// Desktop computer-use MCP server for Kilo (zero dependencies).
// Observe (list_windows / get_window_state -> UIA tree + bounded window
// screenshot), act by element_index first or by window-relative
// coordinates, then re-observe. Element indexes are only valid for the
// state that produced them; re-capture after every action. Input methods
// activate their target window automatically, so callers never depend on
// whatever happened to be foreground. Actions are executed by a persistent
// helper.ps1 process (UI Automation + SendInput via P/Invoke) over
// JSON-lines stdio. No npm packages required.
import { spawn } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, watch, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import readline from "node:readline";

const HERE = dirname(fileURLToPath(import.meta.url));
const HELPER = join(HERE, "helper.ps1");
const TMP = process.env.TEMP || process.env.TMPDIR || ".";
const PROTOCOL_VERSION = "2024-11-05";

// Last observed state. Element indexes are tied to the UIA tree; coordinate
// actions are tied to the LAST screenshot. Window screenshots are bounded
// to the target window, so coordinate input is window-relative: (0,0) is
// the window's top-left in the screenshot, and the server converts it to
// virtual-screen pixels by adding the window bounds / screenshot origin.
// Full-desktop screenshots (get_screenshot) keep the combined-monitor
// origin instead. The server converts points to virtual-screen pixels
// before sending them to the helper.
let lastState = null; // { windowId, windowBounds: {x, y, width, height} | null, elementCount, tree, screenshot: record | null }
// Bounded screenshot registry: every get_window_state screenshot and
// get_screenshot capture gets a unique id. Coordinate actions resolve an
// explicit screenshotId (or the latest capture for an explicit window_id)
// and validate the point against that screenshot's viewport.
const screenshots = new Map();
const SCREENSHOT_LIMIT = 24;
// Active drag_handle sessions: handleId -> { lastPoint: {x, y}, windowId } in virtual coords.
const dragHandles = new Map();
// Set by runHelper when the helper reports userInputDetected; appended to
// the next tool result so the model re-observes instead of acting on a
// stale view after the user interacted with the desktop.
let userInputNotice = null;
// Automatic overlay: show the yellow status pill/edge glow while computer-use tools are
// active, and hide it when the host turn ends or is cancelled. The Kilo plugin
// forwards session lifecycle events through a local signal file; the idle timer
// remains a fallback for MCP clients without that integration.
const OVERLAY_IDLE_MS = (() => {
  const n = Number(process.env.KILO_CU_OVERLAY_IDLE_MS);
  return Number.isFinite(n) && n > 0 ? n : 12000;
})();
const OVERLAY_AUTO_EXEMPT = new Set(["show_overlay", "hide_overlay", "diagnostic_state", "close"]);
let overlayAutoShown = false;
let overlayManual = false;
let overlayTimer = null;
let overlayToken = 0;
const LIFECYCLE_LOG = join(TMP, "cache", "computer-use", "lifecycle.log");
function lifecycleLog(type, details = {}) {
  if (process.env.COMPUTER_USE_DEBUG !== "1" && !existsSync(join(TMP, "cache", "computer-use", "debug"))) return;
  try {
    mkdirSync(dirname(LIFECYCLE_LOG), { recursive: true });
    appendFileSync(LIFECYCLE_LOG, JSON.stringify({
      time: new Date().toISOString(), source: "server", pid: process.pid, type, ...details
    }) + "\n");
  } catch {}
}

function clearOverlayTimer() {
  if (overlayTimer) { clearTimeout(overlayTimer); overlayTimer = null; }
}
function resetOverlayState() {
  clearOverlayTimer();
  overlayToken++;
  overlayAutoShown = false;
  overlayManual = false;
}
async function autoShowOverlay() {
  lifecycleLog("auto_show", { showing: overlayAutoShown, manual: overlayManual });
  if (overlayManual) { clearOverlayTimer(); return; }
  clearOverlayTimer();
  if (overlayAutoShown) return;
  const token = overlayToken;
  try {
    const r = await runHelper("show_overlay", {});
    if (r.error) throw new Error(r.error);
    if (token === overlayToken) overlayAutoShown = r.showing === true;
  } catch (e) {
    log("overlay auto-show failed:", e.message);
  }
}
async function endTurn() {
  lifecycleLog("turn_end", { showing: overlayAutoShown, manual: overlayManual });
  clearOverlayTimer();
  overlayToken++;
  overlayAutoShown = false;
  overlayManual = false;
  stoppedByEscape = false;
  if (!helperChild) return;
  try {
    const r = await request("hide_overlay", { reset_turn: true }, 5000);
    if (r.error) throw new Error(r.error);
  } catch (e) { log("overlay turn-end hide failed:", e.message); }
}
const TURN_SIGNAL_DIR = join(TMP, "cache", "computer-use", "turn-ended");
const TURN_SIGNAL_NAME = String(process.ppid);
let turnLifecycleIntegrated = existsSync(join(TURN_SIGNAL_DIR, TURN_SIGNAL_NAME));
try {
  mkdirSync(TURN_SIGNAL_DIR, { recursive: true });
  const turnSignalWatcher = watch(TURN_SIGNAL_DIR, (eventType, filename) => {
    if (String(filename) !== TURN_SIGNAL_NAME) return;
    lifecycleLog("turn_signal");
    turnLifecycleIntegrated = true;
    clearOverlayTimer();
    void endTurn();
  });
  turnSignalWatcher.unref();
} catch (e) { log("turn-end watcher unavailable:", e.message); }
function scheduleOverlayHide() {
  if (turnLifecycleIntegrated) { clearOverlayTimer(); return; }
  if (overlayManual || !overlayAutoShown) return;
  clearOverlayTimer();
  const token = ++overlayToken;
  lifecycleLog("idle_scheduled");
  overlayTimer = setTimeout(async () => {
    overlayTimer = null;
    lifecycleLog("idle_hide");
    if (token !== overlayToken || overlayManual) return;
    overlayAutoShown = false;
    try {
      const r = await request("hide_overlay", {}, 5000);
      if (r.error) throw new Error(r.error);
    } catch (e) { log("overlay auto-hide failed:", e.message); }
  }, OVERLAY_IDLE_MS);
  if (typeof overlayTimer.unref === "function") overlayTimer.unref();
}

// Persistent helper client (native transport shape): spawn once with
// --parent-pid, JSON-lines over stdio, 10s request timeout (15s for
// screenshots / typing / launch) that preserves the child on timeout.
// Turn scope: a session id for this server process and a fresh turn id
// per tools/call; a physical Escape writes the native interrupt marker
// cache/computer-use/interrupts/<session>/<turn>/computer-use-escape-stop
// and stops the turn permanently (no further helper calls this turn).
const sessionId = randomUUID();
let turnId = randomUUID();
let stoppedByEscape = false;
let helperChild = null;
let helperBuffer = "";
const pending = new Map(); // id -> { resolve, reject, timer }
const ESCAPE_STOP_MESSAGE = "Computer Use was stopped by the user with the physical Escape key. Stop your work, do not call further Computer Use tools in this turn, and send a final message noting that the user stopped Computer Use.";

function writeInterruptMarker() {
  try {
    const dir = join(TMP, "cache", "computer-use", "interrupts", sessionId, turnId);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "computer-use-escape-stop"), "");
  } catch {}
}

function killHelper() {
  resetOverlayState();
  if (helperChild) { try { helperChild.kill(); } catch {} helperChild = null; }
}
process.on("exit", killHelper);
process.on("SIGINT", () => { killHelper(); process.exit(0); });
process.on("SIGTERM", () => { killHelper(); process.exit(0); });

function spawnHelper() {
  if (helperChild) return helperChild;
  const child = spawn("powershell.exe",
    ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
     "-File", HELPER, "-ParentPid", String(process.pid)],
    { stdio: ["pipe", "pipe", "pipe"] });
  helperChild = child;
  child.stderr.on("data", (d) => log("helper stderr:", d.toString().trim()));
  child.stdout.on("data", (d) => {
    helperBuffer += d.toString();
    let nl;
    while ((nl = helperBuffer.indexOf("\n")) >= 0) {
      const line = helperBuffer.slice(0, nl).trim();
      helperBuffer = helperBuffer.slice(nl + 1);
      if (!line) continue;
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      const p = pending.get(msg.id);
      if (!p) continue;
      pending.delete(msg.id);
      clearTimeout(p.timer);
      p.resolve(msg);
    }
  });
  child.on("error", (err) => {
    if (helperChild !== child) return;
    resetOverlayState();
    log("helper error:", err.message);
    for (const [, p] of pending) { clearTimeout(p.timer); p.reject(err); }
    pending.clear();
    helperChild = null;
  });
  child.on("exit", () => {
    if (helperChild !== child) return;
    lifecycleLog("helper_exit");
    resetOverlayState();
    for (const [, p] of pending) { clearTimeout(p.timer); p.reject(new Error("helper exited")); }
    pending.clear();
    helperChild = null;
  });
  return child;
}

async function request(method, params, timeoutMs = 10000) {
  const child = spawnHelper();
  if (!child.stdin.writable) throw new Error("helper stdin unavailable");
  const id = randomUUID();
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pending.delete(id);
      // Preserve the helper on timeout (native transport keeps the child
      // and only rejects the request), so the next call reuses it.
      reject(new Error(`helper timeout: ${method}`));
    }, timeoutMs);
    pending.set(id, { resolve, reject, timer });
    child.stdin.write(JSON.stringify({ id, method, params }) + "\n", (err) => {
      if (err) { clearTimeout(timer); pending.delete(id); reject(err); }
    });
  });
}

// Helper-level request that converts a physical-Escape error into the
// native stop: write the interrupt marker, latch stoppedByEscape, and
// return an error response (or throw when the caller wants a throw).
async function helperRequest(method, params, timeoutMs) {
  const r = await request(method, params, timeoutMs);
  if (r.error) throw new Error(r.error);
  return r;
}

// Returns an error response when the helper reported a physical Escape,
// handling the native stop side effects (interrupt marker + stopped latch).
function escapeStop() {
  stoppedByEscape = true;
  resetOverlayState();
  writeInterruptMarker();
  return { content: textContent(ESCAPE_STOP_MESSAGE), isError: true };
}
// Wrap a helper result: if it carries an Escape error, stop the turn.
function checkEscapeResult(r) {
  if (r?.error && /physical Escape/.test(r.error)) { stoppedByEscape = true; resetOverlayState(); writeInterruptMarker(); return true; }
  return false;
}

function registerScreenshot(rec) {
  screenshots.set(rec.id, rec);
  while (screenshots.size > SCREENSHOT_LIMIT) {
    const oldest = screenshots.keys().next().value;
    screenshots.delete(oldest);
  }
  return rec;
}
function recordWindowScreenshot(id, shot, windowId, windowBounds) {
  return registerScreenshot({ id, kind: "window", originX: shot.originX, originY: shot.originY,
    width: shot.width, height: shot.height, windowId, windowBounds: windowBounds || null });
}
function recordDesktopScreenshot(id, shot) {
  return registerScreenshot({ id, kind: "desktop", originX: shot.originX, originY: shot.originY,
    width: shot.width, height: shot.height, windowId: null, windowBounds: null });
}
function latestScreenshotForWindow(windowId) {
  let found = null;
  for (const rec of screenshots.values()) {
    if (rec.kind === "window" && rec.windowId === windowId) found = rec;
  }
  return found;
}
function screenshotForInput(a) {
  if (a.screenshotId) {
    const rec = screenshots.get(a.screenshotId);
    if (!rec) throw new Error(`unknown screenshotId ${a.screenshotId}`);
    return rec;
  }
  if (a.window_id) {
    const rec = latestScreenshotForWindow(a.window_id);
    if (rec) return rec;
    throw new Error(`no screenshots captured for window ${a.window_id}`);
  }
  const latest = lastState?.screenshot ? screenshots.get(lastState.screenshot.id) : null;
  if (latest) return latest;
  if (lastState?.windowId) throw new Error(`no screenshots captured for window ${lastState.windowId}`);
  throw new Error("no screenshots captured for another window");
}
// Validate a screenshot-relative point (0,0 = top-left of the screenshot
// region) and convert it to virtual-screen pixels for the helper. For
// window screenshots the origin is the window's top-left; for full-desktop
// screenshots it is the combined-monitor origin. The helper uses
// SetCursorPos, which handles negative origins natively.
function resolvePointOnScreenshot(shot, x, y) {
  if (!Number.isFinite(x) || !Number.isFinite(y)) throw new Error("x and y must be finite numbers");
  const sx = Math.round(x), sy = Math.round(y);
  if (sx < 0 || sy < 0 || sx >= shot.width || sy >= shot.height) {
    throw new Error(`point (${x}, ${y}) is outside viewport { originX: ${shot.originX}, originY: ${shot.originY}, width: ${shot.width}, height: ${shot.height} }`);
  }
  return { x: Math.round(shot.originX + sx), y: Math.round(shot.originY + sy) };
}
function resolveCoordinate(a, x, y) {
  const shot = screenshotForInput(a);
  const point = resolvePointOnScreenshot(shot, x, y);
  const windowId = a.window_id || (shot.kind === "window" ? shot.windowId : undefined);
  return { point, windowId, shot };
}
async function resolvePoint(a, x, y) { return resolveCoordinate(a, x, y).point; }
function normalizeMouseButton(value) {
  if (value === undefined || value === null || String(value).trim() === "") return "left";
  switch (String(value).trim().toLowerCase()) {
    case "l": case "left": return "left";
    case "r": case "right": return "right";
    case "m": case "middle": return "middle";
    default: throw new Error(`unsupported mouse_button: ${value}`);
  }
}
function normalizeClickCount(value) {
  if (value === undefined || value === null) return 1;
  if (!Number.isInteger(value) || value < 1) throw new Error("click_count must be >= 1");
  return value;
}
function clickOptions(a) {
  const button = normalizeMouseButton(a.mouse_button);
  const count = normalizeClickCount(a.click_count);
  if (button === "right" && count > 1) throw new Error("right double click is not supported");
  return { button, count };
}
function normalizeScrollDirection(value) {
  if (value === undefined || value === null) throw new Error("unsupported scroll direction: ");
  switch (String(value).trim().toLowerCase()) {
    case "up": case "u": return "up";
    case "down": case "d": return "down";
    case "left": case "l": return "left";
    case "right": case "r": return "right";
    default: throw new Error(`unsupported scroll direction: ${value}`);
  }
}
function normalizeScrollPages(value) {
  if (value === undefined || value === null) return 1;
  const v = Number(value);
  if (!Number.isFinite(v) || v <= 0) throw new Error("pages must be a finite number > 0");
  return v;
}
function scrollWheelDeltas(a) {
  if (a.direction !== undefined && a.direction !== null) {
    const dir = normalizeScrollDirection(a.direction);
    const pages = normalizeScrollPages(a.pages);
    const delta = 120 * Math.max(1, Math.round(pages * 3));
    switch (dir) {
      case "up": return { scrollX: 0, scrollY: delta };
      case "down": return { scrollX: 0, scrollY: -delta };
      case "left": return { scrollX: -delta, scrollY: 0 };
      case "right": return { scrollX: delta, scrollY: 0 };
    }
  }
  if (!Number.isFinite(a.scrollY) && !Number.isFinite(a.scrollX)) throw new Error("unsupported scroll direction: ");
  return { scrollX: Number.isFinite(a.scrollX) ? a.scrollX : 0, scrollY: Number.isFinite(a.scrollY) ? a.scrollY : 0 };
}
function validateLaunchApp(a) {
  if (typeof a.app !== "string" || a.app.trim() === "") throw new Error("app is required");
  const app = a.app.trim();
  if (/^pid[:_.\-\s]*\d+$/i.test(app) || /^\d+$/.test(app)) throw new Error("launch_app does not support pid app identifiers");
  if (/[&|<>^%!"`\r\n]/.test(app)) throw new Error("launch_app has no approved target");
  return app;
}

function log(...args) { process.stderr.write("[computer-use] " + args.join(" ") + "\n"); }

// runHelper over the persistent client: one JSON-lines request. The
// helper returns screenshot pixels as base64 inside screenshot.base64;
// map it to _screenshotBase64 for the existing handleTool code. A
// physical-Escape error latches the turn stop (interrupt marker +
// stoppedByEscape) and throws the native stop message.
async function runHelper(action, params, needShot) {
  const r = await request(action, params, needShot ? 15000 : 10000);
  if (r.error) {
    if (/physical Escape/.test(r.error)) {
      stoppedByEscape = true;
      resetOverlayState();
      writeInterruptMarker();
      throw new Error(ESCAPE_STOP_MESSAGE);
    }
    return r;
  }
  if (r.userInputDetected) {
    userInputNotice = `User input detected: the user interacted with the desktop since your last action (last input ${r.inputIdleMs ?? "?"} ms ago). The screen state may have changed - re-observe with get_window_state before acting, and do not assume your previous action took effect as seen.`;
  }
  if (r.screenshot?.base64) r._screenshotBase64 = r.screenshot.base64;
  return r;
}

const TOOLS = [
  {
    name: "list_windows",
    description: "List top-level desktop windows. Returns each window's id ('pid:class'), name, class, and bounds. Always call this first to pick a target window; ids are unique per window. No screenshot is taken.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "get_window_state",
    description: "Capture a point-in-time state for ONE window: its UI Automation accessibility tree (indexed elements with control type, name, class, bounds, invoke/value capability) plus a screenshot bounded to that window only (window-relative coordinates, (0,0) = window top-left). Element indexes are ONLY valid for the state that produced them - re-capture after every action that may change the tree. Prefer acting by element_index over coordinates. include_screenshot defaults true; include_text defaults true. Set include_text=false to get only the screenshot.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from list_windows, e.g. '500:CabinetWClass'. Required unless app is given." },
        app: { type: "string", description: "Exact window title from list_windows, e.g. 'Downloads - File Explorer'. Use instead of window_id." },
        include_screenshot: { type: "boolean", description: "Capture a full-screen screenshot. Default true." },
        include_text: { type: "boolean", description: "Capture the UIA accessibility tree. Default true." }
      },
      additionalProperties: false
    }
  },
  {
    name: "activate_window",
    description: "Bring a window to the foreground (restore + SetForegroundWindow). Use after list_windows when the target window is not focused. Then re-capture get_window_state.",
    inputSchema: {
      type: "object",
      properties: { window_id: { type: "string", description: "Window id from list_windows." } },
      required: ["window_id"], additionalProperties: false
    }
  },
  {
    name: "click",
    description: "Click an element by element_index from the LATEST get_window_state (preferred; uses InvokePattern when available, focuses Edit elements directly, otherwise clicks the element center), or by window-relative x/y coordinates (0,0 = top-left of the target window in the latest window screenshot; pass window_id or screenshotId). The target window is activated automatically. Element indexes are invalid after the tree changes - re-capture state first. After clicking, re-capture get_window_state to verify.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from the latest get_window_state. Required when using element_index." },
        element_index: { type: "integer", description: "Element index from the latest get_window_state tree." },
        x: { type: "integer", description: "Screenshot-relative x coordinate (use instead of element_index when no suitable element exists)." },
        y: { type: "integer", description: "Screenshot-relative y coordinate." },
        screenshotId: { type: "string", description: "Screenshot id from get_window_state / get_screenshot. Its origin and viewport bound x/y." },
        click_count: { type: "integer", description: "Number of clicks >= 1. Default 1. Right double click is not supported." },
        mouse_button: { type: "string", description: "left|right|middle (aliases l|r|m). Default 'left'." }
      },
      additionalProperties: false
    }
  },
  {
    name: "click_element",
    description: "Click an indexed element from the latest get_window_state. Uses InvokePattern when available, focuses Edit elements directly, otherwise validates and clicks the element center. Re-capture get_window_state afterwards.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from the latest get_window_state." },
        element_index: { type: "integer", description: "Element index from the latest get_window_state tree." },
        click_count: { type: "integer", description: "Number of clicks >= 1. Default 1. Right double click is not supported." },
        mouse_button: { type: "string", description: "left|right|middle (aliases l|r|m). Default 'left'." }
      },
      required: ["window_id", "element_index"], additionalProperties: false
    }
  },
  {
    name: "scroll_element",
    description: "Scroll an indexed element from the latest get_window_state in a direction (up|down|left|right) by pages (default 1) using wheel input at the element center. Re-capture get_window_state afterwards.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from the latest get_window_state." },
        element_index: { type: "integer", description: "Element index from the latest get_window_state tree." },
        direction: { type: "string", description: "Scroll direction: up|down|left|right (aliases u|d|l|r)." },
        pages: { type: "number", description: "Pages to scroll, finite number > 0. Default 1." }
      },
      required: ["window_id", "element_index", "direction"], additionalProperties: false
    }
  },
  {
    name: "press_key",
    description: "Press a keyboard chord into a window's current focus. The target window (window_id, or the last observed window) is activated automatically. Key names: single letters/digits, space, return, tab, escape, backspace, delete, home, end, pageup, pagedown, up, down, left, right, control/ctrl, alt, shift, super. Chords are '+' separated, e.g. 'control+c', 'alt+tab'.",
    inputSchema: {
      type: "object",
      properties: {
        key: { type: "string", description: "Key or '+'-separated chord, e.g. 'Return' or 'control+c'." },
        window_id: { type: "string", description: "Window id to activate first. Defaults to the last observed window." }
      },
      required: ["key"], additionalProperties: false
    }
  },
  {
    name: "type_text",
    description: "Type text into the current keyboard focus. Short single-line ASCII is typed one character at a time; multiline, long, or non-ASCII text uses a synchronized temporary clipboard paste. The target window (window_id, or the last observed window) is activated automatically, so focus an Edit element by element_index first when targeting a specific field. Then re-capture state to verify. Do not use for passwords or secrets.",
    inputSchema: {
      type: "object",
      properties: {
        text: { type: "string", description: "Text to type." },
        window_id: { type: "string", description: "Window id to activate first. Defaults to the last observed window." }
      },
      required: ["text"], additionalProperties: false
    }
  },
  {
    name: "set_value",
    description: "Replace the value of an editable element (element_index from the latest get_window_state) via its ValuePattern. Use instead of click+type_text when the element supports it. Re-capture state afterwards.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from the latest get_window_state." },
        element_index: { type: "integer", description: "Element index from the latest get_window_state tree." },
        value: { type: "string", description: "New value." }
      },
      required: ["window_id", "element_index", "value"], additionalProperties: false
    }
  },
  {
    name: "scroll",
    description: "Scroll at a screenshot-relative point (pass screenshotId, or window_id for a window-relative point). Supply direction (up|down|left|right) and optional pages (>0, default 1), or raw wheel deltas scrollX/scrollY. The target window is activated automatically. Prefer scroll_element when an element supports it.",
    inputSchema: {
      type: "object",
      properties: {
        x: { type: "integer" }, y: { type: "integer" },
        window_id: { type: "string", description: "Window id for window-relative coordinates (activated automatically). Use instead of screenshotId when the point is relative to the window." },
        screenshotId: { type: "string", description: "Screenshot id from get_window_state / get_screenshot. Its origin and viewport bound x/y." },
        direction: { type: "string", description: "Scroll direction: up|down|left|right (aliases u|d|l|r)." },
        pages: { type: "number", description: "Pages to scroll, finite number > 0. Default 1." },
        scrollX: { type: "integer", description: "Raw horizontal wheel delta (legacy)." },
        scrollY: { type: "integer", description: "Raw vertical wheel delta (legacy)." }
      },
      required: ["x", "y"], additionalProperties: false
    }
  },
  {
    name: "drag",
    description: "Drag from one window-relative point to another (left button, 10 steps; 0,0 = top-left of the target window in the latest window screenshot; pass window_id or screenshotId). The target window is activated automatically. Use for sliders, window moves, and file dragging. Re-capture state afterwards.",
    inputSchema: {
      type: "object",
      properties: {
        from_x: { type: "integer" }, from_y: { type: "integer" }, to_x: { type: "integer" }, to_y: { type: "integer" },
        window_id: { type: "string", description: "Window id for window-relative coordinates (activated automatically)." },
        screenshotId: { type: "string", description: "Screenshot id from the latest get_window_state / get_screenshot. Omit when window_id is given." }
      },
      required: ["from_x", "from_y", "to_x", "to_y"], additionalProperties: false
    }
  },
  {
    name: "launch_app",
    description: "Launch an app by executable path or command name (e.g. 'notepad.exe', 'C:\\\\Program Files\\\\App\\\\app.exe'). Then call list_windows to find its window and get_window_state to observe it. Never pass shell metacharacters.",
    inputSchema: {
      type: "object",
      properties: { app: { type: "string", description: "Executable path or command name." } },
      required: ["app"], additionalProperties: false
    }
  },
  {
    name: "get_screenshot",
    description: "Capture a screenshot of the full desktop (all monitors combined into one image, virtual screen). Returns screenshotId, originX, originY, width, height. Coordinate actions (click, scroll, drag, move) must pass this screenshotId and use screenshot-relative pixels (0,0 = top-left of the combined image). Use when you need a fresh image without the element list. Prefer get_window_state when you also need to act by element_index.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "list_apps",
    description: "List apps with their currently open windows (grouped by process). Each app has id (process name), displayName, isRunning, and windows[]. Use to discover apps before list_windows / get_window_state.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "get_window",
    description: "Rehydrate a currently open window by id from list_windows (returns {id, app, title}). Useful after losing a window binding. Does not capture state - call get_window_state next.",
    inputSchema: {
      type: "object",
      properties: { window_id: { type: "string", description: "Window id from list_windows, e.g. '500:CabinetWClass'." } },
      required: ["window_id"], additionalProperties: false
    }
  },
  {
    name: "move",
    description: "Move the pointer to a window-relative point (0,0 = top-left of the target window in the latest window screenshot). Pass window_id or screenshotId; the target window is activated automatically. No click. Use for hover.",
    inputSchema: {
      type: "object",
      properties: {
        x: { type: "integer", description: "Window-relative x (0 = left edge of the window screenshot)." },
        y: { type: "integer", description: "Window-relative y (0 = top edge of the window screenshot)." },
        window_id: { type: "string", description: "Window id for window-relative coordinates (activated automatically)." },
        screenshotId: { type: "string", description: "screenshotId from the latest get_window_state / get_screenshot. Omit when window_id is given." }
      },
      required: ["x", "y"], additionalProperties: false
    }
  },
  {
    name: "move_relative",
    description: "Move the desktop pointer by a relative offset (dx, dy in pixels) from its current position. No screenshotId needed.",
    inputSchema: {
      type: "object",
      properties: { dx: { type: "integer" }, dy: { type: "integer" } },
      required: ["dx", "dy"], additionalProperties: false
    }
  },
  {
    name: "key_down",
    description: "Hold a keyboard chord down (does not release). Use key_up to release. The target window (window_id, or the last observed window) is activated automatically. Same key names as press_key: letters/digits, space, return, tab, escape, control/ctrl, alt, shift, super, '+'-separated chords.",
    inputSchema: {
      type: "object",
      properties: {
        key: { type: "string", description: "Key or '+'-separated chord to hold down, e.g. 'control' or 'shift'." },
        window_id: { type: "string", description: "Window id to activate first. Defaults to the last observed window." }
      },
      required: ["key"], additionalProperties: false
    }
  },
  {
    name: "key_up",
    description: "Release a keyboard chord held by key_down. Same key names as press_key.",
    inputSchema: {
      type: "object",
      properties: { key: { type: "string", description: "Key or '+'-separated chord to release, e.g. 'control' or 'shift'." } },
      required: ["key"], additionalProperties: false
    }
  },
  {
    name: "perform_secondary_action",
    description: "Invoke a named accessibility action on an indexed element from the latest get_window_state (e.g. 'Expand', 'Collapse', 'ScrollIntoView', 'Close', 'Minimize', 'Maximize', 'Restore'). Falls back to InvokePattern when no pattern-specific handler applies.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from the latest get_window_state." },
        element_index: { type: "integer", description: "Element index from the latest get_window_state tree." },
        action: { type: "string", description: "Secondary action name." }
      },
      required: ["window_id", "element_index", "action"], additionalProperties: false
    }
  },
  {
    name: "select_text",
    description: "Select text in an indexed editable element from the latest get_window_state. Uses TextPattern to select all text, or the span bounded by prefix/suffix, and falls back to focus + Ctrl+A when TextPattern is unavailable or the bounds do not match.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from the latest get_window_state." },
        element_index: { type: "integer", description: "Element index from the latest get_window_state tree." },
        prefix: { type: "string", description: "Optional text immediately before the target span. With suffix, selects text between them; alone selects text after it to the end." },
        suffix: { type: "string", description: "Optional text immediately after the target span. With prefix, selects text between them; alone selects text from the start up to it." }
      },
      required: ["window_id", "element_index"], additionalProperties: false
    }
  },
  {
    name: "paste",
    description: "Paste plain text into the currently focused control, then restore the previous clipboard contents. Use instead of type_text when the text is long or contains special characters.",
    inputSchema: {
      type: "object",
      properties: { text: { type: "string", description: "Plain text to paste." } },
      required: ["text"], additionalProperties: false
    }
  },
  {
    name: "clipboard_read",
    description: "Read the current Windows clipboard text (empty string if none).",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "clipboard_write",
    description: "Write plain text to the Windows clipboard.",
    inputSchema: {
      type: "object",
      properties: { text: { type: "string" } },
      required: ["text"], additionalProperties: false
    }
  },
  {
    name: "clipboard_release",
    description: "Clear the Windows clipboard.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "drag_handle",
    description: "Create a drag handle: start presses the left mouse button at a screenshot-relative point (requires screenshotId from the latest screenshot), move_to moves the pressed pointer, end releases. A handle can only be started once; move_to/end require a started handle. Use to hold the button while inspecting a fresh screenshot.",
    inputSchema: {
      type: "object",
      properties: {
        action: { type: "string", enum: ["start", "move_to", "end"], description: "Drag-handle operation." },
        handle_id: { type: "string", description: "Handle id returned by start; required for move_to and end." },
        x: { type: "integer", description: "Screenshot-relative x for start / move_to." },
        y: { type: "integer", description: "Screenshot-relative y for start / move_to." },
        screenshotId: { type: "string", description: "screenshotId from the latest screenshot; required for start and move_to." }
      },
      required: ["action"], additionalProperties: false
    }
  },
  {
    name: "show_overlay",
    description: "Show the yellow status-pill/edge-glow overlay ('Kilo is using your computer - press Esc to stop'). It is click-through and never takes focus. The overlay is shown automatically during computer-use tool activity and hides when the turn ends; use this tool to keep it visible until the turn ends, hide_overlay, or a physical Escape. Returns immediately; the overlay runs in the persistent helper.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "hide_overlay",
    description: "Hide the yellow status-pill/edge-glow overlay immediately. It will be shown again automatically on the next computer-use tool call.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "input_state",
    description: "Report whether the user interacted with the desktop (mouse or keyboard) since the previous computer-use call. Returns userInputDetected and inputIdleMs (ms since the last physical input). When userInputDetected is true, re-observe with get_window_state before acting - the screen may have changed under you.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "diagnostic_state",
    description: "Return helper and server diagnostics: helper pid/parent pid, monitor availability and hook error, physical Escape/user-input latch, overlay visibility, captured window bounds, last observed window/bounds/element count, screenshot cache keys, drag handle ids, and whether the turn was stopped by physical Escape.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "close",
    description: "Close the computer-use helper session: asks the helper to shut down, terminates the helper process, and clears server-side screenshot, drag-handle, and last-window state. Does not close any desktop window.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  }
];

function textContent(text) { return [{ type: "text", text }]; }
function imageContent(base64) { return [{ type: "image", data: base64, mimeType: "image/png" }]; }

async function handleTool(name, args) {
  const a = args || {};
  // Fresh turn scope per tools/call (native transport derives it from
  // request metadata); a latched physical Escape stops the whole turn
  // before any further helper call, as in the native client.
  turnId = randomUUID();
  if (stoppedByEscape && name !== "close" && name !== "diagnostic_state") return { content: textContent(ESCAPE_STOP_MESSAGE), isError: true };
  const autoOverlay = !OVERLAY_AUTO_EXEMPT.has(name);
  if (autoOverlay) await autoShowOverlay();
  if (stoppedByEscape && name !== "close" && name !== "diagnostic_state") return { content: textContent(ESCAPE_STOP_MESSAGE), isError: true };
  try {
    return await handleToolInner(name, a);
  } finally {
    if (autoOverlay && !stoppedByEscape) scheduleOverlayHide();
  }
}

async function handleToolInner(name, a) {
  switch (name) {
    case "list_windows": {
      const r = await runHelper("list_windows", {});
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(
        r.windows.map((w) => `[id=${w.id}] '${w.name}' class=${w.class} bounds=${w.bounds}`).join("\n") +
        `\n${r.windows.length} window(s). Pick one with get_window_state.` ) };
    }
    case "get_window_state": {
      const includeShot = a.include_screenshot !== false;
      const includeText = a.include_text !== false;
      if (!includeShot && !includeText)
        return { content: textContent("Error: get_window_state must request include_text, include_screenshot, or both"), isError: true };
      const r = await runHelper("get_window_state",
        { window_id: a.window_id, app: a.app, include_screenshot: includeShot, include_text: includeText }, includeShot);
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      // A new observation supersedes every earlier capture of this window,
      // including text-only observations that contain no replacement image.
      for (const [id, shot] of screenshots) {
        if (shot.kind === "window" && shot.windowId === r.window.id) screenshots.delete(id);
      }
      lastState = { windowId: r.window.id, windowBounds: r.window.bounds || null,
                    elementCount: r.element_count, tree: r.tree || "", screenshot: null };
      if (includeShot && r.screenshot) {
        lastState.screenshot = recordWindowScreenshot(`screenshot-${randomUUID()}`, r.screenshot, r.window.id, r.window.bounds || null);
      }
      const parts = [];
      parts.push(`Window: '${r.window.name}' [${r.window.class}] id=${r.window.id} - ${r.element_count} elements (truncated=${r.truncated}). Focused: ${r.focused_element || "unknown"}`);
      if (lastState.screenshot) {
        const s = lastState.screenshot;
        parts.push(`Screenshot: id=${s.id} originX=${s.originX} originY=${s.originY} width=${s.width} height=${s.height} (bounded to this window; coordinate actions use window-relative pixels, (0,0) = window top-left, and activate this window automatically)`);
      }
      if (includeText) parts.push(r.tree || "(no text captured)");
      else parts.push("(text omitted; call again with include_text=true before acting by element_index)");
      const content = textContent(parts.join("\n\n"));
      if (includeShot && r._screenshotBase64) content.push(...imageContent(r._screenshotBase64));
      return { content };
    }
    case "get_screenshot": {
      const r = await runHelper("get_screenshot", {}, true);
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      const desktopShot = recordDesktopScreenshot(`screenshot-${randomUUID()}`, r.screenshot);
      lastState = { windowId: lastState?.windowId ?? null, windowBounds: lastState?.windowBounds ?? null,
                    elementCount: lastState?.elementCount ?? 0, tree: lastState?.tree ?? "",
                    screenshot: desktopShot };
      const s = lastState.screenshot;
      return { content: [...textContent(`Screenshot ${s.width}x${s.height} originX=${s.originX} originY=${s.originY} id=${s.id} (combines ALL monitors; coordinate actions must pass this screenshotId and use screenshot-relative pixels).`),
                          ...(r._screenshotBase64 ? imageContent(r._screenshotBase64) : [])] };
    }
    case "activate_window": {
      const r = await runHelper("activate_window", { window_id: a.window_id });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Activated window ${a.window_id}. Re-capture get_window_state before acting.`) };
    }
    case "list_apps": {
      const r = await runHelper("list_apps", {});
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(r.apps.map((app) =>
        `${app.id} (displayName='${app.displayName}', isRunning=${app.isRunning}) windows: ` +
        app.windows.map((w) => `[id=${w.id}] '${w.title}' class=${w.class}`).join("; ")
      ).join("\n") + `\n${r.apps.length} app(s). Pick one with list_windows / get_window_state.`) };
    }
    case "get_window": {
      const r = await runHelper("get_window", { window_id: a.window_id });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      const b = r.window.bounds ? ` bounds=${r.window.bounds.x},${r.window.bounds.y},${r.window.bounds.width},${r.window.bounds.height}` : "";
      return { content: textContent(`Window id=${r.window.id} app=${r.window.app} title='${r.window.title}'${b}. Call get_window_state next.`) };
    }
    case "move": {
      const c = resolveCoordinate(a, a.x, a.y);
      const r = await runHelper("move", { x: c.point.x, y: c.point.y, window_id: c.windowId });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Moved pointer to (${a.x}, ${a.y}) (virtual ${r.cursor}). No click.`) };
    }
    case "move_relative": {
      const r = await runHelper("move_relative", { dx: a.dx, dy: a.dy });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Moved pointer by (${a.dx}, ${a.dy}) to virtual ${r.cursor}.`) };
    }
    case "key_down": {
      if (!a.key) return { content: textContent("Error: key is required"), isError: true };
      const r = await runHelper("key_down", { key: a.key, window_id: a.window_id || lastState?.windowId });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Held down ${a.key} (not released). Use key_up to release.`) };
    }
    case "key_up": {
      if (!a.key) return { content: textContent(`Error: key is required`), isError: true };
      const r = await runHelper("key_up", { key: a.key, window_id: a.window_id || lastState?.windowId });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Released ${a.key}.`) };
    }
    case "perform_secondary_action": {
      if (!a.action) return { content: textContent("Error: action is required"), isError: true };
      const r = await runHelper("perform_secondary_action", { window_id: a.window_id, element_index: a.element_index, action: a.action });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Performed '${a.action}' on element ${a.element_index}. Re-capture get_window_state - indexes may have changed.`) };
    }
    case "select_text": {
      const r = await runHelper("select_text", { window_id: a.window_id, element_index: a.element_index, prefix: a.prefix, suffix: a.suffix });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Selected text in element ${a.element_index} via ${r.method}${r.branch ? ` (${r.branch})` : ""}.`) };
    }
    case "paste": {
      if (typeof a.text !== "string") return { content: textContent("Error: text is required"), isError: true };
      const r = await runHelper("paste", { text: a.text, window_id: a.window_id || lastState?.windowId });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Pasted text (previous clipboard restored).`) };
    }
    case "clipboard_read": {
      const r = await runHelper("clipboard_read", {});
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Clipboard text: ${r.text ? JSON.stringify(r.text) : "(empty)"}`) };
    }
    case "clipboard_write": {
      if (typeof a.text !== "string") return { content: textContent("Error: text is required"), isError: true };
      const r = await runHelper("clipboard_write", { text: a.text });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Clipboard set (${a.text.length} characters).`) };
    }
    case "clipboard_release": {
      const r = await runHelper("clipboard_release", {});
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Clipboard cleared.`) };
    }
    case "drag_handle": {
      const key = a.handle_id || "default";
      if (a.action === "start") {
        if (dragHandles.has(key))
          return { content: textContent("Error: drag handle can only be started once"), isError: true };
        const c = resolveCoordinate(a, a.x, a.y);
          const r = await runHelper("mouse_down", { x: c.point.x, y: c.point.y, window_id: c.windowId });
        if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
        dragHandles.set(key, { lastPoint: c.point, windowId: c.windowId, shotId: c.shot.id });
        return { content: textContent(`Drag handle started at (${a.x}, ${a.y}) (virtual ${r.cursor}). Use move_to / end with handle_id '${key}'.`) };
      }
      if (!dragHandles.has(key))
        return { content: textContent("Error: drag handle must be started before moving / ending"), isError: true };
      const handle = dragHandles.get(key);
      if (a.action === "move_to") {
        const moveArgs = { ...a };
        if (!moveArgs.screenshotId && handle.shotId) moveArgs.screenshotId = handle.shotId;
        const c = resolveCoordinate(moveArgs, a.x, a.y);
        const targetWindowId = c.windowId || handle.windowId;
        const r = await runHelper("move", { x: c.point.x, y: c.point.y, window_id: targetWindowId });
        if (r.error) {
          // Release the held button on error.
          try { await runHelper("mouse_up", { ...handle.lastPoint }); } catch {}
          dragHandles.delete(key);
          return { content: textContent(`Error: ${r.error}`), isError: true };
        }
        handle.lastPoint = c.point;
        return { content: textContent(`Drag handle moved to (${a.x}, ${a.y}) (virtual ${r.cursor}). Button still held.`) };
      }
      if (a.action === "end") {
        const r = await runHelper("mouse_up", { ...handle.lastPoint });
        dragHandles.delete(key);
        if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
        return { content: textContent(`Drag handle ended (button released at virtual ${r.cursor}).`) };
      }
      return { content: textContent("Error: action must be start, move_to, or end"), isError: true };
    }
    case "click": {
      const opts = clickOptions(a);
      const useElement = Number.isInteger(a.element_index);
      if (!useElement) {
        if (!Number.isFinite(a.x) || !Number.isFinite(a.y))
          throw new Error("click requires either element_index or finite x and y coordinates");
        const c = resolveCoordinate(a, a.x, a.y);
          const r = await runHelper("click", { x: c.point.x, y: c.point.y, window_id: c.windowId, click_count: opts.count, mouse_button: opts.button });
        if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
        return { content: textContent(`Clicked at (${a.x}, ${a.y}) (virtual ${r.cursor}). Re-capture get_window_state to verify.`) };
      }
      const r = await runHelper("click", {
        window_id: a.window_id || lastState?.windowId, element_index: a.element_index,
        click_count: opts.count, mouse_button: opts.button
      });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Clicked element ${a.element_index} via ${r.method}. Re-capture get_window_state - indexes are now stale.`) };
    }
    case "click_element": {
      const opts = clickOptions(a);
      if (!Number.isInteger(a.element_index)) throw new Error("element_index is required");
      const r = await runHelper("click_element", {
        window_id: a.window_id, element_index: a.element_index,
        click_count: opts.count, mouse_button: opts.button
      });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Clicked element ${a.element_index} via ${r.method}. Re-capture get_window_state - indexes are now stale.`) };
    }
    case "press_key": {
      if (!a.key) return { content: textContent("Error: key is required"), isError: true };
      const r = await runHelper("press_key", { key: a.key, window_id: a.window_id || lastState?.windowId });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Pressed ${a.key}. Re-capture get_window_state to verify.`) };
    }
    case "type_text": {
      if (typeof a.text !== "string") return { content: textContent("Error: text is required"), isError: true };
      // Long, multiline, or non-ASCII input is not consistent across Windows
      // controls and keyboard layouts. Use synchronized clipboard paste.
      const action = /[\r\n]/.test(a.text) || a.text.length > 32 || /[^\x00-\x7F]/.test(a.text) ? "paste" : "type_text";
      const r = await runHelper(action, { text: a.text, window_id: a.window_id || lastState?.windowId });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Typed ${a.text.length} character(s). Re-capture get_window_state to verify.`) };
    }
    case "set_value": {
      if (typeof a.value !== "string") return { content: textContent("Error: value is required"), isError: true };
      const r = await runHelper("set_value", { window_id: a.window_id, element_index: a.element_index, value: a.value });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Set value on element ${a.element_index}. Re-capture get_window_state to verify.`) };
    }
    case "scroll": {
      if (!Number.isFinite(a.x) || !Number.isFinite(a.y)) throw new Error("scroll requires finite x and y coordinates");
      const deltas = scrollWheelDeltas(a);
      const c = resolveCoordinate(a, a.x, a.y);
      const r = await runHelper("scroll", { x: c.point.x, y: c.point.y, window_id: c.windowId, scrollX: deltas.scrollX, scrollY: deltas.scrollY });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Scrolled at (${a.x}, ${a.y}) (virtual ${r.cursor}) scrollX=${deltas.scrollX} scrollY=${deltas.scrollY}. Re-capture get_window_state to verify.`) };
    }
    case "scroll_element": {
      if (!Number.isInteger(a.element_index)) throw new Error("element_index is required");
      const r = await runHelper("scroll_element", {
        window_id: a.window_id, element_index: a.element_index, direction: a.direction, pages: a.pages
      });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Scrolled element ${a.element_index} ${r.direction} (${r.pages} page(s), virtual ${r.x},${r.y}). Re-capture get_window_state to verify.`) };
    }
    case "drag": {
      if (![a.from_x, a.from_y, a.to_x, a.to_y].every(Number.isFinite))
        throw new Error("drag requires finite from_x, from_y, to_x, and to_y coordinates");
      const fromC = resolveCoordinate(a, a.from_x, a.from_y);
      const toC = resolveCoordinate(a, a.to_x, a.to_y);
      const r = await runHelper("drag", { from_x: fromC.point.x, from_y: fromC.point.y, to_x: toC.point.x, to_y: toC.point.y, window_id: fromC.windowId });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Dragged (${a.from_x}, ${a.from_y}) -> (${a.to_x}, ${a.to_y}). Re-capture get_window_state to verify.`) };
    }
    case "show_overlay": {
      clearOverlayTimer(); overlayToken++;
      const r = await runHelper("show_overlay", {});
      if (r.error || !r.showing) {
        resetOverlayState();
        return { content: textContent(`Error: ${r.error || "Overlay did not appear"}`), isError: true };
      }
      overlayManual = true; overlayAutoShown = false;
      return { content: textContent("Overlay showing: yellow status pill + edge glow, 'Kilo is using your computer' / 'Esc to cancel'. It stays visible until the turn ends, hide_overlay, or the physical Escape key. Returns immediately; the overlay runs in the persistent helper while you keep acting.") };
    }
    case "hide_overlay": {
      clearOverlayTimer(); overlayToken++;
      overlayManual = false; overlayAutoShown = false;
      const r = await runHelper("hide_overlay", {});
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent("Overlay hidden.") };
    }
    case "input_state": {
      const r = await runHelper("input_state", {});
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`userInputDetected=${r.userInputDetected === true} inputIdleMs=${r.inputIdleMs ?? "?"} (ms since last physical mouse/keyboard input). ${r.userInputDetected === true ? "The user interacted since your last call - re-observe with get_window_state before acting." : "No user input detected since your last call."}`) };
    }
    case "launch_app": {
      const app = validateLaunchApp(a);
      const r = await runHelper("launch_app", { app });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      const w = r.window ? ` window=${r.window.id} '${r.window.name}'` : "";
      const next = r.window ? " Call get_window_state next." : " Call list_windows to find its window.";
      return { content: textContent(`Launched '${r.app || app}' (pid ${r.pid})${w}.${next}`) };
    }
    case "diagnostic_state": {
      const r = await runHelper("diagnostic_state", {});
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      const diag = {
        helper: r,
        server: {
          pid: process.pid,
          session_id: sessionId,
          turn_id: turnId,
          last_window_id: lastState?.windowId ?? null,
          last_window_bounds: lastState?.windowBounds ?? null,
          element_count: lastState?.elementCount ?? 0,
          screenshot_cache_keys: [...screenshots.keys()],
          screenshot_cache_limit: SCREENSHOT_LIMIT,
          drag_handle_ids: [...dragHandles.keys()],
          stopped_by_escape: stoppedByEscape,
          overlay: {
            showing: r.overlay?.showing === true,
            mode: overlayManual ? "manual" : "auto",
            idle_ms: OVERLAY_IDLE_MS,
            turn_lifecycle: turnLifecycleIntegrated,
            pending_hide: overlayTimer !== null
          }
        }
      };
      return { content: textContent(JSON.stringify(diag, null, 2)) };
    }
    case "close": {
      let r;
      try { r = await runHelper("close", {}); } catch (e) { r = { error: e.message }; }
      killHelper();
      dragHandles.clear();
      screenshots.clear();
      lastState = null;
      stoppedByEscape = false;
      userInputNotice = null;
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent("Computer-use helper closed; cached screenshots, drag handles, and last-window state cleared.") };
    }
    default:
      return { content: textContent(`Unknown tool: ${name}`), isError: true };
  }
}

function send(obj) { process.stdout.write(JSON.stringify(obj) + "\n"); }

const rl = readline.createInterface({ input: process.stdin, terminal: false });
rl.on("line", async (line) => {
  if (!line.trim()) return;
  let req;
  try { req = JSON.parse(line); } catch { return; }
  if (req.method === "notifications/initialized") return;
  // Kilo emits request-scoped cancellation/end-turn notifications after
  // individual tool calls. Once its plugin integration is available, only
  // session.idle/turn.close signals may finish the overlay turn.
  if (req.method === "notifications/end_turn") {
    if (!turnLifecycleIntegrated) void endTurn();
    return;
  }
  if (req.method === "notifications/cancelled") return;
  if (!req.id && req.id !== 0) return;
  try {
    let result;
    if (req.method === "initialize") {
      result = { protocolVersion: PROTOCOL_VERSION,
                 capabilities: { tools: {} },
                 serverInfo: { name: "kilo-computer-use", version: "1.0.0" } };
    } else if (req.method === "ping") {
      result = {};
    } else if (req.method === "tools/list") {
      result = { tools: TOOLS };
    } else if (req.method === "tools/call") {
      userInputNotice = null;
      try {
        result = await handleTool(req.params.name, req.params.arguments || {});
      } catch (e) {
        log("tool error:", e.message);
        result = { content: textContent(`Error: ${e.message}`), isError: true };
      }
      if (userInputNotice && Array.isArray(result.content)) {
        result.content.push(...textContent(userInputNotice));
        userInputNotice = null;
      }
    } else {
      send({ jsonrpc: "2.0", id: req.id, error: { code: -32601, message: `Method not found: ${req.method}` } });
      return;
    }
    send({ jsonrpc: "2.0", id: req.id, result });
  } catch (e) {
    log("error:", e.message);
    send({ jsonrpc: "2.0", id: req.id, error: { code: -32000, message: e.message } });
  }
});
log("kilo-computer-use MCP server listening on stdio");

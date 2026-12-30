// Desktop computer-use MCP server for Kilo (zero dependencies).
// Mirrors the Sky window2 contract: observe (list_windows /
// get_window_state -> UIA tree + screenshot), act by element_index or by
// screen coordinates, then re-observe. Element indexes are only valid for
// the state that produced them; re-capture after every action.
// Actions are executed by helper.ps1 (UI Automation + SendInput via
// P/Invoke), spawned once per tool call. No npm packages required.
import { spawn } from "node:child_process";
import { readFileSync, writeFileSync, existsSync, rmSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import readline from "node:readline";

const HERE = dirname(fileURLToPath(import.meta.url));
const HELPER = join(HERE, "helper.ps1");
const TMP = process.env.TEMP || process.env.TMPDIR || ".";
const PROTOCOL_VERSION = "2024-11-05";

// Last observed state. Element indexes are tied to the UIA tree; coordinate
// actions are tied to the LAST screenshot. Like a typical desktop client,
// coordinate input is screenshot-relative: the screenshot combines ALL
// monitors (virtual screen), and its origin may be negative on multi-display
// setups. The server converts screenshot-relative points to virtual-screen
// pixels by adding the screenshot origin before sending them to the helper.
let lastState = null; // { windowId, elementCount, tree, screenshot: {id, originX, originY, width, height} | null }
// Active drag_handle sessions: handleId -> { lastPoint: {x, y} } in virtual coords.
const dragHandles = new Map();

function requireScreenshot(args) {
  if (!lastState?.screenshot) throw new Error("Take a new desktop screenshot before sending input");
  if (args.screenshotId && args.screenshotId !== lastState.screenshot.id)
    throw new Error("Take a new desktop screenshot before sending input");
  return lastState.screenshot;
}
// Convert a screenshot-relative point (0,0 = top-left of the combined
// multi-monitor image) to virtual-screen pixels for the helper.
function toVirtual(shot, x, y) {
  // Convert screenshot-relative point (0,0 = top-left of the combined
  // multi-monitor image) to virtual-screen pixels by adding the origin.
  // The helper uses SetCursorPos, which handles negative origins natively.
  return { x: Math.round(shot.originX + x), y: Math.round(shot.originY + y) };
}

function log(...args) { process.stderr.write("[computer-use] " + args.join(" ") + "\n"); }

function runHelper(action, params, needShot) {
  return new Promise((resolve, reject) => {
    const outFile = join(TMP, `cu-out-${randomUUID()}.json`);
    const paramsFile = join(TMP, `cu-params-${randomUUID()}.json`);
    // Params go through a file, not the command line: PowerShell drops
    // embedded double quotes from string arguments passed to a child process.
    writeFileSync(paramsFile, JSON.stringify(params));
    const shotFile = needShot ? join(TMP, `cu-shot-${randomUUID()}.png`) : "";
    const args = ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
      "-File", HELPER, "-Action", action, "-ParamsFile", paramsFile,
      "-OutFile", outFile];
    if (shotFile) args.push("-ShotFile", shotFile);
    const child = spawn("powershell.exe", args, { stdio: ["ignore", "ignore", "pipe"] });
    let stderr = "";
    child.stderr.on("data", (d) => (stderr += d.toString()));
    const timer = setTimeout(() => { child.kill(); reject(new Error(`helper timeout: ${action}`)); }, 60000);
    child.on("error", (err) => { clearTimeout(timer); reject(err); });
    child.on("exit", (code) => {
      clearTimeout(timer);
      try {
        if (!existsSync(outFile)) return reject(new Error(`helper produced no result (exit ${code}): ${stderr.slice(-500)}`));
        const result = JSON.parse(readFileSync(outFile, "utf8"));
        rmSync(outFile, { force: true });
        rmSync(paramsFile, { force: true });
        if (shotFile && existsSync(shotFile)) {
          result._screenshotBase64 = readFileSync(shotFile).toString("base64");
          rmSync(shotFile, { force: true });
        }
        resolve(result);
      } catch (e) { reject(e); }
    });
  });
}

const TOOLS = [
  {
    name: "list_windows",
    description: "List top-level desktop windows. Returns each window's id ('pid:class'), name, class, and bounds. Always call this first to pick a target window; ids are unique per window. No screenshot is taken.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  },
  {
    name: "get_window_state",
    description: "Capture a point-in-time state for ONE window: its UI Automation accessibility tree (indexed elements with control type, name, class, bounds, invoke/value capability) plus a full-screen screenshot. Element indexes are ONLY valid for the state that produced them - re-capture after every action that may change the tree. include_screenshot defaults true; include_text defaults true. Set include_text=false to get only the screenshot.",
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
    description: "Click an element by element_index from the LATEST get_window_state (preferred; uses InvokePattern when available, otherwise clicks the element center), or by screen x/y coordinates. Element indexes are invalid after the tree changes - re-capture state first. After clicking, re-capture get_window_state to verify.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from the latest get_window_state. Required when using element_index." },
        element_index: { type: "integer", description: "Element index from the latest get_window_state tree." },
        x: { type: "integer", description: "Screen x coordinate (use instead of element_index when no suitable element exists)." },
        y: { type: "integer", description: "Screen y coordinate." },
        click_count: { type: "integer", description: "Number of clicks. Default 1." },
        mouse_button: { type: "string", enum: ["left", "right", "middle"], description: "Default 'left'." }
      },
      additionalProperties: false
    }
  },
  {
    name: "press_key",
    description: "Press a keyboard chord into the current focus. Key names: single letters/digits, space, return, tab, escape, backspace, delete, home, end, pageup, pagedown, up, down, left, right, control/ctrl, alt, shift, super. Chords are '+' separated, e.g. 'control+c', 'alt+tab'.",
    inputSchema: {
      type: "object",
      properties: { key: { type: "string", description: "Key or '+'-separated chord, e.g. 'Return' or 'control+c'." } },
      required: ["key"], additionalProperties: false
    }
  },
  {
    name: "type_text",
    description: "Type text into the current keyboard focus (Unicode, one character at a time). Focus the target field first (click or set_value), then re-capture state to verify. Do not use for passwords or secrets.",
    inputSchema: {
      type: "object",
      properties: { text: { type: "string", description: "Text to type." } },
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
    description: "Scroll at a screen point. scrollY is the wheel delta (positive = down). Prefer clicking the target element first if it can be scrolled directly.",
    inputSchema: {
      type: "object",
      properties: {
        x: { type: "integer" }, y: { type: "integer" },
        scrollX: { type: "integer", description: "Horizontal wheel delta (reserved; currently only scrollY is applied)." },
        scrollY: { type: "integer", description: "Vertical wheel delta." }
      },
      required: ["x", "y", "scrollY"], additionalProperties: false
    }
  },
  {
    name: "drag",
    description: "Drag from one screen point to another (left button, 10 steps). Use for sliders, window moves, and file dragging. Re-capture state afterwards.",
    inputSchema: {
      type: "object",
      properties: { from_x: { type: "integer" }, from_y: { type: "integer" }, to_x: { type: "integer" }, to_y: { type: "integer" } },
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
    description: "Move the pointer to a screenshot-relative point (from the latest screenshot, which combines all monitors). Requires screenshotId matching the latest screenshot. No click. Use for hover.",
    inputSchema: {
      type: "object",
      properties: {
        x: { type: "integer", description: "Screenshot-relative x (0 = left edge of combined image)." },
        y: { type: "integer", description: "Screenshot-relative y (0 = top edge of combined image)." },
        screenshotId: { type: "string", description: "screenshotId from the latest get_window_state / get_screenshot." }
      },
      required: ["x", "y", "screenshotId"], additionalProperties: false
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
    description: "Hold a keyboard chord down (does not release). Use key_up to release. Same key names as press_key: letters/digits, space, return, tab, escape, control/ctrl, alt, shift, super, '+'-separated chords.",
    inputSchema: {
      type: "object",
      properties: { key: { type: "string", description: "Key or '+'-separated chord to hold down, e.g. 'control' or 'shift'." } },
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
    description: "Select text in an indexed editable element from the latest get_window_state (via TextPattern when available, otherwise focus + Ctrl+A).",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "string", description: "Window id from the latest get_window_state." },
        element_index: { type: "integer", description: "Element index from the latest get_window_state tree." },
        prefix: { type: "string", description: "Optional text immediately before the target text (currently selects all)." },
        suffix: { type: "string", description: "Optional text immediately after the target text (currently selects all)." }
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
  }
];

function textContent(text) { return [{ type: "text", text }]; }
function imageContent(base64) { return [{ type: "image", data: base64, mimeType: "image/png" }]; }

async function handleTool(name, args) {
  const a = args || {};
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
      lastState = { windowId: r.window.id, elementCount: r.element_count, tree: r.tree || "", screenshot: lastState?.screenshot ?? null };
      if (includeShot && r.screenshot) {
        lastState.screenshot = { id: `screenshot-${randomUUID()}`, originX: r.screenshot.originX, originY: r.screenshot.originY,
                                 width: r.screenshot.width, height: r.screenshot.height };
      }
      const parts = [];
      parts.push(`Window: '${r.window.name}' [${r.window.class}] id=${r.window.id} - ${r.element_count} elements (truncated=${r.truncated}). Focused: ${r.focused_element || "unknown"}`);
      if (lastState.screenshot) {
        const s = lastState.screenshot;
        parts.push(`Screenshot: id=${s.id} originX=${s.originX} originY=${s.originY} width=${s.width} height=${s.height} (combines ALL monitors; coordinate actions must pass this screenshotId and use screenshot-relative pixels)`);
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
      lastState = { windowId: lastState?.windowId ?? null, elementCount: lastState?.elementCount ?? 0, tree: lastState?.tree ?? "",
                    screenshot: { id: `screenshot-${randomUUID()}`, originX: r.screenshot.originX, originY: r.screenshot.originY,
                                  width: r.screenshot.width, height: r.screenshot.height } };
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
      return { content: textContent(`Window id=${r.window.id} app=${r.window.app} title='${r.window.title}'. Call get_window_state next.`) };
    }
    case "move": {
      const shot = requireScreenshot(a);
      const v = toVirtual(shot, a.x, a.y);
      const r = await runHelper("move", { x: v.x, y: v.y });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Moved pointer to (${a.x}, ${a.y}) screenshot-relative (virtual ${r.cursor}). No click.`) };
    }
    case "move_relative": {
      const r = await runHelper("move_relative", { dx: a.dx, dy: a.dy });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Moved pointer by (${a.dx}, ${a.dy}) to virtual ${r.cursor}.`) };
    }
    case "key_down": {
      if (!a.key) return { content: textContent("Error: key is required"), isError: true };
      const r = await runHelper("key_down", { key: a.key });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Held down ${a.key} (not released). Use key_up to release.`) };
    }
    case "key_up": {
      if (!a.key) return { content: textContent(`Error: key is required`), isError: true };
      const r = await runHelper("key_up", { key: a.key });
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
      return { content: textContent(`Selected text in element ${a.element_index} via ${r.method}.`) };
    }
    case "paste": {
      if (typeof a.text !== "string") return { content: textContent("Error: text is required"), isError: true };
      const r = await runHelper("paste", { text: a.text });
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
      if (a.action === "start") {
        if (dragHandles.has(a.handle_id || "default"))
          return { content: textContent("Error: drag handle can only be started once"), isError: true };
        const shot = requireScreenshot(a);
        const v = toVirtual(shot, a.x, a.y);
        const r = await runHelper("mouse_down", { x: v.x, y: v.y });
        if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
        dragHandles.set(a.handle_id || "default", { lastPoint: v });
        return { content: textContent(`Drag handle started at (${a.x}, ${a.y}) screenshot-relative (virtual ${r.cursor}). Use move_to / end with handle_id '${a.handle_id || "default"}'.`) };
      }
      if (!dragHandles.has(a.handle_id || "default"))
        return { content: textContent("Error: drag handle must be started before moving / ending"), isError: true };
      if (a.action === "move_to") {
        const shot = requireScreenshot(a);
        const v = toVirtual(shot, a.x, a.y);
        const r = await runHelper("move", { x: v.x, y: v.y });
        if (r.error) {
          // Release the held button on error.
          try { await runHelper("mouse_up", dragHandles.get(a.handle_id || "default").lastPoint); } catch {}
          dragHandles.delete(a.handle_id || "default");
          return { content: textContent(`Error: ${r.error}`), isError: true };
        }
        dragHandles.get(a.handle_id || "default").lastPoint = v;
        return { content: textContent(`Drag handle moved to (${a.x}, ${a.y}) screenshot-relative (virtual ${r.cursor}). Button still held.`) };
      }
      if (a.action === "end") {
        const last = dragHandles.get(a.handle_id || "default").lastPoint;
        const r = await runHelper("mouse_up", last);
        dragHandles.delete(a.handle_id || "default");
        if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
        return { content: textContent(`Drag handle ended (button released at virtual ${r.cursor}).`) };
      }
      return { content: textContent("Error: action must be start, move_to, or end"), isError: true };
    }
    case "click": {
      const useElement = Number.isInteger(a.element_index);
      if (!useElement) {
        if (!Number.isFinite(a.x) || !Number.isFinite(a.y))
          return { content: textContent("Error: click requires either element_index or finite x and y coordinates"), isError: true };
        const shot = requireScreenshot(a);
        const v = toVirtual(shot, a.x, a.y);
        const r = await runHelper("click", { x: v.x, y: v.y, click_count: a.click_count || 1, mouse_button: a.mouse_button || "left" });
        if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
        return { content: textContent(`Clicked at (${a.x}, ${a.y}) screenshot-relative (virtual ${r.cursor}). Re-capture get_window_state to verify.`) };
      }
      const r = await runHelper("click", {
        window_id: a.window_id, element_index: a.element_index,
        click_count: a.click_count || 1, mouse_button: a.mouse_button || "left"
      });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Clicked element ${a.element_index} via ${r.method}. Re-capture get_window_state - indexes are now stale.`) };
    }
    case "press_key": {
      if (!a.key) return { content: textContent("Error: key is required"), isError: true };
      const r = await runHelper("press_key", { key: a.key });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Pressed ${a.key}. Re-capture get_window_state to verify.`) };
    }
    case "type_text": {
      if (typeof a.text !== "string") return { content: textContent("Error: text is required"), isError: true };
      const r = await runHelper("type_text", { text: a.text });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Typed ${r.chars} character(s). Re-capture get_window_state to verify.`) };
    }
    case "set_value": {
      if (typeof a.value !== "string") return { content: textContent("Error: value is required"), isError: true };
      const r = await runHelper("set_value", { window_id: a.window_id, element_index: a.element_index, value: a.value });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Set value on element ${a.element_index}. Re-capture get_window_state to verify.`) };
    }
    case "scroll": {
      const shot = requireScreenshot(a);
      const v = toVirtual(shot, a.x, a.y);
      const r = await runHelper("scroll", { x: v.x, y: v.y, scrollX: a.scrollX || 0, scrollY: a.scrollY });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Scrolled at (${a.x}, ${a.y}) screenshot-relative (virtual ${r.cursor}) scrollX=${a.scrollX || 0} scrollY=${a.scrollY}. Re-capture get_window_state to verify.`) };
    }
    case "drag": {
      const shot = requireScreenshot(a);
      const from = toVirtual(shot, a.from_x, a.from_y);
      const to = toVirtual(shot, a.to_x, a.to_y);
      const r = await runHelper("drag", { from_x: from.x, from_y: from.y, to_x: to.x, to_y: to.y });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Dragged (${a.from_x}, ${a.from_y}) -> (${a.to_x}, ${a.to_y}) screenshot-relative. Re-capture get_window_state to verify.`) };
    }
    case "launch_app": {
      if (!a.app) return { content: textContent("Error: app is required"), isError: true };
      const r = await runHelper("launch_app", { app: a.app });
      if (r.error) return { content: textContent(`Error: ${r.error}`), isError: true };
      return { content: textContent(`Launched '${a.app}' (pid ${r.pid}). Call list_windows to find its window.`) };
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
      result = await handleTool(req.params.name, req.params.arguments);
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

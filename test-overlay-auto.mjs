// Automatic overlay lifecycle: auto-show on activity, turn-end/cancel hide,
// idle fallback, manual suppression, explicit hide, and window filtering.
import { spawn, execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const IDLE = 1200;
const child = spawn("node", [join(HERE, "server.mjs")], {
  stdio: ["pipe", "pipe", "inherit"],
  env: { ...process.env, KILO_CU_OVERLAY_IDLE_MS: String(IDLE) }
});

let nextId = 1;
const pending = new Map();
let buf = "";
child.stdout.on("data", (d) => {
  buf += d.toString();
  let idx;
  while ((idx = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, idx); buf = buf.slice(idx + 1);
    if (!line.trim()) continue;
    try {
      const msg = JSON.parse(line);
      if (msg.id && pending.has(msg.id)) { pending.get(msg.id)(msg); pending.delete(msg.id); }
    } catch {}
  }
});
function request(method, params) {
  const id = nextId++;
  return new Promise((resolve) => {
    pending.set(id, resolve);
    child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
  });
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function call(name, args = {}) {
  const res = await request("tools/call", { name, arguments: args });
  if (!res.result) throw new Error(`${name}: no result (${JSON.stringify(res.error)})`);
  return res.result;
}
async function diag() {
  const res = await call("diagnostic_state");
  return JSON.parse(res.content[0].text);
}
let failures = 0;
function check(label, cond, detail = "") {
  console.log(`${cond ? "PASS" : "FAIL"}: ${label}${detail ? " - " + detail : ""}`);
  if (!cond) failures++;
}
async function waitForTurnEndHide() {
  const deadline = Date.now() + 700;
  let d;
  do {
    d = await diag();
    if (!d.helper.overlay.showing && !d.server.overlay.showing) return d;
    await sleep(25);
  } while (Date.now() < deadline);
  return d;
}

try {
  await request("initialize", {
    protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "test-overlay-auto", version: "1.0" }
  });
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
  let d = await diag();
  check("diagnostic_state does not auto-show", d.helper.overlay.showing === false && d.server.overlay.showing === false);
  check("idle timeout configurable", d.server.overlay.idle_ms === IDLE, `idle_ms=${d.server.overlay.idle_ms}`);

  const lw = await call("list_windows");
  const lwText = lw.content[0].text;
  check("list_windows does not leak auto overlay", !lwText.includes("KiloComputerUseDisplayOverlay"));
  d = await diag();
  check("tool activity auto-shows overlay", d.helper.overlay.showing === true && d.server.overlay.showing === true);
  check("auto hide fallback is scheduled", d.server.overlay.pending_hide === true && d.server.overlay.mode === "auto");

  await sleep(IDLE + 800);
  d = await diag();
  check("idle fallback hides before plugin integration", d.helper.overlay.showing === false && d.server.overlay.showing === false);
  check("idle fallback timer cleared", d.server.overlay.pending_hide === false);

  const pluginSource = readFileSync(join(HERE, "kilo-plugin.js"), "utf8");
  const pluginModule = await import(`data:text/javascript;base64,${Buffer.from(pluginSource).toString("base64")}`);
  const lifecycle = await pluginModule.ComputerUseTurnLifecycle({});
  await sleep(250);
  await lifecycle.event({ event: { type: "session.turn.open", properties: { sessionID: "computer-a" } } });
  await lifecycle.event({ event: { type: "session.turn.open", properties: { sessionID: "other-b" } } });
  await call("list_windows");
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/cancelled", params: { requestId: 1, reason: "tool_complete" } }) + "\n");
  await sleep(100);
  d = await diag();
  check("request cancellation preserves active overlay", d.helper.overlay.showing === true && d.server.overlay.showing === true);
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/end_turn", params: { requestId: 2, reason: "tool_complete" } }) + "\n");
  await sleep(100);
  d = await diag();
  check("request end-turn preserves integrated overlay", d.helper.overlay.showing === true && d.server.overlay.showing === true);
  await lifecycle.event({ event: { type: "session.turn.close", properties: { sessionID: "other-b", reason: "completed" } } });
  await sleep(IDLE + 800);
  d = await diag();
  check("unrelated turn close preserves active overlay", d.helper.overlay.showing === true && d.server.overlay.showing === true);
  check("integrated overlay has no idle fallback", d.server.overlay.pending_hide === false);
  await lifecycle.event({ event: { type: "session.idle", properties: { sessionID: "computer-a" } } });
  d = await waitForTurnEndHide();
  check("session idle hides overlay immediately", d.helper.overlay.showing === false && d.server.overlay.showing === false);

  execFileSync("powershell.exe", ["-NoProfile", "-Command",
    "Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class Esc { [DllImport(\"user32.dll\")] public static extern void keybd_event(byte v, byte s, uint f, UIntPtr e); }'; [Esc]::keybd_event(27,0,0,[UIntPtr]::Zero); [Esc]::keybd_event(27,0,2,[UIntPtr]::Zero)"
  ]);
  await sleep(100);
  d = await diag();
  check("injected Escape from another process is not latched", d.helper.monitor.physicalEscape === false);
  await lifecycle.event({ event: { type: "session.turn.open", properties: { sessionID: "computer-a" } } });
  const notStopped = await call("move_relative", { dx: 0, dy: 0 });
  check("injected Escape does not stop guarded input", notStopped.isError !== true);
  d = await diag();
  check("injected Escape does not reach server stop latch", d.server.stopped_by_escape === false);
  await lifecycle.event({ event: { type: "session.turn.close", properties: { sessionID: "computer-a", reason: "interrupted" } } });
  d = await waitForTurnEndHide();
  check("turn close leaves injected Escape state clear", d.helper.monitor.physicalEscape === false && d.server.stopped_by_escape === false);

  await lifecycle.event({ event: { type: "session.turn.open", properties: { sessionID: "computer-a" } } });
  await call("list_windows");
  const shown = await call("show_overlay");
  check("manual show_overlay succeeds", !shown.isError, shown.content[0].text.slice(0, 40));
  d = await diag();
  check("manual mode active and showing", d.server.overlay.showing === true && d.server.overlay.mode === "manual" && d.server.overlay.pending_hide === false);
  await sleep(IDLE + 800);
  d = await diag();
  check("manual show suppresses auto-hide", d.helper.overlay.showing === true && d.server.overlay.showing === true);

  const hidden = await call("hide_overlay");
  check("manual hide_overlay succeeds", !hidden.isError);
  d = await diag();
  check("manual hide hides overlay", d.helper.overlay.showing === false && d.server.overlay.showing === false);

  await call("list_windows");
  d = await diag();
  check("overlay auto-shows again after manual hide", d.server.overlay.showing === true && d.server.overlay.mode === "auto");
  await lifecycle.event({ event: { type: "session.turn.close", properties: { sessionID: "computer-a", reason: "interrupted" } } });
  d = await waitForTurnEndHide();
  check("session cancellation hides overlay", d.helper.overlay.showing === false && d.server.overlay.showing === false);

  await call("list_windows");
  await call("hide_overlay");
  d = await diag();
  check("explicit hide cancels pending auto overlay", d.helper.overlay.showing === false && d.server.overlay.showing === false);

  await call("close");
  console.log(failures ? `FAILED (${failures})` : "ALL PASS");
} catch (e) {
  failures++;
  console.log("ERROR:", e.message);
} finally {
  try { child.kill(); } catch {}
}
process.exit(failures ? 1 : 0);

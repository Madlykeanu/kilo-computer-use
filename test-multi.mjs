// Multi-display test: virtual-screen screenshot, screenshot-relative
// coordinate actions on the second monitor, and the new tools.
// Virtual screen on this PC: origin (0,-199), size 4160x1440.
// DISPLAY1 (second monitor) occupies screenshot-relative x >= 1600.
import { spawn } from "node:child_process";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const child = spawn("node", [join(HERE, "server.mjs")], { stdio: ["pipe", "pipe", "inherit"] });
let nextId = 1; const pending = new Map(); let buf = "";
child.stdout.on("data", (d) => {
  buf += d.toString(); let idx;
  while ((idx = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, idx); buf = buf.slice(idx + 1);
    if (!line.trim()) continue;
    try { const m = JSON.parse(line); if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); } } catch {}
  }
});
const request = (method, params) => new Promise((resolve) => {
  const id = nextId++; pending.set(id, resolve);
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
});
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const call = (name, args = {}) => request("tools/call", { name, arguments: args });

await request("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "t", version: "1" } });
child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");

console.log("=== list_apps ===");
const apps = await call("list_apps");
console.log(apps.result.content[0].text.split("\n").slice(0, 4).join("\n"));

console.log("=== get_window (first CabinetWClass) ===");
const lw = await call("list_windows");
const line = lw.result.content[0].text.split("\n").find((l) => l.includes("CabinetWClass"));
const windowId = line.match(/id=([^\]]+)\]/)[1];
const gw = await call("get_window", { window_id: windowId });
console.log(gw.result.content[0].text);

console.log("=== get_screenshot (virtual screen, both monitors) ===");
const shot = await call("get_screenshot", {});
console.log(shot.result.content[0].text);
const shotId = shot.result.content[0].text.match(/id=(screenshot-[^\s]+)/)?.[1];
console.log("screenshotId:", shotId, "| image:", shot.result.content.some((c) => c.type === "image") ? "yes" : "no");

console.log("=== move to second monitor (screenshot-relative x=1700 -> virtual 1700,-99) ===");
const mv = await call("move", { x: 1700, y: 100, screenshotId: shotId });
console.log(mv.result.content[0].text);

console.log("=== click on second monitor (screenshot-relative) ===");
const ck = await call("click", { x: 1700, y: 100, screenshotId: shotId });
console.log(ck.result.content[0].text);

console.log("=== move_relative ===");
const mr = await call("move_relative", { dx: -100, dy: 50 });
console.log(mr.result.content[0].text);

console.log("=== key_down / key_up (Shift, harmless) ===");
console.log((await call("key_down", { key: "shift" })).result.content[0].text);
console.log((await call("key_up", { key: "shift" })).result.content[0].text);

console.log("=== clipboard write/read/release ===");
console.log((await call("clipboard_write", { text: "multi-display test" })).result.content[0].text);
console.log((await call("clipboard_read")).result.content[0].text);
console.log((await call("clipboard_release")).result.content[0].text);

console.log("=== get_window_state + perform_secondary_action + select_text ===");
const st = await call("get_window_state", { window_id: windowId, include_text: true, include_screenshot: false });
const tree = st.result.content.find((c) => c.type === "text").text;
console.log(st.result.content[0].text.split("\n")[0]);
const expandable = tree.split("\n").find((l) => l.includes("Collapse Group")) ||
                   tree.split("\n").find((l) => l.includes("invoke=True"));
console.log("target element:", expandable);
const idx = Number(expandable.match(/\[(\d+)\]/)[1]);
console.log((await call("perform_secondary_action", { window_id: windowId, element_index: idx, action: "Collapse" })).result.content[0].text);
const editEl = tree.split("\n").find((l) => l.includes("ControlType.Edit")) || expandable;
const editIdx = Number(editEl.match(/\[(\d+)\]/)[1]);
console.log((await call("select_text", { window_id: windowId, element_index: editIdx })).result.content[0].text);

console.log("=== drag_handle (start/move_to/end on second monitor) ===");
const dh = await call("drag_handle", { action: "start", handle_id: "test-drag", x: 1700, y: 100, screenshotId: shotId });
console.log(dh.result.content[0].text);
console.log((await call("drag_handle", { action: "move_to", handle_id: "test-drag", x: 1800, y: 200, screenshotId: shotId })).result.content[0].text);
console.log((await call("drag_handle", { action: "end", handle_id: "test-drag" })).result.content[0].text);

console.log("=== scroll (second monitor) ===");
console.log((await call("scroll", { x: 1700, y: 300, scrollX: 0, scrollY: 120, screenshotId: shotId })).result.content[0].text);
console.log("DONE");
child.kill(); process.exit(0);

// Driver: find the Edge window and dump its UIA tree (text only).
import { spawn } from "node:child_process";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const child = spawn("node", [join(HERE, "server.mjs")], { stdio: ["pipe", "pipe", "inherit"] });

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

await request("initialize", {
  protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "drive-edge", version: "1.0" }
});
child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");

const lw = await request("tools/call", { name: "list_windows", arguments: {} });
console.log("=== list_windows ===\n" + lw.result.content[0].text);
const edgeLine = lw.result.content[0].text.split("\n").find((l) => /Chrome_WidgetWin_1/i.test(l) && /Edge|Salad|github/i.test(l))
  || lw.result.content[0].text.split("\n").find((l) => /Chrome_WidgetWin_1/i.test(l));
const edgeId = edgeLine?.match(/id=([^\]]+)\]/)?.[1];
console.log("edge window:", edgeLine);
if (!edgeId) { console.log("NO EDGE WINDOW FOUND"); child.kill(); process.exit(0); }

const st = await request("tools/call", { name: "get_window_state",
  arguments: { window_id: edgeId, include_text: true, include_screenshot: false } });
console.log("=== Edge tree (text) ===\n" + st.result.content[0].text);
console.log("DONE");
child.kill();
process.exit(0);

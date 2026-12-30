// Drive the Edge window (logged into GitHub) to github.com/new and dump the form tree.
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
const call = (name, args) => request("tools/call", { name, arguments: args });

await request("initialize", {
  protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "drive-edge", version: "1.0" }
});
child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");

const lw = await call("list_windows", {});
const edgeLine = lw.result.content[0].text.split("\n").find((l) => /1 more page/i.test(l));
const edgeId = edgeLine?.match(/id=([^\]]+)\]/)?.[1];
console.log("edge window:", edgeLine);
if (!edgeId) { console.log("NO EDGE WINDOW"); child.kill(); process.exit(0); }

// Find the address bar in the Edge tree.
const st = await call("get_window_state", { window_id: edgeId, include_text: true, include_screenshot: false });
const lines = st.result.content[0].text.split("\n");
const addrLine = lines.find((l) => /Address and search bar|Omnibox/i.test(l));
const addrIdx = parseInt(addrLine?.match(/^\[(\d+)\]/)?.[1] ?? "-1", 10);
console.log("address bar element index:", addrIdx, addrLine || "(not found)");
if (addrIdx < 0) { console.log("TREE:\n" + lines.slice(0, 40).join("\n")); child.kill(); process.exit(0); }

const act = await call("activate_window", { window_id: edgeId });
console.log("activate_window:", act.result?.content[0].text || JSON.stringify(act.error));
await sleep(800);
const cl = await call("press_key", { key: "control+l" });
console.log("press_key control+l:", cl.result?.content[0].text || JSON.stringify(cl.error));
const tt = await call("type_text", { text: "https://github.com/new" });
console.log("type_text:", tt.result?.content[0].text || JSON.stringify(tt.error));
const pk = await call("press_key", { key: "return" });
console.log("press_key return:", pk.result?.content[0].text || JSON.stringify(pk.error));
await sleep(6000);

const st2 = await call("get_window_state", { window_id: edgeId, include_text: true, include_screenshot: false });
console.log("=== after navigation (full tree) ===\n" + st2.result.content[0].text);
console.log("DONE");
child.kill();
process.exit(0);

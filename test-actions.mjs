// Action test: observe -> click first invokable element by index -> re-observe.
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

await request("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "t", version: "1" } });
child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");

const lw = await request("tools/call", { name: "list_windows", arguments: {} });
const line = lw.result.content[0].text.split("\n").find((l) => l.includes("CabinetWClass"));
const windowId = line.match(/id=([^\]]+)\]/)[1];
console.log("target:", line);

const st = await request("tools/call", { name: "get_window_state", arguments: { window_id: windowId, include_text: true, include_screenshot: false } });
const tree = st.result.content.find((c) => c.type === "text").text;
const invokable = tree.split("\n").find((l) => l.includes("invoke=True"));
console.log("first invokable:", invokable);
const elementIndex = Number(invokable.match(/\[(\d+)\]/)[1]);

const click = await request("tools/call", { name: "click", arguments: { window_id: windowId, element_index: elementIndex } });
console.log("click ->", click.result.content[0].text);
await sleep(400);
const st2 = await request("tools/call", { name: "get_window_state", arguments: { window_id: windowId, include_text: true, include_screenshot: false } });
console.log("re-observe ->", st2.result.content[0].text.split("\n")[0]);
console.log("DONE");
child.kill(); process.exit(0);

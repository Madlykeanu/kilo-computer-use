// Minimal MCP stdio client test: initialize -> tools/list -> list_windows
// -> get_window_state (text) -> get_window_state (screenshot) -> get_screenshot.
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
function notify(method) {
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method }) + "\n");
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const init = await request("initialize", {
  protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "test-client", version: "1.0" }
});
console.log("initialize ->", JSON.stringify(init.result?.serverInfo), "protocol:", init.result?.protocolVersion);
notify("notifications/initialized");

const list = await request("tools/list", {});
console.log("tools:", list.result.tools.map((t) => t.name).join(", "));

const lw = await request("tools/call", { name: "list_windows", arguments: {} });
console.log("list_windows ->", lw.result.content[0].text.split("\n").length, "lines");
const firstLine = lw.result.content[0].text.split("\n").find((l) => l.includes("CabinetWClass")) || lw.result.content[0].text.split("\n")[0];
console.log("first window line:", firstLine);
const windowId = firstLine.match(/id=([^\]]+)\]/)?.[1];
console.log("using window_id:", windowId);

if (windowId) {
  const st = await request("tools/call", { name: "get_window_state",
    arguments: { window_id: windowId, include_text: true, include_screenshot: false } });
  const txt = st.result.content[0].text;
  console.log("get_window_state (text) ->", txt.split("\n").slice(0, 3).join(" | ").slice(0, 300));
  console.log("tree lines:", (st.result.content.at(-1)?.text || "").split("\n").length);

  const st2 = await request("tools/call", { name: "get_window_state",
    arguments: { window_id: windowId, include_text: true, include_screenshot: true } });
  const img = st2.result.content.find((c) => c.type === "image");
  console.log("get_window_state (shot) -> image:", img ? `${img.data.length} base64 chars, ${img.mimeType}` : "MISSING");
  console.log("text blocks:", st2.result.content.filter((c) => c.type === "text").length);

  const shot = await request("tools/call", { name: "get_screenshot", arguments: {} });
  console.log("get_screenshot ->", shot.result.content[0].text, "| image:", shot.result.content.some((c) => c.type === "image") ? "yes" : "no");

  const act = await request("tools/call", { name: "activate_window", arguments: { window_id: windowId } });
  console.log("activate_window ->", act.result.content[0].text);

  // User-input detection: first call establishes / reads the baseline, the
  // second should report whether anything moved since.
  const inp1 = await request("tools/call", { name: "input_state", arguments: {} });
  console.log("input_state (1) ->", inp1.result.content[0].text);
  const inp2 = await request("tools/call", { name: "input_state", arguments: {} });
  console.log("input_state (2) ->", inp2.result.content[0].text);

  // Overlay: list_windows already auto-showed it; show_overlay switches to
  // manual mode (no idle auto-hide) and hide_overlay hides it synchronously.
  const ov = await request("tools/call", { name: "show_overlay", arguments: {} });
  console.log("show_overlay ->", ov.result.content[0].text);
  await sleep(500);
  const ov2 = await request("tools/call", { name: "hide_overlay", arguments: {} });
  console.log("hide_overlay ->", ov2.result.content[0].text);
}
// Packaged-app launchers can succeed without owning the resulting window.
const calculatorWindow = (line) => line.includes("'Calculator'") && line.includes("class=ApplicationFrameWindow");
const calculatorIds = (text) => new Set(text.split("\n").filter(calculatorWindow).map((line) => line.match(/id=([^\]]+)\]/)?.[1]).filter(Boolean));
const calculatorsBefore = calculatorIds(lw.result.content[0].text);
const launchedCalculator = await request("tools/call", { name: "launch_app", arguments: { app: "calc.exe" } });
console.log("launch_app calc.exe ->", launchedCalculator.result?.content?.[0]?.text);
if (launchedCalculator.result?.isError) throw new Error("Calculator launch failed");
const windowsAfterCalculator = await request("tools/call", { name: "list_windows", arguments: {} });
for (const id of calculatorIds(windowsAfterCalculator.result.content[0].text)) {
  if (!calculatorsBefore.has(id)) await request("tools/call", { name: "press_key", arguments: { key: "alt+f4", window_id: id } });
}
console.log("DONE");
child.kill();
process.exit(0);

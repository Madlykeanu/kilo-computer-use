// select_text regression test: TextPattern all/bounded branches, no-match fallback.
import { spawn, execFileSync } from "node:child_process";
import { join, dirname } from "node:path";
import { tmpdir } from "node:os";
import { randomUUID } from "node:crypto";
import { writeFileSync, unlinkSync } from "node:fs";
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
const textOf = (r) => r.result?.content?.find((c) => c.type === "text")?.text ?? "";
const assert = (cond, msg) => { if (!cond) throw new Error(`ASSERT FAILED: ${msg}`); };
const norm = (s) => s.replace(/\r\n/g, "\n").replace(/\r/g, "\n");

const base = `cu-sel-${randomUUID().slice(0, 8)}.txt`;
const file = join(tmpdir(), base);
writeFileSync(file, "seed", "utf8");
let windowId = null;
let originalClipboard = null;
let exitCode = 0;
let closed = false;
const withTimeout = (p, ms) => Promise.race([p, sleep(ms)]);
const uiaCloseNotepad = (baseName) => {
  const script = "Add-Type -AssemblyName UIAutomationClient; Add-Type -AssemblyName UIAutomationTypes; $root=[System.Windows.Automation.AutomationElement]::RootElement; $ws=$root.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition); " +
    `foreach($w in $ws){ try { if($w.Current.ClassName -eq 'Notepad' -and $w.Current.Name -like '*${baseName}*'){ ([System.Windows.Automation.WindowPattern]$w.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)).Close() } } catch {} }`;
  try { execFileSync("powershell.exe", ["-NoProfile", "-Command", script], { timeout: 5000 }); } catch {}
};
const isWindowOpen = async (id) => {
  const lw = textOf(await call("list_windows"));
  return lw.split("\n").some((l) => l.includes(`id=${id}]`));
};

try {
  await request("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "t", version: "1" } });
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");

  const readClipboard = async () => {
    const raw = textOf(await call("clipboard_read")).replace(/^Clipboard text: /, "");
    return raw === "(empty)" ? "" : JSON.parse(raw);
  };
  originalClipboard = await readClipboard();

  spawn("notepad.exe", [file], { stdio: "ignore", detached: true }).unref();
  for (let i = 0; i < 60 && !windowId; i++) {
    await sleep(150);
    const lw = textOf(await call("list_windows"));
    const line = lw.split("\n").find((l) => l.includes(base) && l.includes("class=Notepad"));
    if (line) windowId = line.match(/id=([^\]]+)\]/)[1];
  }
  assert(windowId, "temporary Notepad window did not appear");
  console.log("window:", windowId, base);

  let st = await call("get_window_state", { window_id: windowId, include_text: true, include_screenshot: false });
  const tree = st.result.content.find((c) => c.type === "text").text;
  let editLine = tree.split("\n").find((l) => /^\[\d+\]/.test(l) && l.includes("ControlType.Document"));
  assert(editLine, `Notepad document element not found in: ${tree.slice(0, 500)}`);
  const editIndex = Number(editLine.match(/\[(\d+)\]/)[1]);
  const nonTextLine = tree.split("\n").find((l) => /^\[\d+\]/.test(l) && !l.includes("ControlType.Document"));
  const nonTextIndex = Number(nonTextLine.match(/\[(\d+)\]/)[1]);

  const sample = "AAalpha\r\nbeta😀ZZ";
  const set = await call("set_value", { window_id: windowId, element_index: editIndex, value: sample });
  console.log("set_value ->", textOf(set));
  assert(!set.result?.isError, "set_value failed");

  const copySelected = async () => {
    const c = await call("press_key", { key: "ctrl+c", window_id: windowId });
    assert(!c.result?.isError, `ctrl+c failed: ${textOf(c)}`);
    await sleep(120);
    return norm(await readClipboard());
  };
  const check = async (args, expected, method, branch) => {
    const r = await call("select_text", { window_id: windowId, element_index: editIndex, ...args });
    const msg = textOf(r);
    console.log("select_text", JSON.stringify(args), "->", msg);
    assert(!r.result?.isError, `select_text failed: ${msg}`);
    assert(msg.includes(`via ${method} (${branch})`), `expected ${method}/${branch}, got: ${msg}`);
    const selected = await copySelected();
    assert(selected === norm(expected), `selected ${JSON.stringify(selected)} != expected ${JSON.stringify(norm(expected))}`);
  };

  await check({}, sample, "textpattern", "all");
  await check({ prefix: "AA", suffix: "ZZ" }, "alpha\r\nbeta😀", "textpattern", "between-prefix-suffix");
  await check({ prefix: "AA" }, "alpha\r\nbeta😀ZZ", "textpattern", "after-prefix");
  await check({ suffix: "ZZ" }, "AAalpha\r\nbeta😀", "textpattern", "before-suffix");
  await check({ prefix: "AA", suffix: "NOPE" }, sample, "ctrl-a", "no-match");
  await check({ prefix: "NOPE" }, sample, "ctrl-a", "no-match");

  const noTp = await call("select_text", { window_id: windowId, element_index: nonTextIndex });
  const noTpMsg = textOf(noTp);
  console.log("select_text without TextPattern ->", noTpMsg);
  assert(noTpMsg.includes("via ctrl-a (textpattern-unavailable)"), `expected TextPattern-unavailable fallback, got: ${noTpMsg}`);

  st = await call("get_window_state", { window_id: windowId, include_text: true, include_screenshot: false });
  assert(!st.result?.isError, "final re-observe failed");

  await withTimeout(call("press_key", { key: "ctrl+s", window_id: windowId }), 5000);
  await sleep(300);
  const closeKey = await withTimeout(call("press_key", { key: "alt+f4", window_id: windowId }), 5000);
  for (let i = 0; i < 20 && !closed; i++) {
    await sleep(150);
    closed = !(await isWindowOpen(windowId));
  }
  console.log("close key ->", textOf(closeKey).split("\n")[0], "| closed=" + closed);
  console.log("DONE");
} catch (e) {
  console.error(e.stack || e);
  exitCode = 1;
} finally {
  if (windowId && !closed) {
    try {
      await withTimeout(call("press_key", { key: "ctrl+s", window_id: windowId }), 5000);
      await sleep(250);
      await withTimeout(call("press_key", { key: "alt+f4", window_id: windowId }), 5000);
      await sleep(300);
    } catch {}
    let stillOpen = await isWindowOpen(windowId).catch(() => true);
    if (stillOpen) {
      uiaCloseNotepad(base);
      await sleep(600);
      stillOpen = await isWindowOpen(windowId).catch(() => true);
    }
    if (stillOpen) {
      try { process.kill(Number(windowId.split(":")[0])); } catch {}
      await sleep(300);
    }
  }
  try {
    if (originalClipboard) await withTimeout(call("clipboard_write", { text: originalClipboard }), 5000);
    else await withTimeout(call("clipboard_release", {}), 5000);
  } catch {}
  child.kill();
  try { unlinkSync(file); } catch {}
}
process.exit(exitCode);

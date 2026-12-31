// Live paste regression test: multiline/special text lands in a real Notepad
// edit control, clipboard is restored, and paste activates the requested window.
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
const withTimeout = (p, ms) => Promise.race([p, sleep(ms)]);

const foregroundTitle = () => execFileSync("powershell.exe", ["-NoProfile", "-Command",
  "Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; using System.Text; public class FG { [DllImport(\"user32.dll\")] public static extern IntPtr GetForegroundWindow(); [DllImport(\"user32.dll\", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n); public static string Title() { var s = new StringBuilder(512); GetWindowText(GetForegroundWindow(), s, 512); return s.ToString(); } }'; [FG]::Title()"
], { encoding: "utf8" }).trim();

const uiaPrefix = "Add-Type -AssemblyName UIAutomationClient; Add-Type -AssemblyName UIAutomationTypes; $root=[System.Windows.Automation.AutomationElement]::RootElement; $ws=$root.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition); ";
const readDocumentValue = (base) => {
  const script = uiaPrefix + `foreach($w in $ws){ try { if($w.Current.ClassName -eq 'Notepad' -and $w.Current.Name -like '*${base}*'){ $cond=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::Document); $e=$w.FindFirst([System.Windows.Automation.TreeScope]::Descendants,$cond); if($e){ $p=$e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern); [Console]::Out.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$p.Current.Value))); return } } } catch {} }`;
  const enc = execFileSync("powershell.exe", ["-NoProfile", "-Command", script], { encoding: "utf8" }).trim();
  return enc ? Buffer.from(enc, "base64").toString("utf8") : null;
};
const uiaCloseNotepad = (base) => {
  const script = uiaPrefix + `foreach($w in $ws){ try { if($w.Current.ClassName -eq 'Notepad' -and $w.Current.Name -like '*${base}*'){ ([System.Windows.Automation.WindowPattern]$w.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)).Close() } } catch {} }`;
  try { execFileSync("powershell.exe", ["-NoProfile", "-Command", script], { timeout: 5000 }); } catch {}
};

const baseT = `cu-paste-${randomUUID().slice(0, 8)}.txt`;
const baseO = `cu-paste-foreground-${randomUUID().slice(0, 8)}`;
const fileT = join(tmpdir(), baseT);
writeFileSync(fileT, "seed", "utf8");
let blockerProc = null;
let targetWin = null;
let originalClipboard = null;
let exitCode = 0;
const sentinel = `CU_PASTE_SENTINEL_${randomUUID()}`;
const pasteText = `Line one "quoted" \\ slash\nLine two\tTabbed\n\n😀 ünïcode — end`;
const paragraphText = "Computer-use MCP smoke test run on 2026-12-30. This paragraph was typed by the agent into a fresh Notepad tab, saved to a known path under the Temp folder, then reopened to confirm the saved bytes match.";
const pasteText2 = `Activated paste line 1\nline 2 😀 "quoted"`;
const unicodeClipboardText = "Hello 世界 🚀 Gamma café";
const shortUnicodeText = "世界 🚀 café";

const waitWindow = async (title, cls) => {
  for (let i = 0; i < 100; i++) {
    await sleep(150);
    const lw = textOf(await call("list_windows"));
    const line = lw.split("\n").find((l) => l.includes(title) && l.includes(`class=${cls}`));
    if (line) return { id: line.match(/id=([^\]]+)\]/)[1], title };
  }
  return null;
};
const observeEdit = async (win) => {
  const st = await call("get_window_state", { window_id: win.id, include_text: true, include_screenshot: false });
  assert(!st.result?.isError, `get_window_state failed for ${win.title}: ${textOf(st)}`);
  const tree = textOf(st);
  const line = tree.split("\n").find((l) => /^\[\d+\]/.test(l) && l.includes("ControlType.Document"));
  assert(line, `document not found for ${win.title} in: ${tree.slice(0, 800)}`);
  return Number(line.match(/\[(\d+)\]/)[1]);
};
const readClipboard = async (waitFor = null) => {
  let last = "";
  for (let i = 0; i < 20; i++) {
    const raw = textOf(await call("clipboard_read")).replace(/^Clipboard text: /, "");
    last = raw === "(empty)" ? "" : JSON.parse(raw);
    if (waitFor === null || last === waitFor) return last;
    await sleep(50);
  }
  return last;
};
const readClipboardExternal = () => {
  const script = "Add-Type -AssemblyName System.Windows.Forms; [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([System.Windows.Forms.Clipboard]::GetText()))";
  const enc = execFileSync("powershell.exe", ["-NoProfile", "-STA", "-Command", script], { encoding: "utf8" }).trim();
  return enc ? Buffer.from(enc, "base64").toString("utf8") : "";
};
const focusDocument = async (win) => {
  for (let i = 0; i < 4; i++) {
    const idx = await observeEdit(win);
    const cr = await call("click", { window_id: win.id, element_index: idx });
    assert(!cr.result?.isError, `target focus click failed: ${textOf(cr)}`);
    await sleep(100);
    const st = await call("get_window_state", { window_id: win.id, include_text: true, include_screenshot: false });
    const focusLine = textOf(st).split("\n").find((l) => l.includes("Focused:"));
    console.log(`focus attempt ${i + 1}:`, textOf(cr).split(" - ")[0], "|", focusLine?.slice(0, 120));
    if (focusLine && focusLine.includes("ControlType.Document")) return;
  }
  throw new Error("could not focus Notepad document");
};

try {
  await request("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "t", version: "1" } });
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");

  originalClipboard = await readClipboard();
  const sw = await call("clipboard_write", { text: sentinel });
  console.log("sentinel write ->", textOf(sw));
  await sleep(120);
  const sc = await readClipboard(sentinel);
  console.log("sentinel read ->", JSON.stringify(sc));
  assert(!sw.result?.isError, `sentinel write failed: ${textOf(sw)}`);
  assert(sc === sentinel, `sentinel was not written (read ${JSON.stringify(sc)})`);
  const unicodeWrite = await call("clipboard_write", { text: unicodeClipboardText });
  assert(!unicodeWrite.result?.isError, `Unicode clipboard_write failed: ${textOf(unicodeWrite)}`);
  assert(await readClipboard(unicodeClipboardText) === unicodeClipboardText, "Unicode clipboard did not round-trip through MCP");
  const externalUnicode = readClipboardExternal();
  console.log("external Unicode clipboard:", JSON.stringify(externalUnicode));
  assert(externalUnicode === unicodeClipboardText, `Windows clipboard landed ${JSON.stringify(externalUnicode)}, expected ${JSON.stringify(unicodeClipboardText)}`);
  await call("clipboard_write", { text: sentinel });
  assert(readClipboardExternal() === sentinel, "could not restore ASCII sentinel after Unicode clipboard check");

  spawn("notepad.exe", [fileT], { stdio: "ignore", detached: true }).unref();
  targetWin = await waitWindow(baseT, "Notepad");
  assert(targetWin, "target Notepad window did not appear");
  console.log("target:", targetWin.id, baseT);
  const captured = await call("get_window_state", { window_id: targetWin.id, include_text: false, include_screenshot: true });
  assert(!captured.result?.isError, `screenshot capture failed: ${textOf(captured)}`);
  const staleShotId = textOf(captured).match(/Screenshot: id=(screenshot-[^\s]+)/)?.[1];
  assert(staleShotId, `screenshot id missing: ${textOf(captured)}`);
  const dragged = await call("drag", { window_id: targetWin.id, screenshotId: staleShotId, from_x: 100, from_y: 100, to_x: 120, to_y: 120 });
  assert(!dragged.result?.isError, `window-relative drag failed: ${textOf(dragged)}`);
  const textOnly = await call("get_window_state", { window_id: targetWin.id, include_text: true, include_screenshot: false });
  assert(!textOnly.result?.isError, `text-only observation failed: ${textOf(textOnly)}`);
  assert(!textOf(textOnly).includes("Screenshot: id="), "text-only observation retained a stale screenshot");
  const staleMove = await call("move", { x: 0, y: 0, screenshotId: staleShotId });
  assert(staleMove.result?.isError && textOf(staleMove).includes("unknown screenshotId"), `stale screenshot remained usable: ${textOf(staleMove)}`);
  await focusDocument(targetWin);
  const editT = await observeEdit(targetWin);
  const setT = await call("set_value", { window_id: targetWin.id, element_index: editT, value: "" });
  assert(!setT.result?.isError, `target clear failed: ${textOf(setT)}`);
  assert((readDocumentValue(baseT) ?? "") === "", "target document is not initially empty");

  const p1 = await call("paste", { window_id: targetWin.id, text: pasteText });
  console.log("paste 1 ->", textOf(p1));
  assert(!p1.result?.isError && textOf(p1).includes("Pasted text"), `paste 1 failed: ${textOf(p1)}`);
  const clipAfter1 = await readClipboard(sentinel);
  const landed1 = norm(readDocumentValue(baseT) ?? "");
  console.log("clipboard after paste 1:", JSON.stringify(clipAfter1));
  console.log("document after paste 1:", JSON.stringify(landed1));
  assert(clipAfter1 === sentinel, `paste 1 did not restore clipboard sentinel immediately (got ${JSON.stringify(clipAfter1)})`);
  assert(landed1 === norm(pasteText), `paste 1 landed ${JSON.stringify(landed1)}, expected ${JSON.stringify(norm(pasteText))}`);

  await focusDocument(targetWin);
  const editParagraph = await observeEdit(targetWin);
  const clearParagraph = await call("set_value", { window_id: targetWin.id, element_index: editParagraph, value: "" });
  assert(!clearParagraph.result?.isError, `paragraph clear failed: ${textOf(clearParagraph)}`);
  const typedParagraph = await call("type_text", { window_id: targetWin.id, text: paragraphText });
  assert(!typedParagraph.result?.isError, `paragraph type_text failed: ${textOf(typedParagraph)}`);
  const landedParagraph = norm(readDocumentValue(baseT) ?? "");
  console.log("document after paragraph type_text:", JSON.stringify(landedParagraph));
  assert(landedParagraph === paragraphText, `paragraph type_text landed ${JSON.stringify(landedParagraph)}, expected ${JSON.stringify(paragraphText)}`);

  await focusDocument(targetWin);
  const editType = await observeEdit(targetWin);
  const clearType = await call("set_value", { window_id: targetWin.id, element_index: editType, value: "" });
  assert(!clearType.result?.isError, `type_text clear failed: ${textOf(clearType)}`);
  const typed = await call("type_text", { window_id: targetWin.id, text: pasteText });
  console.log("multiline type_text ->", textOf(typed));
  assert(!typed.result?.isError, `multiline type_text failed: ${textOf(typed)}`);
  const landedType = norm(readDocumentValue(baseT) ?? "");
  console.log("document after multiline type_text:", JSON.stringify(landedType));
  assert(landedType === norm(pasteText), `multiline type_text landed ${JSON.stringify(landedType)}, expected ${JSON.stringify(norm(pasteText))}`);

  await focusDocument(targetWin);
  const editShortUnicode = await observeEdit(targetWin);
  const clearShortUnicode = await call("set_value", { window_id: targetWin.id, element_index: editShortUnicode, value: "" });
  assert(!clearShortUnicode.result?.isError, `short Unicode clear failed: ${textOf(clearShortUnicode)}`);
  const typedShortUnicode = await call("type_text", { window_id: targetWin.id, text: shortUnicodeText });
  assert(!typedShortUnicode.result?.isError, `short Unicode type_text failed: ${textOf(typedShortUnicode)}`);
  const landedShortUnicode = norm(readDocumentValue(baseT) ?? "");
  console.log("document after short Unicode type_text:", JSON.stringify(landedShortUnicode));
  assert(landedShortUnicode === shortUnicodeText, `short Unicode type_text landed ${JSON.stringify(landedShortUnicode)}, expected ${JSON.stringify(shortUnicodeText)}`);

  await focusDocument(targetWin);
  const editT2 = await observeEdit(targetWin);
  const setT2 = await call("set_value", { window_id: targetWin.id, element_index: editT2, value: "" });
  assert(!setT2.result?.isError, `target reset failed: ${textOf(setT2)}`);
  assert((readDocumentValue(baseT) ?? "") === "", "target did not clear before activation check");

  blockerProc = spawn("powershell.exe", ["-NoProfile", "-STA", "-Command",
    "Add-Type -AssemblyName System.Windows.Forms; $f=New-Object System.Windows.Forms.Form; $f.Text='" + baseO + "'; $f.Width=320; $f.Height=180; $f.StartPosition='CenterScreen'; $l=New-Object System.Windows.Forms.Label; $l.Text='blocker'; $l.Dock=[System.Windows.Forms.DockStyle]::Fill; $l.TextAlign='MiddleCenter'; $f.Controls.Add($l); $f.Add_Shown({$f.Activate()}); [void]$f.ShowDialog()"
  ], { stdio: "ignore" });
  const blocker = await waitWindow(baseO, "WindowsForms10.Window");
  assert(blocker, "blocker form window did not appear");
  console.log("blocker:", blocker.id, baseO);
  const act = await call("activate_window", { window_id: blocker.id });
  assert(!act.result?.isError && textOf(act).includes("Activated window"), `activate blocker failed: ${textOf(act)}`);
  await sleep(300);
  const fg = foregroundTitle();
  console.log("foreground before activated paste:", fg);
  assert(fg.includes(baseO), `expected blocker window foreground before activated paste, got ${JSON.stringify(fg)}`);

  const p2 = await call("paste", { window_id: targetWin.id, text: pasteText2 });
  console.log("paste 2 ->", textOf(p2));
  assert(!p2.result?.isError && textOf(p2).includes("Pasted text"), `paste 2 failed: ${textOf(p2)}`);
  const clipAfter2 = await readClipboard(sentinel);
  const landedT = norm(readDocumentValue(baseT) ?? "");
  console.log("clipboard after paste 2:", JSON.stringify(clipAfter2));
  console.log("document after paste 2:", JSON.stringify(landedT));
  assert(clipAfter2 === sentinel, `paste 2 did not restore clipboard sentinel immediately (got ${JSON.stringify(clipAfter2)})`);
  assert(landedT === norm(pasteText2), `activated paste landed in target as ${JSON.stringify(landedT)}`);

  console.log("DONE");
} catch (e) {
  console.error(e.stack || e);
  exitCode = 1;
} finally {
  if (targetWin) {
    try { await withTimeout(call("press_key", { key: "ctrl+s", window_id: targetWin.id }), 4000); } catch {}
    await sleep(250);
    try { await withTimeout(call("press_key", { key: "alt+f4", window_id: targetWin.id }), 4000); } catch {}
    await sleep(300);
    uiaCloseNotepad(baseT);
    await sleep(200);
  }
  if (blockerProc) { try { blockerProc.kill(); } catch {} }
  try {
    if (originalClipboard) await withTimeout(call("clipboard_write", { text: originalClipboard }), 4000);
    else await withTimeout(call("clipboard_release", {}), 4000);
  } catch {}
  child.kill();
  try { unlinkSync(fileT); } catch {}
}
process.exit(exitCode);

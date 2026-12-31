// Edge-case regression test: already-foreground activation, minimized window
// recovery, maximize/restore bounds, and owned modal dialog activation.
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
const isErr = (r) => !!r.result?.isError;
const assert = (cond, msg) => { if (!cond) throw new Error(`ASSERT FAILED: ${msg}`); };
const withTimeout = (p, ms) => Promise.race([p, sleep(ms)]);
const foregroundTitle = () => execFileSync("powershell.exe", ["-NoProfile", "-Command",
  "Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; using System.Text; public class FG { [DllImport(\"user32.dll\")] public static extern IntPtr GetForegroundWindow(); [DllImport(\"user32.dll\", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n); public static string Title() { var s = new StringBuilder(512); GetWindowText(GetForegroundWindow(), s, 512); return s.ToString(); } }'; [FG]::Title()"
], { encoding: "utf8" }).trim();
const uiaPrefix = "Add-Type -AssemblyName UIAutomationClient; Add-Type -AssemblyName UIAutomationTypes; $root=[System.Windows.Automation.AutomationElement]::RootElement; $ws=$root.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition); ";
const uiaCloseNotepad = (base) => {
  const script = uiaPrefix + `foreach($w in $ws){ try { if($w.Current.ClassName -eq 'Notepad' -and $w.Current.Name -like '*${base}*'){ ([System.Windows.Automation.WindowPattern]$w.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)).Close() } } catch {} }`;
  try { execFileSync("powershell.exe", ["-NoProfile", "-Command", script], { timeout: 5000 }); } catch {}
};

const baseT = `cu-edge-${randomUUID().slice(0, 8)}.txt`;
const baseO = `cu-edge-owner-${randomUUID().slice(0, 8)}`;
const baseD = `cu-edge-dialog-${randomUUID().slice(0, 8)}`;
const fileT = join(tmpdir(), baseT);
writeFileSync(fileT, "seed", "utf8");
let targetWin = null;
let ownerProc = null;
let exitCode = 0;

const waitWindow = async (title, cls) => {
  for (let i = 0; i < 100; i++) {
    await sleep(150);
    const line = textOf(await call("list_windows")).split("\n").find((l) => l.includes(title) && l.includes(`class=${cls}`));
    if (line) return { id: line.match(/id=([^\]]+)\]/)[1], title, line };
  }
  return null;
};
const getBounds = async (win) => {
  const r = await call("get_window", { window_id: win.id });
  assert(!isErr(r), `get_window failed for ${win.title}: ${textOf(r)}`);
  const m = textOf(r).match(/bounds=(-?\d+),(-?\d+),(\d+),(\d+)/);
  assert(m, `bounds missing for ${win.title}: ${textOf(r)}`);
  return { x: Number(m[1]), y: Number(m[2]), width: Number(m[3]), height: Number(m[4]) };
};
const win32ShowWindow = (windowId, cmd) => {
  const pid = Number(windowId.split(":")[0]);
  execFileSync("powershell.exe", ["-NoProfile", "-Command",
    "Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class W { [DllImport(\"user32.dll\")] public static extern bool ShowWindow(IntPtr h, int n); }'; " +
    `$p=Get-Process -Id ${pid}; if(-not $p.MainWindowHandle -or $p.MainWindowHandle -eq 0){ throw 'no main window handle' }; [void][W]::ShowWindow($p.MainWindowHandle, ${cmd})`
  ], { encoding: "utf8", timeout: 10000 });
};

try {
  await request("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "t", version: "1" } });
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");

  spawn("notepad.exe", [fileT], { stdio: "ignore", detached: true }).unref();
  targetWin = await waitWindow(baseT, "Notepad");
  assert(targetWin, "target Notepad window did not appear");
  console.log("target:", targetWin.id);

  // Already-foreground activation must succeed and stay on the target.
  const act1 = await call("activate_window", { window_id: targetWin.id });
  assert(!isErr(act1) && textOf(act1).includes("Activated window"), `first activation failed: ${textOf(act1)}`);
  await sleep(300);
  assert(foregroundTitle().includes(baseT), `target not foreground after first activation: ${foregroundTitle()}`);
  const act2 = await call("activate_window", { window_id: targetWin.id });
  assert(!isErr(act2) && textOf(act2).includes("Activated window"), `already-foreground activation failed: ${textOf(act2)}`);
  await sleep(250);
  assert(foregroundTitle().includes(baseT), `target lost foreground after second activation: ${foregroundTitle()}`);
  console.log("already-foreground activation: OK");

  const original = await getBounds(targetWin);
  console.log("original bounds:", JSON.stringify(original));

  // Minimize externally: observe fails with the minimized message, activate restores.
  win32ShowWindow(targetWin.id, 6);
  await sleep(450);
  const stMin = await call("get_window_state", { window_id: targetWin.id, include_text: true, include_screenshot: false });
  console.log("minimized observe ->", textOf(stMin).split("\n")[0]);
  assert(isErr(stMin) && textOf(stMin).includes("window is minimized"), `expected minimized error, got: ${textOf(stMin).slice(0, 300)}`);
  const restoreAct = await call("activate_window", { window_id: targetWin.id });
  assert(!isErr(restoreAct) && textOf(restoreAct).includes("Activated window"), `activation from minimized failed: ${textOf(restoreAct)}`);
  await sleep(500);
  const stRestored = await call("get_window_state", { window_id: targetWin.id, include_text: true, include_screenshot: true });
  assert(!isErr(stRestored), `observe after restore failed: ${textOf(stRestored)}`);
  assert(textOf(stRestored).includes("Screenshot: id="), "restored screenshot missing");
  const restored = await getBounds(targetWin);
  assert(Math.abs(restored.width - original.width) <= 2 && Math.abs(restored.height - original.height) <= 2,
    `restored bounds changed: original=${JSON.stringify(original)} restored=${JSON.stringify(restored)}`);
  console.log("minimized -> activate restore: OK", JSON.stringify(restored));

  // Maximize externally: bounds grow and bounded screenshot matches the live bounds.
  win32ShowWindow(targetWin.id, 3);
  await sleep(450);
  const maximized = await getBounds(targetWin);
  console.log("maximized bounds:", JSON.stringify(maximized));
  assert(maximized.width >= original.width && maximized.height >= original.height &&
    (maximized.width > original.width || maximized.height > original.height),
    `maximize did not grow window: original=${JSON.stringify(original)} maximized=${JSON.stringify(maximized)}`);
  const stMax = await call("get_window_state", { window_id: targetWin.id, include_text: false, include_screenshot: true });
  assert(!isErr(stMax), `maximized observe failed: ${textOf(stMax)}`);
  const shotLine = textOf(stMax).split("\n").find((l) => l.startsWith("Screenshot:"));
  assert(shotLine && shotLine.includes(`width=${maximized.width} height=${maximized.height}`),
    `maximized screenshot bounds mismatch: ${shotLine} vs ${JSON.stringify(maximized)}`);
  win32ShowWindow(targetWin.id, 9);
  await sleep(450);
  const afterRestore = await getBounds(targetWin);
  assert(Math.abs(afterRestore.width - original.width) <= 2 && Math.abs(afterRestore.height - original.height) <= 2,
    `bounds after restore changed: original=${JSON.stringify(original)} restored=${JSON.stringify(afterRestore)}`);
  console.log("maximize -> restore: OK", JSON.stringify(afterRestore));

  // Owned modal dialog: activating the owner while its dialog is foreground is
  // accepted as matching the owned window; the dialog remains foreground.
  const ownerScript = "Add-Type -AssemblyName System.Windows.Forms; " +
    `$f=New-Object System.Windows.Forms.Form; $f.Text='${baseO}'; $f.Width=360; $f.Height=200; $f.StartPosition='CenterScreen'; ` +
    `$f.Add_Shown({ $d=New-Object System.Windows.Forms.SaveFileDialog; $d.Title='${baseD}'; $d.FileName='probe.txt'; [void]$d.ShowDialog($f); $f.Close() }); ` +
    "[void]$f.ShowDialog()";
  ownerProc = spawn("powershell.exe", ["-NoProfile", "-STA", "-Command", ownerScript], { stdio: "ignore" });
  const owner = await waitWindow(baseO, "WindowsForms10.Window");
  assert(owner, "owner form did not appear");
  let dlgState = null;
  for (let i = 0; i < 80; i++) {
    await sleep(150);
    const st = await call("get_window_state", { window_id: owner.id, include_text: true, include_screenshot: false });
    if (!isErr(st) && textOf(st).includes(`'${baseD}'`) && textOf(st).includes("class=#32770")) { dlgState = st; break; }
  }
  assert(dlgState, "owned modal dialog did not appear in the owner UIA tree");
  const dlgLine = textOf(dlgState).split("\n").find((l) => /^\[\d+\]/.test(l) && l.includes(`'${baseD}'`) && l.includes("class=#32770"));
  console.log("owned dialog in owner tree:", dlgLine);
  assert(foregroundTitle().includes(baseD), `owned dialog not foreground after open: ${foregroundTitle()}`);
  const lwOwned = textOf(await call("list_windows"));
  const separate = lwOwned.split("\n").find((l) => l.includes(`id=${owner.id.split(":")[0]}:#32770]`));
  console.log("owned dialog listed as separate top-level window:", separate || "no (nested under owner)");
  const actOwner = await call("activate_window", { window_id: owner.id });
  assert(!isErr(actOwner) && textOf(actOwner).includes("Activated window"), `owner activation with owned dialog failed: ${textOf(actOwner)}`);
  await sleep(250);
  assert(foregroundTitle().includes(baseD), `owned dialog should stay foreground, got: ${foregroundTitle()}`);
  const esc = await withTimeout(call("press_key", { key: "escape", window_id: owner.id }), 5000);
  assert(!isErr(esc), `closing owned dialog through owner target failed: ${textOf(esc)}`);
  let closed = false;
  for (let i = 0; i < 40 && !closed; i++) {
    await sleep(150);
    closed = !textOf(await call("list_windows")).split("\n").some((l) => l.includes(`id=${owner.id}]`));
  }
  assert(closed, "owner window did not close after dismissing owned dialog");
  console.log("owned dialog observe + owner activation + close: OK");

  console.log("DONE");
} catch (e) {
  console.error(e.stack || e);
  exitCode = 1;
} finally {
  if (targetWin) {
    try { await withTimeout(call("press_key", { key: "alt+f4", window_id: targetWin.id }), 4000); } catch {}
    await sleep(300);
    uiaCloseNotepad(baseT);
  }
  if (ownerProc) { try { ownerProc.kill(); } catch {} }
  child.kill();
  try { unlinkSync(fileT); } catch {}
}
process.exit(exitCode);

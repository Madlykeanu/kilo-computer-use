# Computer-use helper: UIA tree + SendInput + full-screen screenshot.
# One action per invocation. Writes a JSON result to -OutFile. Exit 0 always;
# failures are reported as {error: "..."} in the result file.
param(
  [Parameter(Mandatory = $true)][string]$Action,
  [string]$ParamsJson = "",
  [string]$ParamsFile = "",
  [Parameter(Mandatory = $true)][string]$OutFile,
  [string]$ShotFile = ""
)

$ErrorActionPreference = "Stop"

function Write-Result($obj) {
  # Record the post-action input tick as the new baseline, so the next
  # invocation can tell whether the user interacted in between. Our own
  # synthetic input advances the tick too, but it is captured here AFTER
  # the action, so the next call only fires when the tick moved again.
  try { Save-InputBaseline } catch {}
  if ($script:UserInputDetected) {
    $obj['userInputDetected'] = $true
    try { $obj['inputIdleMs'] = [WinInput]::InputIdleMs() } catch {}
  }
  $json = $obj | ConvertTo-Json -Depth 6 -Compress
  # No BOM: the Node server parses this file and a BOM breaks JSON.parse.
  [System.IO.File]::WriteAllText($OutFile, $json, (New-Object System.Text.UTF8Encoding($false)))
}

try {
  Add-Type -AssemblyName UIAutomationClient, UIAutomationProvider, System.Windows.Forms, System.Drawing

  # P/Invoke for SendInput / mouse_event / keybd_event / window activation.
  $cs = @'
using System;
using System.Runtime.InteropServices;
public static class WinInput {
  [DllImport("user32.dll")] static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(int x, int y);
  [DllImport("user32.dll")] static extern uint SendInput(uint nInputs, INPUT[] inputs, int cbSize);
  [DllImport("user32.dll")] static extern int GetSystemMetrics(int nIndex);
  [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT pt);
  [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vKey);
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
  [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr hWnd, int nIndex);
  [DllImport("user32.dll")] static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
  [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

  const uint MOVE = 0x0001, LEFTDOWN = 0x0002, LEFTUP = 0x0004,
             RIGHTDOWN = 0x0008, RIGHTUP = 0x0010, MIDDLEDOWN = 0x0020,
             MIDDLEUP = 0x0040, WHEEL = 0x0800, WHEEL_H = 0x0100, ABSOLUTE = 0x8000;
  const uint KEYUP = 0x0002, UNICODE = 0x0004;
  const int SW_RESTORE = 9;

  // Virtual-screen metrics (may be negative origin on multi-display setups).
  public static int VirtualX() { return GetSystemMetrics(76); } // SM_XVIRTUALSCREEN
  public static int VirtualY() { return GetSystemMetrics(77); } // SM_YVIRTUALSCREEN
  static int VirtualW() { return GetSystemMetrics(78); } // SM_CXVIRTUALSCREEN
  static int VirtualH() { return GetSystemMetrics(79); } // SM_CYVIRTUALSCREEN

  // Absolute move: dx/dy are normalized 0..65535 across the VIRTUAL screen,
  // so negative-origin monitors map correctly. All coordinate input in the
  // helper is in virtual-screen pixels; the server converts screenshot-
  // relative points by adding the screenshot origin.
  // MoveTo takes VIRTUAL-screen pixel coords (server adds the screenshot
  // origin). SetCursorPos handles negative origins natively, unlike
  // mouse_event ABSOLUTE which normalizes against the primary monitor.
  static void MoveToAbsolute(int vx, int vy) { SetCursorPos(vx, vy); }
  public static bool EscapePressed() { return (GetAsyncKeyState(27) & 0x8000) != 0; }
  // Tick count (ms, wraps like Environment.TickCount) of the most recent
  // physical input. The server compares this against a baseline file: if it
  // changed since the previous helper invocation, the user interacted with
  // the desktop between calls and the model must re-observe before acting.
  public static uint LastInputTick() {
    LASTINPUTINFO info = new LASTINPUTINFO();
    info.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
    if (GetLastInputInfo(ref info)) return info.dwTime;
    return 0;
  }
  public static int InputIdleMs() {
    LASTINPUTINFO info = new LASTINPUTINFO();
    info.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
    if (!GetLastInputInfo(ref info)) return -1;
    return (int)((uint)Environment.TickCount - info.dwTime);
  }
  // WS_EX_TRANSPARENT (0x20) + WS_EX_NOACTIVATE (0x08000000): the overlay
  // never takes focus and clicks pass through to the app underneath.
  public static void MakeClickThrough(IntPtr hWnd) {
    int style = GetWindowLong(hWnd, -20); // GWL_EXSTYLE
    SetWindowLong(hWnd, -20, style | 0x20 | 0x08000000);
  }
  public static string CursorPos() { POINT pt; GetCursorPos(out pt); return pt.X + "," + pt.Y; }

  // INPUT is a union in Win32: type (4 bytes) + 4 bytes padding, then the
  // union member at offset 8. Explicit layout keeps Marshal.SizeOf at 40
  // (the real INPUT size on x64) so SendInput accepts cbSize; the old
  // sequential form sized to 60 and SendInput returned 0, sending nothing.
  [StructLayout(LayoutKind.Explicit)] struct INPUT {
    [FieldOffset(0)] public uint type;
    [FieldOffset(8)] public MOUSEINPUT mi;
    [FieldOffset(8)] public KEYBDINPUT ki;
    [FieldOffset(8)] public HARDWAREINPUT hi;
  }
  [StructLayout(LayoutKind.Sequential)] struct MOUSEINPUT { public int dx, dy; public uint mouseData; public uint flags; public uint buttonState; public uint time; public IntPtr extraInfo; }
  [StructLayout(LayoutKind.Sequential)] struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr extraInfo; }
  [StructLayout(LayoutKind.Sequential)] struct HARDWAREINPUT { public uint uMsg; public ushort wParamL; public ushort wParamH; }
  [StructLayout(LayoutKind.Sequential)] struct POINT { public int X; public int Y; }

  public static void MoveTo(int x, int y) { MoveToAbsolute(x, y); }
  public static void Click(int x, int y, string button, int count) {
    MoveTo(x, y);
    for (int i = 0; i < count; i++) {
      if (button == "right") { mouse_event(RIGHTDOWN, 0, 0, 0, UIntPtr.Zero); mouse_event(RIGHTUP, 0, 0, 0, UIntPtr.Zero); }
      else if (button == "middle") { mouse_event(MIDDLEDOWN, 0, 0, 0, UIntPtr.Zero); mouse_event(MIDDLEUP, 0, 0, 0, UIntPtr.Zero); }
      else { mouse_event(LEFTDOWN, 0, 0, 0, UIntPtr.Zero); mouse_event(LEFTUP, 0, 0, 0, UIntPtr.Zero); }
    }
  }
  public static void MouseDown(int x, int y) { MoveTo(x, y); mouse_event(LEFTDOWN, 0, 0, 0, UIntPtr.Zero); }
  public static void MouseUp(int x, int y) { MoveTo(x, y); mouse_event(LEFTUP, 0, 0, 0, UIntPtr.Zero); }
  public static void MoveRelative(int dx, int dy) {
    POINT pt; GetCursorPos(out pt);
    MoveToAbsolute(pt.X + dx, pt.Y + dy);
  }
  public static void Drag(int fromX, int fromY, int toX, int toY) {
    MoveTo(fromX, fromY);
    mouse_event(LEFTDOWN, 0, 0, 0, UIntPtr.Zero);
    for (int i = 1; i <= 10; i++) {
      int x = fromX + (toX - fromX) * i / 10;
      int y = fromY + (toY - fromY) * i / 10;
      MoveTo(x, y);
    }
    mouse_event(LEFTUP, 0, 0, 0, UIntPtr.Zero);
  }
  public static void Wheel(int x, int y, int delta) { MoveTo(x, y); mouse_event(WHEEL, 0, 0, (uint)delta, UIntPtr.Zero); }
  public static void WheelH(int x, int y, int delta) { MoveTo(x, y); mouse_event(WHEEL_H, 0, 0, (uint)delta, UIntPtr.Zero); }
  public static void Key(byte vk, bool up) { keybd_event(vk, 0, up ? KEYUP : 0, UIntPtr.Zero); }
  public static void TypeUnicode(string text) {
    foreach (char c in text) {
      INPUT inp = new INPUT();
      inp.type = 1; inp.ki.wVk = 0; inp.ki.wScan = c; inp.ki.dwFlags = UNICODE;
      SendInput(1, new INPUT[] { inp }, Marshal.SizeOf(typeof(INPUT)));
      inp.ki.dwFlags = UNICODE | KEYUP;
      SendInput(1, new INPUT[] { inp }, Marshal.SizeOf(typeof(INPUT)));
    }
  }
  public static void Activate(IntPtr hWnd) { ShowWindow(hWnd, SW_RESTORE); SetForegroundWindow(hWnd); }
  public static IntPtr Foreground() { return GetForegroundWindow(); }
}
'@
  Add-Type -TypeDefinition $cs -Language CSharp

  if ($ParamsFile -and (Test-Path $ParamsFile)) {
    $p = Get-Content $ParamsFile -Raw | ConvertFrom-Json
  } else {
    $p = $ParamsJson | ConvertFrom-Json
  }
  # User-input detection across helper invocations. The helper is spawned
  # fresh per tool call, so the last-seen input tick is kept in a baseline
  # file in TEMP. If the current tick differs from the stored one, the user
  # pressed a key or moved/clicked with the mouse since the previous call
  # (synthetic input from the previous action is already in the baseline,
  # because Write-Result refreshes it after every action).
  $script:UserInputDetected = $false
  $script:InputBaselineFile = [System.IO.Path]::Combine($env:TEMP, "cu-input-baseline.json")
  function Get-InputBaseline {
    try {
      if (Test-Path $script:InputBaselineFile) {
        $parsed = Get-Content $script:InputBaselineFile -Raw | ConvertFrom-Json
        if ($parsed.tick) { return [uint32]$parsed.tick }
      }
    } catch {}
    return $null
  }
  function Save-InputBaseline {
    try {
      $tick = [WinInput]::LastInputTick()
      [System.IO.File]::WriteAllText($script:InputBaselineFile,
        ('{"tick":' + $tick + '}'), (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
  }
  function Test-UserInputSinceLastCall {
    $prev = Get-InputBaseline
    if ($null -eq $prev) { return $false }
    return ([WinInput]::LastInputTick() -ne $prev)
  }
  $script:UserInputDetected = Test-UserInputSinceLastCall

  $root = [System.Windows.Automation.AutomationElement]::RootElement

  function Get-TopWindows {
    return $root.FindAll([System.Windows.Automation.TreeScope]::Children,
      [System.Windows.Automation.Condition]::TrueCondition)
  }
  function Get-WindowById($id) {
    # id is "pid:class" (unique per window) or a bare pid (first match).
    $targetPid = [int]($id -split ':')[0]
    $targetClass = $null
    if ("$id" -match ':') { $targetClass = ($id -split ':', 2)[1] }
    foreach ($w in (Get-TopWindows)) {
      if ($w.Current.ProcessId -ne $targetPid) { continue }
      if ($targetClass -and $w.Current.ClassName -ne $targetClass) { continue }
      return $w
    }
    return $null
  }
  function Window-Id($w) { return "$($w.Current.ProcessId):$($w.Current.ClassName)" }
  function Get-WindowByName($name) {
    foreach ($w in (Get-TopWindows)) {
      if ($w.Current.Name -eq $name) { return $w }
    }
    return $null
  }
  function Get-ElementAt($window, $index) {
    $all = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants,
      [System.Windows.Automation.Condition]::TrueCondition)
    if ($index -lt 0 -or $index -ge $all.Count) { throw "element_index $index out of range (window has $($all.Count) descendants)" }
    return $all[$index]
  }
  function Save-Screenshot($path) {
    # Capture the VIRTUAL screen (union of all monitors) as one combined
    # desktop screenshot. Origin may be negative on multi-display setups;
    # callers convert screenshot-relative points by adding originX/originY.
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bmp = New-Object System.Drawing.Bitmap($vs.Width, $vs.Height)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $gfx.CopyFromScreen($vs.Location, [System.Drawing.Point]::Empty, $vs.Size,
      [System.Drawing.CopyPixelOperation]::SourceCopy)
    $gfx.Dispose()
    $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return @{ width = $vs.Width; height = $vs.Height; originX = $vs.X; originY = $vs.Y }
  }
  function Save-WindowScreenshot($path, $window) {
    # Bounded screenshot: crop only the target window's bounding rectangle.
    # Origin is the window's top-left in virtual-screen pixels, so callers
    # convert window-relative points by adding originX/originY. This stays
    # valid across multi-display layouts because the window bounds are
    # already in virtual-screen coordinates.
    $r = $window.Current.BoundingRectangle
    # UIA reports Empty bounds as Infinity for minimized / not-yet-laid-out
    # windows; guard before [int] conversion (which throws on Infinity).
    if ([double]::IsInfinity($r.Width) -or [double]::IsInfinity($r.Height) -or
        [double]::IsInfinity($r.X) -or [double]::IsInfinity($r.Y)) { return $null }
    if ($r.Width -le 0 -or $r.Height -le 0) { return $null }
    $bmp = New-Object System.Drawing.Bitmap([int]$r.Width, [int]$r.Height)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    # BoundingRectangle.Location/Size are System.Windows types, not
    # System.Drawing types - convert explicitly or CopyFromScreen throws.
    $src = New-Object System.Drawing.Point([int]$r.X, [int]$r.Y)
    $sz = New-Object System.Drawing.Size([int]$r.Width, [int]$r.Height)
    $gfx.CopyFromScreen($src, [System.Drawing.Point]::Empty, $sz,
      [System.Drawing.CopyPixelOperation]::SourceCopy)
    $gfx.Dispose()
    $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return @{ width = [int]$r.Width; height = [int]$r.Height; originX = [int]$r.X; originY = [int]$r.Y }
  }
  function Window-Bounds($window) {
    $r = $window.Current.BoundingRectangle
    # Empty bounds come back as Infinity (UIA formats them as "Empty"); do
    # not try [int] on Infinity, it throws. Return $null so the caller can
    # still report the tree instead of erroring on a minimized window.
    if ([double]::IsInfinity($r.Width) -or [double]::IsInfinity($r.Height) -or
        [double]::IsInfinity($r.X) -or [double]::IsInfinity($r.Y)) { return $null }
    return @{ x = [int]$r.X; y = [int]$r.Y; width = [int]$r.Width; height = [int]$r.Height }
  }
  function Activate-Window($window) {
    # Input methods activate their target window automatically, so callers
    # never depend on whatever happened to be foreground.
    if (-not $window) { return }
    $h = $window.Current.NativeWindowHandle
    if ($h -and $h -ne 0) { [WinInput]::Activate([IntPtr]$h) }
  }
  function Activate-ById($window_id) {
    $window = Get-WindowById $window_id
    if (-not $window) { throw "window not found (window_id=$window_id) - refresh state first" }
    Activate-Window $window
    return $window
  }
  function Check-Escape {
    if ([WinInput]::EscapePressed()) {
      throw "Kilo Computer Use was stopped by the user with the physical Escape key. Stop your work, do not call further Computer Use tools in this turn, and send a final message noting that the user stopped Computer Use."
    }
  }
  function Has-Pattern($el, $pattern) {
    try { $null = $el.GetCurrentPattern($pattern); return $true } catch { return $false }
  }

  switch ($Action) {
    "list_windows" {
      $wins = @()
      foreach ($w in (Get-TopWindows)) {
        $wins += @{ id = "$($w.Current.ProcessId):$($w.Current.ClassName)"; name = $w.Current.Name; class = $w.Current.ClassName;
                    bounds = "$($w.Current.BoundingRectangle)" }
      }
      Write-Result @{ ok = $true; windows = $wins }
    }
    "list_apps" {
      Check-Escape
      $byPid = @{}
      foreach ($w in (Get-TopWindows)) {
        $procName = "unknown"
        try { $procName = [System.Diagnostics.Process]::GetProcessById($w.Current.ProcessId).ProcessName } catch {}
        if (-not $byPid.ContainsKey($w.Current.ProcessId)) {
          $byPid[$w.Current.ProcessId] = @{ id = $procName; displayName = $w.Current.Name;
            isRunning = $true; windows = @() }
        }
        $byPid[$w.Current.ProcessId].windows += @{ id = (Window-Id $w); app = $procName;
          title = $w.Current.Name; class = $w.Current.ClassName }
      }
      Write-Result @{ ok = $true; apps = @($byPid.Values) }
    }
    "get_window" {
      Check-Escape
      $window = Get-WindowById $p.window_id
      if (-not $window) { throw "window not found (window_id=$($p.window_id)) - call list_windows first" }
      $procName = "unknown"
      try { $procName = [System.Diagnostics.Process]::GetProcessById($window.Current.ProcessId).ProcessName } catch {}
      Write-Result @{ ok = $true; window = @{ id = (Window-Id $window); app = $procName; title = $window.Current.Name; bounds = (Window-Bounds $window) } }
    }
    "get_window_state" {
      Check-Escape
      $window = $null
      if ($p.window_id) { $window = Get-WindowById $p.window_id }
      if (-not $window -and $p.app) { $window = Get-WindowByName $p.app }
      if (-not $window) { throw "window not found (window_id=$($p.window_id) app=$($p.app)) - call list_windows first" }
      $all = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
      $lines = @(); $elements = @()
      # No truncation: the full descendant list is needed when the target
      # element (e.g. a message input) sits deep in the tree.
      for ($i = 0; $i -lt $all.Count; $i++) {
        $e = $all[$i]
        $inv = Has-Pattern $e ([System.Windows.Automation.InvokePattern]::Pattern)
        $val = Has-Pattern $e ([System.Windows.Automation.ValuePattern]::Pattern)
        $line = "[$i] $($e.Current.ControlType.ProgrammaticName) '$($e.Current.Name)' class=$($e.Current.ClassName) bounds=$($e.Current.BoundingRectangle) invoke=$inv value=$val"
        $lines += $line
        $elements += @{ index = $i; name = $e.Current.Name; controlType = $e.Current.ControlType.ProgrammaticName;
                        class = $e.Current.ClassName; bounds = "$($e.Current.BoundingRectangle)"; invoke = $inv; value = $val }
      }
      $shot = $null
      if ($p.include_screenshot -and $ShotFile) { $shot = Save-WindowScreenshot $ShotFile $window }
      $focused = $null
      try { $f = [System.Windows.Automation.AutomationElement]::FocusedElement
            $focused = "$($f.Current.ControlType.ProgrammaticName) '$($f.Current.Name)'" } catch {}
      Write-Result @{ ok = $true
        window = @{ id = (Window-Id $window); name = $window.Current.Name; class = $window.Current.ClassName; bounds = (Window-Bounds $window) }
        element_count = $all.Count; truncated = $false
        tree = ($lines -join "`n"); elements = $elements
        focused_element = $focused
        screenshot = $shot }
    }
    "get_screenshot" {
      Check-Escape
      if (-not $ShotFile) { throw "no ShotFile supplied" }
      $shot = Save-Screenshot $ShotFile
      Write-Result @{ ok = $true; screenshot = $shot }
    }
    "move" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      [WinInput]::MoveTo([int]$p.x, [int]$p.y)
      Write-Result @{ ok = $true; x = $p.x; y = $p.y; cursor = [WinInput]::CursorPos() }
    }
    "mouse_down" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      [WinInput]::MouseDown([int]$p.x, [int]$p.y)
      Write-Result @{ ok = $true; x = $p.x; y = $p.y; cursor = [WinInput]::CursorPos() }
    }
    "mouse_up" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      [WinInput]::MouseUp([int]$p.x, [int]$p.y)
      Write-Result @{ ok = $true; x = $p.x; y = $p.y; cursor = [WinInput]::CursorPos() }
    }
    "move_relative" {
      Check-Escape
      [WinInput]::MoveRelative([int]$p.dx, [int]$p.dy)
      Write-Result @{ ok = $true; dx = $p.dx; dy = $p.dy; cursor = [WinInput]::CursorPos() }
    }
    "key_down" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      $chord = ($p.key -split '\+') | ForEach-Object { $_.Trim() }
      $vkMap = @{ a=65; b=66; c=67; d=68; e=69; f=70; g=71; h=72; i=73; j=74; k=75; l=76; m=77; n=78; o=79; p=80; q=81; r=82; s=83; t=84; u=85; v=86; w=87; x=88; y=89; z=90;
                  "0"=48; "1"=49; "2"=50; "3"=51; "4"=52; "5"=53; "6"=54; "7"=55; "8"=56; "9"=57;
                  space=32; return=13; tab=9; escape=27; backspace=8; delete=46; home=36; end=35; pageup=33; pagedown=34; up=38; down=40; left=37; right=39;
                  control=17; ctrl=17; alt=18; shift=16; super=91; win=91 }
      foreach ($part in $chord) {
        $key = $part.ToLower()
        if (-not $vkMap.ContainsKey($key)) { throw "unknown key '$part' in chord '$($p.key)'" }
        [WinInput]::Key([byte]$vkMap[$key], $false)
      }
      Write-Result @{ ok = $true; key = $p.key; held = $true }
    }
    "key_up" {
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      $chord = ($p.key -split '\+') | ForEach-Object { $_.Trim() }
      $vkMap = @{ a=65; b=66; c=67; d=68; e=69; f=70; g=71; h=72; i=73; j=74; k=75; l=76; m=77; n=78; o=79; p=80; q=81; r=82; s=83; t=84; u=85; v=86; w=87; x=88; y=89; z=90;
                  "0"=48; "1"=49; "2"=50; "3"=51; "4"=52; "5"=53; "6"=54; "7"=55; "8"=56; "9"=57;
                  space=32; return=13; tab=9; escape=27; backspace=8; delete=46; home=36; end=35; pageup=33; pagedown=34; up=38; down=40; left=37; right=39;
                  control=17; ctrl=17; alt=18; shift=16; super=91; win=91 }
      foreach ($part in $chord) {
        $key = $part.ToLower()
        if (-not $vkMap.ContainsKey($key)) { throw "unknown key '$part' in chord '$($p.key)'" }
        [WinInput]::Key([byte]$vkMap[$key], $true)
      }
      Write-Result @{ ok = $true; key = $p.key; held = $false }
    }
    "perform_secondary_action" {
      Check-Escape
      $window = Get-WindowById $p.window_id
      if (-not $window) { throw "window not found (window_id=$($p.window_id)) - refresh state first" }
      Activate-Window $window
      $el = Get-ElementAt $window $p.element_index
      $act = "$($p.action)"
      $done = $false
      if ($act -match '^(?i)expand$') {
        if (Has-Pattern $el ([System.Windows.Automation.ExpandCollapsePattern]::Pattern)) {
          ([System.Windows.Automation.ExpandCollapsePattern]$el.GetCurrentPattern(
            [System.Windows.Automation.ExpandCollapsePattern]::Pattern)).Expand(); $done = $true }
      } elseif ($act -match '^(?i)collapse$') {
        if (Has-Pattern $el ([System.Windows.Automation.ExpandCollapsePattern]::Pattern)) {
          ([System.Windows.Automation.ExpandCollapsePattern]$el.GetCurrentPattern(
            [System.Windows.Automation.ExpandCollapsePattern]::Pattern)).Collapse(); $done = $true }
      } elseif ($act -match '^(?i)scrollintoview$') {
        if (Has-Pattern $el ([System.Windows.Automation.ScrollItemPattern]::Pattern)) {
          ([System.Windows.Automation.ScrollItemPattern]$el.GetCurrentPattern(
            [System.Windows.Automation.ScrollItemPattern]::Pattern)).ScrollIntoView(); $done = $true }
      } elseif ($act -match '^(?i)(close|minimize|maximize|restore|shownormal)$') {
        if (Has-Pattern $el ([System.Windows.Automation.WindowPattern]::Pattern)) {
          $wp = [System.Windows.Automation.WindowPattern]$el.GetCurrentPattern(
            [System.Windows.Automation.WindowPattern]::Pattern)
          switch ($act.ToLower()) { "close" { $wp.Close() } "minimize" { $wp.Minimize() }
            "maximize" { $wp.Maximize() } "restore" { $wp.Restore() } "shownormal" { $wp.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal, [System.Windows.Automation.WindowInteractionState]::ReadyForUserInput) } }
          $done = $true }
      }
      if (-not $done -and (Has-Pattern $el ([System.Windows.Automation.InvokePattern]::Pattern))) {
        ([System.Windows.Automation.InvokePattern]$el.GetCurrentPattern(
          [System.Windows.Automation.InvokePattern]::Pattern)).Invoke(); $done = $true }
      if (-not $done) { throw "no pattern available for secondary action '$act' on element $($p.element_index)" }
      Write-Result @{ ok = $true; element_index = $p.element_index; action = $act }
    }
    "select_text" {
      Check-Escape
      $window = Get-WindowById $p.window_id
      if (-not $window) { throw "window not found (window_id=$($p.window_id))" }
      Activate-Window $window
      $el = Get-ElementAt $window $p.element_index
      $method = $null
      if (Has-Pattern $el ([System.Windows.Automation.TextPattern]::Pattern)) {
        try {
          $tp = [System.Windows.Automation.TextPattern]$el.GetCurrentPattern(
            [System.Windows.Automation.TextPattern]::Pattern)
          $doc = $tp.DocumentRange
          if ($doc) { $doc.Select(); $method = "textpattern" }
        } catch {}
      }
      if (-not $method) {
        # Fallback: focus the element (may fail), then Ctrl+A to select all.
        try { $el.SetFocus() } catch {}
        [WinInput]::Key(17, $false); [WinInput]::Key(65, $false); [WinInput]::Key(65, $true); [WinInput]::Key(17, $true)
        $method = "ctrl-a"
      }
      Write-Result @{ ok = $true; element_index = $p.element_index; method = $method }
    }
    "paste" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      $prev = $null; $had = $false
      try { $prev = [System.Windows.Forms.Clipboard]::GetText(); $had = $true } catch {}
      try {
        [System.Windows.Forms.Clipboard]::SetText([string]$p.text)
        [WinInput]::Key(17, $false); [WinInput]::Key(86, $false); [WinInput]::Key(86, $true); [WinInput]::Key(17, $true)
        Start-Sleep -Milliseconds 150
      } finally {
        try { if ($had) { [System.Windows.Forms.Clipboard]::SetText($prev) } else { [System.Windows.Forms.Clipboard]::Clear() } } catch {}
      }
      Write-Result @{ ok = $true; restored_clipboard = $true }
    }
    "clipboard_read" {
      try { $t = [System.Windows.Forms.Clipboard]::GetText() } catch { $t = "" }
      Write-Result @{ ok = $true; text = $(if ($t) { $t } else { "" }) }
    }
    "clipboard_write" {
      [System.Windows.Forms.Clipboard]::SetText([string]$p.text)
      Write-Result @{ ok = $true }
    }
    "clipboard_release" {
      [System.Windows.Forms.Clipboard]::Clear()
      Write-Result @{ ok = $true }
    }
    "activate_window" {
      $window = Get-WindowById $p.window_id
      if (-not $window) { throw "window not found (window_id=$($p.window_id))" }
      # Use the window handle via NativeWindowHandle property when present.
      $h = $window.Current.NativeWindowHandle
      if ($h -and $h -ne 0) { [WinInput]::Activate([IntPtr]$h) }
      Write-Result @{ ok = $true; window_id = $p.window_id }
    }
    "click" {
      if ($null -ne $p.element_index) {
        $window = Get-WindowById $p.window_id
        if (-not $window) { throw "window not found (window_id=$($p.window_id)) - refresh state first" }
        Activate-Window $window
        $el = Get-ElementAt $window $p.element_index
        if (Has-Pattern $el ([System.Windows.Automation.InvokePattern]::Pattern)) {
          ([System.Windows.Automation.InvokePattern]$el.GetCurrentPattern(
            [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
          Write-Result @{ ok = $true; method = "invoke"; element_index = $p.element_index }
        } elseif ($el.Current.ControlType.ProgrammaticName -eq 'ControlType.Edit') {
          # Element-first: focus the editable element directly instead of
          # falling back to a coordinate click. Subsequent type_text /
          # press_key then go to this focused control.
          try {
            $el.SetFocus()
            Write-Result @{ ok = $true; method = "focus"; element_index = $p.element_index }
          } catch {
            $r = $el.Current.BoundingRectangle
            $cx = [int]($r.X + $r.Width / 2); $cy = [int]($r.Y + $r.Height / 2)
            [WinInput]::Click($cx, $cy, $(if ($p.mouse_button) { $p.mouse_button } else { "left" }),
              $(if ($p.click_count) { $p.click_count } else { 1 }))
            Write-Result @{ ok = $true; method = "coordinate"; element_index = $p.element_index; x = $cx; y = $cy; cursor = [WinInput]::CursorPos() }
          }
        } else {
          $r = $el.Current.BoundingRectangle
          $cx = [int]($r.X + $r.Width / 2); $cy = [int]($r.Y + $r.Height / 2)
          # UIA BoundingRectangle is already in virtual-screen coordinates and
          # WinInput.Click uses SetCursorPos (virtual pixels), so do NOT
          # subtract VirtualX/Y here - that pushed the click off-screen for
          # elements whose document-coordinate bounds exceed the window.
          [WinInput]::Click($cx, $cy, $(if ($p.mouse_button) { $p.mouse_button } else { "left" }),
            $(if ($p.click_count) { $p.click_count } else { 1 }))
          Write-Result @{ ok = $true; method = "coordinate"; element_index = $p.element_index; x = $cx; y = $cy; cursor = [WinInput]::CursorPos() }
        }
      } else {
        Check-Escape
        if ($null -eq $p.x -or $null -eq $p.y) { throw "click needs element_index or x and y" }
        [WinInput]::Click([int]$p.x, [int]$p.y, $(if ($p.mouse_button) { $p.mouse_button } else { "left" }),
          $(if ($p.click_count) { $p.click_count } else { 1 }))
        Write-Result @{ ok = $true; method = "coordinate"; x = $p.x; y = $p.y; cursor = [WinInput]::CursorPos() }
      }
    }
    "press_key" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      $chord = ($p.key -split '\+') | ForEach-Object { $_.Trim() }
      $vkMap = @{ a=65; b=66; c=67; d=68; e=69; f=70; g=71; h=72; i=73; j=74; k=75; l=76; m=77; n=78; o=79; p=80; q=81; r=82; s=83; t=84; u=85; v=86; w=87; x=88; y=89; z=90;
                  "0"=48; "1"=49; "2"=50; "3"=51; "4"=52; "5"=53; "6"=54; "7"=55; "8"=56; "9"=57;
                  space=32; return=13; tab=9; escape=27; backspace=8; delete=46; home=36; end=35; pageup=33; pagedown=34; up=38; down=40; left=37; right=39;
                  control=17; ctrl=17; alt=18; shift=16; super=91; win=91 }
      $down = @()
      foreach ($part in $chord) {
        $key = $part.ToLower()
        if (-not $vkMap.ContainsKey($key)) { throw "unknown key '$part' in chord '$($p.key)'" }
        [WinInput]::Key([byte]$vkMap[$key], $false); $down += $vkMap[$key]
      }
      for ($i = $down.Count - 1; $i -ge 0; $i--) { [WinInput]::Key([byte]$down[$i], $true) }
      Write-Result @{ ok = $true; key = $p.key }
    }
    "type_text" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      if (-not $p.text) { throw "type_text needs text" }
      [WinInput]::TypeUnicode([string]$p.text)
      Write-Result @{ ok = $true; chars = $p.text.Length }
    }
    "set_value" {
      $window = Get-WindowById $p.window_id
      if (-not $window) { throw "window not found (window_id=$($p.window_id))" }
      Activate-Window $window
      $el = Get-ElementAt $window $p.element_index
      if (-not (Has-Pattern $el ([System.Windows.Automation.ValuePattern]::Pattern))) {
        throw "element $($p.element_index) has no ValuePattern"
      }
      ([System.Windows.Automation.ValuePattern]$el.GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern)).SetValue([string]$p.value)
      Write-Result @{ ok = $true; element_index = $p.element_index }
    }
    "scroll" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      if ($null -eq $p.x -or $null -eq $p.y) { throw "scroll needs x and y" }
      if ($p.scrollY) { [WinInput]::Wheel([int]$p.x, [int]$p.y, [int]$p.scrollY) }
      if ($p.scrollX) { [WinInput]::WheelH([int]$p.x, [int]$p.y, [int]$p.scrollX) }
      Write-Result @{ ok = $true; x = $p.x; y = $p.y; scrollX = $p.scrollX; scrollY = $p.scrollY; cursor = [WinInput]::CursorPos() }
    }
    "drag" {
      Check-Escape
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      [WinInput]::Drag([int]$p.from_x, [int]$p.from_y, [int]$p.to_x, [int]$p.to_y)
      Write-Result @{ ok = $true; from_x = $p.from_x; from_y = $p.from_y; to_x = $p.to_x; to_y = $p.to_y; cursor = [WinInput]::CursorPos() }
    }
    "launch_app" {
      if (-not $p.app) { throw "launch_app needs app (path or command name)" }
      $proc = Start-Process -FilePath ([string]$p.app) -PassThru
      Start-Sleep -Milliseconds 300
      Write-Result @{ ok = $true; app = $p.app; pid = $proc.Id }
    }
    "input_state" {
      # Report whether the user interacted since the previous helper call.
      # $script:UserInputDetected was sampled before this action ran; the
      # server surfaces it as a notice so the model re-observes instead of
      # acting on a stale view of the desktop.
      Write-Result @{ ok = $true; userInputDetected = $script:UserInputDetected;
        inputIdleMs = [WinInput]::InputIdleMs(); inputTick = [WinInput]::LastInputTick() }
    }
    "overlay" {
      # Blue vignette + banner: a topmost, borderless, click-through form
      # covering the virtual screen. A 4px blue frame is drawn on the form
      # and a blue banner across the top reads "Kilo is using your
      # computer - press Esc to stop". The form never takes focus
      # (WS_EX_NOACTIVATE) and mouse input passes through it
      # (WS_EX_TRANSPARENT). This action runs in its own process (spawned
      # by the server, not via runHelper) and waits until the physical
      # Escape key is pressed or the stop file appears; it then returns.
      $stopFile = $p.stop_file
      $blue = [System.Drawing.Color]::FromArgb(0, 120, 215)
      $form = New-Object System.Windows.Forms.Form
      $form.FormBorderStyle = 'None'
      $form.ShowInTaskbar = $false
      $form.ControlBox = $false
      $form.TopMost = $true
      $form.StartPosition = 'Manual'
      $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
      $form.Location = $vs.Location
      $form.Size = $vs.Size
      $banner = New-Object System.Windows.Forms.Panel
      $banner.Dock = 'Top'
      $banner.Height = 36
      $banner.BackColor = $blue
      $label = New-Object System.Windows.Forms.Label
      $label.Dock = 'Fill'
      $label.Text = 'Kilo is using your computer - press Esc to stop'
      $label.ForeColor = [System.Drawing.Color]::White
      $label.Font = New-Object System.Drawing.Font('Segoe UI', 14, [System.Drawing.FontStyle]::Bold)
      $label.TextAlign = 'MiddleCenter'
      $banner.Controls.Add($label)
      $form.Controls.Add($banner)
      $form.add_Paint({ param($sender, $e)
        $pen = New-Object System.Drawing.Pen($blue, 4)
        $e.Graphics.DrawRectangle($pen, 0, 0, $form.ClientSize.Width - 1, $form.ClientSize.Height - 1)
      })
      $form.Show()
      try { [WinInput]::MakeClickThrough($form.Handle) } catch {}
      while (-not ([WinInput]::EscapePressed()) -and -not ($stopFile -and (Test-Path $stopFile))) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 100
      }
      $form.Close()
      $form.Dispose()
      Write-Result @{ ok = $true; stopped_by_escape = [WinInput]::EscapePressed() }
    }
    default {
      Write-Result @{ error = "unknown action '$Action'" }
    }
  }
} catch {
  Write-Result @{ error = $_.Exception.Message }
}

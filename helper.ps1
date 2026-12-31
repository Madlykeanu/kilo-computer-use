# Computer-use helper: UIA tree + SendInput + screenshots, mirroring the
# native Codex helper architecture. The server spawns this process ONCE
# (with --parent-pid) and speaks JSON-lines over stdin/stdout: each request
# is {id, method, params}, each response is {id, ok, ...} or {id, error}.
# Because the process stays alive, the low-level input hooks
# (WH_KEYBOARD_LL / WH_MOUSE_LL, src/input/interruption.rs in the native
# helper) and the display overlay live across actions instead of being
# re-created per call. Exit 0 always; failures are reported as
# {id, error: "..."} on stdout.
param(
  [int]$ParentPid = 0
)

$ErrorActionPreference = "Stop"
# JSON-lines is always UTF-8, regardless of the console code page inherited
# from Kilo. Otherwise PowerShell 5.1 can decode input as CP437 while the
# response round-trip still looks correct to the MCP client.
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[Console]::InputEncoding = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom

# Set by Write-Result; the main loop serializes it as one JSON line.
$script:LastResult = $null
$script:Shutdown = $false
# Per-window observation cache: windowId -> @{ windowId; hwnd; bounds }.
# Coordinate and element input re-validates against the live window rect so
# stale state fails with the native "call get_window_state" errors instead
# of silently clicking the wrong place after a move/resize.
$script:Captured = @{}
function Write-Result($obj) {
  $script:LastResult = $obj
}

try {
  Add-Type -AssemblyName UIAutomationClient, UIAutomationProvider, System.Windows.Forms, System.Drawing

  # P/Invoke for SendInput / mouse_event / keybd_event / window activation.
  $cs = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Threading;
public static class WinInput {
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr SetActiveWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr hWnd, bool fAltTab);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("kernel32.dll")] public static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr OpenProcess(uint access, bool inheritHandle, uint processId);
  [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);
  [DllImport("advapi32.dll", SetLastError = true)] public static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess, out IntPtr tokenHandle);
  [DllImport("advapi32.dll", SetLastError = true)] public static extern bool GetTokenInformation(IntPtr tokenHandle, uint tokenInformationClass, IntPtr tokenInformation, uint tokenInformationLength, out uint returnLength);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT pt);
  [DllImport("user32.dll")] public static extern IntPtr GetFocus();
  [DllImport("user32.dll")] public static extern IntPtr SetFocus(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr hWnd);
  [DllImport("user32.dll", SetLastError = true)] public static extern uint SendInput(uint nInputs, INPUT[] inputs, int cbSize);
  [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hWnd, uint gaFlags);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int nIndex);
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT pt);
  [DllImport("user32.dll", SetLastError = true)] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
  [DllImport("user32.dll")] public static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
  [DllImport("user32.dll")] public static extern IntPtr SetWindowsHookExW(int idHook, LowLevelProc lpfn, IntPtr hMod, uint dwThreadId);
  [DllImport("user32.dll")] public static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool UnhookWindowsHookEx(IntPtr hhk);
  [DllImport("user32.dll")] public static extern bool GetMessageW(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);
  [DllImport("user32.dll")] public static extern bool PeekMessageW(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);
  [DllImport("user32.dll")] public static extern IntPtr DispatchMessageW(ref MSG lpMsg);
  [DllImport("user32.dll")] public static extern IntPtr TranslateMessage(ref MSG lpMsg);
  [DllImport("user32.dll")] public static extern IntPtr SetWinEventHook(uint eventMin, uint eventMax, IntPtr hmodWinEventHook, WinEventProc lpfnWinEventProc, uint idProcess, uint idThread, uint dwFlags);
  [DllImport("user32.dll")] public static extern bool UnhookWinEvent(IntPtr hWinEventHook);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr GetModuleHandleW(string lpModuleName);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern ushort RegisterClassExW(ref WNDCLASSEXW wc);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern IntPtr CreateWindowExW(int dwExStyle, string lpClassName, string lpWindowName, int dwStyle, int x, int y, int nWidth, int nHeight, IntPtr hWndParent, IntPtr hMenu, IntPtr hInstance, IntPtr pvParam);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr DefWindowProcW(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr hWnd);
  [DllImport("user32.dll", SetLastError = true)] public static extern bool SetLayeredWindowAttributes(IntPtr hWnd, uint crKey, byte bAlpha, uint dwFlags);
  [DllImport("user32.dll", SetLastError = true)] public static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);
  [DllImport("user32.dll", SetLastError = true)] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int x, int y, int cx, int cy, uint uFlags);
  [DllImport("user32.dll")] public static extern int SetWindowRgn(IntPtr hWnd, IntPtr region, bool redraw);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateRectRgn(int left, int top, int right, int bottom);
  [DllImport("gdi32.dll")] public static extern int CombineRgn(IntPtr result, IntPtr first, IntPtr second, int mode);
  [DllImport("user32.dll")] public static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MonitorEnumProc lpfnEnum, IntPtr lParam);
  [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
  [DllImport("user32.dll")] public static extern int FillRect(IntPtr hDC, ref RECT lprc, IntPtr hBrush);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int DrawTextW(IntPtr hDC, string lpchText, int cchTextMax, ref RECT lprc, uint format);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateSolidBrush(uint crColor);
  [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr hObject);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr hdc, ref BITMAPINFOHEADER pbmi, uint usage, out IntPtr bits, IntPtr section, uint offset);
  [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")] public static extern void CopyMemory(IntPtr destination, IntPtr source, uint length);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr hDC);
  [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr hDC);
  [DllImport("user32.dll", SetLastError = true)] public static extern bool UpdateLayeredWindow(IntPtr hWnd, IntPtr hdcDst, ref POINT pptDst, ref SIZE psize, IntPtr hdcSrc, ref POINT pptSrc, uint crKey, ref BLENDFUNCTION pblend, uint dwFlags);
  [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hWnd);
  [DllImport("gdi32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr CreateFontW(int height, int width, int escapement, int orientation, int weight, uint italic, uint underline, uint strikeout, uint charset, uint outputPrecision, uint clipPrecision, uint quality, uint pitch, string face);
  [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr hDC, IntPtr hObject);
  [DllImport("gdi32.dll")] public static extern uint SetTextColor(IntPtr hDC, uint crColor);
  [DllImport("gdi32.dll")] public static extern int SetBkMode(IntPtr hDC, int iBkMode);
  [DllImport("user32.dll")] public static extern bool ValidateRect(IntPtr hWnd, IntPtr lpRect);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hWnd, System.Text.StringBuilder lpClassName, int nMaxCount);
  public delegate IntPtr LowLevelProc(int nCode, IntPtr wParam, IntPtr lParam);
  public delegate void WinEventProc(IntPtr hWinEventHook, uint evt, IntPtr hwnd, int idObject, int idChild, uint dwEventThread, IntPtr dwEventParam);
  public delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdcMonitor, ref RECT lprcMonitor, IntPtr dwData);
  [StructLayout(LayoutKind.Sequential)] public struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public POINT pt; public uint lPrivate; }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct WNDCLASSEXW { public uint cbSize; public uint style; public IntPtr lpfnWndProc; public int cbClsExtra; public int cbWndExtra; public IntPtr hInstance; public IntPtr hIcon; public IntPtr hCursor; public IntPtr hbrBackground; public string lpszMenuName; public string lpszClassName; public IntPtr hIconSm; }
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  [StructLayout(LayoutKind.Sequential)] public struct SIZE { public int cx; public int cy; }
  [StructLayout(LayoutKind.Sequential)] public struct BLENDFUNCTION { public byte BlendOp; public byte BlendFlags; public byte SourceConstantAlpha; public byte AlphaFormat; }
  [StructLayout(LayoutKind.Sequential)] public struct BITMAPINFOHEADER { public uint Size; public int Width; public int Height; public ushort Planes; public ushort BitCount; public uint Compression; public uint SizeImage; public int XPelsPerMeter; public int YPelsPerMeter; public uint ColorsUsed; public uint ColorsImportant; }
  [StructLayout(LayoutKind.Sequential)] public struct KBDLLHOOKSTRUCT { public uint vkCode; public uint scanCode; public uint flags; public uint time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Sequential)] public struct MSLLHOOKSTRUCT { public POINT pt; public uint mouseData; public uint flags; public uint time; public IntPtr dwExtraInfo; }
  // Injection fencing: native interruption.rs drops hook events raised
  // while an operation is fenced. Our SendInput calls bracket themselves
  // with Begin/EndInjection; hook callbacks ignore events raised while
  // injecting or within a short grace window after injection ends.
  static int injecting = 0;
  static uint injectionGraceUntil = 0;
  public static void BeginInjection() { System.Threading.Interlocked.Increment(ref injecting); }
  public static void EndInjection() { System.Threading.Interlocked.Decrement(ref injecting); injectionGraceUntil = (uint)Environment.TickCount + 100; }
  public static bool InInjection() { return injecting > 0 || (uint)Environment.TickCount < injectionGraceUntil; }
  [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
  [StructLayout(LayoutKind.Sequential)] public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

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

  static bool ProcessTokenFlag(IntPtr process, uint informationClass) {
    IntPtr token;
    if (!OpenProcessToken(process, 0x0008, out token)) {
      throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "could not inspect target process token");
    }
    try {
      IntPtr buffer = Marshal.AllocHGlobal(4);
      try {
        uint returned;
        if (!GetTokenInformation(token, informationClass, buffer, 4, out returned)) {
          throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "could not inspect target process integrity");
        }
        return Marshal.ReadInt32(buffer) != 0;
      } finally { Marshal.FreeHGlobal(buffer); }
    } finally { CloseHandle(token); }
  }
  public static void EnsureTargetInputAllowed(IntPtr hWnd) {
    if (hWnd == IntPtr.Zero) return;
    uint pid;
    if (GetWindowThreadProcessId(hWnd, out pid) == 0) return;
    IntPtr process = OpenProcess(0x1000, false, pid);
    if (process == IntPtr.Zero) {
      throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "could not inspect target process for input authorization");
    }
    try {
      // TokenElevation=20 and TokenUIAccess=26. Medium-integrity helpers
      //cannot inject into elevated/UIAccess targets through SendInput.
      if ((ProcessTokenFlag(process, 20) && !ProcessTokenFlag(GetCurrentProcess(), 20)) ||
          (ProcessTokenFlag(process, 26) && !ProcessTokenFlag(GetCurrentProcess(), 26))) {
        throw new InvalidOperationException("WINDOWS_ELEVATED_TARGET_BLOCKED: target window is elevated; run Kilo as administrator to control it");
      }
    } finally { CloseHandle(process); }
  }
  // Absolute move: dx/dy are normalized 0..65535 across the VIRTUAL screen,
  // so negative-origin monitors map correctly. All coordinate input in the
  // helper is in virtual-screen pixels; the server converts screenshot-
  // relative points by adding the screenshot origin.
  // MoveTo takes VIRTUAL-screen pixel coords (server adds the screenshot
  // origin). SetCursorPos handles negative origins natively, unlike
  // mouse_event ABSOLUTE which normalizes against the primary monitor.
  static void MoveToAbsolute(int vx, int vy) {
    EnsureTargetInputAllowed(RootWindowAt(vx, vy));
    if (!SetCursorPos(vx, vy)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "SetCursorPos failed");
    POINT actual;
    if (!GetCursorPos(out actual) || actual.X != vx || actual.Y != vy) {
      throw new InvalidOperationException("cursor did not move to requested virtual coordinate " + vx + "," + vy);
    }
  }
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
  [StructLayout(LayoutKind.Explicit)] public struct INPUT {
    [FieldOffset(0)] public uint type;
    [FieldOffset(8)] public MOUSEINPUT mi;
    [FieldOffset(8)] public KEYBDINPUT ki;
    [FieldOffset(8)] public HARDWAREINPUT hi;
  }
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData; public uint flags; public uint buttonState; public uint time; public IntPtr extraInfo; }
  [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr extraInfo; }
  [StructLayout(LayoutKind.Sequential)] public struct HARDWAREINPUT { public uint uMsg; public ushort wParamL; public ushort wParamH; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }

  public static RECT WindowRectOrThrow(IntPtr hWnd) {
    RECT r;
    if (!GetWindowRect(hWnd, out r)) throw new InvalidOperationException("GetWindowRect failed");
    return r;
  }
  public static IntPtr NormalizedRoot(IntPtr hWnd) {
    if (hWnd == IntPtr.Zero) return IntPtr.Zero;
    IntPtr owner = GetAncestor(hWnd, 3);
    if (owner != IntPtr.Zero) return owner;
    IntPtr root = GetAncestor(hWnd, 2);
    return root != IntPtr.Zero ? root : hWnd;
  }
  public static IntPtr RootWindowAt(int x, int y) {
    POINT pt; pt.X = x; pt.Y = y;
    IntPtr h = WindowFromPoint(pt);
    if (h == IntPtr.Zero) return IntPtr.Zero;
    return NormalizedRoot(h);
  }
  // Native input synthesis verifies every SendInput call: a short count
  // means UIPI or a blocked input desktop swallowed the event.
  static void SendChecked(INPUT inp) {
    uint sent = SendInput(1, new INPUT[] { inp }, Marshal.SizeOf(typeof(INPUT)));
    if (sent != 1) throw new InvalidOperationException("SendInput sent " + sent + " of 1 events; GetLastError=" + Marshal.GetLastWin32Error());
  }
  public static void MoveTo(int x, int y) { MoveToAbsolute(x, y); }
  static void SendMouse(uint flags) {
    INPUT inp = new INPUT(); inp.type = 0; inp.mi.dx = 0; inp.mi.dy = 0; inp.mi.flags = flags;
    SendChecked(inp);
  }
  public static void Click(int x, int y, string button, int count) {
    BeginInjection();
    try {
      MoveTo(x, y);
      uint down = button == "right" ? RIGHTDOWN : button == "middle" ? MIDDLEDOWN : LEFTDOWN;
      uint up = button == "right" ? RIGHTUP : button == "middle" ? MIDDLEUP : LEFTUP;
      for (int i = 0; i < count; i++) { SendMouse(down); SendMouse(up); }
    } finally { EndInjection(); }
  }
  public static void MouseDown(int x, int y) {
    BeginInjection();
    try { MoveTo(x, y); SendMouse(LEFTDOWN); } finally { EndInjection(); }
  }
  public static void MouseUp(int x, int y) {
    BeginInjection();
    try { MoveTo(x, y); SendMouse(LEFTUP); } finally { EndInjection(); }
  }
  public static void MoveRelative(int dx, int dy) {
    POINT pt; GetCursorPos(out pt);
    MoveToAbsolute(pt.X + dx, pt.Y + dy);
  }
  public static void Drag(int fromX, int fromY, int toX, int toY) {
    BeginInjection();
    try {
      MoveTo(fromX, fromY);
      SendMouse(LEFTDOWN);
      System.Threading.Thread.Sleep(40);
      for (int i = 1; i <= 10; i++) {
        int x = fromX + (toX - fromX) * i / 10;
        int y = fromY + (toY - fromY) * i / 10;
        MoveTo(x, y);
        // Chromium and other UI frameworks coalesce moves sent in one burst.
        System.Threading.Thread.Sleep(20);
      }
      SendMouse(LEFTUP);
    } finally { EndInjection(); }
  }
  public static void Wheel(int x, int y, int delta) {
    BeginInjection();
    try {
      MoveTo(x, y);
      int remaining = delta;
      while (remaining != 0) {
        int step = Math.Sign(remaining) * Math.Min(120, Math.Abs(remaining));
        INPUT inp = new INPUT(); inp.type = 0; inp.mi.dx = 0; inp.mi.dy = 0; inp.mi.mouseData = (uint)step; inp.mi.flags = WHEEL;
        SendChecked(inp);
        remaining -= step;
        if (remaining != 0) System.Threading.Thread.Sleep(8);
      }
    } finally { EndInjection(); }
  }
  public static void WheelH(int x, int y, int delta) {
    BeginInjection();
    try {
      MoveTo(x, y);
      int remaining = delta;
      while (remaining != 0) {
        int step = Math.Sign(remaining) * Math.Min(120, Math.Abs(remaining));
        INPUT inp = new INPUT(); inp.type = 0; inp.mi.dx = 0; inp.mi.dy = 0; inp.mi.mouseData = (uint)step; inp.mi.flags = WHEEL_H;
        SendChecked(inp);
        remaining -= step;
        if (remaining != 0) System.Threading.Thread.Sleep(8);
      }
    } finally { EndInjection(); }
  }
  // Native input synthesis goes through SendInput (not keybd_event);
  // the injection fence is held across the call so the low-level hooks
  // can tell synthetic input apart from a physical key press.
  public static void Key(byte vk, bool up) {
    BeginInjection();
    try {
      INPUT inp = new INPUT(); inp.type = 1; inp.ki.wVk = vk; inp.ki.wScan = 0; inp.ki.dwFlags = up ? KEYUP : 0;
      SendChecked(inp);
    } finally { EndInjection(); }
  }
  public static void TypeUnicode(string text) {
    BeginInjection();
    try {
      foreach (char c in text) {
        INPUT inp = new INPUT();
        inp.type = 1; inp.ki.wVk = 0; inp.ki.wScan = c; inp.ki.dwFlags = UNICODE;
        SendChecked(inp);
        inp.ki.dwFlags = UNICODE | KEYUP;
        SendChecked(inp);
      }
    } finally { EndInjection(); }
  }
  // SendInput queues Ctrl+V ahead of later clipboard restoration. Flush the
  // foreground UI thread before putting the user's clipboard contents back.
  public static void FlushForegroundInput() {
    IntPtr hWnd = GetForegroundWindow();
    if (hWnd == IntPtr.Zero) throw new Exception("no foreground window for paste synchronization");
    IntPtr result;
    if (SendMessageTimeout(hWnd, 0, IntPtr.Zero, IntPtr.Zero, 0x0003, 5000, out result) == IntPtr.Zero) {
      throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "target UI queue did not flush after paste");
    }
  }
  public static bool ForegroundMatchesTarget(IntPtr hWnd) {
    IntPtr fg = GetForegroundWindow();
    if (fg == IntPtr.Zero) return false;
    if (fg == hWnd) return true;
    IntPtr fgRoot = GetAncestor(fg, 2);
    if (fgRoot == IntPtr.Zero) return false;
    IntPtr tgtRoot = GetAncestor(hWnd, 2);
    if (tgtRoot == IntPtr.Zero) return false;
    if (fgRoot == tgtRoot) return true;
    IntPtr fgOwner = GetAncestor(fg, 3);
    if (fgOwner == tgtRoot) return true;
    IntPtr tgtOwner = GetAncestor(hWnd, 3);
    return tgtOwner == fgRoot;
  }
  public static bool FocusIsUsableOnTarget(IntPtr hWnd) {
    IntPtr focus = GetFocus();
    if (focus == IntPtr.Zero) return false;
    if (!IsWindow(focus) || !IsWindowVisible(focus) || !IsWindowEnabled(focus)) return false;
    if (focus != hWnd) {
      IntPtr root = GetAncestor(focus, 2);
      if (root == IntPtr.Zero || root != hWnd) return false;
    }
    uint tgtPid = 0, focusPid = 0;
    uint tgtThread = GetWindowThreadProcessId(hWnd, out tgtPid);
    uint focusThread = GetWindowThreadProcessId(focus, out focusPid);
    if (tgtThread == 0 || tgtThread != focusThread) return false;
    return tgtPid != 0 && tgtPid == focusPid;
  }
  public static bool Activate(IntPtr hWnd) {
    EnsureTargetInputAllowed(hWnd);
    // GW_ENABLEDPOPUP resolves a modal dialog owned by this window. Activating
    // only its owner can leave the dialog behind and strand keyboard input.
    IntPtr popup = GetWindow(hWnd, 6);
    bool hasPopup = popup != IntPtr.Zero && IsWindowVisible(popup);
    if (hasPopup) hWnd = popup;
    if (GetForegroundWindow() == hWnd && !IsIconic(hWnd)) return true;
    if (!hasPopup && ForegroundMatchesTarget(hWnd) && !IsIconic(hWnd)) return true;
    IntPtr fg = GetForegroundWindow();
    uint fgPid, tgtPid;
    uint fgThread = fg == IntPtr.Zero ? 0 : GetWindowThreadProcessId(fg, out fgPid);
    uint tgtThread = GetWindowThreadProcessId(hWnd, out tgtPid);
    uint cur = GetCurrentThreadId();
    bool a1 = fgThread != 0 && fgThread != cur && AttachThreadInput(cur, fgThread, true);
    bool a2 = tgtThread != 0 && tgtThread != cur && AttachThreadInput(cur, tgtThread, true);
    try {
      if (IsIconic(hWnd)) ShowWindow(hWnd, 9);
      else if (!IsWindowVisible(hWnd)) ShowWindow(hWnd, 5);
      BringWindowToTop(hWnd);
      SetActiveWindow(hWnd);
      if (!FocusIsUsableOnTarget(hWnd)) SetFocus(hWnd);
      SwitchToThisWindow(hWnd, true);
      SetForegroundWindow(hWnd);
      if (ForegroundMatchesTarget(hWnd)) return true;
      SetForegroundWindow(hWnd);
      if (!FocusIsUsableOnTarget(hWnd)) SetFocus(hWnd);
      return ForegroundMatchesTarget(hWnd);
    } finally {
      if (a2) AttachThreadInput(cur, tgtThread, false);
      if (a1) AttachThreadInput(cur, fgThread, false);
    }
  }
  public static IntPtr Foreground() { return GetForegroundWindow(); }
}

// Input monitor, mirroring the native helper: low-level keyboard/mouse
// hooks (src/input/interruption.rs) installed once in a dedicated thread
// with a message pump, plus a SetWinEventHook foreground tracker. Hook
// callbacks record physical input attributed to the foreground window.
// Events raised while SendInput is fenced locally, or marked injected by
// Windows (including input from other helper processes), are dropped so
// synthetic input never looks like the user intervening. A physical Escape
// key-down (VK_ESCAPE, 27) latches a stopped state for the turn.
public static class InputMonitor {
  static readonly object _lock = new object();
  static bool _available;
  static string _hookError = "";
  static bool _physicalEscape;
  static bool _anyPhysical;
  static uint _lastPhysicalTick;
  static readonly Dictionary<string, int> _counts = new Dictionary<string, int>();
  static string _foregroundId = "";
  static WinInput.LowLevelProc _kbdDelegate;
  static WinInput.LowLevelProc _mouseDelegate;
  static WinInput.WinEventProc _winEventDelegate;
  static IntPtr _kbdHook;
  static IntPtr _mouseHook;
  static IntPtr _winEventHook;

  public static void ClearAll() { lock (_lock) { _counts.Clear(); _anyPhysical = false; } }
  public static void ResetTurn() { lock (_lock) { _counts.Clear(); _anyPhysical = false; _physicalEscape = false; } }
  public static bool Available { get { lock (_lock) { return _available; } } }
  public static string HookError { get { lock (_lock) { return _hookError; } } }
  public static bool HasPhysicalEscape() { lock (_lock) { return _physicalEscape; } }
  public static bool HasUserInputForWindow(string id) {
    if (string.IsNullOrEmpty(id)) return false;
    lock (_lock) { int n; return _counts.TryGetValue(id, out n) && n > 0; }
  }
  public static bool AnyUserInput() { lock (_lock) { return _anyPhysical; } }
  public static void ClearWindow(string id) {
    if (string.IsNullOrEmpty(id)) return;
    lock (_lock) { _counts.Remove(id); }
  }
  // input_state: report input since the last check, then clear it.
  public static bool TakeAnyUserInput() {
    lock (_lock) { bool r = _anyPhysical; _anyPhysical = false; _counts.Clear(); return r; }
  }
  public static int GetIdleMs() {
    lock (_lock) { if (_lastPhysicalTick == 0) return -1; return (int)((uint)Environment.TickCount - _lastPhysicalTick); }
  }
  public static uint GetTick() { lock (_lock) { return _lastPhysicalTick; } }

  public static void Install() {
    Thread t = new Thread(Pump);
    t.IsBackground = true;
    t.Start();
    // Give the hook thread a moment to install; Available stays false
    // (monitor unavailable) if neither hook can be installed.
    for (int i = 0; i < 50 && !Available; i++) {
      lock (_lock) { if (_hookError != "") break; }
      Thread.Sleep(20);
    }
    lock (_lock) {
      if (!_available && _hookError == "") _hookError = "failed to receive hook thread readiness: timeout";
    }
  }
  static string ForegroundId() {
    try {
      IntPtr h = WinInput.Foreground();
      if (h == IntPtr.Zero) return "";
      uint pid; WinInput.GetWindowThreadProcessId(h, out pid);
      System.Text.StringBuilder cls = new System.Text.StringBuilder(256);
      WinInput.GetClassNameW(h, cls, 256);
      return pid + ":" + cls.ToString() + ":" + h.ToInt64();
    } catch { return ""; }
  }
  static void Record() {
    lock (_lock) {
      _anyPhysical = true;
      _lastPhysicalTick = (uint)Environment.TickCount;
      string id = _foregroundId;
      if (!string.IsNullOrEmpty(id)) {
        int n; _counts.TryGetValue(id, out n); _counts[id] = n + 1;
      }
    }
  }
  static IntPtr KbdProc(int nCode, IntPtr wParam, IntPtr lParam) {
    if (nCode >= 0 && !WinInput.InInjection()) {
      try {
        WinInput.KBDLLHOOKSTRUCT s = (WinInput.KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(WinInput.KBDLLHOOKSTRUCT));
        // LLKHF_LOWER_IL_INJECTED | LLKHF_INJECTED. Unlike the local fence,
        // these flags also identify SendInput from concurrent helper processes.
        if ((s.flags & 0x12) == 0) {
          int message = wParam.ToInt32();
          // Do not re-latch on a key-up delivered after the turn reset.
          if (s.vkCode == 27 && (message == 0x100 || message == 0x104)) {
            lock (_lock) { _physicalEscape = true; }
          }
          Record();
        }
      } catch {}
    }
    return WinInput.CallNextHookEx(_kbdHook, nCode, wParam, lParam);
  }
  static IntPtr MouseProc(int nCode, IntPtr wParam, IntPtr lParam) {
    if (nCode >= 0 && !WinInput.InInjection()) {
      try {
        WinInput.MSLLHOOKSTRUCT s = (WinInput.MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(WinInput.MSLLHOOKSTRUCT));
        // LLMHF_LOWER_IL_INJECTED | LLMHF_INJECTED.
        if ((s.flags & 0x3) == 0) Record();
      } catch {}
    }
    return WinInput.CallNextHookEx(_mouseHook, nCode, wParam, lParam);
  }
  static void WinEventProc(IntPtr hHook, uint eventType, IntPtr hwnd, int idObject, int idChild, uint threadId, IntPtr eventParam) {
    if (eventType == 0x0008) { // EVENT_SYSTEM_FOREGROUND
      string id = ForegroundId();
      lock (_lock) { _foregroundId = id; }
    }
  }
  static void Pump() {
    try {
      _kbdDelegate = KbdProc;
      _mouseDelegate = MouseProc;
      _winEventDelegate = WinEventProc;
      _kbdHook = WinInput.SetWindowsHookExW(13, _kbdDelegate, IntPtr.Zero, 0); // WH_KEYBOARD_LL
      if (_kbdHook == IntPtr.Zero) { lock (_lock) { _hookError = "failed to install keyboard hook"; } }
      _mouseHook = WinInput.SetWindowsHookExW(14, _mouseDelegate, IntPtr.Zero, 0); // WH_MOUSE_LL
      if (_mouseHook == IntPtr.Zero) { lock (_lock) { if (_hookError == "") _hookError = "failed to install mouse hook"; } }
      if (_kbdHook == IntPtr.Zero || _mouseHook == IntPtr.Zero) {
        lock (_lock) { _available = false; if (_hookError == "") _hookError = "failed to install keyboard hook"; }
        return;
      }
      _winEventHook = WinInput.SetWinEventHook(0x0008, 0x0008, IntPtr.Zero, _winEventDelegate, 0, 0, 0);
      if (_winEventHook == IntPtr.Zero) {
        lock (_lock) { _available = false; _hookError = "SetWinEventHook failed"; }
        return;
      }
      lock (_lock) { _available = true; _foregroundId = ForegroundId(); }
    } catch (Exception ex) {
      lock (_lock) { _available = false; _hookError = ex.Message; }
      return;
    }
    WinInput.MSG msg;
    while (WinInput.GetMessageW(out msg, IntPtr.Zero, 0, 0)) {
      WinInput.TranslateMessage(ref msg);
      WinInput.DispatchMessageW(ref msg);
    }
  }
}

// Each monitor gets its own non-activating, click-through overlay. Rendering
// follows OpenAI's native composition overlay: a small rounded status pill and
// inward-fading animated edges. Kilo uses yellow instead of OpenAI's blue.
// Per-pixel layered bitmaps preserve transparency; the central region is also
// clipped out before the first frame so no full-screen paint can flash white.
public static class KiloOverlay {
  const string ClassName = "KiloComputerUseDisplayOverlay";
  const string StatusText = "Kilo is using your computer";
  const string CancelText = "Esc to cancel";
  const float MaxEdge = 96f, PillHeight = 48f, PillTop = 18f, PillRadius = 8f;
  static readonly Color Accent = Color.FromArgb(242, 201, 76);   // Kilo yellow
  static readonly Color Halo = Color.FromArgb(255, 232, 160);
  static readonly Color Ink = Color.FromArgb(32, 28, 10);
  sealed class OverlayWindow {
    public IntPtr Hwnd;
    public int Left, Top, Width, Height;
    public float Scale;
  }
  delegate IntPtr WndProcDelegate(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
  static readonly WndProcDelegate _wndProc = WndProc;
  static readonly ManualResetEventSlim _ready = new ManualResetEventSlim();
  static readonly ManualResetEventSlim _stop = new ManualResetEventSlim();
  static Thread _thread;
  static bool _registered;
  static volatile bool _showing;
  static volatile string _lastError = "";

  public static bool Showing { get { return _showing; } }
  public static string LastError { get { return _lastError; } }

  // The JSON-lines loop serializes Show and Hide. Only the overlay thread
  // owns the windows. Wait for actual creation before reporting success.
  public static void Show() {
    if (_showing) return;
    Hide();
    _stop.Reset();
    _ready.Reset();
    _lastError = "";
    _thread = new Thread(Run);
    _thread.IsBackground = true;
    _thread.Start();
    if (!_ready.Wait(2500)) {
      _stop.Set();
      throw new TimeoutException("Overlay startup timed out");
    }
    if (!_showing) {
      if (InputMonitor.HasPhysicalEscape()) throw new InvalidOperationException("Stopped by physical Escape");
      throw new InvalidOperationException(_lastError.Length > 0 ? _lastError : "Overlay closed during startup");
    }
  }

  public static void Hide() {
    if (_thread == null) return;
    _stop.Set();
    if (!_thread.Join(1500)) throw new TimeoutException("Overlay shutdown timed out");
    _thread = null;
  }

  internal static void SetFrameRegion(IntPtr hwnd, int w, int h) { SetFrameRegion(hwnd, w, h, 1f); }
  internal static void SetFrameRegion(IntPtr hwnd, int w, int h, float scale) {
    int inset = (int)Math.Ceiling(Math.Min(MaxEdge * scale, Math.Min(w, h) / 2f));
    inset = Math.Max(4, inset);
    if (w <= 2 * inset || h <= 2 * inset) throw new ArgumentException("Display too small for overlay");
    IntPtr outer = WinInput.CreateRectRgn(0, 0, w, h);
    IntPtr hole = WinInput.CreateRectRgn(inset, inset, w - inset, h - inset);
    try {
      if (outer == IntPtr.Zero || hole == IntPtr.Zero ||
          WinInput.CombineRgn(outer, outer, hole, 4) != 3 || // RGN_DIFF -> COMPLEXREGION
          WinInput.SetWindowRgn(hwnd, outer, false) == 0)
        throw new InvalidOperationException("Could not create hollow overlay region");
      outer = IntPtr.Zero; // Windows owns the region after SetWindowRgn succeeds.
    } finally {
      if (hole != IntPtr.Zero) WinInput.DeleteObject(hole);
      if (outer != IntPtr.Zero) WinInput.DeleteObject(outer);
    }
  }

  static GraphicsPath Rounded(RectangleF rect, float radius) {
    GraphicsPath path = new GraphicsPath();
    float diameter = Math.Max(0, radius * 2);
    diameter = Math.Min(diameter, Math.Min(rect.Width, rect.Height));
    if (diameter <= 0) path.AddRectangle(rect);
    else {
      path.AddArc(rect.X, rect.Y, diameter, diameter, 180, 90);
      path.AddArc(rect.Right - diameter, rect.Y, diameter, diameter, 270, 90);
      path.AddArc(rect.Right - diameter, rect.Bottom - diameter, diameter, diameter, 0, 90);
      path.AddArc(rect.X, rect.Bottom - diameter, diameter, diameter, 90, 90);
      path.CloseFigure();
    }
    return path;
  }

  static void FillRounded(Graphics graphics, RectangleF rect, float radius, Color color) {
    using (GraphicsPath path = Rounded(rect, radius))
    using (SolidBrush brush = new SolidBrush(color)) graphics.FillPath(brush, path);
  }

  static GraphicsPath TextPath(string text, FontFamily family, FontStyle style, float scale) {
    GraphicsPath path = new GraphicsPath();
    path.AddString(text, family, (int)style, 16f * scale, PointF.Empty, StringFormat.GenericTypographic);
    return path;
  }

  static float EdgeAlpha(float t) {
    if (t <= 0.18f) return 0.58f + (0.36f - 0.58f) * (t / 0.18f);
    if (t <= 0.58f) return 0.36f + (0.12f - 0.36f) * ((t - 0.18f) / 0.40f);
    if (t <= 0.85f) return 0.12f * (1f - (t - 0.58f) / 0.27f);
    return 0f;
  }

  static void DrawEdge(Graphics graphics, RectangleF rect, bool vertical, bool reverse, float opacity) {
    float length = vertical ? rect.Height : rect.Width;
    if (length <= 0) return;
    // GDI+ alpha gradients interpolate through black at their transparent
    // end, leaving a visible rectangular outline. Explicit solid strips
    // blend every step directly over the existing desktop pixels instead.
    using (SolidBrush brush = new SolidBrush(Accent)) {
      for (int i = 0; i < (int)Math.Ceiling(length); i++) {
        float t = (i + 0.5f) / length;
        if (reverse) t = 1f - t;
        int alpha = (int)Math.Round(255f * EdgeAlpha(t) * opacity);
        if (alpha <= 0) continue;
        brush.Color = Color.FromArgb(alpha, Accent);
        float size = Math.Min(1f, length - i);
        if (vertical) graphics.FillRectangle(brush, rect.X, rect.Y + i, rect.Width, size);
        else graphics.FillRectangle(brush, rect.X + i, rect.Y, size, rect.Height);
      }
    }
  }

  static void DrawPill(Graphics graphics, int width, uint elapsed, float scale) {
    // The native DirectWrite layout uses weight 400 for the status and 600
    // for the cancel action; Segoe UI Semibold matches that second weight.
    using (FontFamily statusFamily = new FontFamily("Segoe UI"))
    using (FontFamily cancelFamily = new FontFamily("Segoe UI Semibold"))
    using (GraphicsPath status = TextPath(StatusText, statusFamily, FontStyle.Regular, scale))
    using (GraphicsPath cancel = TextPath(CancelText, cancelFamily, FontStyle.Regular, scale)) {
      RectangleF statusBounds = status.GetBounds();
      RectangleF cancelBounds = cancel.GetBounds();
      float statusWidth = (float)Math.Ceiling(statusBounds.Width);
      float cancelWidth = (float)Math.Ceiling(cancelBounds.Width);
      float pillWidth = statusWidth + cancelWidth + 60f * scale;
      float pillHeight = PillHeight * scale;
      float x = (width - pillWidth) / 2f, y = PillTop * scale;
      RectangleF pill = new RectangleF(x, y, pillWidth, pillHeight);

      // The native pill has an 18px soft accent-colored halo. Concentric
      // antialiased rounds approximate that blur without a native GPU effect.
      int blur = Math.Max(1, (int)Math.Ceiling(18f * scale));
      for (int i = blur; i >= 1; i--) {
        float expand = i;
        int alpha = Math.Max(1, (int)Math.Round(20f * (1f - i / (float)(blur + 1))));
        FillRounded(graphics, new RectangleF(x - expand, y - expand, pillWidth + 2 * expand, pillHeight + 2 * expand),
          PillRadius * scale + expand, Color.FromArgb(alpha, Halo));
      }
      FillRounded(graphics, pill, PillRadius * scale, Accent);

      float statusX = x + 16f * scale - statusBounds.Left;
      float statusY = y + (pillHeight - statusBounds.Height) / 2f - statusBounds.Top;
      using (Matrix transform = new Matrix()) { transform.Translate(statusX, statusY); status.Transform(transform); }
      float separatorX = x + 16f * scale + statusWidth + 12f * scale;
      float separatorHeight = 20f * scale;
      using (SolidBrush separator = new SolidBrush(Color.FromArgb(204, Ink)))
        graphics.FillRectangle(separator, separatorX, y + (pillHeight - separatorHeight) / 2f, 4f * scale, separatorHeight);

      using (SolidBrush baseText = new SolidBrush(Color.FromArgb(223, Ink))) graphics.FillPath(baseText, status);
      // A two-second transparent/opaque/transparent band sweeps the status
      // text, matching the native shimmer gradient's 0/.4/.6/1 stops.
      float progress = (elapsed % 2000) / 2000f;
      float bandWidth = Math.Max(1f, statusWidth);
      float bandX = x + 16f * scale - bandWidth + progress * (statusWidth + 2f * bandWidth);
      RectangleF band = new RectangleF(bandX, y, bandWidth, pillHeight);
      using (LinearGradientBrush shimmer = new LinearGradientBrush(band, Color.Transparent, Color.Transparent, LinearGradientMode.Horizontal)) {
        shimmer.InterpolationColors = new ColorBlend {
          Positions = new float[] { 0f, 0.4f, 0.6f, 1f },
          Colors = new Color[] { Color.FromArgb(0, Ink), Color.FromArgb(255, Ink), Color.FromArgb(255, Ink), Color.FromArgb(0, Ink) }
        };
        graphics.SetClip(status);
        graphics.FillRectangle(shimmer, band);
        graphics.ResetClip();
      }

      float cancelX = separatorX + 4f * scale + 12f * scale - cancelBounds.Left;
      float cancelY = y + (pillHeight - cancelBounds.Height) / 2f - cancelBounds.Top;
      using (Matrix transform = new Matrix()) { transform.Translate(cancelX, cancelY); cancel.Transform(transform); }
      using (SolidBrush cancelBrush = new SolidBrush(Ink)) graphics.FillPath(cancelBrush, cancel);
    }
  }

  internal static void DrawContent(Graphics graphics, int w, int h, uint elapsed, float scale) {
    graphics.SmoothingMode = SmoothingMode.AntiAlias;
    graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
    // Three-second breathe: 88% -> 100% -> 88% thickness and 76% -> 100%
    // -> 76% opacity, with the native edge-gradient stops intact.
    float phase = (elapsed % 3000) / 3000f;
    float wave = 0.5f - 0.5f * (float)Math.Cos(phase * 2.0 * Math.PI);
    float thickness = Math.Min(MaxEdge * scale * (0.88f + 0.12f * wave), Math.Min(w, h) / 2f);
    float opacity = 0.76f + 0.24f * wave;
    DrawEdge(graphics, new RectangleF(0, 0, w, thickness), true, false, opacity);
    DrawEdge(graphics, new RectangleF(0, h - thickness, w, thickness), true, true, opacity);
    DrawEdge(graphics, new RectangleF(0, 0, thickness, h), false, false, opacity);
    DrawEdge(graphics, new RectangleF(w - thickness, 0, thickness, h), false, true, opacity);
    DrawPill(graphics, w, elapsed, scale);
  }

  static float WindowScale(IntPtr hwnd) {
    try {
      uint dpi = WinInput.GetDpiForWindow(hwnd);
      if (dpi != 0) return Math.Max(0.5f, dpi / 96f);
    } catch (EntryPointNotFoundException) {}
    return 1f;
  }

  internal static IntPtr BitmapToDib(Bitmap bitmap, IntPtr hdc, out IntPtr bits) {
    BitmapData data = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height),
      ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
    try {
      WinInput.BITMAPINFOHEADER info = new WinInput.BITMAPINFOHEADER {
        Size = 40, Width = bitmap.Width, Height = -bitmap.Height,
        Planes = 1, BitCount = 32, Compression = 0
      };
      IntPtr dib = WinInput.CreateDIBSection(hdc, ref info, 0, out bits, IntPtr.Zero, 0);
      if (dib == IntPtr.Zero || bits == IntPtr.Zero) {
        if (dib != IntPtr.Zero) WinInput.DeleteObject(dib);
        throw new System.ComponentModel.Win32Exception();
      }
      int bytes = bitmap.Width * 4;
      for (int y = 0; y < bitmap.Height; y++)
        WinInput.CopyMemory(IntPtr.Add(bits, y * bytes), IntPtr.Add(data.Scan0, y * data.Stride), (uint)bytes);
      return dib;
    } finally { bitmap.UnlockBits(data); }
  }

  static void Render(OverlayWindow window, uint elapsed) {
    using (Bitmap bitmap = new Bitmap(window.Width, window.Height, PixelFormat.Format32bppPArgb))
    using (Graphics graphics = Graphics.FromImage(bitmap)) {
      DrawContent(graphics, window.Width, window.Height, elapsed, window.Scale);
      IntPtr screen = WinInput.GetDC(IntPtr.Zero);
      IntPtr dc = IntPtr.Zero, hBitmap = IntPtr.Zero, previous = IntPtr.Zero;
      try {
        if (screen == IntPtr.Zero) throw new InvalidOperationException("Screen DC unavailable");
        dc = WinInput.CreateCompatibleDC(screen);
        if (dc == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        IntPtr bits;
        hBitmap = BitmapToDib(bitmap, screen, out bits);
        if (hBitmap == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        previous = WinInput.SelectObject(dc, hBitmap);
        WinInput.POINT destination = new WinInput.POINT { X = window.Left, Y = window.Top };
        WinInput.POINT source = new WinInput.POINT { X = 0, Y = 0 };
        WinInput.SIZE size = new WinInput.SIZE { cx = window.Width, cy = window.Height };
        WinInput.BLENDFUNCTION blend = new WinInput.BLENDFUNCTION { BlendOp = 0, SourceConstantAlpha = 255, AlphaFormat = 1 };
        if (!WinInput.UpdateLayeredWindow(window.Hwnd, screen, ref destination, ref size, dc, ref source, 0, ref blend, 2))
          throw new System.ComponentModel.Win32Exception();
      } finally {
        if (previous != IntPtr.Zero) WinInput.SelectObject(dc, previous);
        if (hBitmap != IntPtr.Zero) WinInput.DeleteObject(hBitmap);
        if (dc != IntPtr.Zero) WinInput.DeleteDC(dc);
        if (screen != IntPtr.Zero) WinInput.ReleaseDC(IntPtr.Zero, screen);
      }
    }
  }

  static IntPtr WndProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam) {
    if (msg == 0x0014) return new IntPtr(1); // WM_ERASEBKGND
    if (msg == 0x000F) { WinInput.ValidateRect(hwnd, IntPtr.Zero); return IntPtr.Zero; } // WM_PAINT
    if (msg == 0x0010) { _stop.Set(); return IntPtr.Zero; } // WM_CLOSE
    return WinInput.DefWindowProcW(hwnd, msg, wParam, lParam);
  }

  static void Run() {
    List<OverlayWindow> windows = new List<OverlayWindow>();
    try {
      // Use physical monitor coordinates on this thread only.
      try { WinInput.SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) {}
      IntPtr inst = WinInput.GetModuleHandleW(null);
      if (!_registered) {
        WinInput.WNDCLASSEXW wc = new WinInput.WNDCLASSEXW();
        wc.cbSize = (uint)Marshal.SizeOf(typeof(WinInput.WNDCLASSEXW));
        wc.lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_wndProc);
        wc.hInstance = inst;
        wc.lpszClassName = ClassName;
        if (WinInput.RegisterClassExW(ref wc) == 0) throw new System.ComponentModel.Win32Exception();
        _registered = true;
      }
      List<WinInput.RECT> monitors = new List<WinInput.RECT>();
      WinInput.MonitorEnumProc collect = delegate(IntPtr monitor, IntPtr dc, ref WinInput.RECT rect, IntPtr data) {
        monitors.Add(rect);
        return true;
      };
      if (!WinInput.EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, collect, IntPtr.Zero) || monitors.Count == 0)
        throw new InvalidOperationException("No displays found for overlay");

      foreach (WinInput.RECT rect in monitors) {
        int w = rect.Right - rect.Left, h = rect.Bottom - rect.Top;
        // WS_EX_LAYERED | TRANSPARENT | NOACTIVATE | TOOLWINDOW | TOPMOST, WS_POPUP
        IntPtr hwnd = WinInput.CreateWindowExW(0x80000 | 0x20 | 0x08000000 | 0x80 | 0x08, ClassName, "",
          unchecked((int)0x80000000), rect.Left, rect.Top, w, h, IntPtr.Zero, IntPtr.Zero, inst, IntPtr.Zero);
        if (hwnd == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        OverlayWindow window = new OverlayWindow { Hwnd = hwnd, Left = rect.Left, Top = rect.Top, Width = w, Height = h, Scale = WindowScale(hwnd) };
        windows.Add(window);
        SetFrameRegion(hwnd, w, h, window.Scale);
        WinInput.SetWindowDisplayAffinity(hwnd, 0x11); // WDA_EXCLUDEFROMCAPTURE, best effort
        Render(window, 0);
      }
      foreach (OverlayWindow window in windows) {
        if (_stop.IsSet || InputMonitor.HasPhysicalEscape()) return;
        // HWND_TOPMOST, SWP_NOMOVE | NOSIZE | NOACTIVATE | SHOWWINDOW
        if (!WinInput.SetWindowPos(window.Hwnd, new IntPtr(-1), 0, 0, 0, 0, 0x53))
          throw new System.ComponentModel.Win32Exception();
      }
      _showing = true;
      _ready.Set();
      uint started = (uint)Environment.TickCount;
      WinInput.MSG msg;
      while (!_stop.IsSet && !InputMonitor.HasPhysicalEscape()) {
        while (!_stop.IsSet && WinInput.PeekMessageW(out msg, IntPtr.Zero, 0, 0, 1)) {
          WinInput.TranslateMessage(ref msg);
          WinInput.DispatchMessageW(ref msg);
        }
        if (_stop.IsSet || InputMonitor.HasPhysicalEscape()) break;
        uint elapsed = (uint)Environment.TickCount - started;
        foreach (OverlayWindow window in windows) Render(window, elapsed);
        _stop.Wait(33);
      }
    } catch (Exception ex) {
      _lastError = ex.Message;
    } finally {
      foreach (OverlayWindow window in windows) WinInput.DestroyWindow(window.Hwnd);
      _showing = false;
      _ready.Set();
    }
  }
}
'@
  Add-Type -TypeDefinition $cs -Language CSharp -ReferencedAssemblies System.Drawing

  # Persistent process: install the low-level input hooks ONCE. They live
  # for the lifetime of the helper (as in the native helper), so user-input
  # detection and physical-Escape latching survive across tool calls with
  # no per-call polling.
  [InputMonitor]::Install()
  if ($ParentPid -gt 0) { $script:ParentPid = $ParentPid }

  $root = [System.Windows.Automation.AutomationElement]::RootElement

  # Native key-alias table, extracted from codex-computer-use.exe: the
  # uppercase token list maps every accepted key name to a Windows VK.
  $script:VkMap = @{
    "a"=0x41; "b"=0x42; "c"=0x43; "d"=0x44; "e"=0x45; "f"=0x46; "g"=0x47; "h"=0x48; "i"=0x49; "j"=0x4A;
    "k"=0x4B; "l"=0x4C; "m"=0x4D; "n"=0x4E; "o"=0x4F; "p"=0x50; "q"=0x51; "r"=0x52; "s"=0x53; "t"=0x54;
    "u"=0x55; "v"=0x56; "w"=0x57; "x"=0x58; "y"=0x59; "z"=0x5A;
    "0"=0x30; "1"=0x31; "2"=0x32; "3"=0x33; "4"=0x34; "5"=0x35; "6"=0x36; "7"=0x37; "8"=0x38; "9"=0x39;
    "f1"=0x70; "f2"=0x71; "f3"=0x72; "f4"=0x73; "f5"=0x74; "f6"=0x75; "f7"=0x76; "f8"=0x77;
    "f9"=0x78; "f10"=0x79; "f11"=0x7A; "f12"=0x7B; "f13"=0x7C; "f14"=0x7D; "f15"=0x7E; "f16"=0x7F;
    "f17"=0x80; "f18"=0x81; "f19"=0x82; "f20"=0x83;
    "control"=0x11; "ctrl"=0x11; "control_l"=0xA2; "ctrl_l"=0xA2; "control_r"=0xA3; "ctrl_r"=0xA3;
    "shift"=0x10; "shift_l"=0xA0; "shift_r"=0xA1;
    "alt"=0x12; "option"=0x12; "alt_l"=0xA4; "option_l"=0xA4; "alt_r"=0xA5; "option_r"=0xA5;
    "win"=0x5B; "windows"=0x5B; "meta"=0x5B; "command"=0x5B; "cmd"=0x5B; "super"=0x5B; "os"=0x5B;
    "win_l"=0x5B; "windows_l"=0x5B; "meta_l"=0x5B; "command_l"=0x5B; "cmd_l"=0x5B; "super_l"=0x5B; "os_l"=0x5B;
    "win_r"=0x5C; "windows_r"=0x5C; "meta_r"=0x5C; "command_r"=0x5C; "cmd_r"=0x5C; "super_r"=0x5C; "os_r"=0x5C;
    "enter"=0x0D; "ret"=0x0D; "return"=0x0D; "linefeed"=0x0D; "kp_enter"=0x0D; "numpad_enter"=0x0D;
    "numpadent"=0x0D; "num_enter"=0x0D; "nument"=0x0D;
    "tab"=0x09; "clear"=0x0C; "space"=0x20; "esc"=0x1B; "escape"=0x1B; "backspace"=0x08;
    "delete"=0x2E; "del"=0x2E; "insert"=0x2D; "home"=0x24; "begin"=0x24; "end"=0x23;
    "prior"=0x21; "pageup"=0x21; "page_up"=0x21; "next"=0x22; "pagedown"=0x22; "page_down"=0x22;
    "up"=0x26; "arrowup"=0x26; "down"=0x28; "arrowdown"=0x28; "left"=0x25; "arrowleft"=0x25;
    "right"=0x27; "arrowright"=0x27;
    "menu"=0x12; "help"=0x2F; "select"=0x29; "print"=0x2A; "sys_req"=0x2C; "execute"=0x2B;
    "cancel"=0x03; "break"=0x13; "pause"=0x13; "mode_switch"=0x15; "script_switch"=0x16;
    "scroll_lock"=0x91; "num_lock"=0x90; "caps_lock"=0x14; "shift_lock"=0xA0;
    "kp_delete"=0x2E; "numpad_delete"=0x2E; "numpaddelet"=0x2E; "num_delete"=0x2E; "numdelet"=0x2E;
    "plus"=0xBB; "equal"=0xBB; "equals"=0xBB;
    "minus"=0xBD; "hyphen"=0xBD; "underscore"=0xBD;
    "comma"=0xBC; "less"=0xBC;
    "period"=0xBE; "dot"=0xBE; "full_stop"=0xBE; "greater"=0xBE;
    "slash"=0xBF; "forward_slash"=0xBF; "question"=0xBF;
    "semicolon"=0xBA; "colon"=0xBA;
    "apostrophe"=0xDE; "quote"=0xDE; "single_quote"=0xDE; "double_quote"=0xDE;
    "grave"=0xC0; "backtick"=0xC0; "tilde"=0xC0;
    "left_bracket"=0xDB; "bracket_left"=0xDB; "open_bracket"=0xDB; "bracketleft"=0xDB;
    "left_brace"=0xDB; "brace_left"=0xDB; "open_brace"=0xDB; "braceleft"=0xDB; "left_curly_bracket"=0xDB;
    "right_bracket"=0xDD; "bracket_right"=0xDD; "close_bracket"=0xDD; "bracketright"=0xDD;
    "right_brace"=0xDD; "brace_right"=0xDD; "close_brace"=0xDD; "braceright"=0xDD; "right_curly_bracket"=0xDD;
    "backslash"=0xDC; "back_slash"=0xDC; "bar"=0xDC; "pipe"=0xDC;
    "kp_equal"=0xBB; "numpad_equal"=0xBB; "numpadequal"=0xBB; "num_equal"=0xBB; "numequal"=0xBB;
    "kp_multiply"=0x6A; "kp_star"=0x6A; "numpad_multiply"=0x6A; "numpadmultiply"=0x6A; "numpad_star"=0x6A;
    "numpadstar"=0x6A; "num_multiply"=0x6A; "nummultiply"=0x6A;
    "kp_add"=0x6B; "kp_plus"=0x6B; "numpad_add"=0x6B; "numpadadd"=0x6B; "numpad_plus"=0x6B; "numpadplus"=0x6B;
    "num_add"=0x6B; "numadd"=0x6B;
    "kp_subtract"=0x6D; "kp_minus"=0x6D; "numpad_subtract"=0x6D; "numpadsubtract"=0x6D; "numpad_minus"=0x6D;
    "numpadminus"=0x6D; "num_subtract"=0x6D; "numsubtract"=0x6D;
    "kp_decimal"=0x6E; "kp_period"=0x6E; "kp_dot"=0x6E; "numpad_decimal"=0x6E; "numpaddecimal"=0x6E;
    "numpad_period"=0x6E; "numpadperiod"=0x6E; "numpad_dot"=0x6E; "numpaddot"=0x6E;
    "kp_divide"=0x6F; "kp_slash"=0x6F; "numpad_divide"=0x6F; "numpaddivid"=0x6F; "numpad_slash"=0x6F;
    "numpadslash"=0x6F; "num_divide"=0x6F; "numdivide"=0x6F;
    "kp_0"=0x60; "kp_1"=0x61; "kp_2"=0x62; "kp_3"=0x63; "kp_4"=0x64; "kp_5"=0x65; "kp_6"=0x66;
    "kp_7"=0x67; "kp_8"=0x68; "kp_9"=0x69;
    "numpad_0"=0x60; "numpad_1"=0x61; "numpad_2"=0x62; "numpad_3"=0x63; "numpad_4"=0x64; "numpad_5"=0x65;
    "numpad_6"=0x66; "numpad_7"=0x67; "numpad_8"=0x68; "numpad_9"=0x69;
    "num_0"=0x60; "num_1"=0x61; "num_2"=0x62; "num_3"=0x63; "num_4"=0x64; "num_5"=0x65; "num_6"=0x66;
    "num_7"=0x67; "num_8"=0x68; "num_9"=0x69
  }

  function Get-KeyVk($name) {
    if ($null -eq $name) { throw "key is required" }
    $k = ([string]$name).Trim().ToLowerInvariant()
    if ($k -eq "") { throw "key is required" }
    if ($script:VkMap.ContainsKey($k)) { return [int]$script:VkMap[$k] }
    throw "unsupported key: $name"
  }
  function Get-ChordVks($key) {
    if ($null -eq $key) { throw "key is required" }
    $s = [string]$key
    if ($s.Trim() -eq "") { throw "key is required" }
    $vks = @()
    foreach ($part in ($s -split '\+')) {
      $name = $part.Trim()
      if ($name -eq "") { continue }
      $vks += Get-KeyVk $name
    }
    if ($vks.Count -eq 0) { throw "key is required" }
    return $vks
  }
  function Get-MouseButton($b) {
    if ($null -eq $b -or "$b".Trim() -eq "") { return "left" }
    switch ("$b".Trim().ToLowerInvariant()) {
      "l" { return "left" }
      "left" { return "left" }
      "r" { return "right" }
      "right" { return "right" }
      "m" { return "middle" }
      "middle" { return "middle" }
      default { throw "unsupported mouse_button: $b" }
    }
  }
  function Get-ClickCount($c) {
    if ($null -eq $c) { return 1 }
    $v = 0
    if (-not [int]::TryParse([string]$c, [ref]$v)) { throw "click_count must be >= 1" }
    if ($v -lt 1) { throw "click_count must be >= 1" }
    return $v
  }
  function Get-ScrollDirection($d) {
    if ($null -eq $d) { throw "unsupported scroll direction: " }
    switch ("$d".Trim().ToLowerInvariant()) {
      "up" { return "up" }
      "u" { return "up" }
      "down" { return "down" }
      "d" { return "down" }
      "left" { return "left" }
      "l" { return "left" }
      "right" { return "right" }
      "r" { return "right" }
      default { throw "unsupported scroll direction: $d" }
    }
  }
  function Get-ScrollPages($p) {
    if ($null -eq $p) { return 1.0 }
    $v = 0.0
    try { $v = [double]$p } catch { throw "pages must be a finite number > 0" }
    if ([double]::IsNaN($v) -or [double]::IsInfinity($v) -or $v -le 0) { throw "pages must be a finite number > 0" }
    return $v
  }

  function Get-TopWindows {
    $all = $root.FindAll([System.Windows.Automation.TreeScope]::Children,
      [System.Windows.Automation.Condition]::TrueCondition)
    $out = @()
    foreach ($w in $all) {
      try { if ($w.Current.ClassName -eq 'KiloComputerUseDisplayOverlay') { continue } } catch {}
      $out += $w
    }
    return $out
  }
  function Get-WindowById($id) {
    # Public ids are "pid:class:hwnd". Accept legacy pid:class and bare pid
    # identifiers for compatibility, but never confuse same-process windows.
    if ([string]::IsNullOrWhiteSpace("$id")) { throw "window id is required" }
    $text = "$id"
    $targetPid = 0
    $targetClass = $null
    $targetHwnd = [IntPtr]::Zero
    if ($text -match '^(\d+):(.*):(\d+)$') {
      $targetPid = [int]$Matches[1]
      $targetClass = $Matches[2]
      $targetHwnd = [IntPtr][int64]$Matches[3]
    } else {
      $parts = $text -split ':', 2
      if (-not [int]::TryParse($parts[0], [ref]$targetPid)) { return $null }
      if ($parts.Count -gt 1) { $targetClass = $parts[1] }
    }
    foreach ($w in (Get-TopWindows)) {
      if ($w.Current.ProcessId -ne $targetPid) { continue }
      if ($targetClass -and $w.Current.ClassName -ne $targetClass) { continue }
      if ($targetHwnd -ne [IntPtr]::Zero -and (Get-WindowHwnd $w) -ne $targetHwnd) { continue }
      return $w
    }
    return $null
  }
  function Window-Id($w) { return "$($w.Current.ProcessId):$($w.Current.ClassName):$($w.Current.NativeWindowHandle)" }
  function Get-WindowByName($name) {
    foreach ($w in (Get-TopWindows)) {
      if ($w.Current.Name -eq $name) { return $w }
    }
    return $null
  }
  function Get-WindowHwnd($window) {
    if (-not $window) { return [IntPtr]::Zero }
    try {
      $h = $window.Current.NativeWindowHandle
      if (-not $h -or $h -eq 0) { return [IntPtr]::Zero }
      return [IntPtr]$h
    } catch { return [IntPtr]::Zero }
  }
  function Get-LiveBounds($hwnd) {
    $r = [WinInput]::WindowRectOrThrow($hwnd)
    return @{ x = [int]$r.Left; y = [int]$r.Top; width = [int]($r.Right - $r.Left); height = [int]($r.Bottom - $r.Top) }
  }
  function Test-BoundsEqual($a, $b) {
    if (-not $a -or -not $b) { return $false }
    return ([int]$a.x -eq [int]$b.x -and [int]$a.y -eq [int]$b.y -and
            [int]$a.width -eq [int]$b.width -and [int]$a.height -eq [int]$b.height)
  }
  function Assert-UsableWindow($window) {
    $hwnd = Get-WindowHwnd $window
    if ($hwnd -eq [IntPtr]::Zero -or -not [WinInput]::IsWindow($hwnd)) { throw "window is not a usable app window" }
    if ([WinInput]::IsIconic($hwnd)) {
      throw "window is minimized; call activate_window, refresh with get_window, then retry get_window_state"
    }
    if (-not [WinInput]::IsWindowVisible($hwnd)) { throw "window has invalid bounds or is not visible" }
    $b = Get-LiveBounds $hwnd
    if ($b.width -le 0 -or $b.height -le 0) { throw "window has invalid bounds or is not visible" }
    return $b
  }
  function Assert-CapturedWindow($windowId, $window) {
    $id = "$windowId"
    if (-not $script:Captured.ContainsKey($id)) { throw "call get_window_state before using this window" }
    $cap = $script:Captured[$id]
    $hwnd = Get-WindowHwnd $window
    if ($hwnd -eq [IntPtr]::Zero -or -not [WinInput]::IsWindow($cap.hwnd) -or $cap.hwnd -ne $hwnd) {
      throw "window changed; call get_window_state before using this window"
    }
    if ([WinInput]::IsIconic($hwnd)) {
      throw "window is minimized; call activate_window, refresh with get_window, then retry get_window_state"
    }
    $live = Get-LiveBounds $hwnd
    if (-not (Test-BoundsEqual $cap.bounds $live)) {
      throw "window bounds changed; call get_window_state before using this window"
    }
    return $cap
  }
  function Get-CapturedWindow($windowId) {
    if ([string]::IsNullOrWhiteSpace("$windowId")) { throw "window id is required" }
    $window = Get-WindowById $windowId
    if (-not $window) { throw "window changed; call get_window_state before using this window" }
    # list_windows accepts legacy short ids, while observations are cached
    # under the canonical pid:class:hwnd id. Resolve before cache lookup.
    $id = Window-Id $window
    $null = Assert-CapturedWindow $id $window
    return $window
  }
  function Assert-CoordinateTarget($p, $allowOutsideWindow = $false) {
    if (-not $p.window_id) { return }
    $window = Get-WindowById $p.window_id
    if (-not $window) { throw "window id no longer resolves to the requested coordinate input target" }
    $id = Window-Id $window
    $hwnd = Get-WindowHwnd $window
    if ($hwnd -eq [IntPtr]::Zero -or -not [WinInput]::IsWindow($hwnd)) {
      throw "window id no longer resolves to the requested coordinate input target"
    }
    if (-not $script:Captured.ContainsKey($id)) { throw "call get_window_state before using this window" }
    $cap = $script:Captured[$id]
    if ($cap.hwnd -ne $hwnd) { throw "window changed before coordinate input" }
    if ([WinInput]::IsIconic($hwnd)) { throw "read restored window bounds before coordinate input" }
    $live = Get-LiveBounds $hwnd
    if (-not (Test-BoundsEqual $cap.bounds $live)) { throw "window bounds changed before coordinate input" }
    $rx = [int]$p.x - $live.x
    $ry = [int]$p.y - $live.y
    if (-not $allowOutsideWindow -and
        ($rx -lt 0 -or $ry -lt 0 -or $rx -ge $live.width -or $ry -ge $live.height)) {
      throw "point ($rx, $ry) is outside window bounds { originX: 0, originY: 0, width: $($live.width), height: $($live.height) }"
    }
    $over = [WinInput]::RootWindowAt([int]$p.x, [int]$p.y)
    $target = [WinInput]::NormalizedRoot($hwnd)
    if ($over -ne $target) {
      throw "point ($([int]$p.x), $([int]$p.y)) is over $($over.ToInt64()), not target window $($target.ToInt64()); activate the target or take a fresh screenshot before retrying"
    }
  }
  function Prepare-CoordinateInput($p) {
    if (-not $p.window_id) { return $null }
    $window = Get-WindowById $p.window_id
    if (-not $window) { throw "window id no longer resolves to the requested coordinate input target" }
    Activate-Window $window
    Start-Sleep -Milliseconds 25
    Assert-CoordinateTarget $p
    return $window
  }
  function Get-ElementCenter($el, $index) {
    $r = $el.Current.BoundingRectangle
    if ([double]::IsInfinity($r.Width) -or [double]::IsInfinity($r.Height) -or
        [double]::IsInfinity($r.X) -or [double]::IsInfinity($r.Y) -or
        [double]::IsNaN($r.Width) -or [double]::IsNaN($r.Height) -or
        [double]::IsNaN($r.X) -or [double]::IsNaN($r.Y) -or
        $r.Width -le 0 -or $r.Height -le 0) {
      throw "element $index has no cached bounds"
    }
    return @{ x = [int]($r.X + $r.Width / 2); y = [int]($r.Y + $r.Height / 2) }
  }
  function Test-ForegroundWindowTarget($hwnd) {
    # Owned dialogs must not count as their owner. Menus and in-window editors
    # normally share the owner's Win32 foreground root and need no reactivation.
    $fg = [WinInput]::Foreground()
    if ($fg -eq $hwnd) { return $true }
    if ($fg -eq [IntPtr]::Zero) { return $false }
    $fgRoot = [WinInput]::GetAncestor($fg, 2)
    return $fgRoot -ne [IntPtr]::Zero -and $fgRoot -eq [WinInput]::GetAncestor($hwnd, 2)
  }
  function Invoke-ElementClick($window, $index, $button, $count) {
    $el = Get-ElementAt $window $index
    # A click must have normal mouse semantics for every control type. UIA
    # InvokePattern can trigger a different default action (for example open
    # instead of select), and SetFocus can change a XAML window's geometry.
    # Avoid activating an already-foreground owner: doing so can dismiss its
    # popup before the click. Owned popups may extend outside the owner bounds.
    $hwnd = Get-WindowHwnd $window
    if (-not (Test-ForegroundWindowTarget $hwnd)) {
      Activate-Window $window
      Start-Sleep -Milliseconds 25
    }
    $c = Get-ElementCenter $el $index
    Assert-CoordinateTarget @{ window_id = (Window-Id $window); x = $c.x; y = $c.y } $true
    [WinInput]::Click($c.x, $c.y, $button, $count)
    return @{ method = "coordinate"; element_index = $index; x = $c.x; y = $c.y; cursor = [WinInput]::CursorPos() }
  }
  function Get-ElementAt($window, $index) {
    $id = Window-Id $window
    $all = $null
    if ($script:Captured.ContainsKey($id)) {
      $cap = $script:Captured[$id]
      if ($cap.ContainsKey("elements")) { $all = $cap.elements }
    }
    if ($null -eq $all) {
      $all = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    }
    if ($index -lt 0 -or $index -ge $all.Count) { throw "element_index $index out of range (window has $($all.Count) descendants)" }
    return $all[$index]
  }
  function Save-Screenshot($path) {
    # Capture the VIRTUAL screen (union of all monitors) as one combined
    # desktop screenshot. Origin may be negative on multi-display setups;
    # callers convert screenshot-relative points by adding originX/originY.
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    if ($vs.Width -le 0 -or $vs.Height -le 0) { throw "virtual screen size is invalid" }
    $bmp = New-Object System.Drawing.Bitmap($vs.Width, $vs.Height)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $gfx.CopyFromScreen($vs.Location, [System.Drawing.Point]::Empty, $vs.Size,
      [System.Drawing.CopyPixelOperation]::SourceCopy)
    $gfx.Dispose()
    $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return @{ width = $vs.Width; height = $vs.Height; originX = $vs.X; originY = $vs.Y }
  }
  function Save-WindowScreenshot($path, $bounds) {
    # Bounded screenshot: crop only the target window's Win32 bounding
    # rectangle. The origin is the window's top-left in virtual-screen
    # pixels and matches the bounds validated by Get-LiveBounds.
    if (-not $bounds -or $bounds.width -le 0 -or $bounds.height -le 0) { return $null }
    $bmp = New-Object System.Drawing.Bitmap([int]$bounds.width, [int]$bounds.height)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $src = New-Object System.Drawing.Point([int]$bounds.x, [int]$bounds.y)
    $sz = New-Object System.Drawing.Size([int]$bounds.width, [int]$bounds.height)
    $gfx.CopyFromScreen($src, [System.Drawing.Point]::Empty, $sz,
      [System.Drawing.CopyPixelOperation]::SourceCopy)
    $gfx.Dispose()
    $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return @{ width = [int]$bounds.width; height = [int]$bounds.height; originX = [int]$bounds.x; originY = [int]$bounds.y }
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
    if ($h -and $h -ne 0) {
      $wasForeground = [WinInput]::ForegroundMatchesTarget([IntPtr]$h)
      $ok = [WinInput]::Activate([IntPtr]$h)
      if (-not $ok) {
        throw "WINDOWS_ACTIVATION_FAILED: target window $([IntPtr]$h) did not become foreground"
      }
      if (-not $wasForeground) {
        Start-Sleep -Milliseconds 120
        if (-not [WinInput]::ForegroundMatchesTarget([IntPtr]$h)) {
          throw "WINDOWS_ACTIVATION_FAILED: target window $([IntPtr]$h) did not remain foreground"
        }
      }
    }
  }
  function Activate-ById($window_id) {
    $window = Get-WindowById $window_id
    if (-not $window) { throw "window not found (window_id=$window_id) - refresh state first" }
    Activate-Window $window
    return $window
  }
  # Guard before any input action, mirroring the native helper: if the
  # hook monitor is unavailable the action cannot proceed; a latched
  # physical Escape stops the turn with the native message; physical
  # input attributed to the target window (per-window hook counts) blocks
  # until the model re-observes with get_window_state.
  function Guard-Input($windowId) {
    if (-not [InputMonitor]::Available) {
      $hookErr = [InputMonitor]::HookError
      if ($hookErr) { throw "computer-use user interruption monitor unavailable: $hookErr" }
      throw "user input monitor unavailable; guarded input cannot continue"
    }
    if ([InputMonitor]::HasPhysicalEscape()) {
      throw "Computer Use was stopped by the user with the physical Escape key. Stop your work, do not call further Computer Use tools in this turn, and send a final message noting that the user stopped Computer Use."
    }
    if ($windowId -and [InputMonitor]::HasUserInputForWindow("$windowId")) {
      throw "user input was detected in this window; call get_window_state before continuing"
    }
    if (-not $windowId -and [InputMonitor]::AnyUserInput()) {
      throw "user input was detected in this window; call get_window_state before continuing"
    }
  }
  function Check-Escape { Guard-Input $null }
  function Has-Pattern($el, $pattern) {
    try { $null = $el.GetCurrentPattern($pattern); return $true } catch { return $false }
  }

  function Invoke-Action($method, $params) {
    $p = $params
    $ShotFile = Join-Path $env:TEMP "cu-shot-$([Guid]::NewGuid().ToString('N')).png"
    $script:LastResult = $null
    switch ($method) {
    "list_windows" {
      $wins = @()
      foreach ($w in (Get-TopWindows)) {
        $wins += @{ id = (Window-Id $w); name = $w.Current.Name; class = $w.Current.ClassName;
                    bounds = "$($w.Current.BoundingRectangle)" }
      }
      Write-Result @{ ok = $true; windows = $wins }
    }
    "list_apps" {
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
      $window = Get-WindowById $p.window_id
      if (-not $window) { throw "window not found (window_id=$($p.window_id)) - call list_windows first" }
      $procName = "unknown"
      try { $procName = [System.Diagnostics.Process]::GetProcessById($window.Current.ProcessId).ProcessName } catch {}
      Write-Result @{ ok = $true; window = @{ id = (Window-Id $window); app = $procName; title = $window.Current.Name; bounds = (Window-Bounds $window) } }
    }
    "get_window_state" {
      if (-not $p.include_screenshot -and -not $p.include_text) {
        throw "get_window_state must request include_text, include_screenshot, or both"
      }
      if (-not $p.window_id -and -not $p.app) { throw "window id is required" }
      $window = $null
      if ($p.window_id) { $window = Get-WindowById $p.window_id }
      if (-not $window -and $p.app) { $window = Get-WindowByName $p.app }
      if (-not $window) { throw "window not found (window_id=$($p.window_id) app=$($p.app)) - call list_windows first" }
      $liveBounds = Assert-UsableWindow $window
      $wid = Window-Id $window
      $all = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
      # Keep the exact UIA collection behind the reported indexes. Re-enumerating
      # dynamic XAML trees can otherwise remap an index to a different control.
      $script:Captured[$wid] = @{ windowId = $wid; hwnd = (Get-WindowHwnd $window); bounds = $liveBounds; elements = $all }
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
      if ($p.include_screenshot -and $ShotFile) {
        $shot = Save-WindowScreenshot $ShotFile $liveBounds
        if ($shot) {
          try { $shot['base64'] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($ShotFile)) } catch {}
          Remove-Item $ShotFile -Force -ErrorAction SilentlyContinue
        }
      }
      # Observation resets the per-window user-input baseline, as in the
      # native helper: the next guarded action for this window starts clean.
      [InputMonitor]::ClearWindow($wid)
      $focused = $null
      try { $f = [System.Windows.Automation.AutomationElement]::FocusedElement
            $focused = "$($f.Current.ControlType.ProgrammaticName) '$($f.Current.Name)'" } catch {}
      Write-Result @{ ok = $true
        window = @{ id = $wid; name = $window.Current.Name; class = $window.Current.ClassName; bounds = $liveBounds }
        element_count = $all.Count; truncated = $false
        tree = ($lines -join "`n"); elements = $elements
        focused_element = $focused
        screenshot = $shot }
    }
    "get_screenshot" {
      if (-not $ShotFile) { throw "no ShotFile supplied" }
      $shot = Save-Screenshot $ShotFile
      if ($shot) {
        try { $shot['base64'] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($ShotFile)) } catch {}
        Remove-Item $ShotFile -Force -ErrorAction SilentlyContinue
      }
      # Full-desktop observation clears all per-window baselines.
      [InputMonitor]::ClearAll()
      Write-Result @{ ok = $true; screenshot = $shot }
    }
    "move" {
      Guard-Input $p.window_id
      $null = Prepare-CoordinateInput $p
      [WinInput]::MoveTo([int]$p.x, [int]$p.y)
      Write-Result @{ ok = $true; x = $p.x; y = $p.y; cursor = [WinInput]::CursorPos() }
    }
    "mouse_down" {
      Guard-Input $p.window_id
      $null = Prepare-CoordinateInput $p
      [WinInput]::MouseDown([int]$p.x, [int]$p.y)
      Write-Result @{ ok = $true; x = $p.x; y = $p.y; cursor = [WinInput]::CursorPos() }
    }
    "mouse_up" {
      Guard-Input $p.window_id
      $null = Prepare-CoordinateInput $p
      [WinInput]::MouseUp([int]$p.x, [int]$p.y)
      Write-Result @{ ok = $true; x = $p.x; y = $p.y; cursor = [WinInput]::CursorPos() }
    }
    "move_relative" {
      Guard-Input $p.window_id
      [WinInput]::MoveRelative([int]$p.dx, [int]$p.dy)
      Write-Result @{ ok = $true; dx = $p.dx; dy = $p.dy; cursor = [WinInput]::CursorPos() }
    }
    "key_down" {
      Guard-Input $p.window_id
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      $vks = @(Get-ChordVks $p.key)
      foreach ($vk in $vks) { [WinInput]::Key([byte]$vk, $false) }
      Write-Result @{ ok = $true; key = $p.key; held = $true }
    }
    "key_up" {
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      $vks = @(Get-ChordVks $p.key)
      foreach ($vk in $vks) { [WinInput]::Key([byte]$vk, $true) }
      Write-Result @{ ok = $true; key = $p.key; held = $false }
    }
    "perform_secondary_action" {
      Guard-Input $p.window_id
      $window = Get-CapturedWindow $p.window_id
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
      Guard-Input $p.window_id
      $window = Get-CapturedWindow $p.window_id
      Activate-Window $window
      $el = Get-ElementAt $window $p.element_index
      $prefix = if ($null -ne $p.prefix) { [string]$p.prefix } else { "" }
      $suffix = if ($null -ne $p.suffix) { [string]$p.suffix } else { "" }
      $hasPrefix = -not [string]::IsNullOrEmpty($prefix)
      $hasSuffix = -not [string]::IsNullOrEmpty($suffix)
      $method = $null
      $branch = $null
      $fallbackReason = "textpattern-unavailable"
      if (Has-Pattern $el ([System.Windows.Automation.TextPattern]::Pattern)) {
        try {
          $tp = [System.Windows.Automation.TextPattern]$el.GetCurrentPattern(
            [System.Windows.Automation.TextPattern]::Pattern)
          $doc = $tp.DocumentRange
          if ($doc) {
            if (-not $hasPrefix -and -not $hasSuffix) {
              $doc.Select()
              $method = "textpattern"
              $branch = "all"
            } else {
              $text = [string]$doc.GetText(-1)
              $start = 0
              $end = $text.Length
              $matched = $true
              if ($hasPrefix) {
                $pi = $text.IndexOf($prefix, [System.StringComparison]::Ordinal)
                if ($pi -lt 0) { $matched = $false }
                else { $start = $pi + $prefix.Length }
              }
              if ($matched -and $hasSuffix) {
                if ($hasPrefix) { $si = $text.IndexOf($suffix, $start, [System.StringComparison]::Ordinal) }
                else { $si = $text.IndexOf($suffix, [System.StringComparison]::Ordinal) }
                if ($si -lt 0) { $matched = $false }
                else { $end = $si }
              }
              if (-not $matched) {
                $fallbackReason = "no-match"
              } else {
                $range = $doc.Clone()
                if ($start -gt 0) {
                  $movedStart = $range.MoveEndpointByUnit(
                    [System.Windows.Automation.Text.TextPatternRangeEndpoint]::Start,
                    [System.Windows.Automation.Text.TextUnit]::Character, $start)
                  if ($movedStart -ne $start) { $matched = $false }
                }
                $tail = $text.Length - $end
                if ($matched -and $tail -gt 0) {
                  $movedEnd = $range.MoveEndpointByUnit(
                    [System.Windows.Automation.Text.TextPatternRangeEndpoint]::End,
                    [System.Windows.Automation.Text.TextUnit]::Character, -$tail)
                  if ($movedEnd -ne -$tail) { $matched = $false }
                }
                $expected = $text.Substring($start, $end - $start)
                if ($matched -and $range.GetText(-1) -cne $expected) { $matched = $false }
                if ($matched) {
                  $range.Select()
                  $method = "textpattern"
                  if ($hasPrefix -and $hasSuffix) { $branch = "between-prefix-suffix" }
                  elseif ($hasPrefix) { $branch = "after-prefix" }
                  else { $branch = "before-suffix" }
                } else {
                  $fallbackReason = "no-match"
                }
              }
            }
          }
        } catch {
          $fallbackReason = "textpattern-error"
        }
      }
      if (-not $method) {
        # Fallback: focus the element (may fail), then Ctrl+A to select all.
        try { $el.SetFocus() } catch {}
        [WinInput]::Key(17, $false); [WinInput]::Key(65, $false); [WinInput]::Key(65, $true); [WinInput]::Key(17, $true)
        $method = "ctrl-a"
        $branch = $fallbackReason
      }
      Write-Result @{ ok = $true; element_index = $p.element_index; method = $method; branch = $branch }
    }
    "paste" {
      Guard-Input $p.window_id
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      $prev = $null; $had = $false
      for ($i = 0; $i -lt 10 -and -not $had; $i++) {
        try { $prev = [System.Windows.Forms.Clipboard]::GetText(); $had = $true } catch {}
        if (-not $had) { Start-Sleep -Milliseconds 25 }
      }
      if (-not $had) { throw "could not read previous clipboard before paste" }
      $restored = $false; $restoreErr = $null
      try {
        $pasteText = [string]$p.text
        $setOk = $false
        for ($i = 0; $i -lt 10 -and -not $setOk; $i++) {
          try {
            [System.Windows.Forms.Clipboard]::SetText($pasteText)
            if ([string][System.Windows.Forms.Clipboard]::GetText() -ceq $pasteText) { $setOk = $true }
          } catch {}
          if (-not $setOk) { Start-Sleep -Milliseconds 25 }
        }
        if (-not $setOk) { throw "could not set and verify clipboard text before paste" }
        [WinInput]::Key(17, $false); [WinInput]::Key(86, $false)
        Start-Sleep -Milliseconds 20
        [WinInput]::Key(86, $true); [WinInput]::Key(17, $true)
        [WinInput]::FlushForegroundInput()
        # Chromium reads the clipboard asynchronously after its UI queue flushes.
        Start-Sleep -Milliseconds 150
        [WinInput]::FlushForegroundInput()
      } finally {
        for ($i = 0; $i -lt 20 -and -not $restored; $i++) {
          try {
            if ($had) {
              [System.Windows.Forms.Clipboard]::SetText([string]$prev)
              if ([string][System.Windows.Forms.Clipboard]::GetText() -ceq [string]$prev) { $restored = $true }
            } else {
              [System.Windows.Forms.Clipboard]::Clear()
              if ([string][System.Windows.Forms.Clipboard]::GetText() -eq "") { $restored = $true }
            }
          } catch { $restoreErr = $_.Exception.Message }
          if (-not $restored) { Start-Sleep -Milliseconds 25 }
        }
      }
      if (-not $restored) {
        throw ("previous clipboard could not be restored after paste" + $(if ($restoreErr) { ": $restoreErr" } else { "" }))
      }
      Write-Result @{ ok = $true; restored_clipboard = $true }
    }
    "clipboard_read" {
      $t = ""
      for ($i = 0; $i -lt 5; $i++) {
        try { $t = [System.Windows.Forms.Clipboard]::GetText() } catch { $t = "" }
        if ($t) { break }
        Start-Sleep -Milliseconds 50
      }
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
      $h = Get-WindowHwnd $window
      if ($h -eq [IntPtr]::Zero -or -not [WinInput]::IsWindow($h)) { throw "window is not a usable app window" }
      Activate-Window $window
      Write-Result @{ ok = $true; window_id = $p.window_id }
    }
    "click" {
      $btn = Get-MouseButton $p.mouse_button
      $cnt = Get-ClickCount $p.click_count
      if ($btn -eq "right" -and $cnt -gt 1) { throw "right double click is not supported" }
      if ($null -ne $p.element_index) {
        Guard-Input $p.window_id
        $window = Get-CapturedWindow $p.window_id
        $res = Invoke-ElementClick $window $p.element_index $btn $cnt
        $res['ok'] = $true
        Write-Result $res
      } else {
        Guard-Input $p.window_id
        if ($null -eq $p.x -or $null -eq $p.y) { throw "click needs element_index or x and y" }
        $null = Prepare-CoordinateInput $p
        [WinInput]::Click([int]$p.x, [int]$p.y, $btn, $cnt)
        Write-Result @{ ok = $true; method = "coordinate"; x = $p.x; y = $p.y; cursor = [WinInput]::CursorPos() }
      }
    }
    "click_element" {
      $btn = Get-MouseButton $p.mouse_button
      $cnt = Get-ClickCount $p.click_count
      if ($btn -eq "right" -and $cnt -gt 1) { throw "right double click is not supported" }
      Guard-Input $p.window_id
      if ($null -eq $p.element_index) { throw "element_index is required" }
      $window = Get-CapturedWindow $p.window_id
      $res = Invoke-ElementClick $window ([int]$p.element_index) $btn $cnt
      $res['ok'] = $true
      Write-Result $res
    }
    "press_key" {
      Guard-Input $p.window_id
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      $vks = @(Get-ChordVks $p.key)
      $down = @()
      foreach ($vk in $vks) {
        [WinInput]::Key([byte]$vk, $false); $down += $vk
        if ($vks.Count -gt 1) { Start-Sleep -Milliseconds 30 }
      }
      for ($i = $down.Count - 1; $i -ge 0; $i--) {
        [WinInput]::Key([byte]$down[$i], $true)
        if ($vks.Count -gt 1) { Start-Sleep -Milliseconds 20 }
      }
      Write-Result @{ ok = $true; key = $p.key }
    }
    "type_text" {
      Guard-Input $p.window_id
      if ($p.window_id) { $null = Activate-ById $p.window_id }
      if (-not $p.text) { throw "type_text needs text" }
      [WinInput]::TypeUnicode([string]$p.text)
      [WinInput]::FlushForegroundInput()
      Write-Result @{ ok = $true; chars = $p.text.Length }
    }
    "set_value" {
      Guard-Input $p.window_id
      $window = Get-CapturedWindow $p.window_id
      $el = Get-ElementAt $window $p.element_index
      $hwnd = Get-WindowHwnd $window
      if (-not (Test-ForegroundWindowTarget $hwnd)) { Activate-Window $window }
      if (-not (Has-Pattern $el ([System.Windows.Automation.ValuePattern]::Pattern))) {
        throw "element $($p.element_index) has no ValuePattern"
      }
      $vp = [System.Windows.Automation.ValuePattern]$el.GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern)
      $expected = [string]$p.value
      $normalizedExpected = $expected -replace "\r\n?", "\n"
      $setError = $null
      try {
        $vp.SetValue($expected)
        Start-Sleep -Milliseconds 60
      } catch { $setError = $_.Exception.Message }
      $actual = $null
      try { $actual = $vp.Current.Value } catch {}
      $normalizedActual = ([string]$actual) -replace "\r\n?", "\n"
      if ($setError -or $normalizedActual -cne $normalizedExpected) {
        if ($el.Current.ControlType -ne [System.Windows.Automation.ControlType]::Edit -and
            $el.Current.ControlType -ne [System.Windows.Automation.ControlType]::Document) {
          throw "element $($p.element_index) did not retain the requested value"
        }
        # Some XAML editors reject direct writes until their native editor has
        # focus. Clicking can rebuild the UIA tree, so keep the original pattern.
        $c = Get-ElementCenter $el $p.element_index
        Assert-CoordinateTarget @{ window_id = (Window-Id $window); x = $c.x; y = $c.y }
        [WinInput]::Click($c.x, $c.y, "left", 1)
        Start-Sleep -Milliseconds 60
        [WinInput]::Key(17, $false); [WinInput]::Key(65, $false)
        Start-Sleep -Milliseconds 30
        [WinInput]::Key(65, $true); [WinInput]::Key(17, $true)
        [WinInput]::TypeUnicode($expected)
        [WinInput]::FlushForegroundInput()
        Start-Sleep -Milliseconds 150
        try { $actual = $vp.Current.Value } catch { $actual = $null }
        $normalizedActual = ([string]$actual) -replace "\r\n?", "\n"
        if ($normalizedActual -cne $normalizedExpected) {
          throw "element $($p.element_index) did not retain the requested value"
        }
      }
      Write-Result @{ ok = $true; element_index = $p.element_index; verified = $true }
    }
    "scroll" {
      Guard-Input $p.window_id
      if ($null -eq $p.x -or $null -eq $p.y) { throw "scroll needs x and y" }
      $null = Prepare-CoordinateInput $p
      if ($p.scrollY) { [WinInput]::Wheel([int]$p.x, [int]$p.y, [int]$p.scrollY) }
      if ($p.scrollX) { [WinInput]::WheelH([int]$p.x, [int]$p.y, [int]$p.scrollX) }
      Write-Result @{ ok = $true; x = $p.x; y = $p.y; scrollX = $p.scrollX; scrollY = $p.scrollY; cursor = [WinInput]::CursorPos() }
    }
    "scroll_element" {
      Guard-Input $p.window_id
      if ($null -eq $p.element_index) { throw "element_index is required" }
      $window = Get-CapturedWindow $p.window_id
      $el = Get-ElementAt $window ([int]$p.element_index)
      $dir = Get-ScrollDirection $p.direction
      $pages = Get-ScrollPages $p.pages
      $steps = [int][Math]::Max(1, [Math]::Round($pages * 3))
      $c = Get-ElementCenter $el ([int]$p.element_index)
      Activate-Window $window
      Assert-CoordinateTarget @{ window_id = $p.window_id; x = $c.x; y = $c.y }
      $delta = 120 * $steps
      switch ($dir) {
        "up" { [WinInput]::Wheel($c.x, $c.y, $delta) }
        "down" { [WinInput]::Wheel($c.x, $c.y, -$delta) }
        "left" { [WinInput]::WheelH($c.x, $c.y, -$delta) }
        "right" { [WinInput]::WheelH($c.x, $c.y, $delta) }
      }
      Start-Sleep -Milliseconds 30
      Write-Result @{ ok = $true; element_index = [int]$p.element_index; direction = $dir; pages = $pages; x = $c.x; y = $c.y }
    }
    "drag" {
      Guard-Input $p.window_id
      $null = Prepare-CoordinateInput @{ window_id = $p.window_id; x = $p.from_x; y = $p.from_y }
      Assert-CoordinateTarget @{ window_id = $p.window_id; x = $p.to_x; y = $p.to_y }
      [WinInput]::Drag([int]$p.from_x, [int]$p.from_y, [int]$p.to_x, [int]$p.to_y)
      Write-Result @{ ok = $true; from_x = $p.from_x; from_y = $p.from_y; to_x = $p.to_x; to_y = $p.to_y; cursor = [WinInput]::CursorPos() }
    }
    "launch_app" {
      if ([string]::IsNullOrWhiteSpace("$($p.app)")) { throw "app is required" }
      $app = [string]$p.app
      $proc = $null
      if ($app -match '^pid[:_.\-\s]*\d+$' -or $app -match '^\d+$') { throw "launch_app does not support pid app identifiers" }
      if ($app -match '[&|<>^%!"`]' -or $app -match '[\r\n]') { throw "launch_app has no approved target" }
      $target = $app
      $appKey = $app.ToLowerInvariant()
      $running = $null
      try { $running = Get-Process -Name $appKey -ErrorAction SilentlyContinue | Select-Object -First 1 } catch {}
      if ($running -and $running.Path -and (Test-Path -LiteralPath $running.Path)) {
        $target = $running.Path
      } elseif ($app -match '[\\/]' -or $app -match '\.exe$') {
        if (-not (Test-Path -LiteralPath $app -PathType Leaf)) {
          $cmd = Get-Command $app -ErrorAction SilentlyContinue | Select-Object -First 1
          if (-not $cmd -or $cmd.Source -notmatch '\.exe$') {
            throw "launch_app requires an installed app id from list_apps or a launchable executable identifier"
          }
          $target = $cmd.Source
        }
      } else {
        $cmd = Get-Command "$app.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { $cmd = Get-Command $app -ErrorAction SilentlyContinue | Select-Object -First 1 }
        if (-not $cmd -or $cmd.Source -notmatch '\.exe$') {
          throw "launch_app requires an installed app id from list_apps or a launchable executable identifier"
        }
        $target = $cmd.Source
      }
      try { $proc = Start-Process -FilePath $target -PassThru -ErrorAction Stop }
      catch { throw "launch_app has no approved target" }
      $found = $null; $deadline = (Get-Date).AddMilliseconds(6000)
      do {
        Start-Sleep -Milliseconds 200
        $targetPid = $proc.Id
        foreach ($w in (Get-TopWindows)) {
          try {
            if ($w.Current.ProcessId -eq $targetPid -and $w.Current.Name -and $w.Current.Name.Trim()) { $found = $w; break }
          } catch {}
        }
        if ($found) { break }
        try {
          $childProcs = Get-CimInstance Win32_Process -Filter "ParentProcessId=$targetPid" -ErrorAction SilentlyContinue
          foreach ($cp in @($childProcs)) {
            foreach ($w in (Get-TopWindows)) {
              try { if ($w.Current.ProcessId -eq [int]$cp.ProcessId -and $w.Current.Name -and $w.Current.Name.Trim()) { $found = $w; break } } catch {}
            }
            if ($found) { break }
          }
        } catch {}
      } while ((Get-Date) -lt $deadline -and -not $found)
      # Packaged apps and launcher executables often hand off to an unrelated
      # process (calc.exe -> CalculatorApp.exe). Launch succeeded even when
      # no child window is attributable; list_windows is the discovery step.
      if ($found) {
        Write-Result @{ ok = $true; app = $app; pid = $proc.Id; window = @{ id = (Window-Id $found); name = $found.Current.Name; class = $found.Current.ClassName } }
      } else {
        Write-Result @{ ok = $true; app = $app; pid = $proc.Id }
      }
    }
    "diagnostic_state" {
      $caps = @()
      foreach ($k in @($script:Captured.Keys)) {
        $c = $script:Captured[$k]
        $caps += @{ windowId = $c.windowId; hwnd = $c.hwnd.ToInt64(); bounds = $c.bounds }
      }
      $hookErr = $null
      try { $hookErr = [InputMonitor]::HookError } catch {}
      $showing = $false; $overlayErr = ""
      try { $showing = [KiloOverlay]::Showing; $overlayErr = [KiloOverlay]::LastError } catch {}
      Write-Result @{ ok = $true; pid = $PID; parent_pid = $script:ParentPid
        foreground = [WinInput]::Foreground().ToInt64()
        monitor = @{ available = [InputMonitor]::Available; hookError = $hookErr
          physicalEscape = [InputMonitor]::HasPhysicalEscape(); anyUserInput = [InputMonitor]::AnyUserInput()
          idleMs = [InputMonitor]::GetIdleMs() }
        overlay = @{ showing = $showing; error = $overlayErr }
        captured = $caps }
    }
    "close" {
      [KiloOverlay]::Hide()
      $script:Shutdown = $true
      Write-Result @{ ok = $true; closed = $true }
    }
    "input_state" {
      # Hook-based: report physical input recorded by the low-level hooks
      # since the last check, then clear it. No polling of key state or
      # last-input time.
      $detected = [InputMonitor]::TakeAnyUserInput()
      Write-Result @{ ok = $true; userInputDetected = $detected;
        inputIdleMs = [InputMonitor]::GetIdleMs(); inputTick = [InputMonitor]::GetTick() }
    }
    "show_overlay" {
      # Acknowledge only after the per-monitor frames are ready.
      [KiloOverlay]::Show()
      Write-Result @{ ok = $true; showing = [KiloOverlay]::Showing }
    }
    "hide_overlay" {
      [KiloOverlay]::Hide()
      if ($p.reset_turn) { [InputMonitor]::ResetTurn() }
      Write-Result @{ ok = $true; showing = [KiloOverlay]::Showing }
    }
    default {
      Write-Result @{ error = "unknown action '$method'" }
    }
    } # end switch
  } # end Invoke-Action

  # Persistent JSON-lines loop: one request per line on stdin,
  # one {id, ok, ...} / {id, error} response per line on stdout.
  # Exits on stdin EOF (parent gone) or when the parent pid disappears.
  while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    if (-not $line.Trim()) { continue }
    $reqId = $null; $method = $null; $params = $null
    try {
      $req = $line | ConvertFrom-Json
      $reqId = $req.id; $method = $req.method; $params = $req.params
    } catch { continue }
    if (-not $reqId) { continue }
    if (-not $params) { $params = [PSCustomObject]@{} }
    try {
      Invoke-Action $method $params
      $result = $script:LastResult
      if (-not $result) { $result = @{ ok = $true } }
      $result['id'] = $reqId
      [Console]::Out.WriteLine(($result | ConvertTo-Json -Depth 6 -Compress))
      [Console]::Out.Flush()
    } catch {
      [Console]::Out.WriteLine((@{ id = $reqId; error = $_.Exception.Message } | ConvertTo-Json -Depth 6 -Compress))
      [Console]::Out.Flush()
    }
    if ($script:Shutdown) { break }
    if ($script:ParentPid -and $script:ParentPid -gt 0) {
      try { if (-not (Get-Process -Id $script:ParentPid -ErrorAction Stop)) { break } } catch { break }
    }
  }
} catch {
  # Fatal startup failure: emit one JSON error line (no id available).
  [Console]::Out.WriteLine((@{ error = $_.Exception.Message } | ConvertTo-Json -Compress))
}

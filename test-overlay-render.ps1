# Compile the same Win32 drawing code without starting the helper or its hooks.
# Exercise the renderer on memory bitmaps and the region on hidden windows.
param([switch]$Live)
$ErrorActionPreference = 'Stop'
$source = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'helper.ps1')
if ($source -notmatch "(?s)\`$cs = @'\r?\n(.*?)\r?\n'@") { throw 'Missing helper C# source' }
$cs = $Matches[1]
$test = @'
public static class OverlayTest {
  static bool Near(int rgb, int marker, int tolerance) {
    return Math.Abs(((rgb >> 16) & 255) - ((marker >> 16) & 255)) <= tolerance &&
      Math.Abs(((rgb >> 8) & 255) - ((marker >> 8) & 255)) <= tolerance &&
      Math.Abs((rgb & 255) - (marker & 255)) <= tolerance;
  }
  [DllImport("user32.dll")] static extern int GetWindowRgn(IntPtr hwnd, IntPtr region);
  [DllImport("gdi32.dll")] static extern bool PtInRegion(IntPtr region, int x, int y);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string cls, string title);
  [DllImport("user32.dll")] static extern bool GetWindowDisplayAffinity(IntPtr hwnd, out uint affinity);
  [DllImport("gdi32.dll")] static extern uint GetPixel(IntPtr dc, int x, int y);

  public static void Live() {
    IntPtr foreground = WinInput.GetForegroundWindow();
    try {
      KiloOverlay.Show();
      Thread.Sleep(200);
      IntPtr hwnd = IntPtr.Zero;
      int count = 0;
      while ((hwnd = FindWindowExW(IntPtr.Zero, hwnd, "KiloComputerUseDisplayOverlay", null)) != IntPtr.Zero) {
        uint pid, affinity;
        WinInput.GetWindowThreadProcessId(hwnd, out pid);
        if (pid != System.Diagnostics.Process.GetCurrentProcess().Id) continue;
        WinInput.RECT r = WinInput.WindowRectOrThrow(hwnd);
        int w = r.Right - r.Left, h = r.Bottom - r.Top;
        int styles = WinInput.GetWindowLong(hwnd, -20);
        Console.WriteLine("Window {0} visible={1}, styles={2:X8}, pos={3},{4}, error={5}",
          hwnd, WinInput.IsWindowVisible(hwnd), styles, r.Left, r.Top, KiloOverlay.LastError);
        if (!WinInput.IsWindowVisible(hwnd) || (styles & 0x08080028) != 0x08080028)
          throw new Exception("Expected visible, topmost, click-through, non-activating window");
        IntPtr region = WinInput.CreateRectRgn(0, 0, 0, 0);
        IntPtr dc = WinInput.GetDC(hwnd);
        try {
          if (GetWindowRgn(hwnd, region) != 3 || PtInRegion(region, w/2, h/2))
            throw new Exception("Live frame has no hole");
          GetWindowDisplayAffinity(hwnd, out affinity);
          Console.WriteLine("Frame {0}x{1} at ({2},{3}), affinity={4:X}",
            w, h, r.Left, r.Top, affinity);
        } finally {
          WinInput.ReleaseDC(hwnd, dc);
          WinInput.DeleteObject(region);
        }
        count++;
      }
      if (count != WinInput.GetSystemMetrics(80)) throw new Exception("Expected one frame per monitor");
      if (WinInput.GetForegroundWindow() != foreground) throw new Exception("Foreground window changed");
      // Simulate the hook's latch in this isolated test process. No key injection.
      typeof(InputMonitor).GetField("_physicalEscape", System.Reflection.BindingFlags.NonPublic |
        System.Reflection.BindingFlags.Static).SetValue(null, true);
      if (!SpinWait.SpinUntil(delegate { return !KiloOverlay.Showing; }, 1000))
        throw new Exception("Escape did not dismiss the frames");
    } finally { KiloOverlay.Hide(); }
  }

  static void KeyboardEvent(int message, uint flags, bool expectedEscape) {
    InputMonitor.ResetTurn();
    IntPtr ptr = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(WinInput.KBDLLHOOKSTRUCT)));
    try {
      WinInput.KBDLLHOOKSTRUCT data = new WinInput.KBDLLHOOKSTRUCT();
      data.vkCode = 27; data.flags = flags;
      Marshal.StructureToPtr(data, ptr, false);
      typeof(InputMonitor).GetMethod("KbdProc", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static)
        .Invoke(null, new object[] { 0, new IntPtr(message), ptr });
      if (InputMonitor.HasPhysicalEscape() != expectedEscape)
        throw new Exception("Keyboard input filter misclassified Escape message " + message + " flags " + flags);
    } finally { Marshal.FreeHGlobal(ptr); }
  }
  static void MouseEvent(uint flags, bool expectedInput) {
    InputMonitor.ResetTurn();
    IntPtr ptr = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(WinInput.MSLLHOOKSTRUCT)));
    try {
      WinInput.MSLLHOOKSTRUCT data = new WinInput.MSLLHOOKSTRUCT();
      data.flags = flags;
      Marshal.StructureToPtr(data, ptr, false);
      typeof(InputMonitor).GetMethod("MouseProc", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static)
        .Invoke(null, new object[] { 0, IntPtr.Zero, ptr });
      if (InputMonitor.AnyUserInput() != expectedInput)
        throw new Exception("Mouse input filter misclassified flags " + flags);
    } finally { Marshal.FreeHGlobal(ptr); }
  }
  public static void InputFilter() {
    KeyboardEvent(0x100, 0x10, false); // injected key-down
    KeyboardEvent(0x100, 0x12, false); // lower-integrity injected key-down
    KeyboardEvent(0x101, 0, false);    // physical key-up must not latch
    KeyboardEvent(0x105, 0, false);    // physical system key-up must not latch
    KeyboardEvent(0x100, 0, true);     // physical key-down
    KeyboardEvent(0x104, 0, true);     // physical system key-down
    MouseEvent(0x1, false);
    MouseEvent(0x3, false);
    MouseEvent(0, true);
    InputMonitor.ResetTurn();
  }

  public static void Check(int left, int top, int w, int h) {
    IntPtr hwnd = WinInput.CreateWindowExW(0x80000, "STATIC", "", unchecked((int)0x80000000),
      left, top, w, h, IntPtr.Zero, IntPtr.Zero, WinInput.GetModuleHandleW(null), IntPtr.Zero);
    if (hwnd == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
    IntPtr region = WinInput.CreateRectRgn(0, 0, 0, 0);
    try {
      KiloOverlay.SetFrameRegion(hwnd, w, h);
      if (GetWindowRgn(hwnd, region) != 3 || PtInRegion(region, w/2, h/2) ||
          PtInRegion(region, 96, 96) || PtInRegion(region, w-97, h-97) ||
          !PtInRegion(region, 3, h/2) || !PtInRegion(region, w-4, h/2) ||
          !PtInRegion(region, w/2, 35) || !PtInRegion(region, w/2, h-4))
        throw new Exception("Expected hollow window with animated edges and a top pill");
    } finally {
      WinInput.DeleteObject(region);
      WinInput.DestroyWindow(hwnd);
    }

    const int marker = 0x192435, yellow = 0xF2C94C;
    var format = System.Drawing.Imaging.PixelFormat.Format32bppRgb;
    for (uint elapsed = 0; elapsed < 3000; elapsed += 500) {
      using (var layer = new System.Drawing.Bitmap(w, h, System.Drawing.Imaging.PixelFormat.Format32bppPArgb))
      using (var bitmap = new System.Drawing.Bitmap(w, h, format)) {
        using (var graphics = System.Drawing.Graphics.FromImage(layer))
          KiloOverlay.DrawContent(graphics, w, h, elapsed, 1f);
        IntPtr bits;
        IntPtr hBitmap = KiloOverlay.BitmapToDib(layer, IntPtr.Zero, out bits);
        try {
          int centerAlpha = (Marshal.ReadInt32(bits, ((h/2) * w + w/2) * 4) >> 24) & 255;
          int edgeAlpha = (Marshal.ReadInt32(bits, ((h/2) * w + 2) * 4) >> 24) & 255;
          int cutoffAlpha = (Marshal.ReadInt32(bits, ((h/2) * w + 90) * 4) >> 24) & 255;
          if (centerAlpha != 0 || cutoffAlpha != 0 || edgeAlpha == 0 || edgeAlpha == 255)
            throw new Exception("DIB transfer did not preserve overlay alpha");
        } finally { WinInput.DeleteObject(hBitmap); }
        using (var graphics = System.Drawing.Graphics.FromImage(bitmap)) {
          graphics.Clear(System.Drawing.Color.FromArgb(0x19, 0x24, 0x35));
          graphics.DrawImage(layer, 0, 0, w, h);
        }
      var data = bitmap.LockBits(new System.Drawing.Rectangle(0, 0, w, h),
        System.Drawing.Imaging.ImageLockMode.ReadOnly, format);
      try {
        int[] row = new int[w];
        int yellowPixels = 0, darkText = 0, minYellowY = h, maxYellowY = 0;
        for (int y = 0; y < h; y++) {
          Marshal.Copy(IntPtr.Add(data.Scan0, y * data.Stride), row, 0, w);
          for (int x = 0; x < w; x++) {
            int rgb = row[x] & 0xffffff;
            if (rgb == yellow) {
              yellowPixels++;
              minYellowY = Math.Min(minYellowY, y); maxYellowY = Math.Max(maxYellowY, y);
            }
            if (y >= 18 && y < 66 && x > w/2 - 220 && x < w/2 + 220) {
              int r = (rgb >> 16) & 255, g = (rgb >> 8) & 255, b = rgb & 255;
              if (rgb != marker && r < 100 && g < 100 && b < 100) darkText++;
            }
          }
        }
        int center, edge, leftCutoff, rightCutoff, leftFeather, rightFeather, topFeather, bottomFeather;
        Marshal.Copy(IntPtr.Add(data.Scan0, (h/2) * data.Stride), row, 0, w);
        center = row[w/2] & 0xffffff;
        edge = row[2] & 0xffffff;
        leftCutoff = row[90] & 0xffffff;
        rightCutoff = row[w-91] & 0xffffff;
        leftFeather = row[80] & 0xffffff;
        rightFeather = row[w-81] & 0xffffff;
        Marshal.Copy(IntPtr.Add(data.Scan0, 80 * data.Stride), row, 0, w);
        topFeather = row[w/4] & 0xffffff;
        Marshal.Copy(IntPtr.Add(data.Scan0, (h-81) * data.Stride), row, 0, w);
        bottomFeather = row[w/4] & 0xffffff;
        if (center != marker) throw new Exception("Overlay painted the transparent interior");
        if (leftCutoff != marker || rightCutoff != marker) throw new Exception("Gradient has a hard inner cutoff line");
        if (!Near(leftFeather, marker, 6) || !Near(rightFeather, marker, 6) ||
            !Near(topFeather, marker, 6) || !Near(bottomFeather, marker, 6))
          throw new Exception("An edge fades through black instead of the desktop");
        if (edge == marker || edge == yellow) throw new Exception("Expected a translucent fading edge");
        if (yellowPixels < 100 || minYellowY < 18 || maxYellowY >= 66)
          throw new Exception("Missing or misplaced yellow status pill");
        if (darkText < 30) throw new Exception("Missing dark status/cancel text");
      } finally { bitmap.UnlockBits(data); }
      }
    }
  }
}
'@
Add-Type -TypeDefinition ($cs + "`n" + $test) -ReferencedAssemblies System.Drawing
[OverlayTest]::InputFilter()
Write-Output 'PASS: physical input filtering across injected events and Escape key transitions'
[OverlayTest]::Check(0, 0, 1600, 900)
[OverlayTest]::Check(1600, -199, 2560, 1440)
Write-Output 'PASS: hollow regions, yellow pill, dark text, fading edges and unchanged interiors on both displays'
if ($Live) {
  [OverlayTest]::Live()
  Write-Output 'PASS: live frames, focus, styles and simulated Escape latch'
}

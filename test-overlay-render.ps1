# Compile the same Win32 drawing code without starting the helper or its hooks.
# Exercise the renderer on memory bitmaps and the region on hidden windows.
param([switch]$Live)
$ErrorActionPreference = 'Stop'
$source = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'helper.ps1')
if ($source -notmatch "(?s)\`$cs = @'\r?\n(.*?)\r?\n'@") { throw 'Missing helper C# source' }
$cs = $Matches[1]
$test = @'
public static class OverlayTest {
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
          uint banner = GetPixel(dc, w/2, 16);
          uint edge = GetPixel(dc, 2, h/2);
          Console.WriteLine("Frame {0}x{1} at ({2},{3}), affinity={4:X}, banner={5:X}, edge={6:X}",
            w, h, r.Left, r.Top, affinity, banner, edge);
          if (banner != 0xD77800 || edge != 0xD77800) throw new Exception("Expected blue banner and edge");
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

  public static void Check(int left, int top, int w, int h) {
    IntPtr hwnd = WinInput.CreateWindowExW(0x80000, "STATIC", "", unchecked((int)0x80000000),
      left, top, w, h, IntPtr.Zero, IntPtr.Zero, WinInput.GetModuleHandleW(null), IntPtr.Zero);
    if (hwnd == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
    IntPtr region = WinInput.CreateRectRgn(0, 0, 0, 0);
    try {
      KiloOverlay.SetFrameRegion(hwnd, w, h);
      if (GetWindowRgn(hwnd, region) != 3 || PtInRegion(region, w/2, h/2) ||
          PtInRegion(region, 4, 36) || PtInRegion(region, w-5, h-5) ||
          !PtInRegion(region, 3, h/2) || !PtInRegion(region, w-4, h/2) ||
          !PtInRegion(region, w/2, 35) || !PtInRegion(region, w/2, h-4))
        throw new Exception("Expected hollow window with a banner and four edges");
    } finally {
      WinInput.DeleteObject(region);
      WinInput.DestroyWindow(hwnd);
    }

    const int marker = 0x192435, blue = 0x0078D7;
    var format = System.Drawing.Imaging.PixelFormat.Format32bppRgb;
    using (var bitmap = new System.Drawing.Bitmap(w, h, format)) {
      using (var graphics = System.Drawing.Graphics.FromImage(bitmap)) {
        graphics.Clear(System.Drawing.Color.FromArgb(0x19, 0x24, 0x35));
        IntPtr dc = graphics.GetHdc();
        try { KiloOverlay.DrawFrame(dc, w, h); }
        finally { graphics.ReleaseHdc(dc); }
      }
      var data = bitmap.LockBits(new System.Drawing.Rectangle(0, 0, w, h),
        System.Drawing.Imaging.ImageLockMode.ReadOnly, format);
      try {
        int[] row = new int[w];
        int status = 0, cancel = 0;
        for (int y = 0; y < h; y++) {
          Marshal.Copy(IntPtr.Add(data.Scan0, y * data.Stride), row, 0, w);
          for (int x = 0; x < w; x++) {
            int rgb = row[x] & 0xffffff;
            if (y < 36 && rgb != blue) {
              if (rgb == 0xffffff) {
                if (x < w/2) status++; else cancel++;
              }
              continue;
            }
            bool edge = x < 4 || x >= w-4 || y < 36 || y >= h-4;
            if (rgb != (edge ? blue : marker))
              throw new Exception("Unexpected pixel at " + x + "," + y + ": " + rgb.ToString("X6"));
          }
        }
        if (status < 50 || cancel < 50 || status + cancel > w * 4)
          throw new Exception("Missing banner text or excessive white fill");
      } finally { bitmap.UnlockBits(data); }
    }
  }
}
'@
Add-Type -TypeDefinition ($cs + "`n" + $test) -ReferencedAssemblies System.Drawing
[OverlayTest]::Check(0, 0, 1600, 900)
[OverlayTest]::Check(1600, -199, 2560, 1440)
Write-Output 'PASS: hollow regions, blue edges, banner text and unchanged interiors on both displays'
if ($Live) {
  [OverlayTest]::Live()
  Write-Output 'PASS: live frames, focus, styles and simulated Escape latch'
}

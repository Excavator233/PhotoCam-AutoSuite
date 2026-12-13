# Win32Helper.ps1 - Win32 窗口监测、相对坐标 GetPixel 取色、全局按键与鼠标模拟模块

$win32Source = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public class Win32NativeV2
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct INPUT
    {
        public uint type;
        public MOUSEINPUT mi;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    public const uint INPUT_MOUSE = 0;
    public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP = 0x0004;
    public const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
    public const uint MOUSEEVENTF_RIGHTUP = 0x0010;
    public const int SW_RESTORE = 9;
    public const uint CLR_INVALID = 0xFFFFFFFF;

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int width, int height, uint flags);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowTextW(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowTextLengthW(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetClassNameW(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int X, int Y);

    [DllImport("user32.dll")]
    public static extern bool GetCursorPos(out POINT lpPoint);

    [DllImport("user32.dll")]
    public static extern IntPtr WindowFromPoint(POINT Point);

    [DllImport("user32.dll")]
    public static extern IntPtr GetAncestor(IntPtr hwnd, uint gaFlags);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    public static extern IntPtr GetDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [DllImport("gdi32.dll")]
    public static extern uint GetPixel(IntPtr hdc, int nXPos, int nYPos);

    [DllImport("user32.dll")]
    public static extern short GetAsyncKeyState(int vKey);

    [DllImport("shcore.dll")]
    public static extern int SetProcessDpiAwareness(int value);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    public static void EnableDpiAwareness()
    {
        try
        {
            // 2 = PROCESS_PER_MONITOR_DPI_AWARE
            SetProcessDpiAwareness(2);
        }
        catch
        {
            try { SetProcessDPIAware(); } catch { }
        }
    }

    public static string GetTitle(IntPtr hWnd)
    {
        int len = GetWindowTextLengthW(hWnd);
        if (len <= 0) return string.Empty;
        StringBuilder sb = new StringBuilder(len + 1);
        GetWindowTextW(hWnd, sb, sb.Capacity);
        return sb.ToString();
    }

    public static IntPtr GetTopWindowAtPoint(int x, int y, IntPtr ignoreHwnd)
    {
        // 第1层: WindowFromPoint + GA_ROOT
        POINT pt = new POINT { X = x, Y = y };
        IntPtr raw = WindowFromPoint(pt);
        if (raw != IntPtr.Zero && IsWindow(raw))
        {
            IntPtr root = GetAncestor(raw, 2); // GA_ROOT
            if (root == IntPtr.Zero || !IsWindow(root)) root = raw;
            RECT r;
            string cls = GetClassName(root);
            if (root != ignoreHwnd && GetWindowRect(root, out r) && !string.IsNullOrEmpty(cls) &&
                cls != "Progman" && cls != "WorkerW" && cls != "Shell_TrayWnd")
            {
                return root;
            }
        }

        // 第2层兜底: 按 Z 序遍历可见非最小化顶层窗口命中矩形
        IntPtr hit = IntPtr.Zero;
        EnumWindows((hWnd, lParam) =>
        {
            if (hWnd == ignoreHwnd) return true;
            if (!IsWindowVisible(hWnd) || IsIconic(hWnd)) return true;
            RECT r;
            if (!GetWindowRect(hWnd, out r)) return true;
            if (r.Right - r.Left <= 0 || r.Bottom - r.Top <= 0) return true;
            if (x >= r.Left && x < r.Right && y >= r.Top && y < r.Bottom)
            {
                string cls = GetClassName(hWnd);
                string title = GetTitle(hWnd);
                if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" || cls == "Windows.UI.Core.CoreWindow")
                {
                    return true;
                }
                if (!string.IsNullOrEmpty(title) || !string.IsNullOrEmpty(cls))
                {
                    hit = hWnd;
                    return false;
                }
            }
            return true;
        }, IntPtr.Zero);

        if (hit != IntPtr.Zero) return hit;

        // 第3层兜底: 当前前台窗口
        IntPtr fg = GetForegroundWindow();
        if (fg != IntPtr.Zero && fg != ignoreHwnd && IsWindow(fg))
        {
            return fg;
        }
        return IntPtr.Zero;
    }

    public static string GetClassName(IntPtr hWnd)
    {
        StringBuilder sb = new StringBuilder(256);
        GetClassNameW(hWnd, sb, sb.Capacity);
        return sb.ToString();
    }

    public static int[] GetScreenPixelRgb(int x, int y)
    {
        IntPtr hdc = GetDC(IntPtr.Zero);
        if (hdc == IntPtr.Zero) return null;
        try
        {
            uint pixel = GetPixel(hdc, x, y);
            if (pixel == CLR_INVALID) return null;
            int r = (int)(pixel & 0x000000FF);
            int g = (int)((pixel & 0x0000FF00) >> 8);
            int b = (int)((pixel & 0x00FF0000) >> 16);
            return new int[] { r, g, b };
        }
        finally
        {
            ReleaseDC(IntPtr.Zero, hdc);
        }
    }

    public static int[,] GetMultipleScreenPixelsRgb(int[] xs, int[] ys)
    {
        int n = Math.Min(xs.Length, ys.Length);
        int[,] result = new int[n, 4]; // [valid(1/0), r, g, b]
        IntPtr hdc = GetDC(IntPtr.Zero);
        if (hdc == IntPtr.Zero) return result;
        try
        {
            for (int i = 0; i < n; i++)
            {
                uint pixel = GetPixel(hdc, xs[i], ys[i]);
                if (pixel == CLR_INVALID)
                {
                    result[i, 0] = 0;
                }
                else
                {
                    result[i, 0] = 1;
                    result[i, 1] = (int)(pixel & 0x000000FF);
                    result[i, 2] = (int)((pixel & 0x0000FF00) >> 8);
                    result[i, 3] = (int)((pixel & 0x00FF0000) >> 16);
                }
            }
            return result;
        }
        finally
        {
            ReleaseDC(IntPtr.Zero, hdc);
        }
    }

    public static bool IsKeyDown(int vKey)
    {
        return (GetAsyncKeyState(vKey) & 0x8000) != 0;
    }

    public static int ClickAt(int x, int y, string button, int clicks)
    {
        if (!SetCursorPos(x, y))
        {
            return -1; // SetCursorPos failed (e.g., UIPI / admin privilege mismatch)
        }
        System.Threading.Thread.Sleep(30);

        uint downFlag = MOUSEEVENTF_LEFTDOWN;
        uint upFlag = MOUSEEVENTF_LEFTUP;
        if (string.Equals(button, "right", StringComparison.OrdinalIgnoreCase))
        {
            downFlag = MOUSEEVENTF_RIGHTDOWN;
            upFlag = MOUSEEVENTF_RIGHTUP;
        }

        uint totalSent = 0;
        int count = clicks > 0 ? clicks : 1;
        int inputSize = Marshal.SizeOf(typeof(INPUT));
        for (int i = 0; i < count; i++)
        {
            INPUT[] downInput = new INPUT[1];
            downInput[0].type = INPUT_MOUSE;
            downInput[0].mi.dwFlags = downFlag;
            totalSent += SendInput(1, downInput, inputSize);

            System.Threading.Thread.Sleep(35);

            INPUT[] upInput = new INPUT[1];
            upInput[0].type = INPUT_MOUSE;
            upInput[0].mi.dwFlags = upFlag;
            totalSent += SendInput(1, upInput, inputSize);

            if (i < count - 1)
            {
                System.Threading.Thread.Sleep(70);
            }
        }
        return (int)totalSent;
    }
}

// Only the IFileDialog methods up to GetResult are needed; preserve the COM vtable order.
public static class ModernFolderPicker
{
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItem
    {
        void BindToHandler();
        void GetParent();
        void GetDisplayName(uint form, [MarshalAs(UnmanagedType.LPWStr)] out string path);
    }
    [ComImport, Guid("D57C7288-D4AD-4768-BE02-9D969532D960"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IFileOpenDialog
    {
        [PreserveSig] int Show(IntPtr owner);
        void SetFileTypes(); void SetFileTypeIndex(); void GetFileTypeIndex();
        void Advise(); void Unadvise();
        void SetOptions(uint options); void GetOptions(out uint options);
        void SetDefaultFolder(); void SetFolder(IShellItem item); void GetFolder();
        void GetCurrentSelection(); void SetFileName(); void GetFileName();
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string title);
        void SetOkButtonLabel(); void SetFileNameLabel();
        void GetResult(out IShellItem item);
    }
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern int SHCreateItemFromParsingName(string path, IntPtr context, ref Guid id, out IShellItem item);

    public static string PickFolder(IntPtr owner, string initial, string title)
    {
        IFileOpenDialog dialog = null;
        IShellItem folder = null, result = null;
        try
        {
            var type = Type.GetTypeFromCLSID(new Guid("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7"));
            dialog = (IFileOpenDialog)Activator.CreateInstance(type);
            uint options;
            dialog.GetOptions(out options);
            dialog.SetOptions(options | 0x20 | 0x40 | 0x800);
            dialog.SetTitle(title);
            var id = typeof(IShellItem).GUID;
            if (!String.IsNullOrEmpty(initial) && SHCreateItemFromParsingName(initial, IntPtr.Zero, ref id, out folder) == 0)
                dialog.SetFolder(folder);
            int hr = dialog.Show(owner);
            if (hr == unchecked((int)0x800704C7)) return String.Empty; // user cancelled
            Marshal.ThrowExceptionForHR(hr);
            dialog.GetResult(out result);
            string path;
            result.GetDisplayName(0x80058000, out path);
            return path;
        }
        catch (COMException) { return null; }
        finally
        {
            if (result != null) Marshal.ReleaseComObject(result);
            if (folder != null) Marshal.ReleaseComObject(folder);
            if (dialog != null) Marshal.ReleaseComObject(dialog);
        }
    }
}
"@

function Import-SuiteType {
    param([string]$Name, [string]$Source, [string]$TypeName = $Name)
    if (([System.Management.Automation.PSTypeName]$TypeName).Type) { return }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Source))).Replace('-', '').Substring(0,12) }
    finally { $sha.Dispose() }
    $cache = Join-Path $PSScriptRoot '.cache'
    $dll = Join-Path $cache "${Name}_${hash}.dll"
    try {
        if (-not [IO.File]::Exists($dll)) {
            [void][IO.Directory]::CreateDirectory($cache)
            $tempDll = Join-Path $cache ("tmp_" + [Guid]::NewGuid().ToString('N') + '.dll')
            try {
                Add-Type -TypeDefinition $Source -Language CSharp -OutputAssembly $tempDll -ErrorAction Stop
                if (-not [IO.File]::Exists($dll)) { [IO.File]::Move($tempDll, $dll) }
            } finally { if ([IO.File]::Exists($tempDll)) { [IO.File]::Delete($tempDll) } }
            Get-ChildItem -LiteralPath $cache -Filter "${Name}_*.dll" -File -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -ne $dll -and $_.BaseName -match "^${Name}_[A-F0-9]{12}$" } |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
        [void][Reflection.Assembly]::LoadFrom($dll)
    } catch {
        if (-not ([System.Management.Automation.PSTypeName]$TypeName).Type) {
            Add-Type -TypeDefinition $Source -Language CSharp -ErrorAction Stop
        }
    }
}

Import-SuiteType 'Win32Native' $win32Source 'Win32NativeV2'

[Win32NativeV2]::EnableDpiAwareness()

function Find-TargetWindow {
    param(
        [string]$TitleContains = "",
        [string]$TitleRegex = "",
        [string]$ClassName = "",
        [string]$ProcessName = "",
        [bool]$RequireVisible = $true,
        [bool]$SkipMinimized = $true
    )

    $callback = [Win32NativeV2+EnumWindowsProc]{
        param([IntPtr]$hWnd, [IntPtr]$lParam)

        if ($RequireVisible -and -not [Win32NativeV2]::IsWindowVisible($hWnd)) {
            return $true
        }
        if ($SkipMinimized -and [Win32NativeV2]::IsIconic($hWnd)) {
            return $true
        }

        $title = [Win32NativeV2]::GetTitle($hWnd)
        $cls = [Win32NativeV2]::GetClassName($hWnd)

        if (-not [string]::IsNullOrEmpty($TitleContains)) {
            if ($title.IndexOf($TitleContains, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                return $true
            }
        }

        if (-not [string]::IsNullOrEmpty($TitleRegex)) {
            if ($title -notmatch $TitleRegex) {
                return $true
            }
        }

        if (-not [string]::IsNullOrEmpty($ClassName)) {
            if (-not [string]::Equals($cls, $ClassName, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }

        $procName = ""
        [uint32]$pidOut = 0
        [void][Win32NativeV2]::GetWindowThreadProcessId($hWnd, [ref]$pidOut)
        if ($pidOut -gt 0) {
            try {
                $proc = Get-Process -Id $pidOut -ErrorAction SilentlyContinue
                if ($proc) { $procName = $proc.ProcessName }
            } catch { }
        }

        if (-not [string]::IsNullOrEmpty($ProcessName)) {
            if (-not [string]::Equals($procName, $ProcessName, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }

        $rect = New-Object Win32NativeV2+RECT
        [void][Win32NativeV2]::GetWindowRect($hWnd, [ref]$rect)

        $script:_foundWin = [PSCustomObject]@{
            Handle      = $hWnd
            Title       = $title
            ClassName   = $cls
            ProcessName = $procName
            ProcessId   = $pidOut
            Left        = $rect.Left
            Top         = $rect.Top
            Right       = $rect.Right
            Bottom      = $rect.Bottom
            Width       = ($rect.Right - $rect.Left)
            Height      = ($rect.Bottom - $rect.Top)
        }
        return $false
    }

    $script:_foundWin = $null
    [void][Win32NativeV2]::EnumWindows($callback, [IntPtr]::Zero)
    return $script:_foundWin
}

function Get-ScreenPixelColor {
    param(
        [int]$X,
        [int]$Y
    )
    $rgb = [Win32NativeV2]::GetScreenPixelRgb($X, $Y)
    if ($null -eq $rgb) {
        return $null
    }
    return [PSCustomObject]@{
        R   = $rgb[0]
        G   = $rgb[1]
        B   = $rgb[2]
        Hex = ("#{0:X2}{1:X2}{2:X2}" -f $rgb[0], $rgb[1], $rgb[2])
    }
}

function Test-WindowPixelPoints {
    param(
        $WindowInfo,
        $Points,
        [int]$DefaultTolerance = 15
    )

    if ($null -eq $WindowInfo -or $null -eq $Points -or $Points.Count -eq 0) {
        return [PSCustomObject]@{
            Matched = $false
            Details = @()
        }
    }

    $count = $Points.Count
    $xs = New-Object int[] $count
    $ys = New-Object int[] $count
    for ($i = 0; $i -lt $count; $i++) {
        $xs[$i] = [int]$WindowInfo.Left + [int]$Points[$i].dx
        $ys[$i] = [int]$WindowInfo.Top + [int]$Points[$i].dy
    }

    $raw = [Win32NativeV2]::GetMultipleScreenPixelsRgb($xs, $ys)
    $allMatched = $true
    $details = @()

    for ($i = 0; $i -lt $count; $i++) {
        $pt = $Points[$i]
        $name = if ($pt.name) { $pt.name } else { "点$($i + 1)" }
        $tol = if ($null -ne $pt.tolerance) { [int]$pt.tolerance } else { $DefaultTolerance }
        $valid = ($raw[$i, 0] -eq 1)

        if (-not $valid) {
            $allMatched = $false
            $details += [PSCustomObject]@{
                Name    = $name
                AbsX    = $xs[$i]
                AbsY    = $ys[$i]
                Matched = $false
                Actual  = "INVALID"
                Target  = "RGB($($pt.r),$($pt.g),$($pt.b))±$tol"
            }
            continue
        }

        $ar = $raw[$i, 1]
        $ag = $raw[$i, 2]
        $ab = $raw[$i, 3]

        $ok = (
            ([Math]::Abs($ar - [int]$pt.r) -le $tol) -and
            ([Math]::Abs($ag - [int]$pt.g) -le $tol) -and
            ([Math]::Abs($ab - [int]$pt.b) -le $tol)
        )

        if (-not $ok) { $allMatched = $false }
        $details += [PSCustomObject]@{
            Name    = $name
            AbsX    = $xs[$i]
            AbsY    = $ys[$i]
            Matched = $ok
            Actual  = "RGB($ar,$ag,$ab)"
            Target  = "RGB($($pt.r),$($pt.g),$($pt.b))±$tol"
        }
    }

    return [PSCustomObject]@{
        Matched = $allMatched
        Details = $details
    }
}

function Resize-TargetWindow {
    param([IntPtr]$Handle, [int]$Width, [int]$Height)
    if ($Width -le 0 -or $Height -le 0 -or -not [Win32NativeV2]::IsWindow($Handle)) { return $false }
    if ([Win32NativeV2]::IsIconic($Handle)) { [void][Win32NativeV2]::ShowWindow($Handle, 9) }
    # SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE
    return [Win32NativeV2]::SetWindowPos($Handle, [IntPtr]::Zero, 0, 0, $Width, $Height, 0x16)
}

function Get-CursorPosPoint {
    $point = New-Object Win32NativeV2+POINT
    if ([Win32NativeV2]::GetCursorPos([ref]$point)) { return $point }
}

function Set-CursorPosPoint {
    param([int]$X, [int]$Y)
    return [Win32NativeV2]::SetCursorPos($X, $Y)
}

function Set-WindowFocus {
    param([IntPtr]$Handle)
    if ($Handle -eq [IntPtr]::Zero) { return }
    if ([Win32NativeV2]::IsIconic($Handle)) {
        [void][Win32NativeV2]::ShowWindow($Handle, [Win32NativeV2]::SW_RESTORE)
    }
    [void][Win32NativeV2]::SetForegroundWindow($Handle)
}

function Invoke-MouseClick {
    param(
        [int]$X,
        [int]$Y,
        [string]$Button = "left",
        [int]$Clicks = 1
    )
    return [Win32NativeV2]::ClickAt($X, $Y, $Button, $Clicks)
}

function Get-VisibleWindows {
    param([IntPtr]$IgnoreHandle = [IntPtr]::Zero)

    $script:_visList = New-Object System.Collections.ArrayList
    $cb = [Win32NativeV2+EnumWindowsProc]{
        param([IntPtr]$hWnd, [IntPtr]$lParam)
        if ($hWnd -eq $IgnoreHandle) { return $true }
        if (-not [Win32NativeV2]::IsWindowVisible($hWnd)) { return $true }
        if ([Win32NativeV2]::IsIconic($hWnd)) { return $true }

        $title = [Win32NativeV2]::GetTitle($hWnd)
        $cls = [Win32NativeV2]::GetClassName($hWnd)
        if ([string]::IsNullOrWhiteSpace($title)) { return $true }
        if ($cls -eq "Progman" -or $cls -eq "WorkerW" -or $cls -eq "Shell_TrayWnd") { return $true }

        $rect = New-Object Win32NativeV2+RECT
        if (-not [Win32NativeV2]::GetWindowRect($hWnd, [ref]$rect)) { return $true }
        $w = $rect.Right - $rect.Left
        $h = $rect.Bottom - $rect.Top
        if ($w -le 10 -or $h -le 10) { return $true }

        $procName = ""
        [uint32]$pidOut = 0
        [void][Win32NativeV2]::GetWindowThreadProcessId($hWnd, [ref]$pidOut)
        if ($pidOut -gt 0) {
            $p = Get-Process -Id $pidOut -ErrorAction SilentlyContinue
            if ($p) { $procName = $p.ProcessName }
        }

        [void]$script:_visList.Add([PSCustomObject]@{
            Handle      = $hWnd
            Title       = $title
            ClassName   = $cls
            ProcessName = $procName
            ProcessId   = $pidOut
            Left        = $rect.Left
            Top         = $rect.Top
            Width       = $w
            Height      = $h
        })
        return $true
    }
    [void][Win32NativeV2]::EnumWindows($cb, [IntPtr]::Zero)
    return @($script:_visList)
}

function Get-CursorWindowSnapshot {
    param([IntPtr]$IgnoreHandle = [IntPtr]::Zero)

    $pt = New-Object Win32NativeV2+POINT
    [void][Win32NativeV2]::GetCursorPos([ref]$pt)
    $rootHwnd = [Win32NativeV2]::GetTopWindowAtPoint($pt.X, $pt.Y, $IgnoreHandle)

    $rect = New-Object Win32NativeV2+RECT
    $hasRect = $false
    if ($rootHwnd -ne [IntPtr]::Zero) {
        $hasRect = [Win32NativeV2]::GetWindowRect($rootHwnd, [ref]$rect)
    }

    [uint32]$pidOut = 0
    $procName = ""
    $title = ""
    $cls = ""
    if ($rootHwnd -ne [IntPtr]::Zero) {
        [void][Win32NativeV2]::GetWindowThreadProcessId($rootHwnd, [ref]$pidOut)
        if ($pidOut -gt 0) {
            $p = Get-Process -Id $pidOut -ErrorAction SilentlyContinue
            if ($p) { $procName = $p.ProcessName }
        }
        $title = [Win32NativeV2]::GetTitle($rootHwnd)
        $cls = [Win32NativeV2]::GetClassName($rootHwnd)
    }

    $color = Get-ScreenPixelColor -X $pt.X -Y $pt.Y

    return [PSCustomObject]@{
        CursorX     = $pt.X
        CursorY     = $pt.Y
        RelX        = if ($hasRect) { ($pt.X - $rect.Left) } else { $pt.X }
        RelY        = if ($hasRect) { ($pt.Y - $rect.Top) } else { $pt.Y }
        Color       = $color
        Handle      = $rootHwnd
        Title       = $title
        ClassName   = $cls
        ProcessName = $procName
        WindowLeft  = if ($hasRect) { $rect.Left } else { 0 }
        WindowTop   = if ($hasRect) { $rect.Top } else { 0 }
        WindowWidth = if ($hasRect) { $rect.Right - $rect.Left } else { 0 }
        WindowHeight = if ($hasRect) { $rect.Bottom - $rect.Top } else { 0 }
    }
}

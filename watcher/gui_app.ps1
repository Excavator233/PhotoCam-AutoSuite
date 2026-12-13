# gui_app.ps1 - PhotoCam-AutoSuite 二合一可视化控制台（PhotoCam 虚拟摄像头 + 弹窗监测自动点击器）
$ErrorActionPreference = "Stop"
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

. (Join-Path $PSScriptRoot "Win32Helper.ps1")

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# C# 异步子进程输出读取器（支持自定义前缀与工作目录，避免 PowerShell WinForms 死锁）
$runnerSource = @"
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Text;

public class SuiteProcessRunner
{
    private Process _proc;
    private readonly ConcurrentQueue<string> _queue = new ConcurrentQueue<string>();
    private string _prefix = "";

    public bool IsRunning
    {
        get { return _proc != null && !_proc.HasExited; }
    }

    public int? ExitCode { get { return _proc != null && _proc.HasExited ? (int?)_proc.ExitCode : null; } }
    public bool WaitForExit(int timeoutMs) { return _proc == null || _proc.WaitForExit(timeoutMs); }

    public int Start(string fileName, string arguments, string workingDirectory, string prefix, bool useUtf8)
    {
        if (IsRunning) throw new InvalidOperationException("进程正在运行，请勿重复启动");
        Stop();
        _prefix = prefix ?? "";
        var psi = new ProcessStartInfo();
        psi.FileName = fileName;
        psi.Arguments = arguments;
        if (!string.IsNullOrEmpty(workingDirectory))
        {
            psi.WorkingDirectory = workingDirectory;
        }
        psi.UseShellExecute = false;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        var enc = useUtf8 ? Encoding.UTF8 : Encoding.Default;
        psi.StandardOutputEncoding = enc;
        psi.StandardErrorEncoding = enc;
        psi.CreateNoWindow = true;

        _proc = new Process();
        _proc.StartInfo = psi;
        _proc.EnableRaisingEvents = true;
        _proc.OutputDataReceived += (s, e) => { if (e.Data != null) _queue.Enqueue(_prefix + e.Data); };
        _proc.ErrorDataReceived += (s, e) => { if (e.Data != null) _queue.Enqueue(_prefix + "[ERR] " + e.Data); };
        _proc.Exited += (s, e) => { _queue.Enqueue(_prefix + "进程已退出。"); };

        try { _proc.Start(); }
        catch { _proc.Dispose(); _proc = null; throw; }
        _proc.BeginOutputReadLine();
        _proc.BeginErrorReadLine();
        return _proc.Id;
    }

    public string[] DrainLines()
    {
        var list = new List<string>();
        string line;
        while (_queue.TryDequeue(out line))
        {
            list.Add(line);
        }
        return list.ToArray();
    }

    public void Stop()
    {
        if (_proc != null)
        {
            try
            {
                if (!_proc.HasExited)
                {
                    _proc.Kill();
                    _proc.WaitForExit(2000);
                }
            }
            catch { }
            finally
            {
                try { _proc.Dispose(); } catch { }
                _proc = null;
            }
        }
    }
}

// All network I/O runs off the WinForms thread; never follow redirects from a local port.
public sealed class SuiteWebClient : System.Net.WebClient
{
    public int TimeoutMs = 1500;
    protected override System.Net.WebRequest GetWebRequest(Uri address)
    {
        var request = (System.Net.HttpWebRequest)base.GetWebRequest(address);
        request.AllowAutoRedirect = false;
        request.KeepAlive = false;
        request.Proxy = null;
        request.Timeout = TimeoutMs;
        request.ReadWriteTimeout = TimeoutMs;
        return request;
    }
    public System.Threading.Tasks.Task<string> BeginRequest(string uri, string data)
    {
        Encoding = System.Text.Encoding.UTF8;
        Headers[System.Net.HttpRequestHeader.ContentType] = "application/json; charset=utf-8";
        return System.Threading.Tasks.Task.Factory.StartNew<string>(() =>
            data == null ? DownloadString(uri) : UploadString(uri, "POST", data));
    }
}
"@

Import-SuiteType 'SuiteProcessRunner' $runnerSource

# 路径初始化
$script:SuiteRoot     = Split-Path -Parent $PSScriptRoot
$script:PhotoCamDir   = Join-Path $script:SuiteRoot "photocam"
$script:PhotoCamExe   = Join-Path $script:PhotoCamDir "PhotoCam.exe"
$script:PhotoCamCfg   = Join-Path $script:PhotoCamDir "config.json"
$script:ActivePhotoDir = Join-Path $script:PhotoCamDir "photos"
$script:PhotoCamApi   = "http://127.0.0.1:8765"

$script:DefaultPhotoDir = $script:ActivePhotoDir
$script:StatePath = Join-Path $script:SuiteRoot 'local_state.json'
$script:RecentFolders = @()
$script:AutoCam = $true
$script:CamState = 'Stopped'
$script:CamOwned = $false
$script:CamRequest = $null
$script:ProbeAt = [DateTime]::MinValue
$script:StartDeadline = [DateTime]::MinValue
$script:CamPendingStart = $false
$script:WatchPending = $false
$script:CameraError = ''
$script:PreviewKey = ''
$script:RefWinWidth = $script:RefWinHeight = 0
$script:Failures = 0
$script:CamStopping = $false
$script:ClosePending = $false
$script:StopTargets = @()
$script:CamHasStatus = $false
$script:CamHealthError = ''
if (Test-Path -LiteralPath $script:PhotoCamCfg) {
    try {
        $pcfg = Get-Content -LiteralPath $script:PhotoCamCfg -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($pcfg.http.enabled -eq $false) { $script:CamHealthError = '控制台需要在 PhotoCam 配置中启用 HTTP。' }
        if ($pcfg.http -and $pcfg.http.port) {
            $script:PhotoCamApi = "http://127.0.0.1:$($pcfg.http.port)"
        }
        if ($pcfg.photos -and $pcfg.photos.directory) {
            $dirVal = [string]$pcfg.photos.directory
            if ([System.IO.Path]::IsPathRooted($dirVal)) {
                $script:ActivePhotoDir = $dirVal
            } else {
                $script:ActivePhotoDir = Join-Path $script:PhotoCamDir $dirVal
            }
        }
    } catch { $script:CamHealthError = "摄像头配置读取失败：$($_.Exception.Message)" }
} else { $script:CamHealthError = '未找到摄像头配置。' }

$script:ConfigPath    = Join-Path $PSScriptRoot "config.json"
$script:WatcherScript = Join-Path $PSScriptRoot "watch_and_click.ps1"
$script:CamRunner     = New-Object SuiteProcessRunner
$script:WatchRunner   = New-Object SuiteProcessRunner
$script:ClickSteps    = New-Object System.Collections.ArrayList

# 拾取状态机: None | Window | Point | SequencePoints | Button
$script:CaptureMode = "None"
$script:CapturePointIndex = 0
$script:F8WasDown = $false
$script:EscWasDown = $false
$script:VK_F8 = 0x77
$script:VK_ESC = 0x1B

# DPI 缩放适配
$tmpBmp = New-Object System.Drawing.Bitmap(1, 1)
$tmpG = [System.Drawing.Graphics]::FromImage($tmpBmp)
$script:DpiScale = [double]$tmpG.DpiX / 96.0
$tmpG.Dispose()
$tmpBmp.Dispose()
if ($script:DpiScale -lt 1.0) { $script:DpiScale = 1.0 }

function S([int]$px) {
    return [int][Math]::Round($px * $script:DpiScale)
}

function New-UiFont([float]$pxSize, [System.Drawing.FontStyle]$style = [System.Drawing.FontStyle]::Regular, [string]$family = "Microsoft YaHei UI") {
    return New-Object System.Drawing.Font($family, [float]($pxSize * $script:DpiScale), $style, [System.Drawing.GraphicsUnit]::Pixel)
}

# 调色板
$colCanvas   = [System.Drawing.Color]::FromArgb(245, 247, 250)
$colCard     = [System.Drawing.Color]::White
$colBorder   = [System.Drawing.Color]::FromArgb(221, 226, 234)
$colText     = [System.Drawing.Color]::FromArgb(30, 41, 59)
$colMuted    = [System.Drawing.Color]::FromArgb(100, 116, 139)
$colPrimary  = [System.Drawing.Color]::FromArgb(37, 99, 235)
$colSuccess  = [System.Drawing.Color]::FromArgb(15, 118, 110)
$colDanger   = [System.Drawing.Color]::FromArgb(220, 38, 38)
$colWarnBg   = [System.Drawing.Color]::FromArgb(254, 243, 199)
$colWarnText = [System.Drawing.Color]::FromArgb(146, 64, 14)
$colLogBg    = [System.Drawing.Color]::FromArgb(15, 23, 42)
$colLogText  = [System.Drawing.Color]::FromArgb(226, 232, 240)

$fontTitle = New-UiFont 18 ([System.Drawing.FontStyle]::Bold)
$fontCard  = New-UiFont 13 ([System.Drawing.FontStyle]::Bold)
$fontBody  = New-UiFont 12
$fontSmall = New-UiFont 11
$fontMono  = New-UiFont 12 ([System.Drawing.FontStyle]::Regular) "Consolas"

function New-FlatButton {
    param(
        [string]$Text,
        [int]$X, [int]$Y, [int]$W, [int]$H,
        [System.Drawing.Color]$BackColor = ([System.Drawing.Color]::FromArgb(241, 245, 249)),
        [System.Drawing.Color]$ForeColor = $colText
    )
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $Text
    $btn.Location = New-Object System.Drawing.Point((S $X), (S $Y))
    $btn.Size = New-Object System.Drawing.Size((S $W), (S $H))
    $btn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btn.FlatAppearance.BorderColor = $colBorder
    $btn.FlatAppearance.BorderSize = 1
    $btn.BackColor = $BackColor
    $btn.ForeColor = $ForeColor
    $btn.Font = $fontBody
    $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
    return $btn
}

function New-CardPanel {
    param([string]$Title, [int]$X, [int]$Y, [int]$W, [int]$H)
    $panel = New-Object System.Windows.Forms.Panel
    $panel.Location = New-Object System.Drawing.Point((S $X), (S $Y))
    $panel.Size = New-Object System.Drawing.Size((S $W), (S $H))
    $panel.BackColor = $colCard
    $panel.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $Title
    $lbl.AutoSize = $true
    $lbl.Location = New-Object System.Drawing.Point((S 12), (S 8))
    $lbl.Font = $fontCard
    $lbl.ForeColor = $colText
    $panel.Controls.Add($lbl)
    return $panel
}

function Add-Label {
    param($Parent, [string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 22, $Font = $fontSmall, $Color = $colMuted)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point((S $X), (S $Y))
    $l.Size = New-Object System.Drawing.Size((S $W), (S $H))
    $l.Font = $Font
    $l.ForeColor = $Color
    $l.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $Parent.Controls.Add($l)
    return $l
}

function Add-TextBox {
    param($Parent, [int]$X, [int]$Y, [int]$W, [int]$H = 24, [string]$Text = "", [bool]$Multiline = $false, $Font = $fontBody)
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Location = New-Object System.Drawing.Point((S $X), (S $Y))
    $tb.Size = New-Object System.Drawing.Size((S $W), (S $H))
    $tb.Text = $Text
    $tb.Font = $Font
    $tb.ForeColor = $colText
    $tb.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    if ($Multiline) {
        $tb.Multiline = $true
        $tb.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $tb.AcceptsReturn = $true
    }
    $Parent.Controls.Add($tb)
    return $tb
}

# 主窗体
$form = New-Object System.Windows.Forms.Form
$form.Text = "PhotoCam-AutoSuite - 虚拟摄像头 + 弹窗监测 二合一控制台"
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
$form.ClientSize = New-Object System.Drawing.Size((S 932), (S 836))
$form.StartPosition = "CenterScreen"
$form.BackColor = $colCanvas
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$workArea = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$clientW = [Math]::Min((S 932), $workArea.Width - 24)
$clientH = [Math]::Min((S 836), $workArea.Height - 48)
if ($clientH -lt (S 836) -or $clientW -lt (S 932)) {
    $form.AutoScroll = $true
    $form.AutoScrollMinSize = New-Object Drawing.Size((S 932), (S 836))
    $form.ClientSize = New-Object Drawing.Size([Math]::Min(($clientW + 20), ($workArea.Width - 24)), $clientH)
}

# ==================== 顶部标题栏 ====================
$header = New-Object System.Windows.Forms.Panel
$header.Location = New-Object System.Drawing.Point(0, 0)
$header.Size = New-Object System.Drawing.Size((S 932), (S 52))
$header.BackColor = $colCard
$form.Controls.Add($header)

$lblAppTitle = New-Object System.Windows.Forms.Label
$lblAppTitle.Text = "PhotoCam-AutoSuite"
$lblAppTitle.AutoSize = $true
$lblAppTitle.Location = New-Object System.Drawing.Point((S 16), (S 13))
$lblAppTitle.Font = $fontTitle
$lblAppTitle.ForeColor = $colText
$header.Controls.Add($lblAppTitle)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = "● 待机中"
$lblStatus.Location = New-Object System.Drawing.Point((S 232), (S 14))
$lblStatus.Size = New-Object System.Drawing.Size((S 282), (S 24))
$lblStatus.AutoEllipsis = $true
$chkAutoCam = New-Object Windows.Forms.CheckBox
$chkAutoCam.Text = '启动监测时联动摄像头'
$chkAutoCam.Location = New-Object Drawing.Point((S 520), (S 14))
$chkAutoCam.Size = New-Object Drawing.Size((S 170), (S 24))
$chkAutoCam.Font = $fontBody
$chkAutoCam.ForeColor = $colText
$header.Controls.Add($chkAutoCam)
$lblStatus.Font = $fontBody
$lblStatus.ForeColor = $colMuted
$lblStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$header.Controls.Add($lblStatus)

$btnSave = New-FlatButton -Text "保存配置" -X 692 -Y 10 -W 96 -H 32
$header.Controls.Add($btnSave)

$btnStartStop = New-FlatButton -Text "启动弹窗监测" -X 798 -Y 10 -W 120 -H 32 -BackColor $colPrimary -ForeColor ([System.Drawing.Color]::White)
$btnStartStop.FlatAppearance.BorderColor = $colPrimary
$header.Controls.Add($btnStartStop)

# ==================== 卡片 0: PhotoCam 虚拟摄像头控制 ====================
$cardCam = New-CardPanel -Title "0. OBS 虚拟摄像头" -X 14 -Y 62 -W 904 -H 94
$form.Controls.Add($cardCam)

$lblCamStatus = Add-Label $cardCam '正在检查本机服务…' 168 5 578 23 $fontBody $colMuted
$lblCamStatus.AutoEllipsis = $true
$lblCamStatus.UseMnemonic = $false
$lblCamStatus.BringToFront()

$btnCamToggle = New-FlatButton -Text "启动虚拟摄像头" -X 14 -Y 34 -W 132 -H 28 -BackColor $colSuccess -ForeColor ([System.Drawing.Color]::White)
$btnCamToggle.FlatAppearance.BorderColor = $colSuccess
$btnPickFolder = New-FlatButton -Text "浏览图库…" -X 156 -Y 34 -W 126 -H 28 -BackColor ([System.Drawing.Color]::FromArgb(239, 246, 255)) -ForeColor $colPrimary
$btnCamRandom  = New-FlatButton -Text "随机切图" -X 296 -Y 34 -W 84 -H 28
$btnCamNext    = New-FlatButton -Text "下一张" -X 388 -Y 34 -W 74 -H 28
$btnCamReload  = New-FlatButton -Text "重载图库" -X 470 -Y 34 -W 84 -H 28
$btnCamStatus  = New-FlatButton -Text "查当前状态" -X 562 -Y 34 -W 94 -H 28
$cardCam.Controls.AddRange(@($btnCamToggle, $btnPickFolder, $btnCamRandom, $btnCamNext, $btnCamReload, $btnCamStatus))

$btnOpenFolder = New-FlatButton '打开目录' 664 34 82 28
$cardCam.Controls.Add($btnOpenFolder)
Add-Label $cardCam '当前图库' 14 65 60 22 $fontSmall $colMuted | Out-Null
$cmbPhotoDir = New-Object Windows.Forms.ComboBox
$cmbPhotoDir.Location = New-Object Drawing.Point((S 78), (S 65))
$cmbPhotoDir.Size = New-Object Drawing.Size((S 668), (S 24))
$cmbPhotoDir.Font = $fontSmall
$cmbPhotoDir.DropDownStyle = 'DropDown'
$cmbPhotoDir.MaxDropDownItems = 10
$cardCam.Controls.Add($cmbPhotoDir)
$picPreview = New-Object Windows.Forms.PictureBox
$picPreview.Location = New-Object Drawing.Point((S 760), (S 10))
$picPreview.Size = New-Object Drawing.Size((S 128), (S 72))
$picPreview.SizeMode = 'Zoom'
$picPreview.BackColor = $colLogBg
$picPreview.AccessibleName = '当前原图缩略图，不含摄像头裁切'
$cardCam.Controls.Add($picPreview)

# ==================== 卡片 1: 绑定窗口与时序参数 ====================
$cardWin = New-CardPanel -Title "1. 绑定目标窗口与轮询参数" -X 14 -Y 166 -W 904 -H 112
$form.Controls.Add($cardWin)
$btnSize = New-FlatButton '检测/还原尺寸' 766 5 122 25
$cardWin.Controls.Add($btnSize)
$btnSize.BringToFront()
$lblRefSize = Add-Label $cardWin '尚未记录尺寸' 478 6 278 22 $fontSmall $colMuted

Add-Label $cardWin "标题包含" 14 38 62 | Out-Null
$txtTitle = Add-TextBox $cardWin 78 36 190 24

Add-Label $cardWin "进程名" 278 38 48 | Out-Null
$txtProcess = Add-TextBox $cardWin 328 36 115 24

Add-Label $cardWin "窗口类名" 452 38 60 | Out-Null
$txtClass = Add-TextBox $cardWin 514 36 144 24

$btnPickWin = New-FlatButton -Text "F8 拾取窗口" -X 668 -Y 34 -W 106 -H 28 -BackColor ([System.Drawing.Color]::FromArgb(239, 246, 255)) -ForeColor $colPrimary
$cardWin.Controls.Add($btnPickWin)

$btnListWin = New-FlatButton -Text "列表选窗" -X 782 -Y 34 -W 106 -H 28 -BackColor ([System.Drawing.Color]::FromArgb(240, 253, 250)) -ForeColor $colSuccess
$cardWin.Controls.Add($btnListWin)

Add-Label $cardWin "轮询(ms)" 14 74 62 | Out-Null
$txtPoll = Add-TextBox $cardWin 78 72 68 24

Add-Label $cardWin "二次确认(ms)" 164 74 86 | Out-Null
$txtConfirm = Add-TextBox $cardWin 252 72 68 24

Add-Label $cardWin "复检等待(ms)" 338 74 86 | Out-Null
$txtVerify = Add-TextBox $cardWin 426 72 68 24

Add-Label $cardWin "最大重试(0=无限)" 512 74 112 | Out-Null
$txtMaxRetry = Add-TextBox $cardWin 626 72 56 24

Add-Label $cardWin "RGB容差(±)" 702 74 78 | Out-Null
$txtTolerance = Add-TextBox $cardWin 784 72 56 24

# ==================== 卡片 2: 固定 3 个特征点 (GetPixel) ====================
$cardPts = New-CardPanel -Title "2. 自定义 3 个相对坐标特征点（全部命中才触发）" -X 14 -Y 288 -W 904 -H 160
$form.Controls.Add($cardPts)

$btnPickAll3 = New-FlatButton -Text "一键连续拾取 1→2→3 (F8)" -X 560 -Y 6 -W 196 -H 26 -BackColor ([System.Drawing.Color]::FromArgb(239, 246, 255)) -ForeColor $colPrimary
$cardPts.Controls.Add($btnPickAll3)
$btnPickAll3.BringToFront()

$btnTestPixels = New-FlatButton -Text "立即测试取色" -X 766 -Y 6 -W 122 -H 26 -BackColor ([System.Drawing.Color]::FromArgb(240, 253, 250)) -ForeColor $colSuccess
$cardPts.Controls.Add($btnTestPixels)
$btnTestPixels.BringToFront()

$script:PointRows = @()
for ($i = 0; $i -lt 3; $i++) {
    $rowY = 42 + ($i * 38)
    Add-Label $cardPts ("特征点 " + ($i + 1)) 14 ($rowY + 2) 60 22 $fontBody $colText | Out-Null

    $swatch = New-Object System.Windows.Forms.Panel
    $swatch.Location = New-Object System.Drawing.Point((S 78), (S ($rowY + 1)))
    $swatch.Size = New-Object System.Drawing.Size((S 32), (S 24))
    $swatch.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $swatch.BackColor = [System.Drawing.Color]::White
    $cardPts.Controls.Add($swatch)

    Add-Label $cardPts "dx:" 124 ($rowY + 2) 26 | Out-Null
    $tbDx = Add-TextBox $cardPts 150 $rowY 64 24 "0" $false $fontMono

    Add-Label $cardPts "dy:" 226 ($rowY + 2) 26 | Out-Null
    $tbDy = Add-TextBox $cardPts 252 $rowY 64 24 "0" $false $fontMono

    Add-Label $cardPts "R:" 334 ($rowY + 2) 20 | Out-Null
    $tbR = Add-TextBox $cardPts 354 $rowY 50 24 "255" $false $fontMono

    Add-Label $cardPts "G:" 416 ($rowY + 2) 20 | Out-Null
    $tbG = Add-TextBox $cardPts 436 $rowY 50 24 "255" $false $fontMono

    Add-Label $cardPts "B:" 498 ($rowY + 2) 20 | Out-Null
    $tbB = Add-TextBox $cardPts 518 $rowY 50 24 "255" $false $fontMono

    $lblHex = Add-Label $cardPts "#FFFFFF" 580 ($rowY + 2) 76 22 $fontMono $colMuted

    $btnPickSingle = New-FlatButton -Text ("F8 拾取点" + ($i + 1)) -X 654 -Y ($rowY - 1) -W 96 -H 27
    $btnPickSingle.Tag = $i
    $cardPts.Controls.Add($btnPickSingle)

    $lblLive = Add-Label $cardPts "未测试" 757 ($rowY + 2) 134 22 $fontSmall $colMuted

    $rowObj = [PSCustomObject]@{
        Index   = $i
        Swatch  = $swatch
        Dx      = $tbDx
        Dy      = $tbDy
        R       = $tbR
        G       = $tbG
        B       = $tbB
        HexLbl  = $lblHex
        LiveLbl = $lblLive
        PickBtn = $btnPickSingle
    }
    $script:PointRows += $rowObj

    $updateSwatchHandler = {
        param($sender, $e)
        $rObj = $script:PointRows[[int]$sender.Tag]
        $rv = 0; $gv = 0; $bv = 0
        if ([int]::TryParse($rObj.R.Text, [ref]$rv) -and [int]::TryParse($rObj.G.Text, [ref]$gv) -and [int]::TryParse($rObj.B.Text, [ref]$bv)) {
            $rv = [Math]::Max(0, [Math]::Min(255, $rv))
            $gv = [Math]::Max(0, [Math]::Min(255, $gv))
            $bv = [Math]::Max(0, [Math]::Min(255, $bv))
            $rObj.Swatch.BackColor = [System.Drawing.Color]::FromArgb($rv, $gv, $bv)
            $rObj.HexLbl.Text = ("#{0:X2}{1:X2}{2:X2}" -f $rv, $gv, $bv)
        }
    }
    $tbR.Tag = $i; $tbG.Tag = $i; $tbB.Tag = $i
    $tbR.Add_TextChanged($updateSwatchHandler)
    $tbG.Add_TextChanged($updateSwatchHandler)
    $tbB.Add_TextChanged($updateSwatchHandler)

    $btnPickSingle.Add_Click({
        param($sender, $e)
        Start-CaptureMode -Mode "Point" -PointIdx ([int]$sender.Tag)
    })
}

# ==================== 卡片 3 (左): PowerShell 命令 ====================
$cardPs = New-CardPanel -Title "3. PowerShell 动作" -X 14 -Y 458 -W 436 -H 188
$form.Controls.Add($cardPs)

$chkPsEnabled = New-Object System.Windows.Forms.CheckBox
$chkPsEnabled.Text = "启用"
$chkPsEnabled.Location = New-Object System.Drawing.Point((S 360), (S 7))
$chkPsEnabled.Size = New-Object System.Drawing.Size((S 64), (S 22))
$chkPsEnabled.Font = $fontSmall
$chkPsEnabled.Checked = $true
$cardPs.Controls.Add($chkPsEnabled)
$chkPsEnabled.BringToFront()

$btnFillRandom = New-FlatButton '填入:随机切图' 156 5 102 26
$btnFillNext = New-FlatButton '填入:下一张' 263 5 90 26
$cardPs.Controls.AddRange(@($btnFillRandom,$btnFillNext))
$txtPsCmds = Add-TextBox $cardPs 12 36 410 138 "" $true $fontMono
$txtPsCmds.Height = S 138

# ==================== 卡片 4 (右): 点击按钮序列 ====================
$cardBtns = New-CardPanel -Title "4. 点击步骤 · 双击编辑" -X 462 -Y 458 -W 456 -H 188
$form.Controls.Add($cardBtns)
$chkRestore = New-Object Windows.Forms.CheckBox
$chkRestore.Text = '点击后鼠标归位'
$chkRestore.Location = New-Object Drawing.Point((S 312), (S 6))
$chkRestore.Size = New-Object Drawing.Size((S 132), (S 23))
$chkRestore.Checked = $true
$chkRestore.Font = $fontBody
$cardBtns.Controls.Add($chkRestore)

$lvSteps = New-Object System.Windows.Forms.ListView
$lvSteps.Location = New-Object System.Drawing.Point((S 12), (S 36))
$lvSteps.Size = New-Object System.Drawing.Size((S 430), (S 102))
$lvSteps.View = [System.Windows.Forms.View]::Details
$lvSteps.FullRowSelect = $true
$lvSteps.GridLines = $true
$lvSteps.MultiSelect = $false
$lvSteps.HideSelection = $false
$lvSteps.Font = $fontSmall
[void]$lvSteps.Columns.Add("#", (S 28))
[void]$lvSteps.Columns.Add("按钮名", (S 94))
[void]$lvSteps.Columns.Add("坐标 (x,y)", (S 96))
[void]$lvSteps.Columns.Add("按键", (S 60))
[void]$lvSteps.Columns.Add("前/后延迟ms", (S 118))
$cardBtns.Controls.Add($lvSteps)

$btnAddBtn = New-FlatButton -Text "F8 拾取按钮" -X 12 -Y 146 -W 112 -H 30 -BackColor ([System.Drawing.Color]::FromArgb(239, 246, 255)) -ForeColor $colPrimary
$btnEditStep = New-FlatButton '编辑' 130 146 59 30
$btnMoveUp = New-FlatButton '上移' 194 146 58 30
$btnMoveDn = New-FlatButton '下移' 257 146 58 30
$btnDelBtn = New-FlatButton '删除' 320 146 58 30
$btnClrBtn = New-FlatButton '清空' 383 146 58 30
$cardBtns.Controls.AddRange(@($btnAddBtn, $btnEditStep, $btnMoveUp, $btnMoveDn, $btnDelBtn, $btnClrBtn))

# ==================== 卡片 5: 实时双路日志 ====================
$cardLog = New-CardPanel -Title "5. 实时运行日志（PhotoCam + 弹窗监测）" -X 14 -Y 656 -W 904 -H 168
$form.Controls.Add($cardLog)

$btnClearLog = New-FlatButton -Text "清空日志" -X 806 -Y 5 -W 84 -H 24
$cardLog.Controls.Add($btnClearLog)
$btnClearLog.BringToFront()

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point((S 12), (S 34))
$txtLog.Size = New-Object System.Drawing.Size((S 878), (S 122))
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$txtLog.BackColor = $colLogBg
$txtLog.ForeColor = $colLogText
$txtLog.Font = $fontMono
$txtLog.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$cardLog.Controls.Add($txtLog)

# ==================== 辅助方法 ====================
function Append-GuiLog([string]$msg) {
    $ts = (Get-Date).ToString("HH:mm:ss")
    if ($txtLog.TextLength -gt 28000) {
        $txtLog.Text = $txtLog.Text.Substring($txtLog.TextLength - 14000)
    }
    $txtLog.AppendText("[$ts] $msg`r`n")
}

function Set-StatusBanner([string]$text, [System.Drawing.Color]$fg, [System.Drawing.Color]$bg) {
    $lblStatus.Text = $text
    $lblStatus.ForeColor = $fg
    $lblStatus.BackColor = $bg
}

function Write-AtomicJson($Path, $Value) {
    $temp = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $json = ConvertTo-Json -InputObject $Value -Depth 64
        [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Get-PhotoFolder([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    try {
        $path = $Path.Trim().Trim('"')
        if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $script:PhotoCamDir $path }
        $dir = [IO.DirectoryInfo]::new($path)
        if ($dir.Exists) {
            if ($dir.Parent) { return $dir.FullName.TrimEnd('\','/') }
            return $dir.FullName
        }
    } catch { return }
}

function Set-FolderHistory([string]$Path) {
    $recent = @()
    foreach ($item in (@($Path) + $script:RecentFolders)) {
        $valid = Get-PhotoFolder $item
        if ($valid -and $recent -notcontains $valid) { $recent += $valid }
        if ($recent.Count -ge 10) { break }
    }
    $default = Get-PhotoFolder $script:DefaultPhotoDir
    if ($default -and $recent -notcontains $default) {
        $recent = @($recent | Select-Object -First 9) + $default
    }
    $script:RecentFolders = $recent
    $cmbPhotoDir.BeginUpdate()
    try {
        $cmbPhotoDir.Items.Clear()
        foreach ($item in $recent) { [void]$cmbPhotoDir.Items.Add($item) }
        $cmbPhotoDir.Text = $Path
    } finally { $cmbPhotoDir.EndUpdate() }
}

function Save-LocalState {
    try {
        Write-AtomicJson $script:StatePath ([ordered]@{
            last_photo_dir = $script:ActivePhotoDir
            recent_folders = @($script:RecentFolders)
            auto_start_cam_with_watcher = $chkAutoCam.Checked
        })
    } catch { Append-GuiLog "保存图库历史失败：$($_.Exception.Message)" }
}

function Initialize-LocalState {
    $configured = Get-PhotoFolder $script:ActivePhotoDir
    if ([IO.File]::Exists($script:StatePath)) {
        try {
            $state = [IO.File]::ReadAllText($script:StatePath) | ConvertFrom-Json
            $script:RecentFolders = @($state.recent_folders)
            if ($state.auto_start_cam_with_watcher -is [bool]) { $script:AutoCam = $state.auto_start_cam_with_watcher }
            $last = Get-PhotoFolder $state.last_photo_dir
            if ($last) { $configured = $last }
            elseif ($state.last_photo_dir) { Append-GuiLog '上次图库不可用，已回退到配置目录。' }
        } catch { Append-GuiLog '无法读取图库历史，改用默认设置。' }
    }
    $script:ActivePhotoDir = if ($configured) { $configured } else { $script:DefaultPhotoDir }
    $chkAutoCam.Checked = $script:AutoCam
    Set-FolderHistory $script:ActivePhotoDir
}

function Apply-PhotoFolder([string]$Path) {
    $script:ActivePhotoDir = $Path
    Set-FolderHistory $Path
    Save-LocalState
    Append-GuiLog "当前图库：$Path"
}

function Update-Preview($Status) {
    $key = if ($Status.name) { "$($Status.folder)\$($Status.name)" } else { '' }
    if ($script:PreviewKey -eq $key) { return }
    $script:PreviewKey = $key
    $old = $picPreview.Image
    $picPreview.Image = $null
    if ($old) { $old.Dispose() }
    if (-not $key) { return }
    $src = $stream = $null
    try {
        $base = [IO.Path]::GetFullPath($Status.folder).TrimEnd('\') + '\'
        $path = [IO.Path]::GetFullPath($key)
        if (-not $path.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) -or $path -notmatch '\.(jpe?g|png|bmp|webp)$') { return }
        $stream = [IO.MemoryStream]::new([IO.File]::ReadAllBytes($path))
        $src = [Drawing.Image]::FromStream($stream)
        $ratio = [Math]::Min($picPreview.Width / $src.Width, $picPreview.Height / $src.Height)
        $w = [Math]::Max(1, [int]($src.Width * $ratio))
        $h = [Math]::Max(1, [int]($src.Height * $ratio))
        $picPreview.Image = [Drawing.Bitmap]::new($src, $w, $h)
    } catch { Append-GuiLog '原图暂时无法预览，推流状态请看上方。' }
    finally { if ($src) { $src.Dispose() }; if ($stream) { $stream.Dispose() } }
}

function Try-ApplyStagedPhotoCamExe {
    $new = Join-Path $script:PhotoCamDir 'PhotoCam.new.exe'
    if (-not [IO.File]::Exists($new) -or (Get-Process -Name PhotoCam -ErrorAction SilentlyContinue)) { return }
    try {
        if ([IO.File]::Exists($script:PhotoCamExe)) { [IO.File]::Replace($new, $script:PhotoCamExe, [NullString]::Value) }
        else { [IO.File]::Move($new, $script:PhotoCamExe) }
        Append-GuiLog '已在服务空闲时更新 PhotoCam。'
    } catch { Append-GuiLog "程序暂时无法升级，保留待更新文件：$($_.Exception.Message)" }
}

function Update-CamControls {
    $ready = $script:CamState -eq 'Running'
    $hasService = $ready -or $script:CamRunner.IsRunning -or $script:CamHasStatus
    $busy = $script:CamStopping -or ($script:CamRequest -and -not $script:CamRequest.Silent)
    $btnCamToggle.Enabled = -not $script:CamStopping -and -not $script:CamPendingStart
    $btnCamToggle.Text = if ($script:CamStopping) { '正在释放…' } elseif ($hasService) { '停止虚拟摄像头' } else { '启动虚拟摄像头' }
    $btnCamToggle.BackColor = if ($hasService) { $colDanger } else { $colSuccess }
    $btnCamToggle.FlatAppearance.BorderColor = $btnCamToggle.BackColor
    foreach ($button in @($btnCamRandom,$btnCamNext,$btnCamReload)) { $button.Enabled = $ready -and -not $busy }
    $btnCamStatus.Enabled = -not $busy
    $btnPickFolder.Enabled = $cmbPhotoDir.Enabled = -not $busy -and $script:CamState -ne 'Starting'
    if ($script:CamStopping) { $lblCamStatus.Text = '正在等待摄像头释放…'; $lblCamStatus.ForeColor = $colMuted }
}

function Set-CameraState([string]$State, [string]$Text) {
    $script:CamState = $State
    $lblCamStatus.Text = $Text
    $lblCamStatus.ForeColor = switch ($State) {
        'Running' { $colSuccess }
        'Starting' { $colWarnText }
        'Error' { $colDanger }
        default { $colMuted }
    }
    if ($State -in @('Stopped','Error')) {
        Update-Preview $null
        if ($script:WatchPending) {
            $script:WatchPending = $false
            $btnStartStop.Text = '启动弹窗监测'
            Set-StatusBanner '● 摄像头未就绪，未启动监测' $colWarnText $colWarnBg
        }
    }
    Update-CamControls
}

function Start-CamRequest([string]$Action, [bool]$Silent = $false, [string]$Folder = '') {
    if ($script:CamRequest) {
        if ($script:CamRequest.Silent -and $Action -eq 'status') {
            if (-not $Silent) { $script:CamRequest.Silent = $false }
            return
        }
        if ($Action -ne 'shutdown' -and -not $script:CamRequest.Silent) { return }
        # A single queued UI action takes precedence over the next periodic check.
        if ($Action -ne 'shutdown') {
            $script:QueuedCamAction = @($Action, $Folder)
            $script:CamRequest.Silent = $false
            Update-CamControls
            return
        }
    }
    $client = [SuiteWebClient]::new()
    $client.TimeoutMs = switch ($Action) { 'folder' { 60000 }; 'reload' { 60000 }; 'shutdown' { 1200 }; default { 3000 } }
    $body = if ($Action -eq 'folder') { @{path=$Folder} | ConvertTo-Json -Compress } elseif ($Action -ne 'status') { '{}' } else { [NullString]::Value }
    $task = $client.BeginRequest("$($script:PhotoCamApi)/$Action", $body)
    $script:CamRequest = [PSCustomObject]@{Task=$task; Client=$client; Action=$Action; Silent=$Silent; Folder=$Folder}
    Update-CamControls
}

function Start-LocalCamera {
    try {
        if ($script:CamHealthError) { throw $script:CamHealthError }
        if ($script:CamRunner.IsRunning) { return }
        Try-ApplyStagedPhotoCamExe
        if (-not [IO.File]::Exists($script:PhotoCamExe)) { throw '未找到 PhotoCam.exe' }
        $dir = Get-PhotoFolder $script:ActivePhotoDir
        if (-not $dir) { throw '图库已不可用，请重新选择。' }
        # A trailing backslash before a quote must be escaped for Windows argv.
        $dirArg = $dir -replace '\\$', '\\'
        $camArgs = '--config "{0}" --dir "{1}"' -f $script:PhotoCamCfg, $dirArg
        $cid = $script:CamRunner.Start($script:PhotoCamExe, $camArgs, $script:PhotoCamDir, '[PhotoCam] ', $false)
        $script:CamOwned = $true
        $script:Failures = 0
        $script:StartDeadline = [DateTime]::UtcNow.AddSeconds(60)
        $script:ProbeAt = [DateTime]::UtcNow.AddMilliseconds(350)
        Set-CameraState 'Starting' '启动中 · 等待驱动和首帧…'
        Append-GuiLog "正在启动 PhotoCam，PID=$cid。"
    } catch {
        Set-CameraState 'Error' "启动失败：$($_.Exception.Message)"
        Append-GuiLog $lblCamStatus.Text
    }
}

function Request-CameraStart {
    if ($script:CamStopping -or $script:CamPendingStart) { return }
    if ($script:CamHealthError) { Set-CameraState 'Error' $script:CamHealthError; return }
    $script:CamPendingStart = $true
    Set-CameraState 'Starting' '检查本机是否已有摄像头服务…'
    Start-CamRequest 'status' $true
}

function Request-CameraStop {
    if ($script:CamStopping) { return }
    $script:CamStopping = $true
    if ($script:CamRequest) {
        try { $script:CamRequest.Client.Dispose() } catch { }
        $script:CamRequest = $null
    }
    $script:CamPendingStart = $false
    $script:QueuedCamAction = $null
    $script:StopTargets = @()
    if (-not $script:CamOwned) {
        $script:StopTargets = @(Get-Process -Name PhotoCam -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $script:PhotoCamExe })
    }
    $script:StopDeadline = [DateTime]::UtcNow.AddMilliseconds(1500)
    if ($script:CamHasStatus) { Start-CamRequest 'shutdown' }
    else { $script:StopDeadline = [DateTime]::UtcNow }
    Update-CamControls
}

function Complete-CameraStop {
    $owned = $script:CamOwned
    $alive = @($script:StopTargets | Where-Object { -not $_.HasExited })
    if ($owned) {
        if (-not $script:CamRunner.WaitForExit(0) -and [DateTime]::UtcNow -lt $script:StopDeadline) { return }
        if ($script:CamRunner.IsRunning) { Append-GuiLog '服务未及时退出，停止本台启动的子进程。' }
        $script:CamRunner.Stop()
    } elseif ($alive.Count) {
        if ([DateTime]::UtcNow -lt $script:StopDeadline) { return }
        $script:StopDeadline = [DateTime]::MaxValue
        $answer = [Windows.Forms.MessageBox]::Show($form, "外部 PhotoCam 可能是旧版或尚未退出。是否结束本目录的外部进程 $($alive.Id -join ', ')？`n这会中断推流，并在空闲后应用待安装更新。", '确认停止外部摄像头', 'YesNo', 'Warning', 'Button2')
        if ($answer -eq 'Yes') {
            foreach ($proc in $alive) {
                try {
                    if (-not $proc.HasExited -and [string]::Equals($proc.Path, $script:PhotoCamExe, [StringComparison]::OrdinalIgnoreCase)) {
                        Stop-Process -InputObject $proc -Force -ErrorAction Stop
                        try { [void]$proc.WaitForExit(1500) } catch { }
                    }
                } catch { Append-GuiLog "外部进程未停止：$($_.Exception.Message)" }
            }
        } else { Append-GuiLog '未强制停止外部服务。' }
    }
    $script:CamOwned = $script:CamHasStatus = $script:CamStopping = $false
    $script:StopTargets = @()
    $script:ProbeAt = [DateTime]::UtcNow.AddMilliseconds(600)
    Set-CameraState 'Stopped' '已断开 · 正在检查本机服务'
    Try-ApplyStagedPhotoCamExe
    if ($script:ClosePending) { $form.Close() }
}

function Receive-CamStatus($Status) {
    if ($Status.ok -ne $true -or $Status.running -isnot [bool] -or $null -eq $Status.frames_sent -or
        $null -eq $Status.count -or -not $Status.folder -or $null -eq $Status.resolution) {
        throw '本机端口返回了非 PhotoCam 状态，请检查端口。'
    }
    $script:CamHasStatus = $true
    $script:CamPendingStart = $false
    $script:Failures = 0
    if (-not $Status.running -or $Status.frames_sent -lt 1 -or $Status.loading) {
        Set-CameraState 'Starting' '启动中 · 等待图库加载与首帧输出…'
        return
    }
    if ($script:ActivePhotoDir -ne $Status.folder) {
        $script:ActivePhotoDir = [string]$Status.folder
        Set-FolderHistory $script:ActivePhotoDir
    }
    $source = if ($script:CamOwned) { '本台托管' } else { '已接管外部实例' }
    $photo = if ($Status.count) { "$([int]$Status.index+1)/$($Status.count) · $($Status.zoom_percent)% · $($Status.name)" } else { '空图库 · 占位画面' }
    Set-CameraState 'Running' "推流中 [$source]  $($Status.measured_fps) FPS  $photo"
    Update-Preview $Status
    if ($script:WatchPending) { Start-WatcherService }
}

function Update-Camera {
    $req = $script:CamRequest
    if ($req -and $req.Task.IsCompleted) {
        $script:CamRequest = $null
        $req.Client.Dispose()
        if (-not $script:CamStopping -and $req.Action -ne 'shutdown') {
            try {
                $json = $req.Task.GetAwaiter().GetResult()
                $res = $json | ConvertFrom-Json
                if ($res.stopping -eq $true) { return }
                if ($req.Action -eq 'reload') { $script:PreviewKey = 'reload' }
                Receive-CamStatus $res
                if ($req.Action -eq 'folder') { Apply-PhotoFolder $res.folder }
                if (-not $req.Silent) { Append-GuiLog "[PhotoCam /$($req.Action)] $($lblCamStatus.Text)" }
            } catch {
                $cause = $_.Exception.GetBaseException()
                $offline = $cause -is [Net.Sockets.SocketException] -and $cause.SocketErrorCode -eq 'ConnectionRefused'
                if ($script:CamPendingStart) {
                    $script:CamPendingStart = $false
                    if ($offline) { Start-LocalCamera }
                    else { Set-CameraState 'Error' "无法确认本机服务：$($cause.Message)" }
                } elseif ($req.Action -ne 'status') {
                    $cmbPhotoDir.Text = $script:ActivePhotoDir
                    Append-GuiLog "[PhotoCam /$($req.Action)] 操作失败：$($cause.Message)"
                } elseif ($script:CamOwned -and -not $script:CamHasStatus -and [DateTime]::UtcNow -lt $script:StartDeadline) {
                    # The single-file executable may still be unpacking.
                } elseif ($script:CamHasStatus -or $script:CamOwned) {
                    $script:Failures++
                    if ($script:Failures -ge 2) {
                        $script:CamHasStatus = $false
                        Set-CameraState 'Error' "摄像头失联：$($cause.Message)"
                    }
                } elseif ($script:CamState -ne 'Error') {
                    if ($offline) { Set-CameraState 'Stopped' "未启动 · $($script:PhotoCamApi)" }
                    else { Set-CameraState 'Error' $cause.Message }
                }
                if (-not $req.Silent -and $req.Action -eq 'status') { Append-GuiLog "状态查询失败：$($cause.Message)" }
            }
        }
        $interval = if ($script:CamState -eq 'Starting') { 400 } elseif ($script:CamState -eq 'Running') { 1500 } else { 4500 }
        $script:ProbeAt = [DateTime]::UtcNow.AddMilliseconds($interval)
        Update-CamControls
    }
    if ($script:CamStopping) { Complete-CameraStop; return }
    if ($script:CamOwned -and -not $script:CamRunner.IsRunning) {
        $script:CamOwned = $script:CamHasStatus = $false
        Set-CameraState 'Error' "摄像头进程退出，代码 $($script:CamRunner.ExitCode) · 请查看日志"
        Append-GuiLog $lblCamStatus.Text
    }
    if (-not $script:CamRequest -and $script:QueuedCamAction) {
        $queued = $script:QueuedCamAction
        $script:QueuedCamAction = $null
        if ($script:CamState -eq 'Running') { Start-CamRequest $queued[0] $false $queued[1] }
    } elseif (-not $script:CamRequest -and -not $script:CamHealthError -and [DateTime]::UtcNow -ge $script:ProbeAt) {
        Start-CamRequest 'status' $true
    }
}

function Select-PhotoFolder([string]$Path) {
    $valid = Get-PhotoFolder $Path
    if (-not $valid) {
        Append-GuiLog '图库目录无效或不可访问，保留上次选择。'
        $cmbPhotoDir.Text = $script:ActivePhotoDir
        return
    }
    if ($script:CamState -eq 'Running') { Start-CamRequest 'folder' $false $valid }
    else { Apply-PhotoFolder $valid }
}

function Refresh-StepsListView {
    $lvSteps.Items.Clear()
    for ($i = 0; $i -lt $script:ClickSteps.Count; $i++) {
        $st = $script:ClickSteps[$i]
        $item = New-Object System.Windows.Forms.ListViewItem(($i + 1).ToString())
        [void]$item.SubItems.Add($st.name)
        [void]$item.SubItems.Add("($($st.x), $($st.y))")
        [void]$item.SubItems.Add("$($st.button) x$($st.clicks)")
        [void]$item.SubItems.Add("$($st.delay_before_ms) / $($st.delay_after_ms)")
        [void]$lvSteps.Items.Add($item)
    }
}

function Start-CaptureMode {
    param([string]$Mode, [int]$PointIdx = 0)
    $script:CaptureMode = $Mode
    $script:CapturePointIndex = $PointIdx
    $script:F8WasDown = [Win32NativeV2]::IsKeyDown($script:VK_F8)
    $script:EscWasDown = [Win32NativeV2]::IsKeyDown($script:VK_ESC)

    switch ($Mode) {
        "Window" {
            Set-StatusBanner "● 拾取窗口中：悬停目标窗口按 [F8]，按 [Esc] 取消" $colWarnText $colWarnBg
            Append-GuiLog "进入窗口拾取模式：请把鼠标放到目标浏览器/弹窗上按 F8（Esc 取消）。"
        }
        "Point" {
            Set-StatusBanner ("● 拾取特征点 " + ($PointIdx + 1) + "：悬停弹窗按 [F8]，按 [Esc] 取消") $colWarnText $colWarnBg
            Append-GuiLog ("进入特征点 " + ($PointIdx + 1) + " 拾取模式：请悬停在弹窗特征位置按 F8（Esc 取消）。")
        }
        "SequencePoints" {
            Set-StatusBanner ("● 连续拾取 [特征点 " + ($PointIdx + 1) + "/3]：悬停按 [F8]，[Esc] 取消") $colWarnText $colWarnBg
            Append-GuiLog ("进入 3 点连续拾取：请先悬停在【特征点 " + ($PointIdx + 1) + "】按 F8。")
        }
        "Button" {
            Set-StatusBanner "● 拾取点击按钮：悬停目标按钮按 [F8] 添加，按 [Esc] 结束" $colWarnText $colWarnBg
            Append-GuiLog "进入按钮拾取模式：悬停目标按钮按 F8 逐个添加，按 Esc 结束拾取。"
        }
    }
}

function Stop-CaptureMode {
    $script:CaptureMode = "None"
    if ($script:WatchRunner.IsRunning) {
        Set-StatusBanner "● 弹窗监测运行中..." $colSuccess $colCard
    } else {
        Set-StatusBanner "● 待机中" $colMuted $colCard
    }
}

function Load-ConfigToGui {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
        Append-GuiLog "未找到 watcher/config.json，将使用默认参数。"
        return
    }
    try {
        $cfg = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $chkRestore.Checked = if ($null -ne $cfg.click_sequence.restore_cursor) { [bool]$cfg.click_sequence.restore_cursor } else { $true }
        Set-ReferenceSize ([int]$cfg.reference_window_size.width) ([int]$cfg.reference_window_size.height)
        $wm = if ($cfg.window_match) { $cfg.window_match } else { $cfg.popup_match }
        $script:TitleRegex = [string]$wm.title_regex
        $txtTitle.Text = if ($wm -and $wm.title_contains) { [string]$wm.title_contains } else { "" }
        $txtProcess.Text = if ($wm -and $wm.process_name) { [string]$wm.process_name } else { "" }
        $txtClass.Text = if ($wm -and $wm.class_name) { [string]$wm.class_name } else { "" }

        $txtPoll.Text = if ($cfg.poll_interval_ms) { [string]$cfg.poll_interval_ms } else { "300" }
        $txtConfirm.Text = if ($null -ne $cfg.confirm_delay_ms) { [string]$cfg.confirm_delay_ms } else { "1000" }
        $txtVerify.Text = if ($null -ne $cfg.post_click_verify_delay_ms) { [string]$cfg.post_click_verify_delay_ms } else { "1200" }
        $txtMaxRetry.Text = if ($null -ne $cfg.max_retry_cycles) { [string]$cfg.max_retry_cycles } else { "5" }

        $px = $cfg.pixel_check
        $txtTolerance.Text = if ($px -and $null -ne $px.default_tolerance) { [string]$px.default_tolerance } else { "15" }

        $pts = if ($px -and $px.points) { @($px.points) } else { @() }
        for ($i = 0; $i -lt 3; $i++) {
            $rObj = $script:PointRows[$i]
            if ($i -lt $pts.Count) {
                $rObj.Dx.Text = [string]$pts[$i].dx
                $rObj.Dy.Text = [string]$pts[$i].dy
                $rObj.R.Text  = [string]$pts[$i].r
                $rObj.G.Text  = [string]$pts[$i].g
                $rObj.B.Text  = [string]$pts[$i].b
            } else {
                $rObj.Dx.Text = "0"; $rObj.Dy.Text = "0"
                $rObj.R.Text = "255"; $rObj.G.Text = "255"; $rObj.B.Text = "255"
            }
        }

        $psCfg = $cfg.powershell_actions
        $chkPsEnabled.Checked = if ($psCfg -and $null -ne $psCfg.enabled) { [bool]$psCfg.enabled } else { $true }
        if ($psCfg -and $psCfg.commands) {
            $txtPsCmds.Text = (@($psCfg.commands) -join "`r`n")
        } else {
            $txtPsCmds.Text = ""
        }

        $script:ClickSteps.Clear()
        if ($cfg.click_sequence -and $cfg.click_sequence.steps) {
            foreach ($st in $cfg.click_sequence.steps) {
                [void]$script:ClickSteps.Add([PSCustomObject]@{
                    Original           = $st
                    name               = if ($st.name) { [string]$st.name } else { "按钮" }
                    x                  = [int]$st.x
                    y                  = [int]$st.y
                    relative_to_window = if ($null -ne $st.relative_to_window) { [bool]$st.relative_to_window } else { $true }
                    button             = if ($st.button) { [string]$st.button } else { "left" }
                    clicks             = if ($st.clicks) { [int]$st.clicks } else { 1 }
                    delay_before_ms    = if ($null -ne $st.delay_before_ms) { [int]$st.delay_before_ms } else { 120 }
                    delay_after_ms     = if ($null -ne $st.delay_after_ms) { [int]$st.delay_after_ms } else { 200 }
                })
            }
        }
        Refresh-StepsListView
        Append-GuiLog "已加载配置: $($script:ConfigPath)"
    } catch {
        Append-GuiLog "加载配置失败: $($_.Exception.Message)"
    }
}

function Parse-IntOrDefault([string]$text, [int]$def) {
    $v = 0
    if ([int]::TryParse($text.Trim(), [ref]$v)) { return $v }
    return $def
}

function Merge-ConfigFields($Original, $Fields) {
    if (-not $Original -or $Original -isnot [PSCustomObject]) { $Original = [PSCustomObject]@{} }
    foreach ($key in $Fields.Keys) {
        $value = $Fields[$key]
        if ($value -is [Collections.IDictionary]) { $value = Merge-ConfigFields $Original.$key $value }
        $Original | Add-Member -MemberType NoteProperty -Name $key -Value $value -Force
    }
    return $Original
}

function Save-GuiToConfig {
    try {
        $old = [PSCustomObject]@{}
        if ([IO.File]::Exists($script:ConfigPath)) {
            $old = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Json
            if ($old -isnot [PSCustomObject]) { throw '请检查配置文件格式。' }
        }
        if (-not $old.window_match -and $old.popup_match) { $old | Add-Member window_match $old.popup_match }
        if (@($old.pixel_check.points).Count -gt 3) { throw '此配置超过三个特征点，需用文本编辑器修改，未覆盖原文件。' }
    } catch { Append-GuiLog "没有覆盖旧配置：$($_.Exception.Message)"; return $false }
    if (
        [string]::IsNullOrWhiteSpace($txtTitle.Text) -and
        [string]::IsNullOrWhiteSpace($txtProcess.Text) -and
        [string]::IsNullOrWhiteSpace($txtClass.Text) -and
        [string]::IsNullOrWhiteSpace($old.window_match.title_regex)
    ) {
        [System.Windows.Forms.MessageBox]::Show("请至少填写「标题包含」「进程名」或「窗口类名」之一，用于绑定目标窗口。", "配置提示", "OK", "Warning") | Out-Null
        return $false
    }

    $pointsArr = @()
    for ($i = 0; $i -lt 3; $i++) {
        $rObj = $script:PointRows[$i]
        $dx = Parse-IntOrDefault $rObj.Dx.Text 0
        $dy = Parse-IntOrDefault $rObj.Dy.Text 0
        $rv = [Math]::Max(0, [Math]::Min(255, (Parse-IntOrDefault $rObj.R.Text 0)))
        $gv = [Math]::Max(0, [Math]::Min(255, (Parse-IntOrDefault $rObj.G.Text 0)))
        $bv = [Math]::Max(0, [Math]::Min(255, (Parse-IntOrDefault $rObj.B.Text 0)))
        $existingPoint = if ($old.pixel_check.points -and $i -lt $old.pixel_check.points.Count) { $old.pixel_check.points[$i] }
        $pointsArr += Merge-ConfigFields $existingPoint ([ordered]@{
            name = if ($existingPoint.name) { $existingPoint.name } else { "特征点$($i + 1)" }
            dx   = $dx
            dy   = $dy
            r    = $rv
            g    = $gv
            b    = $bv
        })
    }

    $cmdLines = @()
    foreach ($line in ($txtPsCmds.Text -split "`r?`n")) {
        if (-not [string]::IsNullOrWhiteSpace($line)) {
            $cmdLines += $line.Trim()
        }
    }

    $stepsArr = @()
    foreach ($st in $script:ClickSteps) {
        $stepsArr += Merge-ConfigFields $st.Original ([ordered]@{
            name               = $st.name
            x                  = [int]$st.x
            y                  = [int]$st.y
            relative_to_window = [bool]$st.relative_to_window
            button             = $st.button
            clicks             = [int]$st.clicks
            delay_before_ms    = [int]$st.delay_before_ms
            delay_after_ms     = [int]$st.delay_after_ms
        })
    }

    $obj = [ordered]@{
        poll_interval_ms           = [Math]::Max(50, (Parse-IntOrDefault $txtPoll.Text 300))
        confirm_delay_ms           = [Math]::Max(0, (Parse-IntOrDefault $txtConfirm.Text 1000))
        post_click_verify_delay_ms = [Math]::Max(0, (Parse-IntOrDefault $txtVerify.Text 1200))
        max_retry_cycles           = [Math]::Max(0, (Parse-IntOrDefault $txtMaxRetry.Text 5))
        window_match               = [ordered]@{
            title_contains  = $txtTitle.Text.Trim()
            title_regex     = [string]$old.window_match.title_regex
            class_name      = $txtClass.Text.Trim()
            process_name    = $txtProcess.Text.Trim()
            require_visible = if ($null -ne $old.window_match.require_visible) { $old.window_match.require_visible } else { $true }
        }
        pixel_check                = [ordered]@{
            enabled           = if ($null -ne $old.pixel_check.enabled) { $old.pixel_check.enabled } else { $true }
            default_tolerance = [Math]::Max(0, [Math]::Min(255, (Parse-IntOrDefault $txtTolerance.Text 15)))
            points            = $pointsArr
        }
        powershell_actions         = [ordered]@{
            enabled             = [bool]$chkPsEnabled.Checked
            commands            = $cmdLines
            wait_for_completion = if ($null -ne $old.powershell_actions.wait_for_completion) { $old.powershell_actions.wait_for_completion } else { $true }
            timeout_seconds     = if ($null -ne $old.powershell_actions.timeout_seconds) { $old.powershell_actions.timeout_seconds } else { 15 }
            continue_on_error   = if ($null -ne $old.powershell_actions.continue_on_error) { $old.powershell_actions.continue_on_error } else { $true }
        }
        click_sequence             = [ordered]@{
            restore_cursor    = $chkRestore.Checked
            focus_window      = if ($null -ne $old.click_sequence.focus_window) { $old.click_sequence.focus_window } else { $true }
            delay_after_ps_ms = if ($null -ne $old.click_sequence.delay_after_ps_ms) { $old.click_sequence.delay_after_ps_ms } else { 250 }
            steps             = $stepsArr
        }
    }

    if ($script:RefWinWidth -gt 0 -and $script:RefWinHeight -gt 0) {
        $obj['reference_window_size'] = [ordered]@{width=$script:RefWinWidth; height=$script:RefWinHeight}
    }
    try {
        $merged = Merge-ConfigFields $old $obj
        Write-AtomicJson $script:ConfigPath $merged
    } catch { Append-GuiLog "保存配置失败：$($_.Exception.Message)"; return $false }
    Append-GuiLog "配置已保存至 watcher/config.json。"
    return $true
}

# ==================== PhotoCam 控制事件 ====================
$btnCamToggle.Add_Click({
    if ($script:CamOwned -or $script:CamHasStatus) { Request-CameraStop }
    else { Request-CameraStart }
})
$btnPickFolder.Add_Click({
    try { $path = [ModernFolderPicker]::PickFolder($form.Handle, $script:ActivePhotoDir, '选择 PhotoCam 图库') }
    catch { $path = $null }
    if ($null -eq $path) {
        $fbd = New-Object Windows.Forms.FolderBrowserDialog
        try {
            $fbd.Description = '选择 PhotoCam 图库'
            $fbd.SelectedPath = $script:ActivePhotoDir
            if ($fbd.ShowDialog($form) -eq 'OK') { $path = $fbd.SelectedPath }
        } finally { $fbd.Dispose() }
    }
    if ($path) { Select-PhotoFolder $path }
})
$btnOpenFolder.Add_Click({
    $dir = Get-PhotoFolder $script:ActivePhotoDir
    if ($dir) { Start-Process explorer.exe -ArgumentList ('"' + $dir + '"') }
    else { Append-GuiLog '当前图库不可用，请重新选择。' }
})
$cmbPhotoDir.Add_SelectionChangeCommitted({ Select-PhotoFolder $cmbPhotoDir.SelectedItem })
$cmbPhotoDir.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq 'Enter') { $e.SuppressKeyPress = $true; Select-PhotoFolder $sender.Text }
    elseif ($e.KeyCode -eq 'Escape') { $sender.Text = $script:ActivePhotoDir }
})
$btnCamRandom.Add_Click({ Start-CamRequest 'random' })
$btnCamNext.Add_Click({ Start-CamRequest 'next' })
$btnCamReload.Add_Click({ Start-CamRequest 'reload' })
$btnCamStatus.Add_Click({ Start-CamRequest 'status' })

function Set-ReferenceSize([int]$Width, [int]$Height) {
    if ($Width -gt 0 -and $Height -gt 0) {
        $script:RefWinWidth = $Width
        $script:RefWinHeight = $Height
        $lblRefSize.Text = "录制窗口：${Width} × ${Height} px"
    }
}

function Get-BoundWindow {
    if (-not ($txtTitle.Text.Trim() -or $txtProcess.Text.Trim() -or $txtClass.Text.Trim() -or $script:TitleRegex)) { return }
    return Find-TargetWindow -TitleContains $txtTitle.Text.Trim() -TitleRegex $script:TitleRegex `
        -ClassName $txtClass.Text.Trim() -ProcessName $txtProcess.Text.Trim() -RequireVisible $true -SkipMinimized $true
}

function Test-ReferenceSize($Window) {
    if (-not $Window -or $script:RefWinWidth -le 0) { return $false }
    $changed = ($Window.Width -ne $script:RefWinWidth -or $Window.Height -ne $script:RefWinHeight)
    $lblRefSize.Text = "录制 $($script:RefWinWidth)×$($script:RefWinHeight)  /  当前 $($Window.Width)×$($Window.Height)"
    $lblRefSize.ForeColor = if ($changed) { $colWarnText } else { $colSuccess }
    if ($changed) { Append-GuiLog "窗口尺寸变化：$($lblRefSize.Text)，请检查坐标。" }
    return $changed
}

$btnSize.Add_Click({
    $win = Get-BoundWindow
    if (-not $win) { Append-GuiLog '未找到可见的目标窗口，请检查绑定或取消最小化。'; return }
    if (-not $script:RefWinWidth) { Append-GuiLog "当前窗口 $($win.Width)×$($win.Height)，请先用 F8 录制尺寸。"; return }
    if (-not (Test-ReferenceSize $win)) { Append-GuiLog '窗口尺寸与录制时一致。'; return }
    if ([Windows.Forms.MessageBox]::Show($form, "将「$($win.Title)」还原到 $($script:RefWinWidth)×$($script:RefWinHeight)？", '还原窗口尺寸', 'YesNo', 'Question') -eq 'Yes') {
        if (Resize-TargetWindow $win.Handle $script:RefWinWidth $script:RefWinHeight) { [void](Test-ReferenceSize (Get-BoundWindow)) }
        else { Append-GuiLog '调整失败，请手动还原窗口。' }
    }
})

function Fill-PhotoCommand([string]$Action) {
    $command = 'Invoke-RestMethod -Method Post "{0}/{1}"' -f $script:PhotoCamApi, $Action
    if ($txtPsCmds.Text.Trim() -and $txtPsCmds.Text.Trim() -notmatch '^Invoke-RestMethod\s+-Method\s+Post\s+"?http://127\.0\.0\.1:\d+/(random|next|prev)"?$') {
        if ([Windows.Forms.MessageBox]::Show($form, '已有自定义命令，要在末尾追加一行吗？', '保留已有命令', 'YesNo', 'Question') -ne 'Yes') { return }
        $txtPsCmds.AppendText("`r`n$command")
    } else { $txtPsCmds.Text = $command }
}
$btnFillRandom.Add_Click({ Fill-PhotoCommand 'random' })
$btnFillNext.Add_Click({ Fill-PhotoCommand 'next' })

# ==================== 窗口监测控制事件 ====================
$btnPickWin.Add_Click({ Start-CaptureMode -Mode "Window" })
$btnListWin.Add_Click({
    $wins = Get-VisibleWindows -IgnoreHandle $form.Handle
    if ($wins.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("当前未检测到其他可见窗口，请先打开目标浏览器/弹窗后再点「列表选窗」。", "窗口列表", "OK", "Information") | Out-Null
        return
    }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "选择要绑定的目标窗口（双击确认）"
    $dlg.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $dlg.ClientSize = New-Object System.Drawing.Size((S 680), (S 400))
    $dlg.StartPosition = "CenterParent"
    $dlg.BackColor = $colCanvas
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $lv = New-Object System.Windows.Forms.ListView
    $lv.Location = New-Object System.Drawing.Point((S 12), (S 12))
    $lv.Size = New-Object System.Drawing.Size((S 656), (S 330))
    $lv.View = [System.Windows.Forms.View]::Details
    $lv.FullRowSelect = $true
    $lv.GridLines = $true
    $lv.MultiSelect = $false
    $lv.Font = $fontSmall
    [void]$lv.Columns.Add("进程名", (S 120))
    [void]$lv.Columns.Add("窗口标题", (S 330))
    [void]$lv.Columns.Add("类名", (S 130))
    [void]$lv.Columns.Add("尺寸", (S 70))

    foreach ($w in $wins) {
        $it = New-Object System.Windows.Forms.ListViewItem($w.ProcessName)
        [void]$it.SubItems.Add($w.Title)
        [void]$it.SubItems.Add($w.ClassName)
        [void]$it.SubItems.Add("$($w.Width)x$($w.Height)")
        $it.Tag = $w
        [void]$lv.Items.Add($it)
    }
    $dlg.Controls.Add($lv)

    $btnOk = New-FlatButton -Text "绑定选中窗口" -X 452 -Y 354 -W 116 -H 32 -BackColor $colPrimary -ForeColor ([System.Drawing.Color]::White)
    $btnCancel = New-FlatButton -Text "取消" -X 578 -Y 354 -W 90 -H 32
    $dlg.Controls.AddRange(@($btnOk, $btnCancel))

    $applySelected = {
        if ($lv.SelectedItems.Count -eq 0) { return }
        $chosen = $lv.SelectedItems[0].Tag
        $txtTitle.Text = $chosen.Title
        $txtProcess.Text = $chosen.ProcessName
        $txtClass.Text = ""
        Append-GuiLog "已从列表绑定窗口: Title='$($chosen.Title)' Process='$($chosen.ProcessName)' Rect=($($chosen.Left),$($chosen.Top),$($chosen.Width)x$($chosen.Height))"
        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $dlg.Close()
    }
    $btnOk.Add_Click($applySelected)
    $lv.Add_DoubleClick($applySelected)
    $btnCancel.Add_Click({ $dlg.Close() })

    [void]$dlg.ShowDialog($form)
})

$btnPickAll3.Add_Click({ Start-CaptureMode -Mode "SequencePoints" -PointIdx 0 })
$btnAddBtn.Add_Click({ Start-CaptureMode -Mode "Button" })
$btnClearLog.Add_Click({ $txtLog.Clear() })
$btnSave.Add_Click({ [void](Save-GuiToConfig) })

$btnTestPixels.Add_Click({
    $win = Get-BoundWindow
    [void](Test-ReferenceSize $win)

    if ($null -eq $win) {
        Append-GuiLog "[取色测试] 未找到匹配的可见窗口！请检查窗口是否已打开且未最小化。"
        foreach ($rObj in $script:PointRows) {
            $rObj.LiveLbl.Text = "无窗口"
            $rObj.LiveLbl.ForeColor = $colDanger
        }
        return
    }

    $tol = [Math]::Max(0, (Parse-IntOrDefault $txtTolerance.Text 15))
    $pts = @()
    for ($i = 0; $i -lt 3; $i++) {
        $rObj = $script:PointRows[$i]
        $pts += [PSCustomObject]@{
            name = "特征点$($i + 1)"
            dx   = (Parse-IntOrDefault $rObj.Dx.Text 0)
            dy   = (Parse-IntOrDefault $rObj.Dy.Text 0)
            r    = (Parse-IntOrDefault $rObj.R.Text 0)
            g    = (Parse-IntOrDefault $rObj.G.Text 0)
            b    = (Parse-IntOrDefault $rObj.B.Text 0)
        }
    }

    $res = Test-WindowPixelPoints -WindowInfo $win -Points $pts -DefaultTolerance $tol
    for ($i = 0; $i -lt 3; $i++) {
        $d = $res.Details[$i]
        $rObj = $script:PointRows[$i]
        if ($d.Matched) {
            $rObj.LiveLbl.Text = '命中 ' + ($d.Actual -replace '^RGB','')
            $rObj.LiveLbl.ForeColor = $colSuccess
        } else {
            $rObj.LiveLbl.Text = '未中 ' + ($d.Actual -replace '^RGB','')
            $rObj.LiveLbl.ForeColor = $colDanger
        }
        Append-GuiLog ("[取色测试] $($d.Name)@($($d.AbsX),$($d.AbsY)): 实测 $($d.Actual) vs 目标 $($d.Target) -> " + $(if ($d.Matched) { "OK" } else { "MISS" }))
    }
    Append-GuiLog ("[取色测试] 综合判定: " + $(if ($res.Matched) { "全部 3 点命中，弹窗已展开！" } else { "未全部命中。" }))
})

function Edit-SelectedStep {
    if (-not $lvSteps.SelectedIndices.Count) { Append-GuiLog '请先选中一个步骤。'; return }
    $idx = $lvSteps.SelectedIndices[0]
    $step = $script:ClickSteps[$idx]
    $editor = New-Object Windows.Forms.Form
    $editor.Text = "编辑步骤 $($idx + 1)"
    $editor.AutoScaleMode = 'None'
    $editor.ClientSize = New-Object Drawing.Size((S 420), (S 310))
    $editor.StartPosition = 'CenterParent'
    $editor.FormBorderStyle = 'FixedDialog'
    $editor.MinimizeBox = $editor.MaximizeBox = $false
    $editor.BackColor = $colCard
    Add-Label $editor '按钮名称' 16 19 78 | Out-Null
    $nameBox = Add-TextBox $editor 100 18 300 24 $step.name
    $fields = @{}
    foreach ($spec in @(@('x','X',16,62), @('y','Y',215,62), @('clicks','次数',215,104), @('delay_before_ms','前延迟 ms',16,146), @('delay_after_ms','后延迟 ms',215,146))) {
        $key,$label,$x,$y = $spec
        Add-Label $editor $label $x $y 82 | Out-Null
        $fields[$key] = Add-TextBox $editor ($x + 84) $y 101 24 ([string]$step.$key) $false $fontMono
    }
    Add-Label $editor '鼠标按键' 16 104 82 | Out-Null
    $mouse = New-Object Windows.Forms.ComboBox
    $mouse.Location = New-Object Drawing.Point((S 100),(S 104))
    $mouse.Width = S 101
    $mouse.Font = $fontBody
    $mouse.DropDownStyle = 'DropDownList'
    $mouse.Items.AddRange(@('左键','右键'))
    $mouse.SelectedIndex = [int]($step.button -eq 'right')
    $relative = New-Object Windows.Forms.CheckBox
    $relative.Text = '相对目标窗口左上角，取消勾选则使用屏幕绝对坐标'
    $relative.Location = New-Object Drawing.Point((S 16),(S 187))
    $relative.Size = New-Object Drawing.Size((S 386),(S 25))
    $relative.Font = $fontBody
    $relative.Checked = $step.relative_to_window
    $feedback = Add-Label $editor '' 16 218 386 24 $fontSmall $colDanger
    $locate = New-FlatButton '测试定位（仅移鼠标）' 16 257 174 33
    $confirm = New-FlatButton '确定' 222 257 85 33 $colPrimary ([Drawing.Color]::White)
    $cancel = New-FlatButton '取消' 315 257 85 33
    $cancel.DialogResult = 'Cancel'
    $editor.Controls.AddRange(@($mouse,$relative,$locate,$confirm,$cancel))
    $editor.AcceptButton = $confirm
    $editor.CancelButton = $cancel
    $submit = {
        param($sender, $eventArgs)
        $numbers = @{}
        foreach ($key in $fields.Keys) {
            $value = 0
            if (-not [int]::TryParse($fields[$key].Text, [ref]$value) -or
                ($key -eq 'clicks' -and ($value -lt 1 -or $value -gt 100)) -or
                ($key -like 'delay_*' -and $value -lt 0)) {
                $feedback.Text = '请输入整数、1～100 次点击和非负延迟。'
                [void]$fields[$key].Focus()
                return
            }
            $numbers[$key] = $value
        }
        if ($sender -eq $locate) {
            $tx = $numbers.x; $ty = $numbers.y
            if ($relative.Checked) {
                $win = Get-BoundWindow
                if (-not $win) { $feedback.Text = '未找到可见目标窗口。'; return }
                $tx += $win.Left; $ty += $win.Top
            }
            if (-not [Windows.Forms.SystemInformation]::VirtualScreen.Contains($tx, $ty)) { $feedback.Text = '坐标超出屏幕。'; return }
            if (Set-CursorPosPoint $tx $ty) { $feedback.Text = "已定位到 ($tx, $ty)，未点击。" }
            else { $feedback.Text = '无法移动鼠标。' }
            return
        }
        if (-not $nameBox.Text.Trim()) { $feedback.Text = '请填写按钮名称。'; return }
        foreach ($key in $fields.Keys) { $step.$key = $numbers[$key] }
        $step.name = $nameBox.Text.Trim()
        $step.button = if ($mouse.SelectedIndex) { 'right' } else { 'left' }
        $step.relative_to_window = $relative.Checked
        $editor.DialogResult = 'OK'
    }
    $locate.Add_Click($submit)
    $confirm.Add_Click($submit)
    try {
        if ($editor.ShowDialog($form) -eq 'OK') {
            Refresh-StepsListView
            $lvSteps.Items[$idx].Selected = $true
            $lvSteps.Items[$idx].EnsureVisible()
        }
    } finally { $editor.Dispose() }
}
$btnEditStep.Add_Click({ Edit-SelectedStep })
$lvSteps.Add_DoubleClick({ Edit-SelectedStep })

$btnMoveUp.Add_Click({
    if ($lvSteps.SelectedIndices.Count -eq 0) { return }
    $idx = $lvSteps.SelectedIndices[0]
    if ($idx -le 0) { return }
    $tmp = $script:ClickSteps[$idx - 1]
    $script:ClickSteps[$idx - 1] = $script:ClickSteps[$idx]
    $script:ClickSteps[$idx] = $tmp
    Refresh-StepsListView
    $lvSteps.Items[$idx - 1].Selected = $true
})

$btnMoveDn.Add_Click({
    if ($lvSteps.SelectedIndices.Count -eq 0) { return }
    $idx = $lvSteps.SelectedIndices[0]
    if ($idx -ge ($script:ClickSteps.Count - 1)) { return }
    $tmp = $script:ClickSteps[$idx + 1]
    $script:ClickSteps[$idx + 1] = $script:ClickSteps[$idx]
    $script:ClickSteps[$idx] = $tmp
    Refresh-StepsListView
    $lvSteps.Items[$idx + 1].Selected = $true
})

$btnDelBtn.Add_Click({
    if ($lvSteps.SelectedIndices.Count -eq 0) { return }
    $idx = $lvSteps.SelectedIndices[0]
    $script:ClickSteps.RemoveAt($idx)
    Refresh-StepsListView
})

$btnClrBtn.Add_Click({
    $script:ClickSteps.Clear()
    Refresh-StepsListView
})

function Start-WatcherService {
    $script:WatchPending = $false
    $btnStartStop.Text = '启动弹窗监测'
    if ($script:WatchRunner.IsRunning -or $script:ClosePending) { return }
    try {
        $watchArgs = "-NoProfile -File `"$($script:WatcherScript)`" -ConfigPath `"$($script:ConfigPath)`""
        $procId = $script:WatchRunner.Start('powershell.exe', $watchArgs, $PSScriptRoot, '', $true)
        $btnStartStop.Text = '停止弹窗监测'
        $btnStartStop.BackColor = $colDanger
        $btnStartStop.FlatAppearance.BorderColor = $colDanger
        Set-StatusBanner "● 弹窗监测运行中 (PID=$procId)" $colSuccess $colCard
        Append-GuiLog "已启动弹窗监测服务 (PID=$procId)。"
    } catch { Append-GuiLog "启动监测失败：$($_.Exception.Message)" }
}

$btnStartStop.Add_Click({
    if ($script:WatchPending) {
        $script:WatchPending = $false
        $btnStartStop.Text = '启动弹窗监测'
        Set-StatusBanner '● 已取消等待' $colMuted $colCard
        return
    }
    if ($script:WatchRunner.IsRunning) {
        $script:WatchRunner.Stop()
        $btnStartStop.Text = "启动弹窗监测"
        $btnStartStop.BackColor = $colPrimary
        $btnStartStop.FlatAppearance.BorderColor = $colPrimary
        Set-StatusBanner "● 已停止监测" $colMuted $colCard
        Append-GuiLog "已手动停止弹窗监测。"
    } else {
        if (-not (Save-GuiToConfig)) { return }
        Stop-CaptureMode
        if ($script:CamStopping) { Append-GuiLog '摄像头正在停止，请稍后再试。'; return }
        if ($script:CamState -ne 'Running' -and $chkAutoCam.Checked) {
            $script:WatchPending = $true
            $btnStartStop.Text = '取消等待'
            Set-StatusBanner '● 等待摄像头就绪…' $colWarnText $colWarnBg
            if ($script:CamState -ne 'Starting') { Request-CameraStart }
            return
        }
        if ($script:CamState -ne 'Running') { Append-GuiLog '摄像头未就绪，依赖摄像头的命令可能失败。' }
        Start-WatcherService
    }
})

# ==================== 主 UI 定时器（异步双路日志 + F8 拾取热键） ====================
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 40
$timer.Add_Tick({
    # 1. 拉取 PhotoCam 与 Watcher 异步日志
    foreach ($ln in ($script:CamRunner.DrainLines())) {
        if ($txtLog.TextLength -gt 28000) { $txtLog.Text = $txtLog.Text.Substring($txtLog.TextLength - 14000) }
        $txtLog.AppendText("$ln`r`n")
    }
    foreach ($ln in ($script:WatchRunner.DrainLines())) {
        if ($txtLog.TextLength -gt 28000) { $txtLog.Text = $txtLog.Text.Substring($txtLog.TextLength - 14000) }
        $txtLog.AppendText("$ln`r`n")
    }

    try { Update-Camera }
    catch {
        $script:CamPendingStart = $false
        $script:ProbeAt = [DateTime]::UtcNow.AddSeconds(5)
        Set-CameraState 'Error' "摄像头控制异常：$($_.Exception.Message)"
    }

    if (-not $script:WatchRunner.IsRunning -and $btnStartStop.Text -eq "停止弹窗监测") {
        $btnStartStop.Text = "启动弹窗监测"
        $btnStartStop.BackColor = $colPrimary
        $btnStartStop.FlatAppearance.BorderColor = $colPrimary
        if ($script:CaptureMode -eq "None") {
            Set-StatusBanner "● 待机中" $colMuted $colCard
        }
    }

    # 2. 处理全局 F8 / Esc 拾取热键
    if ($script:CaptureMode -ne "None") {
        $escDown = [Win32NativeV2]::IsKeyDown($script:VK_ESC)
        if ($escDown -and -not $script:EscWasDown) {
            Append-GuiLog "已退出拾取模式。"
            Stop-CaptureMode
            $script:EscWasDown = $escDown
            return
        }
        $script:EscWasDown = $escDown

        $f8Down = [Win32NativeV2]::IsKeyDown($script:VK_F8)
        if ($f8Down -and -not $script:F8WasDown) {
            $snap = Get-CursorWindowSnapshot -IgnoreHandle $form.Handle
            [Console]::Beep(880, 70)

            $hasWinInfo = (
                (-not [string]::IsNullOrWhiteSpace($snap.Title)) -or
                (-not [string]::IsNullOrWhiteSpace($snap.ProcessName)) -or
                (-not [string]::IsNullOrWhiteSpace($snap.ClassName))
            )

            if ($hasWinInfo -and $script:CaptureMode -in @('Point','SequencePoints','Button')) {
                Set-ReferenceSize $snap.WindowWidth $snap.WindowHeight
            }
            if ($script:CaptureMode -eq "Window") {
                if ($hasWinInfo) {
                    $txtTitle.Text = $snap.Title
                    $txtProcess.Text = $snap.ProcessName
                    $txtClass.Text = $snap.ClassName
                    Append-GuiLog "已捕获窗口: Title='$($snap.Title)' Process='$($snap.ProcessName)' Class='$($snap.ClassName)' Rect=($($snap.WindowLeft),$($snap.WindowTop))"
                } else {
                    Append-GuiLog "[警告] 未能从鼠标位置读取到有效窗口信息，已保留原输入；请直接点「列表选窗」进行绑定！"
                }
                Stop-CaptureMode
            }
            elseif ($script:CaptureMode -eq "Point" -or $script:CaptureMode -eq "SequencePoints") {
                $idx = $script:CapturePointIndex
                $rObj = $script:PointRows[$idx]
                $rObj.Dx.Text = [string]$snap.RelX
                $rObj.Dy.Text = [string]$snap.RelY
                if ($snap.Color) {
                    $rObj.R.Text = [string]$snap.Color.R
                    $rObj.G.Text = [string]$snap.Color.G
                    $rObj.B.Text = [string]$snap.Color.B
                }
                $curTitle = $txtTitle.Text.Trim()
                $isDefaultOrEmpty = (
                    ([string]::IsNullOrWhiteSpace($curTitle) -and [string]::IsNullOrWhiteSpace($txtProcess.Text)) -or
                    ($curTitle -eq "测试弹窗") -or
                    ($script:CaptureMode -eq "SequencePoints" -and $idx -eq 0)
                )
                if ($isDefaultOrEmpty -and $hasWinInfo) {
                    $txtTitle.Text = $snap.Title
                    $txtProcess.Text = $snap.ProcessName
                    $txtClass.Text = ""
                    Append-GuiLog "已自动同步绑定窗口: Title='$($snap.Title)' Process='$($snap.ProcessName)'"
                } elseif (-not $hasWinInfo) {
                    Append-GuiLog "[提示] 本次仅录入了屏幕坐标与RGB，未能识别鼠标下窗口，请点「列表选窗」绑定目标窗口。"
                }
                $cStr = if ($snap.Color) { "RGB($($snap.Color.R),$($snap.Color.G),$($snap.Color.B))" } else { "INVALID" }
                Append-GuiLog ("已录入特征点 " + ($idx + 1) + ": dx=$($snap.RelX), dy=$($snap.RelY), $cStr (窗口='$($snap.Title)')")

                if ($script:CaptureMode -eq "SequencePoints" -and $idx -lt 2) {
                    $script:CapturePointIndex = $idx + 1
                    Set-StatusBanner ("● 连续拾取 [特征点 " + ($script:CapturePointIndex + 1) + "/3]：悬停按 [F8]，[Esc] 取消") $colWarnText $colWarnBg
                    Append-GuiLog ("请继续悬停在【特征点 " + ($script:CapturePointIndex + 1) + "】按 F8...")
                } else {
                    if ($script:CaptureMode -eq "SequencePoints") {
                        Append-GuiLog "3 个特征点已全部录入完成！可点「立即测试取色」或「保存配置」。"
                    }
                    Stop-CaptureMode
                }
            }
            elseif ($script:CaptureMode -eq "Button") {
                $newIdx = $script:ClickSteps.Count + 1
                [void]$script:ClickSteps.Add([PSCustomObject]@{
                    name               = "按钮$newIdx"
                    x                  = [int]$snap.RelX
                    y                  = [int]$snap.RelY
                    relative_to_window = $true
                    button             = "left"
                    clicks             = 1
                    delay_before_ms    = 120
                    delay_after_ms     = 200
                })
                Refresh-StepsListView
                Append-GuiLog "已添加点击步骤 [按钮$newIdx] -> 相对坐标=($($snap.RelX), $($snap.RelY))（继续按 F8 添加下一个，按 Esc 结束）"
            }
        }
        $script:F8WasDown = $f8Down
    }
})

$form.Add_FormClosing({
    param($sender, $e)
    $script:WatchPending = $false
    $script:WatchRunner.Stop()
    if ($script:CamOwned -and $script:CamRunner.IsRunning) {
        $e.Cancel = $true
        $script:ClosePending = $true
        if (-not $script:CamStopping) { Request-CameraStop }
        return
    }
    $timer.Stop()
    if ($script:CamRequest) { $script:CamRequest.Client.Dispose() }
    if ($picPreview.Image) { $picPreview.Image.Dispose() }
})

Initialize-LocalState
$chkAutoCam.Add_CheckedChanged({ Save-LocalState })
Load-ConfigToGui
if ($script:CamHealthError) { Set-CameraState 'Error' $script:CamHealthError }
else { Start-CamRequest 'status' $true }
$timer.Start()
try { [void]$form.ShowDialog() }
finally { $timer.Dispose(); $form.Dispose() }

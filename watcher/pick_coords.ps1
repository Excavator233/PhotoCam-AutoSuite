. (Join-Path $PSScriptRoot "Win32Helper.ps1")

$VK_F8  = 0x77
$VK_ESC = 0x1B

Write-Host "=== 弹窗相对坐标 + RGB 特征点拾取工具 ===" -ForegroundColor Cyan
Write-Host "用法：保持浏览器/弹窗在前台，把鼠标悬停到目标特征点或按钮上，直接按 [F8] 抓取！" -ForegroundColor Yellow
Write-Host "      （无需切换回本窗口，避免鼠标移偏；按 [Esc] 退出。）" -ForegroundColor Yellow
Write-Host ""

$index = 1
$f8WasDown = $false

while ($true) {
    if ([Win32NativeV2]::IsKeyDown($VK_ESC)) {
        Write-Host "已按 Esc，退出拾取工具。" -ForegroundColor Gray
        break
    }

    $f8Down = [Win32NativeV2]::IsKeyDown($VK_F8)
    if ($f8Down -and -not $f8WasDown) {
        $snap = Get-CursorWindowSnapshot
        $c = $snap.Color
        $colorStr = if ($c) { "RGB($($c.R), $($c.G), $($c.B))  $($c.Hex)" } else { "读取失败 (INVALID)" }

        Write-Host "================ 抓取 #$index ================" -ForegroundColor Green
        Write-Host "绑定窗口 Title       : $($snap.Title)"
        Write-Host "绑定窗口 ClassName   : $($snap.ClassName)"
        Write-Host "绑定窗口 ProcessName : $($snap.ProcessName)"
        Write-Host "屏幕绝对坐标         : ($($snap.CursorX), $($snap.CursorY))"
        Write-Host "相对窗口坐标 (dx,dy) : ($($snap.RelX), $($snap.RelY))"
        Write-Host "当前像素颜色         : $colorStr"
        Write-Host ""

        if ($c) {
            Write-Host "[1] 作为 pixel_check.points 特征点（复制进 config.json）：" -ForegroundColor Cyan
            @"
{ "name": "特征点$index", "dx": $($snap.RelX), "dy": $($snap.RelY), "r": $($c.R), "g": $($c.G), "b": $($c.B) }
"@ | Write-Host
            Write-Host ""
        }

        Write-Host "[2] 作为 click_sequence.steps 点击按钮（复制进 config.json）：" -ForegroundColor Magenta
        @"
{
  "name": "按钮$index",
  "x": $($snap.RelX),
  "y": $($snap.RelY),
  "relative_to_window": true,
  "button": "left",
  "clicks": 1,
  "delay_before_ms": 120,
  "delay_after_ms": 200
}
"@ | Write-Host
        Write-Host ""
        [Console]::Beep(880, 80)
        $index++
    }

    $f8WasDown = $f8Down
    Start-Sleep -Milliseconds 30
}

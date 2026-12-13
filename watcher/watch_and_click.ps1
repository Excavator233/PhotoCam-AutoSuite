param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "config.json"),
    [switch]$DryRun,
    [switch]$Once,
    [switch]$VerbosePixels
)

$ErrorActionPreference = "Stop"
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

. (Join-Path $PSScriptRoot "Win32Helper.ps1")

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff")
    Write-Host "[$ts] [$Level] $Message"
}

if (-not (Test-Path $ConfigPath)) {
    Write-Log "找不到配置文件: $ConfigPath" "ERROR"
    exit 1
}

$config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

$matchCfg = if ($config.window_match) { $config.window_match } else { $config.popup_match }
if (
    -not $matchCfg -or (
        [string]::IsNullOrEmpty($matchCfg.title_contains) -and
        [string]::IsNullOrEmpty($matchCfg.title_regex) -and
        [string]::IsNullOrEmpty($matchCfg.class_name) -and
        [string]::IsNullOrEmpty($matchCfg.process_name)
    )
) {
    Write-Log "window_match 至少需要配置 title_contains / title_regex / class_name / process_name 之一，用于绑定目标窗口。" "ERROR"
    exit 1
}

$pollMs = if ($config.poll_interval_ms) { [int]$config.poll_interval_ms } else { 300 }
$confirmDelayMs = if ($null -ne $config.confirm_delay_ms) { [int]$config.confirm_delay_ms } else { 1000 }
$postVerifyDelayMs = if ($null -ne $config.post_click_verify_delay_ms) { [int]$config.post_click_verify_delay_ms } else { 1200 }
$maxRetryCycles = if ($null -ne $config.max_retry_cycles) { [int]$config.max_retry_cycles } else { 5 }
$requireVisible = if ($null -ne $matchCfg.require_visible) { [bool]$matchCfg.require_visible } else { $true }

$pixelCfg = $config.pixel_check
$pixelEnabled = ($null -ne $pixelCfg -and [bool]$pixelCfg.enabled)
$defaultTol = if ($pixelCfg -and $null -ne $pixelCfg.default_tolerance) { [int]$pixelCfg.default_tolerance } else { 15 }
$samplePoints = if ($pixelCfg -and $pixelCfg.points) { @($pixelCfg.points) } else { @() }

if ($pixelEnabled -and $samplePoints.Count -eq 0) {
    Write-Log "已启用 pixel_check，但 points 列表为空，请在 config.json 中配置特征点（推荐 3 个）。" "ERROR"
    exit 1
}

Write-Log "弹窗监测已启动 (Poll=${pollMs}ms, ConfirmDelay=${confirmDelayMs}ms, VerifyDelay=${postVerifyDelayMs}ms, MaxRetries=$maxRetryCycles, DryRun=$DryRun)"
Write-Log "绑定窗口规则: TitleContains='$($matchCfg.title_contains)' TitleRegex='$($matchCfg.title_regex)' Class='$($matchCfg.class_name)' Process='$($matchCfg.process_name)'"
if ($pixelEnabled) {
    Write-Log "相对坐标取色已启用: 特征点数=$($samplePoints.Count), 默认容差=±$defaultTol"
} else {
    Write-Log "相对坐标取色未启用，仅按窗口出现判断。"
}

function Format-PixelSummary {
    param($Details)
    if (-not $Details -or $Details.Count -eq 0) { return "" }
    $parts = foreach ($d in $Details) {
        $flag = if ($d.Matched) { "OK" } else { "MISS" }
        "$($d.Name)@$($d.AbsX),$($d.AbsY):$($d.Actual)/$($d.Target)[$flag]"
    }
    return ($parts -join " | ")
}

function Test-PopupExpanded {
    $win = Find-TargetWindow `
        -TitleContains $matchCfg.title_contains `
        -TitleRegex $matchCfg.title_regex `
        -ClassName $matchCfg.class_name `
        -ProcessName $matchCfg.process_name `
        -RequireVisible $requireVisible `
        -SkipMinimized $true

    if ($null -eq $win) {
        return [PSCustomObject]@{
            Expanded    = $false
            Window      = $null
            PixelResult = $null
        }
    }

    if (-not $pixelEnabled) {
        return [PSCustomObject]@{
            Expanded    = $true
            Window      = $win
            PixelResult = $null
        }
    }

    $pxRes = Test-WindowPixelPoints -WindowInfo $win -Points $samplePoints -DefaultTolerance $defaultTol
    if ($VerbosePixels) {
        Write-Log ("采样详情: " + (Format-PixelSummary -Details $pxRes.Details)) "DEBUG"
    }

    return [PSCustomObject]@{
        Expanded    = [bool]$pxRes.Matched
        Window      = $win
        PixelResult = $pxRes
    }
}

function Invoke-PowerShellActions {
    param($psCfg, [bool]$IsDryRun)

    if (-not $psCfg -or -not $psCfg.enabled) {
        return $true
    }
    if (-not $psCfg.commands -or $psCfg.commands.Count -eq 0) {
        return $true
    }

    $timeoutSec = if ($psCfg.timeout_seconds) { [int]$psCfg.timeout_seconds } else { 15 }
    $wait = if ($null -ne $psCfg.wait_for_completion) { [bool]$psCfg.wait_for_completion } else { $true }
    $continueOnErr = if ($null -ne $psCfg.continue_on_error) { [bool]$psCfg.continue_on_error } else { $true }

    foreach ($cmd in $psCfg.commands) {
        if ([string]::IsNullOrWhiteSpace($cmd)) { continue }
        Write-Log "执行 PowerShell 命令: $cmd"
        if ($IsDryRun) {
            Write-Log "[DryRun] 跳过实际执行 PowerShell 命令"
            continue
        }

        $ps = $null
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $ps = [powershell]::Create()
            [void]$ps.AddScript("`$ProgressPreference = 'SilentlyContinue'`r`n" + $cmd)

            if ($wait) {
                $ar = $ps.BeginInvoke()
                $completed = $ar.AsyncWaitHandle.WaitOne($timeoutSec * 1000)
                if (-not $completed) {
                    Write-Log "PowerShell 命令超时 (${timeoutSec}s)，正在中止..." "WARN"
                    try { $ps.Stop() } catch { }
                    if (-not $continueOnErr) { return $false }
                } else {
                    $results = $ps.EndInvoke($ar)
                    $sw.Stop()
                    $outLines = @()
                    if ($results) {
                        foreach ($r in $results) {
                            if ($null -ne $r) { $outLines += ($r | Out-String).Trim() }
                        }
                    }
                    if ($ps.Streams.Information.Count -gt 0) {
                        foreach ($inf in $ps.Streams.Information) {
                            $outLines += $inf.ToString().Trim()
                        }
                    }
                    $joinedOut = ($outLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join " | "
                    if ($joinedOut) {
                        Write-Log ("PS 输出 (" + $sw.ElapsedMilliseconds + "ms): " + $joinedOut)
                    } else {
                        Write-Log ("PS 命令执行完成 (" + $sw.ElapsedMilliseconds + "ms)")
                    }
                    if ($ps.Streams.Error.Count -gt 0) {
                        $errMsg = ($ps.Streams.Error | ForEach-Object { $_.ToString() }) -join "; "
                        Write-Log "PS 错误输出: $errMsg" "WARN"
                        if (-not $continueOnErr) { return $false }
                    }
                }
            } else {
                [void]$ps.BeginInvoke()
                $ps = $null # 异步不等待，不立即 Dispose
            }
        } catch {
            Write-Log "执行 PowerShell 命令异常: $($_.Exception.Message)" "ERROR"
            if (-not $continueOnErr) { return $false }
        } finally {
            if ($null -ne $ps) {
                try { $ps.Dispose() } catch { }
            }
        }
    }
    return $true
}

function Invoke-PopupClickSequence {
    param($clickCfg, $winInfo, [bool]$IsDryRun)

    if (-not $clickCfg -or -not $clickCfg.steps -or $clickCfg.steps.Count -eq 0) {
        Write-Log "未配置点击步骤，跳过点击。" "WARN"
        return $true
    }

    $delayAfterPs = if ($clickCfg.delay_after_ps_ms) { [int]$clickCfg.delay_after_ps_ms } else { 0 }
    if ($delayAfterPs -gt 0) {
        Start-Sleep -Milliseconds $delayAfterPs
    }

    if ($clickCfg.focus_window -and -not $IsDryRun) {
        Set-WindowFocus -Handle $winInfo.Handle
        Start-Sleep -Milliseconds 100
    }

    # 临门复检：即将点击前再确认一次弹窗特征仍在，避免 PS 执行与等待期间弹窗已关造成空点
    $preCheck = Test-PopupExpanded
    if (-not $preCheck.Expanded) {
        Write-Log "点击前临门复检：弹窗已消失，中止本轮点击（已避免空点）。"
        return $false
    }
    $winInfo = $preCheck.Window

    $originalCursor = if (-not $IsDryRun -and $clickCfg.restore_cursor) { Get-CursorPosPoint }
    $stepIndex = 0
    foreach ($step in $clickCfg.steps) {
        $stepIndex++
        $name = if ($step.name) { $step.name } else { "步骤$stepIndex" }
        $isRel = if ($null -ne $step.relative_to_window) { [bool]$step.relative_to_window } else { $true }
        $btn = if ($step.button) { $step.button } else { "left" }
        $clicks = if ($step.clicks) { [int]$step.clicks } else { 1 }
        $delayBefore = if ($step.delay_before_ms) { [int]$step.delay_before_ms } else { 0 }
        $delayAfter = if ($step.delay_after_ms) { [int]$step.delay_after_ms } else { 0 }

        $targetX = [int]$step.x
        $targetY = [int]$step.y
        if ($isRel) {
            $targetX = $winInfo.Left + $targetX
            $targetY = $winInfo.Top + $targetY
        }

        if ($delayBefore -gt 0) {
            Start-Sleep -Milliseconds $delayBefore
        }

        Write-Log "点击 [$name] -> 坐标=($targetX, $targetY) [relative=$isRel, button=$btn, clicks=$clicks]"
        if (-not $IsDryRun) {
            $sent = Invoke-MouseClick -X $targetX -Y $targetY -Button $btn -Clicks $clicks
            if ($sent -lt 0) {
                Write-Log "警告: SetCursorPos 移动鼠标失败（若目标窗口为管理员权限，请以管理员身份运行本脚本）" "WARN"
            } elseif ($sent -eq 0) {
                Write-Log "警告: SendInput 返回 0（点击可能被 UIPI 权限拦截）" "WARN"
            }
        }

        if ($delayAfter -gt 0) {
            Start-Sleep -Milliseconds $delayAfter
        }
    }
    if ($null -ne $originalCursor) {
        # Do not pull the cursor away if the user has already moved it.
        $now = Get-CursorPosPoint
        if ($now -and $now.X -eq $targetX -and $now.Y -eq $targetY) {
            [void](Set-CursorPosPoint -X $originalCursor.X -Y $originalCursor.Y)
        }
    }
    return $true
}

$lastWindowFoundState = $null
$lastWindowSize = ''

try {
    while ($true) {
        $firstCheck = Test-PopupExpanded

        $winNowFound = ($null -ne $firstCheck.Window)
        if ($lastWindowFoundState -ne $winNowFound) {
            $lastWindowFoundState = $winNowFound
            if (-not $winNowFound) {
                Write-Log "当前未找到匹配的可见窗口（TitleContains='$($matchCfg.title_contains)' Process='$($matchCfg.process_name)'），持续等待中..." "WARN"
            } else {
                Write-Log "已锁定目标窗口: Title='$($firstCheck.Window.Title)' Process='$($firstCheck.Window.ProcessName)'，正在持续监测 3 个特征点..."
            }
        }

        $reference = $config.reference_window_size
        if ($winNowFound -and $reference.width -gt 0 -and $reference.height -gt 0) {
            $current = $firstCheck.Window
            $size = "$($current.Width)×$($current.Height)"
            if ($size -ne $lastWindowSize -and ([Math]::Abs($current.Width - $reference.width) -gt 16 -or
                    [Math]::Abs($current.Height - $reference.height) -gt 16)) {
                Write-Log "当前窗口 $size 与录制尺寸 $($reference.width)×$($reference.height) 不符，坐标可能偏移。请先在控制台检测尺寸。" 'WARN'
            }
            $lastWindowSize = $size
        } else { $lastWindowSize = '' }

        if (-not $firstCheck.Expanded) {
            Start-Sleep -Milliseconds $pollMs
            continue
        }

        $win = $firstCheck.Window
        Write-Log "初次命中弹窗特征: Title='$($win.Title)' Rect=($($win.Left),$($win.Top),$($win.Width)x$($win.Height))"
        if ($firstCheck.PixelResult) {
            Write-Log ("初次采样: " + (Format-PixelSummary -Details $firstCheck.PixelResult.Details))
        }

        if ($confirmDelayMs -gt 0) {
            Write-Log "等待 ${confirmDelayMs}ms 后进行二次轮询确认..."
            Start-Sleep -Milliseconds $confirmDelayMs
        }

        $secondCheck = Test-PopupExpanded
        if (-not $secondCheck.Expanded) {
            Write-Log "二次轮询未命中（弹窗已消失或为瞬时闪烁），取消触发，继续监听。" "WARN"
            Start-Sleep -Milliseconds $pollMs
            continue
        }

        Write-Log "二次轮询确认通过，弹窗已展开，启动自动化进程。"
        $currentWin = $secondCheck.Window
        $attempt = 1

        while ($true) {
            Write-Log "=== 开始第 $attempt 轮自动化执行 ==="
            $ok = Invoke-PowerShellActions -psCfg $config.powershell_actions -IsDryRun $DryRun
            if ($ok) {
                $didClick = Invoke-PopupClickSequence -clickCfg $config.click_sequence -winInfo $currentWin -IsDryRun $DryRun
                if (-not $didClick) {
                    Write-Log "弹窗在点击前已关闭，本轮自动化流程提前结束。"
                    break
                }
            } else {
                Write-Log "PowerShell 命令失败且 continue_on_error=false，跳过本轮点击。" "WARN"
            }

            if ($postVerifyDelayMs -gt 0) {
                Start-Sleep -Milliseconds $postVerifyDelayMs
            }

            $verifyCheck = Test-PopupExpanded
            if (-not $verifyCheck.Expanded) {
                Write-Log "点击后复检：弹窗已关闭/消失，自动化进程完成。"
                break
            }

            Write-Log "点击后复检：弹窗特征依旧存在！" "WARN"
            if ($verifyCheck.PixelResult) {
                Write-Log ("复检采样: " + (Format-PixelSummary -Details $verifyCheck.PixelResult.Details))
            }

            if ($maxRetryCycles -gt 0 -and $attempt -ge $maxRetryCycles) {
                Write-Log "已达到最大重试轮次 ($maxRetryCycles)，停止重试；等待弹窗消失后重新进入监听。" "WARN"
                if (-not $Once) {
                    while ((Test-PopupExpanded).Expanded) {
                        Start-Sleep -Milliseconds $pollMs
                    }
                    Write-Log "弹窗已消失，恢复常规监听。"
                }
                break
            }

            $currentWin = $verifyCheck.Window
            $attempt++
            Write-Log "准备进入第 $attempt 轮重试（再次执行 PS 命令并依次点击按钮）..."
        }

        if ($Once) {
            Write-Log "已启用 -Once，本次处理结束并退出。"
            break
        }

        Start-Sleep -Milliseconds $pollMs
    }
}
catch [System.Management.Automation.PipelineStoppedException] {
    Write-Log "收到中断信号，已停止监测。"
}

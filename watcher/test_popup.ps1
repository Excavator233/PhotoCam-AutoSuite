param(
    [int]$RequireRoundsToClose = 2
)

. (Join-Path $PSScriptRoot "Win32Helper.ps1")

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:btn1Count = 0
$script:btn2Count = 0

$form = New-Object System.Windows.Forms.Form
$form.Text = "测试弹窗 - 自动点击与复检重试验证"
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$form.Size = New-Object System.Drawing.Size(560, 280)
$form.StartPosition = "CenterScreen"
$form.TopMost = $true

# 顶部特征色条 RGB(255, 210, 120)，供 3 点相对坐标 GetPixel 采样
$banner = New-Object System.Windows.Forms.Panel
$banner.BackColor = [System.Drawing.Color]::FromArgb(255, 210, 120)
$banner.Location = New-Object System.Drawing.Point(0, 0)
$banner.Size = New-Object System.Drawing.Size(560, 110)
$form.Controls.Add($banner)

$label = New-Object System.Windows.Forms.Label
$label.Text = "特征色条 RGB(255,210,120) | 需完成 $RequireRoundsToClose 轮点击才关闭"
$label.BackColor = [System.Drawing.Color]::Transparent
$label.Location = New-Object System.Drawing.Point(20, 12)
$label.Size = New-Object System.Drawing.Size(520, 26)
$banner.Controls.Add($label)

$btn1 = New-Object System.Windows.Forms.Button
$btn1.Text = "按钮1 (下一步)"
$btn1.Location = New-Object System.Drawing.Point(75, 140)
$btn1.Size = New-Object System.Drawing.Size(160, 52)
$btn1.Add_Click({
    $script:btn1Count++
    Write-Host "[TestPopup] 按钮1 已被点击 (第 $($script:btn1Count) 次)"
    $label.Text = "按钮1 第 $($script:btn1Count) 次点击完成，等待按钮2..."
})
$form.Controls.Add($btn1)

$btn2 = New-Object System.Windows.Forms.Button
$btn2.Text = "按钮2 (确认)"
$btn2.Location = New-Object System.Drawing.Point(325, 140)
$btn2.Size = New-Object System.Drawing.Size(160, 52)
$btn2.Add_Click({
    $script:btn2Count++
    Write-Host "[TestPopup] 按钮2 已被点击 (第 $($script:btn2Count) / $RequireRoundsToClose 轮)"
    if ($script:btn2Count -ge $RequireRoundsToClose) {
        Write-Host "[TestPopup] 已达到 $RequireRoundsToClose 轮，测试弹窗关闭。"
        $form.Close()
    } else {
        $label.Text = "第 $($script:btn2Count) 轮点击后弹窗仍未关闭，等待复检重试..."
    }
})
$form.Controls.Add($btn2)

[void]$form.ShowDialog()

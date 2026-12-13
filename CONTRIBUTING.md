# 贡献与发布

## 本地开发

在 Windows x64 上使用 PowerShell 与 Python 3.12 x64。在项目根目录执行：

```powershell
py -3.12 -m venv .\photocam\.venv
$python = (Resolve-Path .\photocam\.venv\Scripts\python.exe).Path
& $python -m pip install -r .\scripts\release-requirements.txt
foreach ($module in 'photocam','watcher') {
    $local = Join-Path $module 'config.json'
    if (-not (Test-Path -LiteralPath $local)) {
        Copy-Item -LiteralPath (Join-Path $module 'config.example.json') -Destination $local
    }
}
Push-Location .\photocam
try { & $python -m unittest discover -s tests -v }
finally { Pop-Location }
```

示例针对本地测试窗口。可在另一终端运行 `./watcher/test_popup.ps1`。若要演练而不执行命令、不点击，使用 `./watcher/watch_and_click.ps1 -ConfigPath ./watcher/config.example.json -DryRun -Once`。只使用可信配置。

## 构建 Windows 发布包

从项目根目录运行：

```powershell
.\scripts\Build-Release.ps1 -Version 0.1.0
```

该脚本使用 Windows 的 .NET Framework C# 编译器生成图形入口，用 PyInstaller 从源码构建独立摄像头后端，并在 `dist/` 生成 Windows x64 ZIP 和 `.sha256`。构建不会替换正在使用的摄像头后端、个人配置或照片。要试用整套新构建，请完整解压 ZIP，而不是只复制入口 EXE。

Windows CI 会构建并在 Actions 中保留构建产物，但不自动发布。准备发版时，检查 CI、解压测试并完成 OBS 接收端与本地界面实测，再在 GitHub Releases 创建对应版本标签并上传 ZIP 和 `.sha256`。Git 仓库只提交源码、示例配置、许可和构建脚本，不提交二进制、私人图库或本机状态。发布包未配置代码签名。

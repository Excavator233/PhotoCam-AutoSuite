param(
    [ValidatePattern('^\d+\.\d+\.\d+([.-][A-Za-z0-9]+)*$')][string]$Version = '0.1.0',
    [string]$Python = '',
    [switch]$InstallDependencies
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$photo = Join-Path $root 'photocam'
$dist = Join-Path $root 'dist'
$build = Join-Path $root 'build/release'
$stage = Join-Path $build 'PhotoCam-AutoSuite'
$csc = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
if (-not (Test-Path -LiteralPath $csc -PathType Leaf)) { throw 'Windows x64 .NET Framework C# compiler not found.' }
if (-not $Python) { $Python = Join-Path $photo '.venv/Scripts/python.exe' }
if (-not (Test-Path -LiteralPath $Python -PathType Leaf)) { throw 'Create photocam/.venv using Python 3.12 x64, or specify -Python.' }
$Python = (Resolve-Path -LiteralPath $Python).Path
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
foreach ($dir in @($dist, $stage, "$stage/watcher", "$stage/photocam/photos", "$stage/docs")) {
    [void][IO.Directory]::CreateDirectory($dir)
}
if ($InstallDependencies) {
    & $Python -m pip install --only-binary=:all: -r (Join-Path $PSScriptRoot 'release-requirements.txt')
    if ($LASTEXITCODE) { throw 'Release dependency installation failed.' }
}
& $Python -c "import sys,struct; sys.exit(0 if sys.version_info[:2]==(3,12) and struct.calcsize('P')==8 else 1)"
if ($LASTEXITCODE) { throw 'Python 3.12 x64 is required.' }
$launcher = Join-Path $stage 'PhotoCam-AutoSuite.exe'
& $csc /nologo /target:winexe /platform:x64 /codepage:65001 /optimize+ /reference:System.Windows.Forms.dll "/out:$launcher" (Join-Path $root 'launcher/Program.cs')
if ($LASTEXITCODE) { throw 'Launcher compilation failed.' }
Push-Location $photo
try {
    $env:PYINSTALLER_CONFIG_DIR = Join-Path $build 'pyinstaller-cache'
    & $Python -m PyInstaller --noconfirm --onefile --console --name PhotoCam --collect-all pyvirtualcam `
        --distpath "$build/bin" --workpath "$build/work" --specpath "$build" (Join-Path $photo 'main.py')
    if ($LASTEXITCODE) { throw 'Camera compilation failed.' }
} finally { Pop-Location }
Copy-Item -LiteralPath "$build/bin/PhotoCam.exe" -Destination "$stage/photocam/PhotoCam.exe"
foreach ($name in @('README.md','LICENSE','THIRD-PARTY-NOTICES.txt','Start-PhotoCam.cmd','Start-Watcher-CLI.cmd')) {
    Copy-Item -LiteralPath (Join-Path $root $name) -Destination $stage
}
foreach ($name in @('gui_app.ps1','Win32Helper.ps1','watch_and_click.ps1','pick_coords.ps1','test_popup.ps1')) {
    Copy-Item -LiteralPath "$root/watcher/$name" -Destination "$stage/watcher/$name"
}
Copy-Item -LiteralPath "$root/docs/ARCHITECTURE.md","$root/docs/PHOTOCAM_SPEC.md" -Destination "$stage/docs"
Copy-Item -LiteralPath "$photo/test_signal_sender.py" -Destination "$stage/photocam"
foreach ($module in @('photocam','watcher')) {
    Copy-Item -LiteralPath "$root/$module/config.example.json" -Destination "$stage/$module/config.json"
}
# Keep the empty photo directory when the archive is extracted.
[IO.File]::WriteAllText("$stage/photocam/photos/README.txt", 'Place JPG, PNG, BMP or WebP photos in this folder.')
$proc = Start-Process -FilePath $launcher -ArgumentList '--check' -Wait -PassThru
if ($proc.ExitCode) { throw 'Launcher layout check failed.' }
& "$stage/photocam/PhotoCam.exe" --help
if ($LASTEXITCODE) { throw 'Camera executable smoke test failed.' }
$zip = Join-Path $dist "PhotoCam-AutoSuite-v$Version-windows-x64.zip"
Compress-Archive -LiteralPath $stage -DestinationPath $zip -Force
$hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash.ToLowerInvariant()
[IO.File]::WriteAllText("$zip.sha256", "$hash  $([IO.Path]::GetFileName($zip))`n", [Text.Encoding]::ASCII)
Copy-Item -LiteralPath $launcher -Destination (Join-Path $root 'PhotoCam-AutoSuite.exe') -Force
Write-Output "$hash  $zip"

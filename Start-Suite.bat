@echo off
if exist "%~dp0PhotoCam-AutoSuite.exe" (
    start "" "%~dp0PhotoCam-AutoSuite.exe"
    exit /b
)
echo PhotoCam-AutoSuite.exe not found. Extract the Windows release or build it first.
pause
exit /b 1

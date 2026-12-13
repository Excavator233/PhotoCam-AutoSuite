@echo off
setlocal
pushd "%~dp0photocam" || exit /b 1
if exist "PhotoCam.new.exe" (
    tasklist /fi "imagename eq PhotoCam.exe" /nh | findstr /i /b /l "PhotoCam.exe" >nul
    if not errorlevel 1 (
        echo PhotoCam is running. Stop it before upgrading, or use Start-Suite.bat.
        popd
        pause
        exit /b 1
    )
    move /y "PhotoCam.new.exe" "PhotoCam.exe" >nul || (
        echo Upgrade pending. Close PhotoCam and try again.
        popd
        pause
        exit /b 1
    )
)
"%~dp0photocam\PhotoCam.exe" %*
set EXITCODE=%ERRORLEVEL%
popd
if not "%EXITCODE%"=="0" pause
exit /b %EXITCODE%

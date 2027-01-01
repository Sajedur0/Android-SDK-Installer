@echo off
rem One command: installs JDK 17 and the Android SDK, and sets JAVA_HOME, ANDROID_HOME, and PATH.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Android_SDK.ps1" -Choice 1
if errorlevel 1 (
    echo Setup failed. Read the error in the installer window and run Setup.cmd again.
    pause
    exit /b 1
)
call "%~dp0RefreshEnv.cmd"
if errorlevel 1 (
    pause
    exit /b 1
)
echo.
echo Done. Close ALL VS Code / Android Studio / terminal windows, open them again,
echo then run in your project:  gradlew assembleRelease
pause

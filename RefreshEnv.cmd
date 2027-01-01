@echo off
rem Loads JAVA_HOME, the Android variables, and PATH into THIS Command Prompt window.
rem Use: call "<installer folder>\RefreshEnv.cmd"    (no administrator rights needed)
for /f "usebackq tokens=1,* delims==" %%A in (`powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Android_SDK.ps1" -PrintShellEnv`) do set "%%A=%%B"
if not defined JAVA_HOME (
    echo JAVA_HOME is not set on this PC. Run "%~dp0Run.bat" and choose option 1.
    exit /b 1
)
if not exist "%JAVA_HOME%\bin\java.exe" (
    echo JAVA_HOME points to a folder without java.exe: "%JAVA_HOME%". Run "%~dp0Run.bat" and choose option 1.
    exit /b 1
)
if not exist "%ANDROID_HOME%\platform-tools\adb.exe" (
    echo The Android SDK was not found. ANDROID_HOME="%ANDROID_HOME%". Run "%~dp0Setup.cmd".
    exit /b 1
)
echo JAVA_HOME=%JAVA_HOME%
echo ANDROID_HOME=%ANDROID_HOME%

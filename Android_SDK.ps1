#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$OriginalUserSid,
    # Where the SDK goes. Left empty, an ANDROID_HOME that already points at a usable SDK wins.
    [string]$SdkRoot = '',
    # Android API level (and the Build Tools major) to install. 0 keeps the built-in default.
    [int]$ApiLevel = 0,
    # Where Flutter goes. Left empty, ANDROID_SDK_INSTALLER_FLUTTER_ROOT or C:\flutter wins.
    [string]$FlutterRoot = '',
    # Name of the virtual device option 4 creates. Left empty, Pixel_Api<level> is used.
    [string]$AvdName = '',
    # sdkmanager package id of the emulator system image, for example
    # system-images;android-36;google_apis;x86_64. Left empty, a host-ABI default is used.
    [string]$SystemImage = '',
    # Internal helper flag used by Run.bat to propagate updated variables and PATH to cmd.exe.
    [switch]$PrintShellEnv,
    # Runs one menu option and exits. Setup.cmd uses 1. A parameter survives the UAC hop,
    # which an environment variable does not.
    [ValidateSet('', '1', '2', '3', '4', '5')][string]$Choice = ''
)

$ErrorActionPreference = 'Stop'

function Update-CallerProcessEnvironment {
    param([switch]$EmitAssignments)
    foreach ($varName in @('JAVA_HOME', 'ANDROID_HOME', 'ANDROID_SDK_ROOT', 'ANDROID_NDK_HOME', 'FLUTTER_ROOT')) {
        $varVal = [Environment]::GetEnvironmentVariable($varName, 'User')
        if ([string]::IsNullOrWhiteSpace($varVal)) { $varVal = [Environment]::GetEnvironmentVariable($varName, 'Machine') }
        if (-not [string]::IsNullOrWhiteSpace($varVal)) {
            [Environment]::SetEnvironmentVariable($varName, $varVal, 'Process')
            if ($EmitAssignments) { Write-Output ($varName + '=' + $varVal) }
        }
    }
    $pathItems = @()
    if ($env:JAVA_HOME) {
        $cleanJavaHome = $env:JAVA_HOME.Trim().Trim([char]'"').TrimEnd('\')
        if ($cleanJavaHome -and (Test-Path -LiteralPath (Join-Path $cleanJavaHome 'bin') -PathType Container)) {
            $pathItems += (Join-Path $cleanJavaHome 'bin')
        }
    }
    foreach ($scopeName in @('Machine', 'User', 'Process')) {
        if ($EmitAssignments -and ($scopeName -eq 'Process')) { continue }
        $scopePath = [Environment]::GetEnvironmentVariable('Path', $scopeName)
        if ($scopePath) {
            foreach ($piece in ($scopePath -split ';')) {
                $expandedItem = [Environment]::ExpandEnvironmentVariables($piece.Trim().Trim([char]'"'))
                if ([string]::IsNullOrWhiteSpace($expandedItem)) { continue }
                $normItem = $expandedItem.TrimEnd('\')
                $seenItem = $false
                foreach ($existingItem in $pathItems) {
                    if ($existingItem.TrimEnd('\') -ieq $normItem) { $seenItem = $true; break }
                }
                if (-not $seenItem) { $pathItems += $expandedItem }
            }
        }
    }
    if ($pathItems.Count -gt 0) {
        $joinedPath = $pathItems -join ';'
        $env:Path = $joinedPath
        if ($EmitAssignments -and ($joinedPath.Length -lt 8000)) {
            Write-Output ('PATH=' + $joinedPath)
        }
    }
}

if ($PrintShellEnv) {
    Update-CallerProcessEnvironment -EmitAssignments
    exit 0
}
$script:InstallerVersion = '2.2.0'
$script:SdkRootOverride = $SdkRoot
$script:DefaultSdkRoot = 'C:\Android'
$script:SdkRoot = 'C:\Android'
# Resolved once, on first use, because an existing SDK elsewhere must not be silently repointed.
$script:SdkRootResolved = $false
$script:FlutterRootOverride = $FlutterRoot
$script:FlutterRoot = 'C:\flutter'
if ($env:ANDROID_SDK_INSTALLER_FLUTTER_ROOT) { $script:FlutterRoot = $env:ANDROID_SDK_INSTALLER_FLUTTER_ROOT }
if ($script:FlutterRootOverride) { $script:FlutterRoot = $script:FlutterRootOverride }
# Environment variables supply a default; an explicit parameter always wins, as with -SdkRoot.
$script:AvdNameOverride = ''
if ($env:ANDROID_SDK_INSTALLER_AVD_NAME) { $script:AvdNameOverride = $env:ANDROID_SDK_INSTALLER_AVD_NAME }
if ($AvdName) { $script:AvdNameOverride = $AvdName }
$script:SystemImageOverride = ''
if ($env:ANDROID_SDK_INSTALLER_SYSTEM_IMAGE) { $script:SystemImageOverride = $env:ANDROID_SDK_INSTALLER_SYSTEM_IMAGE }
if ($SystemImage) { $script:SystemImageOverride = $SystemImage }
$script:OriginalUserSid = $OriginalUserSid
# The JDK lookup runs java.exe, so its answer is cached until a JDK is installed mid-session.
$script:JdkInfoCache = $null
# True while an inline (single-line, redrawn) progress bar owns the current console line.
$script:InlineProgressActive = $false
$script:EnvBroadcastTypeLoaded = $false
# Set once the user has agreed to accept every Android SDK license; auto-answering a late prompt is
# only allowed afterwards, never as a default.
$script:AcceptAllLicensesGranted = $false
# Every caught failure is counted so the menu can leave a non-zero exit code behind for Run.bat/CI.
$script:FailureCount = 0

# Gradle and the Android Gradle Plugin support JDK 17 up to 21. Newer JDKs are reported but not used.
$script:JdkMinMajor = 17
$script:JdkMaxMajor = 21
$script:ApiLevelDefault = 36
$script:ApiLevel = $script:ApiLevelDefault
if ($ApiLevel -gt 0) { $script:ApiLevel = $ApiLevel }
elseif ($env:ANDROID_SDK_INSTALLER_API_LEVEL -match '^\d+$') { $script:ApiLevel = [int]$env:ANDROID_SDK_INSTALLER_API_LEVEL }
# CMake 4 removed compatibility with the `cmake_minimum_required(VERSION 3.4.1)` declarations that
# most Android and Flutter plugin CMakeLists still carry, so a 3.x build is the safe default.
$script:CMakePreferredMajor = 3
if ($env:ANDROID_SDK_INSTALLER_CMAKE_MAJOR -match '^\d+$') { $script:CMakePreferredMajor = [int]$env:ANDROID_SDK_INSTALLER_CMAKE_MAJOR }
if ($env:ANDROID_SDK_INSTALLER_ROOT) { $script:DefaultSdkRoot = $env:ANDROID_SDK_INSTALLER_ROOT }
if ($script:SdkRootOverride) { $script:DefaultSdkRoot = $script:SdkRootOverride }
$script:SdkRoot = $script:DefaultSdkRoot

# Remember the signed-in user's SID before UAC so C:\ installs remain usable by that user.
$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
if ([string]::IsNullOrWhiteSpace($script:OriginalUserSid)) { $script:OriginalUserSid = $currentIdentity.User.Value }
$principal = New-Object Security.Principal.WindowsPrincipal($currentIdentity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Requesting Administrator privileges...' -ForegroundColor Yellow
    # Windows PowerShell 5.1 is always present on Windows 10/11 and can run this script. Using
    # $PSHOME alone broke elevation under PowerShell 7, whose folder has no powershell.exe.
    $powerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $powerShellExe -PathType Leaf)) {
        try { $powerShellExe = (Get-Process -Id $PID -ErrorAction Stop).Path } catch { $powerShellExe = Join-Path $PSHOME 'powershell.exe' }
    }
    # Everything the caller passed must survive the elevation hop, or a scripted -SdkRoot/-ApiLevel
    # would silently fall back to the defaults in the elevated child.
    $elevationArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -OriginalUserSid `"$script:OriginalUserSid`""
    if ($script:SdkRootOverride) { $elevationArgs += " -SdkRoot `"$($script:SdkRootOverride.Replace('"', ''))`"" }
    if ($ApiLevel -gt 0) { $elevationArgs += " -ApiLevel $ApiLevel" }
    if ($script:FlutterRootOverride) { $elevationArgs += " -FlutterRoot `"$($script:FlutterRootOverride.Replace('"', ''))`"" }
    if ($script:AvdNameOverride) { $elevationArgs += " -AvdName `"$($script:AvdNameOverride.Replace('"', ''))`"" }
    if ($script:SystemImageOverride) { $elevationArgs += " -SystemImage `"$($script:SystemImageOverride.Replace('"', ''))`"" }
    if ($Choice) { $elevationArgs += " -Choice $Choice" }
    try {
        $elevated = Start-Process -FilePath $powerShellExe -ArgumentList $elevationArgs -Verb RunAs -Wait -PassThru
        Update-CallerProcessEnvironment
        exit $elevated.ExitCode
    } catch {
        Write-Host "Administrator elevation was cancelled or failed: $($_.Exception.Message)" -ForegroundColor Red
        # The helper functions are defined below this point, so this one wait is guarded by hand.
        try { [void](Read-Host 'Press Enter to exit') } catch { Start-Sleep -Seconds 5 }
        exit 1
    }
}

# The functions live in src\. Dot-sourcing keeps them in this script's scope.
foreach ($module in @('Common.ps1', 'Environment.ps1', 'Prerequisites.ps1', 'Transfer.ps1', 'SdkPackages.ps1', 'Installers.ps1', 'Diagnostics.ps1')) {
    $modulePath = Join-Path (Join-Path $PSScriptRoot 'src') $module
    if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
        Write-Host "Missing file: $modulePath. Download the whole repository, not only Android_SDK.ps1." -ForegroundColor Red
        exit 1
    }
    . $modulePath
}

Clear-StaleInstallerWorkDirs
# An unattended run selects its step through the environment and then leaves the menu on its own.
$pendingChoice = [string]$env:ANDROID_SDK_INSTALLER_CHOICE
if ($Choice) { $pendingChoice = $Choice }
if ($pendingChoice.Trim() -ne '3') {
    try {
        $movedEntries = @(Move-ToolEntriesToUserPath)
        if ($movedEntries.Count -gt 0) {
            Write-Host "[+] Moved user-writable folders from Machine PATH to User PATH: $($movedEntries -join ', ')" -ForegroundColor Green
            Broadcast-EnvironmentChange
        }
    } catch { Write-Warning "Could not move tool folders out of Machine PATH: $($_.Exception.Message)" }
    if (Repair-JavaEnvironmentIfNeeded) {
        Write-Host "[+] Synchronized JAVA_HOME and PATH for installed JDK ($env:JAVA_HOME)." -ForegroundColor Green
    }
}
while ($true) {
    try { Clear-Host } catch { }
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host "     Android SDK & Flutter Installer for Windows  v$($script:InstallerVersion)" -ForegroundColor Cyan
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host ''
    Write-Host "  1. Java SDK + Android SDK Installation (JDK $script:JdkMinMajor & $script:SdkRoot)" -ForegroundColor Yellow
    Write-Host "  2. Flutter Installation ($script:FlutterRoot)" -ForegroundColor Yellow
    Write-Host '  3. Check Environment Paths' -ForegroundColor Yellow
    Write-Host '  4. Android Emulator + AVD (optional, about 4 GB)' -ForegroundColor Yellow
    Write-Host '  5. Install everything: 1 + 2 + 4 (recommended)' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '  0. Exit' -ForegroundColor Gray
    Write-Host ''
    Write-SetupStatusLine
    if ($script:FailureCount -gt 0) {
        Write-Host ''
        Write-Host "  $script:FailureCount step(s) failed in this session. Option 3 lists what is still missing." -ForegroundColor Yellow
    }
    Write-Host ''
    $choice = $pendingChoice.Trim()
    $pendingChoice = ''
    if ([string]::IsNullOrWhiteSpace($choice)) { $choice = Read-InstallerInput -Prompt 'Enter your choice (1, 2, 3, 4, 5, or 0)' -Default '0' -Choices '1|2|3|4|5|0' }
    switch ($choice) {
        '1' { try { Install-AndroidSdk } catch { $script:FailureCount++; Close-InlineProgressLine; Write-Host "`nANDROID SDK INSTALLATION FAILED: $($_.Exception.Message)" -ForegroundColor Red }; Wait-ForEnter 'Press Enter to return to the menu...' }
        '2' { try { Install-Flutter } catch { $script:FailureCount++; Close-InlineProgressLine; Write-Host "`nFLUTTER INSTALLATION FAILED: $($_.Exception.Message)" -ForegroundColor Red }; Wait-ForEnter 'Press Enter to return to the menu...' }
        '3' { try { Show-EnvironmentPathStatus } catch { $script:FailureCount++; Close-InlineProgressLine; Write-Host "`nENVIRONMENT PATH CHECK FAILED: $($_.Exception.Message)" -ForegroundColor Red }; Wait-ForEnter 'Press Enter to return to the menu...' }
        '4' { try { Install-Emulator } catch { $script:FailureCount++; Close-InlineProgressLine; Write-Host "`nEMULATOR INSTALLATION FAILED: $($_.Exception.Message)" -ForegroundColor Red }; Wait-ForEnter 'Press Enter to return to the menu...' }
        '5' { try { Install-Everything } catch { $script:FailureCount++; Close-InlineProgressLine; Write-Host "`nFULL SETUP FAILED: $($_.Exception.Message)" -ForegroundColor Red }; Wait-ForEnter 'Press Enter to return to the menu...' }
        '0' {
            if ($script:FailureCount -gt 0) {
                # Run.bat forwards this code, so a scripted run can tell success from a handled failure.
                Write-Host "Exiting with code 1 ($script:FailureCount failed step(s) in this session)." -ForegroundColor Yellow
                exit 1
            }
            exit 0
        }
        default { Write-Host 'Invalid choice. Enter 1, 2, 3, 4, 5, or 0.' -ForegroundColor Red; Start-Sleep -Seconds 1 }
    }
    if ($Choice) { exit [int]($script:FailureCount -gt 0) }
}

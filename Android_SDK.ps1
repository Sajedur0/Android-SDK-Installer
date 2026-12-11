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
    [switch]$PrintShellEnv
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

function Wait-ForEnter {
    param([string]$Message = 'Press Enter to continue...')
    if (-not (Test-InteractiveConsoleHost)) { return }
    [void](Read-InstallerInput -Prompt $Message)
}

function Invoke-ExternalToHost {
    param([Parameter(Mandatory = $true)][string]$Path, [string[]]$ArgumentList = @())
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # Merged native stderr arrives as ErrorRecord objects. Out-Host renders those as
        # NativeCommandError blocks, so a plain tool warning looks like a script failure.
        # Print the text of each line instead and keep only the exit code.
        & $Path @ArgumentList 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { Write-Host $_.Exception.Message -ForegroundColor DarkYellow }
            elseif ($null -ne $_) { Write-Host $_.ToString() }
        }
        $code = $LASTEXITCODE
        return $code
    } finally {
        $ErrorActionPreference = $savedPreference
    }
}

function Format-ProcessArgument {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    # Leave plain paths, flags, and slash/colon tokens bare; quote spaces, quotes, and cmd.exe
    # batch parameter delimiters (; = , & | < > ( ) ^ % !) so every argument arrives intact.
    if ($Value -match '^[A-Za-z0-9_.\-:\\/]+$') { return $Value }
    $builder = New-Object Text.StringBuilder
    [void]$builder.Append('"')
    $backslashes = 0
    for ($i = 0; $i -lt $Value.Length; $i++) {
        $ch = $Value[$i]
        if ($ch -eq [char]'\') {
            $backslashes++
        } elseif ($ch -eq [char]'"') {
            [void]$builder.Append(([string][char]'\') * ($backslashes * 2 + 1))
            [void]$builder.Append('"')
            $backslashes = 0
        } else {
            if ($backslashes -gt 0) {
                [void]$builder.Append(([string][char]'\') * $backslashes)
                $backslashes = 0
            }
            [void]$builder.Append($ch)
        }
    }
    if ($backslashes -gt 0) {
        [void]$builder.Append(([string][char]'\') * ($backslashes * 2))
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Complete-ConsoleLineAfterNative {
    # Native tools such as android.exe redraw progress bars with "\r" and can exit without writing
    # a final newline, which would leave the next Write-Host starting mid-line on top of the bar.
    if (-not (Test-InlineProgressSupported)) { return }
    try {
        if ($Host.UI.RawUI.CursorPosition.X -gt 0) { Write-Host '' }
    } catch { }
}

function Invoke-ExternalInteractive {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string[]]$ArgumentList = @(),
        [AllowEmptyCollection()][string[]]$Answers = @()
    )
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # Start the child directly with RedirectStandardOutput = $false and RedirectStandardError = $false
        # instead of invoking "& $Path" inside a function whose return value is assigned ("$code = ...").
        # A captured function pipeline redirects native stdout into the return value, which both hides
        # live progress bars/prompts while the tool runs and turns "$code" into "@(<stdout>, <exit>)".
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $false
        $psi.RedirectStandardError = $false
        $psi.RedirectStandardInput = ($Answers.Count -gt 0)

        $formattedArgs = @($ArgumentList | ForEach-Object { Format-ProcessArgument $_ }) -join ' '
        if ([IO.Path]::GetExtension($Path) -imatch '^\.(bat|cmd)$') {
            $psi.FileName = if ($env:ComSpec) { $env:ComSpec } else { 'cmd.exe' }
            $commandLine = Format-ProcessArgument $Path
            if ($formattedArgs) { $commandLine += ' ' + $formattedArgs }
            $psi.Arguments = '/d /s /c "' + $commandLine + '"'
        } else {
            $psi.FileName = $Path
            $psi.Arguments = $formattedArgs
        }

        $process = [Diagnostics.Process]::Start($psi)
        if ($null -eq $process) { throw "Process could not be started: $Path" }
        try {
            if ($Answers.Count -gt 0) {
                $payloadText = ($Answers -join [Environment]::NewLine) + [Environment]::NewLine
                $payload = [Text.Encoding]::ASCII.GetBytes($payloadText)
                $writeTask = $null
                try {
                    $baseStream = $process.StandardInput.BaseStream
                    $writeTask = $baseStream.WriteAsync($payload, 0, $payload.Length)
                } catch { }
                while (-not $process.WaitForExit(100)) {
                    if (($null -ne $writeTask) -and $writeTask.IsCompleted) {
                        try { $process.StandardInput.Close() } catch { }
                        $writeTask = $null
                    }
                }
                try { $process.StandardInput.Close() } catch { }
                $process.WaitForExit()
            } else {
                $process.WaitForExit()
            }
            $code = [int]$process.ExitCode
        } finally {
            $process.Dispose()
        }
        Complete-ConsoleLineAfterNative
        $global:LASTEXITCODE = $code
        return [int]$code
    } finally {
        $ErrorActionPreference = $savedPreference
    }
}

function Invoke-ExternalCapture {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string[]]$ArgumentList = @(),
        [AllowEmptyCollection()][string[]]$Answers = @()
    )
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # -Answers keeps a captured run from blocking on a prompt it can never display.
        if ($Answers.Count -gt 0) { $output = @($Answers | & $Path @ArgumentList 2>&1) }
        else { $output = @(& $Path @ArgumentList 2>&1) }
        $code = $LASTEXITCODE
        return [pscustomobject]@{ Output = $output; ExitCode = $code }
    } finally {
        $ErrorActionPreference = $savedPreference
    }
}

function Normalize-PathEntry {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return '' }
    $trimmed = $Value.Trim().Trim([char]'"').Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) { return '' }
    if ($trimmed -eq '/' -or $trimmed -eq '\') { return $trimmed }
    return $trimmed.TrimEnd('\', '/')
}

function Get-InstallerStateRoot {
    param([string]$Subfolder = '')
    $root = $env:ProgramData
    if ([string]::IsNullOrWhiteSpace($root)) { $root = $env:LOCALAPPDATA }
    if ([string]::IsNullOrWhiteSpace($root)) { $root = $env:TEMP }
    $state = Join-Path $root 'Android-SDK-Installer'
    if (-not [string]::IsNullOrWhiteSpace($Subfolder)) { $state = Join-Path $state $Subfolder }
    if (-not (Test-Path -LiteralPath $state -PathType Container)) {
        try { New-Item -ItemType Directory -Path $state -Force -ErrorAction Stop | Out-Null } catch { }
    }
    return $state
}

function Test-InstallerFlag {
    # Every ANDROID_SDK_INSTALLER_* switch is read the same way. A plain truthiness test would treat
    # NO_CACHE=0 or NO_PROGRESS=false as "on", which is the opposite of what the value says.
    param([AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return ($Value -imatch '^(y|yes|true|1|on)$')
}

function Read-InstallerCache {
    # Returns cached text while the entry is younger than $MaxAgeHours, otherwise $null.
    param([Parameter(Mandatory = $true)][string]$Name, [double]$MaxAgeHours = 6)
    if (Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_NO_CACHE) { return $null }
    $path = Join-Path (Get-InstallerStateRoot 'cache') $Name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        if (((Get-Date) - (Get-Item -LiteralPath $path).LastWriteTime).TotalHours -gt $MaxAgeHours) { return $null }
        $text = [string](Get-Content -LiteralPath $path -Raw -ErrorAction Stop)
        # Set-Content -Encoding UTF8 writes a BOM on Windows PowerShell 5.1. Left in place it makes
        # a cached number like "15859902" fail its ^\d+$ check and defeats every text cache.
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
        return $text
    } catch { return $null }
}

function Write-InstallerCache {
    param([Parameter(Mandatory = $true)][string]$Name, [AllowEmptyString()][string]$Content)
    if ((Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_NO_CACHE) -or [string]::IsNullOrWhiteSpace($Content)) { return }
    try { Set-Content -LiteralPath (Join-Path (Get-InstallerStateRoot 'cache') $Name) -Value $Content -Encoding UTF8 -Force -ErrorAction Stop } catch { }
}

function Test-InteractiveConsoleHost {
    # True only when a real console can both show a prompt and take keystrokes. A piped or ISE host
    # answers nothing, so every prompt needs a documented default instead of an endless re-ask.
    if (Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_ASSUME_INTERACTIVE) { return $true }
    if (Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_ASSUME_NONINTERACTIVE) { return $false }
    if ($Host.Name -like '*ISE*') { return $false }
    try { if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return $false } } catch { return $false }
    try {
        $ui = $Host.UI.RawUI
        if ($null -eq $ui) { return $false }
        $null = $ui.WindowSize
    } catch { return $false }
    return $true
}

function Read-InstallerInput {
    param(
        [Parameter(Mandatory = $true)][string]$Prompt,
        [string]$Default = '',
        [string]$Choices = ''
    )
    if (-not (Test-InteractiveConsoleHost)) { return $Default }
    $attempts = 0
    while ($attempts -lt 10) {
        $attempts++
        try { $answer = [string](Read-Host $Prompt) } catch { return $Default }
        $answer = $answer.Trim()
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        if ([string]::IsNullOrWhiteSpace($Choices)) { return $answer }
        foreach ($choice in ($Choices -split '\|')) { if ($answer -ieq $choice) { return $choice } }
        Write-Host "Unrecognised answer [$answer]. Enter one of: $(($Choices -split '\|') -join ', ')" -ForegroundColor Yellow
    }
    return $Default
}

function Clear-StaleInstallerWorkDirs {
    # A Ctrl+C, a closed window, or a reboot leaves multi-gigabyte staging folders in TEMP forever.
    $removed = 0
    foreach ($pattern in @('AndroidSdkInstaller-*', 'FlutterInstaller-*', 'TemurinJdk-*', 'GitInstaller-*')) {
        foreach ($dir in (Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter $pattern -ErrorAction SilentlyContinue)) {
            try { if (((Get-Date) - $dir.LastWriteTime).TotalHours -lt 12) { continue } } catch { continue }
            try { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop; $removed++ } catch { }
        }
    }
    if ($removed -gt 0) { Write-Host "[*] Removed $removed staging folder(s) left behind by an earlier run." -ForegroundColor Gray }
}

function Open-EnvironmentRegistryKey {
    param(
        [ValidateSet('User', 'Machine')][string]$Scope = 'Machine',
        [bool]$Writable = $false
    )
    if ($Scope -eq 'Machine') {
        return [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $Writable)
    }
    # When UAC elevated under a different administrator account, CurrentUser points at the admin
    # hive rather than the interactive user's profile; target OriginalUserSid first when available.
    if (-not [string]::IsNullOrWhiteSpace($script:OriginalUserSid)) {
        try {
            $sidSubKey = "$($script:OriginalUserSid)\Environment"
            $sidKey = [Microsoft.Win32.Registry]::Users.OpenSubKey($sidSubKey, $Writable)
            if ($null -ne $sidKey) { return $sidKey }
        } catch { }
    }
    $cuKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $Writable)
    if (($null -eq $cuKey) -and $Writable) {
        $cuKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
    }
    return $cuKey
}

function Set-OriginalUserEnvironmentVariable {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowEmptyString()][string]$Value = ''
    )
    try {
        if ([string]::IsNullOrEmpty($Value)) { [Environment]::SetEnvironmentVariable($Name, $null, 'User') }
        else { [Environment]::SetEnvironmentVariable($Name, $Value, 'User') }
    } catch { }
    if (-not [string]::IsNullOrWhiteSpace($script:OriginalUserSid)) {
        try {
            $sidKey = [Microsoft.Win32.Registry]::Users.OpenSubKey("$($script:OriginalUserSid)\Environment", $true)
            if ($null -ne $sidKey) {
                try {
                    if ([string]::IsNullOrEmpty($Value)) { $sidKey.DeleteValue($Name, $false) }
                    else { $sidKey.SetValue($Name, $Value, [Microsoft.Win32.RegistryValueKind]::String) }
                } finally { $sidKey.Close() }
            }
        } catch { }
    }
}

function Get-RawPathVariable {
    # [Environment]::GetEnvironmentVariable() expands REG_EXPAND_SZ values, so writing the result
    # straight back would hard-code %SystemRoot%-style entries. The registry keeps them verbatim.
    param([ValidateSet('User', 'Machine')][string]$Scope = 'Machine')
    $result = $null
    try {
        $key = Open-EnvironmentRegistryKey -Scope $Scope -Writable $false
        if ($null -ne $key) {
            try {
                $raw = $key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                $kind = [Microsoft.Win32.RegistryValueKind]::Unknown
                try { $kind = $key.GetValueKind('Path') } catch { }
                $result = [pscustomobject]@{ Value = [string]$raw; Expandable = ($kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) }
            } finally { $key.Close() }
        }
    } catch { $result = $null }
    if ($null -eq $result) {
        $result = [pscustomobject]@{ Value = [string][Environment]::GetEnvironmentVariable('Path', $Scope); Expandable = $true }
    }
    return $result
}

function Set-RawPathVariable {
    param(
        [ValidateSet('User', 'Machine')][string]$Scope = 'Machine',
        [AllowEmptyString()][string]$Value = '',
        [bool]$Expandable = $true
    )
    try {
        $key = Open-EnvironmentRegistryKey -Scope $Scope -Writable $true
        if ($null -eq $key) { throw 'the Environment registry key could not be opened for writing' }
        try {
            $kind = [Microsoft.Win32.RegistryValueKind]::String
            if ($Expandable) { $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString }
            $key.SetValue('Path', $Value, $kind)
        } finally { $key.Close() }
        return $true
    } catch {
        try { [Environment]::SetEnvironmentVariable('Path', $Value, $Scope); return $true } catch { return $false }
    }
}

function Get-VolumeFreeBytes {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $probe = $Path
        if (-not [IO.Path]::IsPathRooted($probe)) { $probe = [IO.Path]::GetFullPath($probe) }
        while ($probe -and ($probe -ne [IO.Path]::GetPathRoot($probe)) -and -not (Test-Path -LiteralPath $probe)) { $probe = Split-Path -Parent $probe }
        $root = [IO.Path]::GetPathRoot($probe)
        if ([string]::IsNullOrWhiteSpace($root)) { return [double]-1 }
        return [double](New-Object IO.DriveInfo($root.TrimEnd('\'))).AvailableFreeSpace
    } catch { return [double]-1 }
}

function Assert-DiskSpace {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][double]$RequiredBytes,
        [string]$Label = 'this step'
    )
    $free = Get-VolumeFreeBytes $Path
    $drive = 'the target volume'
    try { $drive = Split-Path -Qualifier $Path } catch { }
    if ($free -lt 0) {
        Write-Host "[*] Free space for $Path could not be measured; continuing without a disk-space check." -ForegroundColor Gray
        return
    }
    if ($free -lt $RequiredBytes) {
        throw "Not enough free space on $drive for ${Label}: $(Format-ByteSize $free) free, about $(Format-ByteSize $RequiredBytes) needed. Free up space, or pass -SdkRoot with a folder on a larger volume."
    }
    if ($free -lt ($RequiredBytes * 1.5)) {
        Write-Host "[!] Only $(Format-ByteSize $free) free on $drive for ${Label} (about $(Format-ByteSize $RequiredBytes) needed)." -ForegroundColor Yellow
    }
}

function Get-FileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    try { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant() } catch { return '' }
}

function Test-FileSha256 {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Expected = ''
    )
    if ([string]::IsNullOrWhiteSpace($Expected)) { return $true }
    $wanted = $Expected.Trim().Replace('sha256:', '').Replace('sha256/', '').ToUpperInvariant()
    $actual = Get-FileSha256 $Path
    if ([string]::IsNullOrWhiteSpace($actual)) {
        Write-Warning "The SHA-256 of $([IO.Path]::GetFileName($Path)) could not be computed, so the download was not verified."
        return $true
    }
    return ($actual -eq $wanted)
}

function Test-AndroidSdkRoot {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    if (Test-Path -LiteralPath (Join-Path $Path 'platform-tools\adb.exe') -PathType Leaf) { return $true }
    return (Test-CmdlineToolsDirectory (Join-Path $Path 'cmdline-tools\latest'))
}

function Resolve-AndroidSdkRoot {
    param([switch]$Quiet)
    if ($script:SdkRootResolved) { return $script:SdkRoot }
    $target = Normalize-PathEntry $script:DefaultSdkRoot
    if ([string]::IsNullOrWhiteSpace($target)) { $target = 'C:\Android' }
    $existing = [string][Environment]::GetEnvironmentVariable('ANDROID_HOME', 'Machine')
    if ([string]::IsNullOrWhiteSpace($existing)) { $existing = [string][Environment]::GetEnvironmentVariable('ANDROID_HOME', 'User') }
    $existing = Normalize-PathEntry $existing
    # Android Studio keeps its SDK under the user profile. Repointing that machine at C:\Android and
    # downloading a second multi-gigabyte SDK has to be a decision, never a side effect of option 1.
    if ($existing -and ($existing -ine $target) -and (Test-AndroidSdkRoot $existing)) {
        if ($script:SdkRootOverride -or $env:ANDROID_SDK_INSTALLER_ROOT -or $Quiet -or -not (Test-InteractiveConsoleHost)) {
            Write-Host "[*] Reusing the Android SDK already configured at $existing (pass -SdkRoot to force another location)." -ForegroundColor Yellow
            $target = $existing
        } else {
            Write-Host "[*] ANDROID_HOME already points at a usable Android SDK: $existing" -ForegroundColor Yellow
            Write-Host "    $target is only needed when you want a second, IDE-free SDK at a fixed path." -ForegroundColor Gray
            $answer = Read-InstallerInput -Prompt "Keep using $existing? (Y = keep it, N = install to $target)" -Default 'Y' -Choices 'Y|N'
            if ($answer -ieq 'Y') { $target = $existing }
        }
    }
    if ($target -match '\s') {
        # The NDK, CMake, and several Gradle tasks break on an SDK path with spaces.
        Write-Host "[!] The Android SDK path contains a space ($target). NDK and CMake builds often fail there; prefer a path such as C:\Android (-SdkRoot)." -ForegroundColor Yellow
    }
    $script:SdkRoot = $target
    $script:SdkRootResolved = $true
    return $script:SdkRoot
}

function Get-SdkPackageManagerHint {
    param(
        [AllowEmptyString()][string]$SdkManager = '',
        [AllowEmptyString()][string]$AndroidCli = '',
        [string]$SdkRoot = '',
        [string]$Arguments = ''
    )
    # Only name a tool that exists, or a repair instruction points at a path nobody can run.
    if ($SdkManager -and (Test-Path -LiteralPath $SdkManager -PathType Leaf)) { return ("`"$SdkManager`" `"--sdk_root=$SdkRoot`" $Arguments").Trim() }
    if ($AndroidCli -and (Test-Path -LiteralPath $AndroidCli -PathType Leaf)) { return ("`"$AndroidCli`" `"--sdk=$SdkRoot`" sdk $Arguments").Trim() }
    return "the Android SDK command-line tools $Arguments".Trim()
}

function Get-InstalledSdkPackagesOnDisk {
    param([Parameter(Mandatory = $true)][string]$SdkRoot)
    # Reads what is really in the SDK folder: cheaper than a repository round-trip, and it also
    # recognises packages another tool (Android Studio) installed.
    $found = @()
    if (-not (Test-Path -LiteralPath $SdkRoot -PathType Container)) { return @() }
    $xmlFiles = @()
    foreach ($name in @('platform-tools', 'emulator', 'cmdline-tools', 'extras')) {
        $dir = Join-Path $SdkRoot $name
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        $ownXml = Join-Path $dir 'package.xml'
        if (Test-Path -LiteralPath $ownXml -PathType Leaf) { $xmlFiles += $ownXml }
        foreach ($child in (Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)) {
            $childXml = Join-Path $child.FullName 'package.xml'
            if (Test-Path -LiteralPath $childXml -PathType Leaf) { $xmlFiles += $childXml }
        }
    }
    foreach ($name in @('platforms', 'build-tools', 'ndk', 'cmake', 'patch', 'sources')) {
        $parent = Join-Path $SdkRoot $name
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { continue }
        foreach ($child in (Get-ChildItem -LiteralPath $parent -Directory -ErrorAction SilentlyContinue)) {
            $childXml = Join-Path $child.FullName 'package.xml'
            if (Test-Path -LiteralPath $childXml -PathType Leaf) { $xmlFiles += $childXml }
        }
    }
    foreach ($xml in $xmlFiles) {
        try { $text = [string](Get-Content -LiteralPath $xml -Raw -ErrorAction Stop) } catch { continue }
        foreach ($match in [regex]::Matches($text, '(?:localPackage|remotePackage)[^>]*?path="(?<id>[^"]+)"')) {
            $id = $match.Groups['id'].Value
            if ($id) { $found += $id }
        }
    }
    # Marker files catch hand-extracted tools and folders that never got a package.xml. A folder that
    # is present but incomplete stays unlisted, so a half-extracted NDK is never advertised as usable.
    $markers = @(
        [pscustomobject]@{ group = 'platforms'; marker = 'android.jar'; prefix = 'platforms;android-'; strip = '^android-' },
        [pscustomobject]@{ group = 'build-tools'; marker = 'aapt2.exe'; prefix = 'build-tools;'; strip = '' },
        [pscustomobject]@{ group = 'ndk'; marker = 'source.properties'; prefix = 'ndk;'; strip = '' },
        [pscustomobject]@{ group = 'cmake'; marker = 'bin\cmake.exe'; prefix = 'cmake;'; strip = '' }
    )
    foreach ($entry in $markers) {
        $parent = Join-Path $SdkRoot $entry.group
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { continue }
        foreach ($child in (Get-ChildItem -LiteralPath $parent -Directory -ErrorAction SilentlyContinue)) {
            if (-not (Test-Path -LiteralPath (Join-Path $child.FullName $entry.marker) -PathType Leaf)) { continue }
            $suffix = $child.Name
            if ($entry.strip) { $suffix = $child.Name -replace $entry.strip, '' }
            $found += ($entry.prefix + $suffix)
        }
    }
    if (Test-Path -LiteralPath (Join-Path $SdkRoot 'platform-tools\adb.exe') -PathType Leaf) { $found += 'platform-tools' }
    if (Test-Path -LiteralPath (Join-Path $SdkRoot 'emulator\emulator.exe') -PathType Leaf) { $found += 'emulator' }
    $found += @(Get-SystemImageFolders -SdkRoot $SdkRoot)
    return @($found | Sort-Object -Unique)
}

function Test-SdkPackageInstalled {
    param([AllowEmptyCollection()][string[]]$Installed = @(), [string]$Package = '')
    if ([string]::IsNullOrWhiteSpace($Package)) { return $false }
    foreach ($entry in $Installed) { if ($entry -ieq $Package) { return $true } }
    return $false
}

function Get-PartialSdkPackageFolders {
    param([Parameter(Mandatory = $true)][string]$SdkRoot)
    # A version folder without its marker file is a half-finished download. Tooling picks such a
    # folder up by name and then fails in confusing ways, so the installer names it instead of
    # pretending it is not there.
    $partial = @()
    $checks = @(
        [pscustomobject]@{ group = 'platforms'; marker = 'android.jar' },
        [pscustomobject]@{ group = 'build-tools'; marker = 'aapt2.exe' },
        [pscustomobject]@{ group = 'ndk'; marker = 'source.properties' },
        [pscustomobject]@{ group = 'cmake'; marker = 'bin\cmake.exe' }
    )
    foreach ($entry in $checks) {
        $parent = Join-Path $SdkRoot $entry.group
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { continue }
        foreach ($child in (Get-ChildItem -LiteralPath $parent -Directory -ErrorAction SilentlyContinue)) {
            if ($child.Name -like '*.backup-*') { continue }
            if ($child.Name -like '*.installer*') { continue }
            if (Test-Path -LiteralPath (Join-Path $child.FullName $entry.marker) -PathType Leaf) { continue }
            $partial += (Join-Path $entry.group $child.Name)
        }
    }
    return @($partial)
}

function Test-DirectoryModifiableBySid {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Sid
    )
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $wanted = [int][Security.AccessControl.FileSystemRights]::Modify
        foreach ($ace in $acl.Access) {
            if ($ace.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
            $identity = $null
            try { $identity = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { $identity = $null }
            if ($identity -ne $Sid) { continue }
            if ((([int]$ace.FileSystemRights) -band $wanted) -eq $wanted) { return $true }
        }
    } catch { }
    return $false
}

function Add-PathEntry {
    param(
        [Parameter(Mandatory = $true)][string]$Entry,
        [ValidateSet('User', 'Machine')][string]$Scope = 'Machine',
        [switch]$Prepend
    )
    $wanted = Normalize-PathEntry $Entry
    if (-not $wanted) { return }
    $raw = Get-RawPathVariable -Scope $Scope
    $current = [string]$raw.Value
    $items = @()
    if (-not [string]::IsNullOrWhiteSpace($current)) { $items = @($current -split ';' | Where-Object { $_.Trim() }) }

    # Match the literal normalized directory rather than an unexpanded %VAR% placeholder so a stale
    # or unexpanded %JAVA_HOME%\bin entry never stops the real bin directory from being persisted.
    $literalIndex = -1
    for ($i = 0; $i -lt $items.Count; $i++) {
        if ((Normalize-PathEntry $items[$i]) -ieq $wanted) {
            $literalIndex = $i
            break
        }
    }

    # Always write PATH as REG_EXPAND_SZ (Expandable = $true), repairing any prior REG_SZ corruption.
    $needsWrite = (-not [bool]$raw.Expandable)
    if ($Prepend) {
        if ($literalIndex -ne 0) {
            $filtered = @($items | Where-Object { (Normalize-PathEntry $_) -ine $wanted })
            $items = @($Entry) + $filtered
            $needsWrite = $true
        }
    } elseif ($literalIndex -lt 0) {
        $items += $Entry
        $needsWrite = $true
    }

    if ($needsWrite) {
        $newValue = $items -join ';'
        if ($newValue.Length -gt 30000) { throw "The $Scope PATH is too long ($($newValue.Length) characters). Remove obsolete entries and retry." }
        if (-not (Set-RawPathVariable -Scope $Scope -Value $newValue -Expandable $true)) {
            throw "The $Scope PATH could not be written. Check that this session may still change system environment variables."
        }
    }

    $processItems = @()
    if ($env:Path) { $processItems = @($env:Path -split ';' | Where-Object { $_.Trim() }) }
    if ($Prepend) {
        $otherProcessItems = @($processItems | Where-Object { (Normalize-PathEntry $_) -ine $wanted })
        $env:Path = (@($Entry) + $otherProcessItems) -join ';'
    } else {
        $processHasEntry = $false
        foreach ($item in $processItems) { if ((Normalize-PathEntry $item) -ieq $wanted) { $processHasEntry = $true; break } }
        if (-not $processHasEntry) { $processItems += $Entry; $env:Path = $processItems -join ';' }
    }
}

function Refresh-ProcessPath {
    $all = @()
    if ($env:JAVA_HOME) {
        $javaBin = Join-Path ($env:JAVA_HOME.Trim().Trim([char]'"')) 'bin'
        if (Test-Path -LiteralPath $javaBin -PathType Container) { $all += $javaBin }
    }
    foreach ($scope in @('Machine', 'User')) {
        $value = [Environment]::GetEnvironmentVariable('Path', $scope)
        if ($value) {
            foreach ($piece in ($value -split ';')) {
                $expanded = [Environment]::ExpandEnvironmentVariables($piece.Trim().Trim([char]'"'))
                if (-not [string]::IsNullOrWhiteSpace($expanded)) { $all += $expanded }
            }
        }
    }
    if ($env:Path) {
        foreach ($piece in ($env:Path -split ';')) {
            $expanded = [Environment]::ExpandEnvironmentVariables($piece.Trim().Trim([char]'"'))
            if (-not [string]::IsNullOrWhiteSpace($expanded)) { $all += $expanded }
        }
    }
    $unique = @()
    foreach ($item in $all) {
        $found = $false
        foreach ($saved in $unique) { if ((Normalize-PathEntry $saved) -ieq (Normalize-PathEntry $item)) { $found = $true; break } }
        if (-not $found) { $unique += $item }
    }
    $env:Path = $unique -join ';'
}

function Broadcast-EnvironmentChange {
    try {
        if (-not $script:EnvBroadcastTypeLoaded) {
            Add-Type -Namespace Native -Name SdkEnvironmentBroadcast -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint="SendMessageTimeoutW", SetLastError=true, CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
public static extern System.IntPtr SendMessageTimeoutW(System.IntPtr hWnd, System.UInt32 Msg, System.UIntPtr wParam, string lParam, System.UInt32 fuFlags, System.UInt32 uTimeout, out System.UIntPtr lpdwResult);
[System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint="SendMessageTimeoutA", SetLastError=true, CharSet=System.Runtime.InteropServices.CharSet.Ansi)]
public static extern System.IntPtr SendMessageTimeoutA(System.IntPtr hWnd, System.UInt32 Msg, System.UIntPtr wParam, string lParam, System.UInt32 fuFlags, System.UInt32 uTimeout, out System.UIntPtr lpdwResult);
'@ -ErrorAction Stop | Out-Null
            $script:EnvBroadcastTypeLoaded = $true
        }
        $result = [UIntPtr]::Zero
        [void][Native.SdkEnvironmentBroadcast]::SendMessageTimeoutW([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 0x0002, 2000, [ref]$result)
        [void][Native.SdkEnvironmentBroadcast]::SendMessageTimeoutA([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 0x0002, 2000, [ref]$result)
    } catch {
        # The environment is persisted even if the notification cannot be sent.
    }
}

function Set-JavaEnvironment {
    param([Parameter(Mandatory = $true)][string]$JavaHome)
    $cleanHome = Normalize-PathEntry ($JavaHome.Trim().Trim([char]'"'))
    if ([string]::IsNullOrWhiteSpace($cleanHome)) { throw 'JAVA_HOME path is empty.' }
    $javaBin = Join-Path $cleanHome 'bin'
    $javaExe = Join-Path $javaBin 'java.exe'
    if (-not (Test-Path -LiteralPath $javaExe -PathType Leaf)) {
        throw "java.exe was not found under $javaBin."
    }

    # Synchronize JAVA_HOME across Machine, User (including OriginalUserSid), and Process so a stale
    # per-user JAVA_HOME never shadows Machine JAVA_HOME in new shells.
    [Environment]::SetEnvironmentVariable('JAVA_HOME', $cleanHome, 'Machine')
    Set-OriginalUserEnvironmentVariable -Name 'JAVA_HOME' -Value $cleanHome
    $env:JAVA_HOME = $cleanHome

    # Prepend the literal <JAVA_HOME>\bin directory to both Machine and User PATH so java/javac work
    # ahead of any stale Oracle javapath shim or unsupported JDK version.
    Add-PathEntry -Entry $javaBin -Scope 'Machine' -Prepend
    try { Add-PathEntry -Entry $javaBin -Scope 'User' -Prepend } catch { }
    Refresh-ProcessPath
    Broadcast-EnvironmentChange
}

function Set-AndroidEnvironment {
    # The root may be an existing ANDROID_HOME, so resolve before persisting anything.
    $null = Resolve-AndroidSdkRoot -Quiet
    [Environment]::SetEnvironmentVariable('ANDROID_HOME', $script:SdkRoot, 'Machine')
    [Environment]::SetEnvironmentVariable('ANDROID_SDK_ROOT', $script:SdkRoot, 'Machine')
    Set-OriginalUserEnvironmentVariable -Name 'ANDROID_HOME' -Value $script:SdkRoot
    Set-OriginalUserEnvironmentVariable -Name 'ANDROID_SDK_ROOT' -Value $script:SdkRoot
    $env:ANDROID_HOME = $script:SdkRoot
    $env:ANDROID_SDK_ROOT = $script:SdkRoot

    $ndk = Get-LatestVersionFolder (Join-Path $script:SdkRoot 'ndk') 'source.properties'
    if ($ndk) {
        [Environment]::SetEnvironmentVariable('ANDROID_NDK_HOME', $ndk, 'Machine')
        Set-OriginalUserEnvironmentVariable -Name 'ANDROID_NDK_HOME' -Value $ndk
        $env:ANDROID_NDK_HOME = $ndk
    } else {
        # A stale value pointing at a removed or half-extracted NDK breaks native builds confusingly.
        [Environment]::SetEnvironmentVariable('ANDROID_NDK_HOME', $null, 'Machine')
        Set-OriginalUserEnvironmentVariable -Name 'ANDROID_NDK_HOME' -Value ''
        $env:ANDROID_NDK_HOME = $null
    }

    $javaHome = $env:JAVA_HOME
    if ([string]::IsNullOrWhiteSpace($javaHome)) { $javaHome = [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine') }
    if ([string]::IsNullOrWhiteSpace($javaHome)) {
        $detectedJdk = Get-JdkInfo
        if ($detectedJdk.Ready) { $javaHome = $detectedJdk.JavaHome }
    }
    if ($javaHome -and (Test-Path -LiteralPath (Join-Path $javaHome 'bin\java.exe') -PathType Leaf)) {
        Set-JavaEnvironment -JavaHome $javaHome
    }

    # The Emulator is opt-in only: the installer never downloads it, so an <SDK>\emulator folder
    # left behind by Android Studio must not be claimed by Machine PATH. Android Studio, Gradle,
    # and `flutter emulators` reach the Emulator through ANDROID_HOME, not through PATH, so nothing
    # breaks without this entry. For the `emulator -avd <name>` command line workflow, add it by hand.
    $entries = @(
        (Join-Path $script:SdkRoot 'cmdline-tools\latest\bin'),
        (Join-Path $script:SdkRoot 'platform-tools')
    )
    $buildTools = Get-LatestVersionFolder (Join-Path $script:SdkRoot 'build-tools') 'aapt2.exe'
    if ($buildTools) { $entries += $buildTools }
    $cmake = Get-LatestVersionFolder (Join-Path $script:SdkRoot 'cmake') 'bin\cmake.exe'
    if ($cmake) { $entries += (Join-Path $cmake 'bin') }
    foreach ($entry in $entries) {
        if (Test-Path -LiteralPath $entry -PathType Container) {
            Add-PathEntry $entry 'Machine'
            try { Add-PathEntry $entry 'User' } catch { }
        }
    }
    Refresh-ProcessPath
    Broadcast-EnvironmentChange
}

function Grant-OriginalUserModifyAccess {
    param([Parameter(Mandatory = $true)][string]$Path, [switch]$Force)
    if (-not (Test-Path -LiteralPath $Path -PathType Container) -or -not $script:OriginalUserSid) { return }
    # Re-running the installer used to walk the whole tree again, which on an installed NDK means
    # a million files for an access entry that is already there.
    if (-not $Force -and (Test-DirectoryModifiableBySid -Path $Path -Sid $script:OriginalUserSid)) { return }
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    if (-not (Test-Path -LiteralPath $icacls)) { Write-Warning "icacls.exe was not found; the signed-in user may not be able to update $Path later."; return }
    $ace = "*$($script:OriginalUserSid):(OI)(CI)M"
    # Inheritance carries the grant into existing and future children. A full /T pass is only needed
    # after someone replaced child ACLs explicitly, so it stays behind an opt-in switch.
    $icaclsArgs = @($Path, '/grant', $ace, '/C', '/Q')
    if ((Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_RECURSIVE_ACL) -or $Force) { $icaclsArgs = @($Path, '/grant', $ace, '/T', '/C', '/Q') }
    $code = Invoke-ExternalToHost -Path $icacls -ArgumentList $icaclsArgs
    if ($code -ne 0) { Write-Warning "Could not grant modify access to the signed-in user for $Path (icacls exit code $code)." }
}

function Get-OriginalUserProfilePath {
    if ([string]::IsNullOrWhiteSpace($script:OriginalUserSid)) { return $null }
    $key = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($script:OriginalUserSid)"
    try {
        $path = (Get-ItemProperty -LiteralPath $key -ErrorAction Stop).ProfileImagePath
        if (-not [string]::IsNullOrWhiteSpace($path)) { return [Environment]::ExpandEnvironmentVariables($path) }
    } catch { }
    return $null
}

function Get-NativeWindowsArch {
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) { $arch = $env:PROCESSOR_ARCHITEW6432 }
    if ($arch -eq 'ARM64') { return 'arm64' }
    return 'x64'
}

function Test-UsableExecutable {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        # App execution aliases under WindowsApps are 0-byte stubs and fail when elevated.
        return ($item.Length -gt 0)
    } catch { return $false }
}

function Get-WingetPath {
    $cmd = Get-Command 'winget.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and (Test-UsableExecutable $cmd.Source)) { return $cmd.Source }

    $candidates = @()
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe') }
    $profile = Get-OriginalUserProfilePath
    if ($profile) { $candidates += (Join-Path $profile 'AppData\Local\Microsoft\WindowsApps\winget.exe') }
    foreach ($path in $candidates) {
        if (Test-UsableExecutable $path) { return $path }
    }

    try {
        $packages = @(Get-AppxPackage -Name 'Microsoft.DesktopAppInstaller' -ErrorAction SilentlyContinue)
        if ($packages.Count -eq 0) {
            $packages = @(Get-AppxPackage -AllUsers -Name 'Microsoft.DesktopAppInstaller' -ErrorAction SilentlyContinue)
        }
        foreach ($pkg in $packages) {
            if ([string]::IsNullOrWhiteSpace($pkg.InstallLocation)) { continue }
            $exe = Join-Path $pkg.InstallLocation 'winget.exe'
            if (Test-UsableExecutable $exe) { return $exe }
        }
    } catch { }

    $windowsApps = Join-Path $env:ProgramFiles 'WindowsApps'
    if (Test-Path -LiteralPath $windowsApps -PathType Container) {
        foreach ($folder in (Get-ChildItem -LiteralPath $windowsApps -Directory -Filter 'Microsoft.DesktopAppInstaller_*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
            $exe = Join-Path $folder.FullName 'winget.exe'
            if (Test-UsableExecutable $exe) { return $exe }
        }
    }
    return $null
}

function Install-WingetPackage {
    param([Parameter(Mandatory = $true)][string]$PackageId, [Parameter(Mandatory = $true)][string]$DisplayName)
    $winget = Get-WingetPath
    if (-not $winget) { throw "winget was not found. Install $DisplayName manually, then run this installer again." }
    Write-Host "[*] Starting winget installation for $DisplayName. Review and approve the package terms if prompted." -ForegroundColor Yellow
    # winget draws its own progress bar and may ask for source agreements, so keep the console attached.
    # Package agreements must also be accepted on the command line: an elevated or detached session
    # cannot answer that prompt, and winget then exits with an agreement error.
    $common = @('install', '--id', $PackageId, '--exact', '--accept-source-agreements', '--accept-package-agreements')
    if (-not (Test-InteractiveConsoleHost)) { $common += '--disable-interactivity' }
    $code = Invoke-ExternalInteractive -Path $winget -ArgumentList ($common + @('--scope', 'machine'))
    if ($code -ne 0) {
        # Some packages only ship a user scope, so retry without the flag before falling back.
        Write-Host "[*] winget rejected the machine scope for $DisplayName; retrying without it..." -ForegroundColor Yellow
        $code = Invoke-ExternalInteractive -Path $winget -ArgumentList $common
    }
    if ($code -ne 0) { throw "winget could not install $DisplayName (exit code $code)." }
    Refresh-ProcessPath
}

function Find-ExtractedJdkHome {
    param([string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $null }
    $roots = @($Root)
    foreach ($dir in (Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue)) { $roots += $dir.FullName }
    foreach ($candidateHome in $roots) {
        $java = Join-Path $candidateHome 'bin\java.exe'
        $javac = Join-Path $candidateHome 'bin\javac.exe'
        if ((Test-Path -LiteralPath $java -PathType Leaf) -and (Test-Path -LiteralPath $javac -PathType Leaf)) { return $candidateHome }
    }
    return $null
}

function Get-TemurinJdkDownloadInfo {
    # The assets API publishes the SHA-256 and exact byte size next to the link; the plain binary
    # redirect does not, so it is only used when that lookup fails.
    param([string]$AdoptiumArch)
    $feature = $script:JdkMinMajor
    $result = [pscustomobject]@{ Url = ''; Sha256 = ''; Size = [double]0 }
    try {
        $api = "https://api.adoptium.net/v3/assets/latest/$feature/hotspot?architecture=$AdoptiumArch&image_type=jdk&os=windows&vendor=eclipse"
        $releases = @(Invoke-RestMethod -Uri $api -Headers @{ 'User-Agent' = 'Android-SDK-Installer' } -ErrorAction Stop)
        foreach ($entry in $releases) {
            $binary = $entry.binary
            if (-not $binary -or -not $binary.link) { continue }
            if ($binary.package) {
                if ($binary.package.checksum) { $result.Sha256 = [string]$binary.package.checksum }
                if ($binary.package.size -gt 0) { $result.Size = [double]$binary.package.size }
            }
            $result.Url = [string]$binary.link
            return $result
        }
        Write-Warning 'The Adoptium release API returned no Windows JDK asset; using the redirect endpoint without a published checksum.'
    } catch {
        Write-Warning "The Adoptium release API was not reachable ($($_.Exception.Message)); using the redirect endpoint without a published checksum."
    }
    $result.Url = "https://api.adoptium.net/v3/binary/latest/$feature/ga/windows/$AdoptiumArch/jdk/hotspot/normal/eclipse?project=jdk"
    return $result
}

function Install-TemurinJdkFromAdoptium {
    $arch = Get-NativeWindowsArch
    $adoptiumArch = if ($arch -eq 'arm64') { 'aarch64' } else { 'x64' }
    $download = Get-TemurinJdkDownloadInfo -AdoptiumArch $adoptiumArch
    $url = $download.Url
    $work = Join-Path $env:TEMP ('TemurinJdk-' + [guid]::NewGuid().ToString('N'))
    $zip = Join-Path $work "temurin-jdk-$($script:JdkMinMajor).zip"
    $extract = Join-Path $work 'extract'
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        Assert-DiskSpace -Path $env:TEMP -RequiredBytes 2GB -Label 'the Eclipse Temurin JDK download and extraction'
        Assert-DiskSpace -Path $env:ProgramFiles -RequiredBytes 1GB -Label 'the Eclipse Temurin JDK installation'
        Write-Host "[*] Downloading Eclipse Temurin JDK $($script:JdkMinMajor) ($adoptiumArch) from Adoptium..." -ForegroundColor Yellow
        Download-File $url $zip "Eclipse Temurin JDK $($script:JdkMinMajor)" -ExpectedSha256 $download.Sha256 -ExpectedBytes $download.Size
        if ((Get-Item -LiteralPath $zip).Length -lt 1048576) { throw 'The Temurin JDK download is too small to be a valid archive.' }
        New-Item -ItemType Directory -Path $extract -Force | Out-Null
        Write-Host "[*] Extracting Eclipse Temurin JDK $($script:JdkMinMajor)..." -ForegroundColor Yellow
        Expand-ArchiveWithProgress -LiteralPath $zip -DestinationPath $extract -Label "Eclipse Temurin JDK $($script:JdkMinMajor)"
        $jdkFolder = Find-ExtractedJdkHome $extract
        if (-not $jdkFolder) { throw 'The Temurin archive did not contain a JDK with java.exe and javac.exe.' }

        $vendorRoot = Join-Path $env:ProgramFiles 'Eclipse Adoptium'
        New-Item -ItemType Directory -Path $vendorRoot -Force | Out-Null
        $destName = Split-Path -Leaf $jdkFolder
        if ([string]::IsNullOrWhiteSpace($destName) -or ($destName -ieq 'extract')) { $destName = "jdk-$($script:JdkMinMajor)-hotspot" }
        $dest = Join-Path $vendorRoot $destName
        if (Test-Path -LiteralPath $dest) { $dest = Join-Path $vendorRoot ($destName + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
        Write-Host "[*] Installing JDK to $dest" -ForegroundColor Yellow
        Move-Item -LiteralPath $jdkFolder -Destination $dest
        if (-not (Test-Path -LiteralPath (Join-Path $dest 'bin\javac.exe') -PathType Leaf)) { throw "JDK files were not found after extracting to $dest." }
        Refresh-ProcessPath
    } finally {
        if (Test-Path -LiteralPath $work -PathType Container) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Get-GitInstallerAsset {
    param([string]$Arch)
    # The unauthenticated GitHub release API is limited to 60 requests per hour per IP, which shared
    # NAT connections hit easily, so a pinned release stays available as a fallback.
    $pinned = [pscustomobject]@{
        x64   = [pscustomobject]@{ Name = 'Git-2.56.0.2-64-bit.exe'; Url = 'https://github.com/git-for-windows/git/releases/download/v2.56.0.windows.2/Git-2.56.0.2-64-bit.exe' }
        arm64 = [pscustomobject]@{ Name = 'Git-2.56.0.2-arm64.exe'; Url = 'https://github.com/git-for-windows/git/releases/download/v2.56.0.windows.2/Git-2.56.0.2-arm64.exe' }
    }
    $fallback = $pinned.x64
    if ($Arch -eq 'arm64') { $fallback = $pinned.arm64 }
    $result = [pscustomobject]@{ Name = [string]$fallback.Name; Url = [string]$fallback.Url; Sha256 = ''; Size = [double]0; Source = 'pinned release' }
    try {
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest' -Headers @{ 'User-Agent' = 'Android-SDK-Installer' } -ErrorAction Stop
        foreach ($item in @($release.assets)) {
            $name = [string]$item.name
            $wanted = $false
            if ($Arch -eq 'arm64') { $wanted = ($name -match '(?i)^Git-.+-arm64\.exe$') }
            else { $wanted = (($name -match '(?i)^Git-.+-64-bit\.exe$') -and ($name -notmatch '(?i)(busybox|mingit|portable|tar)')) }
            if (-not $wanted) { continue }
            $result.Name = $name
            $result.Url = [string]$item.browser_download_url
            if ($item.digest) { $result.Sha256 = ([string]$item.digest).Replace('sha256:', '') }
            if ($item.size -gt 0) { $result.Size = [double]$item.size }
            $result.Source = 'GitHub release API'
            return $result
        }
        Write-Warning 'The latest Git for Windows release has no matching installer asset; using the pinned release.'
    } catch {
        Write-Warning "The GitHub release API was not reachable ($($_.Exception.Message)); using the pinned Git installer."
    }
    return $result
}

function Install-GitFromGitHub {
    $arch = Get-NativeWindowsArch
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Write-Host "[*] Looking up a Git for Windows installer ($arch)..." -ForegroundColor Yellow
    $asset = Get-GitInstallerAsset -Arch $arch
    Write-Host "    Source: $($asset.Source) - $($asset.Name)" -ForegroundColor Gray

    $work = Join-Path $env:TEMP ('GitInstaller-' + [guid]::NewGuid().ToString('N'))
    $setup = Join-Path $work $asset.Name
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        Assert-DiskSpace -Path $env:TEMP -RequiredBytes 500MB -Label 'the Git for Windows installer download'
        Write-Host "[*] Downloading $($asset.Name)..." -ForegroundColor Yellow
        Download-File $asset.Url $setup $asset.Name -ExpectedSha256 $asset.Sha256 -ExpectedBytes $asset.Size
        if ((Get-Item -LiteralPath $setup).Length -lt 1048576) { throw 'The Git installer download is too small to be valid.' }
        Write-Host '[*] Installing Git for Windows...' -ForegroundColor Yellow
        $setupArgs = '/VERYSILENT /NORESTART /NOCANCEL /SP- /CLOSEAPPLICATIONS /COMPONENTS=gitlfs,assoc,assoc_sh /o:PathOption=Cmd'
        $process = Start-Process -FilePath $setup -ArgumentList $setupArgs -Wait -PassThru
        if ($null -eq $process -or ($process.ExitCode -ne 0 -and $process.ExitCode -ne 3010)) {
            $code = if ($null -eq $process) { 'unknown' } else { $process.ExitCode }
            throw "Git installer failed (exit code $code)."
        }
        Refresh-ProcessPath
    } finally {
        if (Test-Path -LiteralPath $work -PathType Container) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Get-JdkInfo {
    # The lookup starts java.exe for every candidate. The answer is cached for the session and
    # refreshed after a JDK is installed, so the menu can show the JDK state on every redraw.
    param([switch]$Refresh)
    if (-not $Refresh -and ($null -ne $script:JdkInfoCache)) { return $script:JdkInfoCache }
    $candidates = @()
    foreach ($rawHome in @(
            $env:JAVA_HOME,
            [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine'),
            [Environment]::GetEnvironmentVariable('JAVA_HOME', 'User')
        )) {
        if (-not [string]::IsNullOrWhiteSpace($rawHome)) {
            $cleanHome = Normalize-PathEntry ($rawHome.Trim().Trim([char]'"'))
            if ($cleanHome) {
                $candidate = Join-Path $cleanHome 'bin\java.exe'
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidates += $candidate }
            }
        }
    }

    $programRoots = @()
    foreach ($progRoot in @($env:ProgramW6432, $env:ProgramFiles)) {
        if (-not [string]::IsNullOrWhiteSpace($progRoot) -and ($programRoots -notcontains $progRoot)) {
            $programRoots += $progRoot
        }
    }
    foreach ($progRoot in $programRoots) {
        foreach ($vendorName in @('Eclipse Adoptium', 'Java', 'Microsoft', 'BellSoft', 'Amazon Corretto', 'Zulu')) {
            $vendorDir = Join-Path $progRoot $vendorName
            if (Test-Path -LiteralPath $vendorDir -PathType Container) {
                foreach ($folder in (Get-ChildItem -LiteralPath $vendorDir -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
                    $candidate = Join-Path $folder.FullName 'bin\java.exe'
                    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidates += $candidate }
                }
            }
        }
    }

    $javac = Get-Command 'javac.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($javac) {
        $javacHome = Split-Path -Parent (Split-Path -Parent $javac.Source)
        $candidate = Join-Path $javacHome 'bin\java.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidates += $candidate }
    }
    $java = Get-Command 'java.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($java) { $candidates += $java.Source }

    $seen = @()
    $found = @()
    foreach ($javaPath in $candidates) {
        $key = $javaPath.ToLowerInvariant()
        if ($seen -contains $key -or -not (Test-Path -LiteralPath $javaPath -PathType Leaf)) { continue }
        $seen += $key
        $bin = Split-Path -Parent $javaPath
        $javaHomeDir = Normalize-PathEntry (Split-Path -Parent $bin)
        if (-not (Test-Path -LiteralPath (Join-Path $bin 'javac.exe') -PathType Leaf)) { continue }
        $versionResult = Invoke-ExternalCapture -Path $javaPath -ArgumentList @('-version')
        $versionText = ($versionResult.Output | Out-String)
        $major = 0
        if ($versionText -match 'version\s+"(?<major>\d+)') { $major = [int]$Matches['major'] }
        elseif ($versionText -match '(?:openjdk|java)\s+(?<major>\d+)') { $major = [int]$Matches['major'] }
        if ($major -le 0) { continue }
        $found += [pscustomobject]@{ JavaHome = $javaHomeDir; Major = $major }
    }
    # Gradle and the Android Gradle Plugin support a bounded JDK range. A JDK that merely satisfies
    # "17 or newer" still fails an Android build with "Unsupported class file major version", so a
    # too-new JDK is reported separately instead of being wired into JAVA_HOME.
    $suitable = @($found | Where-Object { ($_.Major -ge $script:JdkMinMajor) -and ($_.Major -le $script:JdkMaxMajor) })
    if ($suitable.Count -gt 0) {
        $best = @($suitable | Sort-Object Major | Select-Object -First 1)
        $script:JdkInfoCache = [pscustomobject]@{ Ready = $true; JavaHome = $best.JavaHome; Major = $best.Major; NewerMajor = 0; NewerJavaHome = '' }
        return $script:JdkInfoCache
    }
    $newer = @($found | Where-Object { $_.Major -gt $script:JdkMaxMajor } | Sort-Object Major | Select-Object -First 1)
    if ($newer.Count -gt 0) {
        $script:JdkInfoCache = [pscustomobject]@{ Ready = $false; JavaHome = ''; Major = 0; NewerMajor = $newer[0].Major; NewerJavaHome = $newer[0].JavaHome }
        return $script:JdkInfoCache
    }
    $script:JdkInfoCache = [pscustomobject]@{ Ready = $false; JavaHome = ''; Major = 0; NewerMajor = 0; NewerJavaHome = '' }
    return $script:JdkInfoCache
}

function Ensure-Jdk {
    param([switch]$AutoInstall)
    $jdk = Get-JdkInfo
    if (-not $jdk.Ready) {
        if ($jdk.NewerMajor -gt 0) {
            Write-Host "[!] JDK $($jdk.NewerMajor) was found at $($jdk.NewerJavaHome), but Gradle and the Android Gradle Plugin support JDK $($script:JdkMinMajor) to $($script:JdkMaxMajor)." -ForegroundColor Yellow
            Write-Host "    Eclipse Temurin JDK $($script:JdkMinMajor) is installed beside it and becomes JAVA_HOME; the newer JDK itself is left untouched." -ForegroundColor Gray
        }
        if ($AutoInstall) {
            Write-Host "A JDK $($script:JdkMinMajor)-$($script:JdkMaxMajor) is required, and none was found, so Eclipse Temurin JDK $($script:JdkMinMajor) will be installed automatically." -ForegroundColor Yellow
        } else {
            Write-Host "A JDK $($script:JdkMinMajor) to $($script:JdkMaxMajor) is required for Android builds." -ForegroundColor Yellow
            # Enter means yes: the JDK is required, and an unattended run answers through
            # ANDROID_SDK_INSTALLER_INSTALL_JDK instead of failing on an invisible prompt.
            if ([string]::IsNullOrWhiteSpace($env:ANDROID_SDK_INSTALLER_INSTALL_JDK)) {
                $consent = (Read-InstallerInput -Prompt "Install Eclipse Temurin JDK $($script:JdkMinMajor) now? (Y/N)" -Default 'Y' -Choices 'Y|N') -match '(?i)^y'
            } else { $consent = Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_INSTALL_JDK }
            if (-not $consent) { throw "Install a JDK $($script:JdkMinMajor)-$($script:JdkMaxMajor) and run this installer again, or set ANDROID_SDK_INSTALLER_INSTALL_JDK=1." }
        }
        $installed = $false
        if (Get-WingetPath) {
            try {
                Install-WingetPackage "EclipseAdoptium.Temurin.$($script:JdkMinMajor).JDK" "Eclipse Temurin JDK $($script:JdkMinMajor)"
                $installed = $true
            } catch {
                Write-Warning $_.Exception.Message
                Write-Host '[*] Falling back to a direct Adoptium download...' -ForegroundColor Yellow
            }
        } else {
            Write-Host "[*] winget was not found. Downloading Eclipse Temurin JDK $($script:JdkMinMajor) from Adoptium..." -ForegroundColor Yellow
        }
        if (-not $installed) { Install-TemurinJdkFromAdoptium }
        Refresh-ProcessPath
        $jdk = Get-JdkInfo -Refresh
        if (-not $jdk.Ready) { throw "JDK installation finished, but java.exe and javac.exe for JDK $($script:JdkMinMajor)+ were not found. Reopen the terminal and retry." }
    }
    Set-JavaEnvironment -JavaHome $jdk.JavaHome
    $resolvedJava = Get-Command 'java.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $resolvedJava) {
        throw "JAVA_HOME was set to $($jdk.JavaHome), but java.exe could not be resolved from PATH."
    }
    Write-Host "[+] JDK $($jdk.Major) ready: JAVA_HOME=$($jdk.JavaHome) (bin added to Machine & User PATH)" -ForegroundColor Green
}

function Get-GitPath {
    $cmd = Get-Command 'git.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $paths = @((Join-Path $env:ProgramFiles 'Git\cmd\git.exe'), (Join-Path $env:ProgramFiles 'Git\bin\git.exe'))
    if (${env:ProgramFiles(x86)}) { $paths += (Join-Path ${env:ProgramFiles(x86)} 'Git\cmd\git.exe') }
    foreach ($path in $paths) { if (Test-Path -LiteralPath $path -PathType Leaf) { return $path } }
    return $null
}

function Ensure-GitForWindows {
    $git = Get-GitPath
    if (-not $git) {
        Write-Host 'Git for Windows is required by Flutter.' -ForegroundColor Yellow
        # Enter accepts, because Flutter cannot run without Git; an unattended run states its answer
        # through ANDROID_SDK_INSTALLER_INSTALL_GIT instead of being forced to fail.
        if ([string]::IsNullOrWhiteSpace($env:ANDROID_SDK_INSTALLER_INSTALL_GIT)) {
            $consent = (Read-InstallerInput -Prompt 'Install Git for Windows now? (Y/N)' -Default 'Y' -Choices 'Y|N') -match '(?i)^y'
        } else { $consent = Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_INSTALL_GIT }
        if (-not $consent) { throw 'Git for Windows is required by Flutter. Install it, set ANDROID_SDK_INSTALLER_INSTALL_GIT=1, or answer Y when the installer runs in a console.' }
        $installed = $false
        if (Get-WingetPath) {
            try {
                Install-WingetPackage 'Git.Git' 'Git for Windows'
                $installed = $true
            } catch {
                Write-Warning $_.Exception.Message
                Write-Host '[*] Falling back to a direct Git for Windows download...' -ForegroundColor Yellow
            }
        } else {
            Write-Host '[*] winget was not found. Downloading Git for Windows from GitHub...' -ForegroundColor Yellow
        }
        if (-not $installed) { Install-GitFromGitHub }
        Refresh-ProcessPath
        $git = Get-GitPath
        if (-not $git) { throw 'Git installation finished, but git.exe was not found. Reopen the terminal and retry.' }
    }
    $gitDir = Split-Path -Parent $git
    Add-PathEntry $gitDir 'Machine'
    try { Add-PathEntry $gitDir 'User' } catch { }
    Broadcast-EnvironmentChange
    $code = Invoke-ExternalToHost -Path $git -ArgumentList @('--version')
    if ($code -ne 0) { throw "Git did not start successfully (exit code $code)." }
    return $git
}

function Add-GitSafeDirectory {
    param([string]$GitPath, [string]$Directory)
    $safePath = $Directory.Replace('\', '/')
    $configuredResult = Invoke-ExternalCapture -Path $GitPath -ArgumentList @('config', '--system', '--get-all', 'safe.directory')
    $found = $false
    foreach ($value in $configuredResult.Output) { if ($value.ToString().Trim() -ieq $safePath) { $found = $true; break } }
    if (-not $found) {
        $code = Invoke-ExternalToHost -Path $GitPath -ArgumentList @('config', '--system', '--add', 'safe.directory', $safePath)
        if ($code -ne 0) { Write-Warning "Git could not trust $safePath system-wide; Flutter may report a Git ownership warning." }
    }
}

function Test-CmdlineToolsDirectory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    $bin = Join-Path $Path 'bin'
    return ((Test-Path -LiteralPath (Join-Path $bin 'sdkmanager.bat') -PathType Leaf) -or (Test-Path -LiteralPath (Join-Path $bin 'android.exe') -PathType Leaf))
}

function Get-CmdlineToolsFolders {
    param([string]$Root)
    $found = @()
    if (Test-CmdlineToolsDirectory $Root) { $found += (Get-Item -LiteralPath $Root).FullName }
    foreach ($name in @('cmdline-tools', 'commandlinetools', 'tools')) {
        $container = Join-Path $Root $name
        if (-not (Test-Path -LiteralPath $container -PathType Container)) { continue }
        if (Test-CmdlineToolsDirectory $container) { $found += (Get-Item -LiteralPath $container).FullName }
        foreach ($child in (Get-ChildItem -LiteralPath $container -Directory -ErrorAction SilentlyContinue)) {
            if ($child.Name -match '^latest\.backup-') { continue }
            if (Test-CmdlineToolsDirectory $child.FullName) { $found += $child.FullName }
        }
    }
    $unique = @()
    foreach ($item in $found) { if (-not ($unique | Where-Object { $_ -ieq $item })) { $unique += $item } }
    return @($unique)
}

function Get-FlutterFolders {
    param([string]$Root)
    $found = @()
    if (Test-Path -LiteralPath (Join-Path $Root 'bin\flutter.bat') -PathType Leaf) { $found += (Get-Item -LiteralPath $Root).FullName }
    $nested = Join-Path $Root 'flutter'
    if (Test-Path -LiteralPath (Join-Path $nested 'bin\flutter.bat') -PathType Leaf) { $found += (Get-Item -LiteralPath $nested).FullName }
    foreach ($child in (Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue)) {
        if (Test-Path -LiteralPath (Join-Path $child.FullName 'bin\flutter.bat') -PathType Leaf) { $found += $child.FullName }
    }
    $unique = @()
    foreach ($item in $found) { if (-not ($unique | Where-Object { $_ -ieq $item })) { $unique += $item } }
    return @($unique)
}

function Select-SourceCandidate {
    param([object[]]$Candidates, [string]$Title)
    if ($Candidates.Count -eq 0) { return $null }
    if ($Candidates.Count -eq 1) { return $Candidates[0] }
    Write-Host $Title -ForegroundColor Yellow
    for ($i = 0; $i -lt $Candidates.Count; $i++) {
        $label = $Candidates[$i].Name
        if ($Candidates[$i].Size -gt 0) { $label += " ($([math]::Round($Candidates[$i].Size / 1048576.0, 1)) MB)" }
        Write-Host "  $($i + 1). $label"
    }
    while ($true) {
        $answer = Read-InstallerInput -Prompt "Enter a number (1-$($Candidates.Count), Enter for 1, 0 to cancel)"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Candidates[0] }
        if ($answer -eq '0') { return $null }
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $Candidates.Count) { return $Candidates[$number - 1] }
        Write-Host 'Invalid selection.' -ForegroundColor Red
    }
}

function ConvertFrom-FlutterReleaseCache {
    # The cache holds one line: version|url|sha256[|size]. Parsing it on its own keeps the reader
    # testable without a network call and gives one place to reject a malformed cache entry.
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $line = (@($Text -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($line)) { return $null }
    $parts = @($line.Trim() -split '\|')
    if ($parts.Count -lt 2) { return $null }
    $version = $parts[0].Trim()
    $url = $parts[1].Trim()
    $sha = ''
    if ($parts.Count -ge 3) { $sha = $parts[2].Trim() }
    $size = [double]0
    if ($parts.Count -ge 4) {
        $parsedSize = [double]0
        if ([double]::TryParse($parts[3].Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedSize) -and ($parsedSize -gt 0)) {
            $size = $parsedSize
        }
    }
    if ([string]::IsNullOrWhiteSpace($version) -or ($url -notmatch '^https?://')) { return $null }
    if ($sha -and ($sha -notmatch '^[0-9a-fA-F]{64}$')) { $sha = '' }
    return [pscustomobject]@{ Kind = 'Url'; Path = $url; Name = "Flutter $version (stable)"; Size = $size; Sha256 = $sha; Version = $version }
}

function Get-LatestStableFlutterRelease {
    # Flutter publishes releases_windows.json with the current stable hash, the archive path, and a
    # SHA-256 per release, so an automatic download needs no hard-coded version.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $cached = ConvertFrom-FlutterReleaseCache (Read-InstallerCache -Name 'flutter-stable.txt' -MaxAgeHours 6)
    if ($null -ne $cached) {
        Write-Host "    Latest stable Flutter reused from the installer cache: $($cached.Version)" -ForegroundColor DarkGray
        return $cached
    }
    Write-Host '[*] Looking up the latest stable Flutter release...' -ForegroundColor Yellow
    try {
        $index = Invoke-RestMethod -Uri 'https://storage.googleapis.com/flutter_infra_release/releases/releases_windows.json' -Headers @{ 'User-Agent' = 'Android-SDK-Installer' } -ErrorAction Stop
    } catch {
        Write-Warning "The Flutter release list could not be read: $($_.Exception.Message)"
        return $null
    }
    $stableReleases = @($index.releases | Where-Object { ($_.channel -eq 'stable') -and ($_.archive -match 'windows') })
    if ($stableReleases.Count -eq 0) { return $null }
    $stableHash = [string]$index.current_release.stable
    $selected = $stableReleases | Where-Object { ([string]$_.hash) -eq $stableHash } | Select-Object -First 1
    if ($null -eq $selected) { $selected = $stableReleases | Select-Object -First 1 }
    $base = [string]$index.base_url
    if ([string]::IsNullOrWhiteSpace($base)) { $base = 'https://storage.googleapis.com/flutter_infra_release/releases' }
    $url = $base.TrimEnd('/') + '/' + ([string]$selected.archive).TrimStart('/')
    $record = ConvertFrom-FlutterReleaseCache ("$([string]$selected.version)|$url|$([string]$selected.sha256)")
    if ($null -eq $record) { return $null }
    Write-InstallerCache -Name 'flutter-stable.txt' -Content ("$($record.Version)|$($record.Path)|$($record.Sha256)")
    Write-Host "    Latest stable Flutter: $($record.Version)" -ForegroundColor Gray
    return $record
}

function Read-FlutterSource {
    # An unattended run cannot answer "paste a path", so the source can come from the environment.
    param([switch]$OfferDownload)
    $override = [string]$env:ANDROID_SDK_INSTALLER_FLUTTER_SOURCE
    if (-not [string]::IsNullOrWhiteSpace($override)) {
        $value = $override.Trim().Trim([char]'"').Trim()
        Write-Host "[*] Flutter source from ANDROID_SDK_INSTALLER_FLUTTER_SOURCE: $value" -ForegroundColor Yellow
        if ($value -match '^https?://') { return [pscustomobject]@{ Kind = 'Url'; Path = $value; Name = $value; Size = 0 } }
        if ((Test-Path -LiteralPath $value -PathType Leaf) -and ([IO.Path]::GetExtension($value) -ieq '.zip')) {
            $zipItem = Get-Item -LiteralPath $value
            return [pscustomobject]@{ Kind = 'Zip'; Path = $zipItem.FullName; Name = $zipItem.Name; Size = $zipItem.Length }
        }
        if (Test-Path -LiteralPath $value -PathType Container) {
            $folders = @(Get-FlutterFolders $value)
            if ($folders.Count -eq 0) { throw "ANDROID_SDK_INSTALLER_FLUTTER_SOURCE points at a folder that holds no Flutter SDK: $value" }
            return [pscustomobject]@{ Kind = 'Folder'; Path = $folders[0]; Name = "Extracted Flutter: $($folders[0])"; Size = 0 }
        }
        throw "ANDROID_SDK_INSTALLER_FLUTTER_SOURCE is neither a URL, a ZIP file, nor a folder: $value"
    }
    # A fresh install otherwise needs the user to find a Flutter ZIP first. Offer the official
    # stable archive instead, with the published SHA-256, and keep the local options one answer away.
    if ($OfferDownload) {
        $download = ''
        if ($env:ANDROID_SDK_INSTALLER_FLUTTER_DOWNLOAD -match '^(y|yes|true|1)$') { $download = 'Y' }
        elseif ([string]::IsNullOrWhiteSpace($env:ANDROID_SDK_INSTALLER_FLUTTER_DOWNLOAD) -and (Test-InteractiveConsoleHost)) {
            $download = Read-InstallerInput -Prompt 'Download the latest stable Flutter automatically? (Y = download, N = choose a ZIP/folder/URL)' -Default 'Y' -Choices 'Y|N'
        }
        if ($download -match '^(?i)y') {
            $release = Get-LatestStableFlutterRelease
            if ($null -ne $release) { return $release }
            Write-Warning 'The automatic Flutter download is not available; choose a local ZIP, folder, or URL instead.'
        }
    }
    if (-not (Test-InteractiveConsoleHost)) {
        throw 'Flutter has to be told where its SDK comes from, and no console is attached. Run the installer from Run.bat, set ANDROID_SDK_INSTALLER_FLUTTER_DOWNLOAD=1 to fetch the latest stable build, or set ANDROID_SDK_INSTALLER_FLUTTER_SOURCE to a ZIP path, a folder, or a URL.'
    }
    while ($true) {
        Write-Host 'Paste a folder containing flutter*.zip, an extracted Flutter folder, a ZIP path, or a direct URL.' -ForegroundColor Yellow
        Write-Host "Example: $env:USERPROFILE\Downloads" -ForegroundColor Gray
        $value = (Read-InstallerInput -Prompt 'Folder / ZIP / URL').Trim().Trim([char]'"').Trim([char]"'").Trim()
        if ([string]::IsNullOrWhiteSpace($value)) { Write-Host 'Input cannot be empty.' -ForegroundColor Red; continue }
        if ($value -match '^https?://') { return [pscustomobject]@{ Kind = 'Url'; Path = $value; Name = $value; Size = 0 } }
        if (Test-Path -LiteralPath $value -PathType Leaf) {
            if ([IO.Path]::GetExtension($value) -ine '.zip') { Write-Host 'Select a .zip file or a folder.' -ForegroundColor Red; continue }
            $zip = Get-Item -LiteralPath $value
            return [pscustomobject]@{ Kind = 'Zip'; Path = $zip.FullName; Name = $zip.Name; Size = $zip.Length }
        }
        if (Test-Path -LiteralPath $value -PathType Container) {
            $sources = @()
            foreach ($zip in (Get-ChildItem -LiteralPath $value -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)^flutter.*\.zip$' } | Sort-Object LastWriteTime -Descending)) {
                $sources += [pscustomobject]@{ Kind = 'Zip'; Path = $zip.FullName; Name = $zip.Name; Size = $zip.Length }
            }
            foreach ($folder in (Get-FlutterFolders $value)) {
                if (-not ($sources | Where-Object { $_.Path -ieq $folder })) { $sources += [pscustomobject]@{ Kind = 'Folder'; Path = $folder; Name = "Extracted Flutter: $folder"; Size = 0 } }
            }
            if ($sources.Count -eq 0) { Write-Host 'No Flutter ZIP or extracted Flutter SDK was found.' -ForegroundColor Red; continue }
            $selected = Select-SourceCandidate $sources 'Matching Flutter sources:'
            if ($null -ne $selected) { return $selected }
            continue
        }
        Write-Host 'Path not found. Try again.' -ForegroundColor Red
    }
}

# ---------------------------------------------------------------------------
# Transfer progress: one live bar for every download and extraction, showing
# percentage, MB moved, MB/second, elapsed time, and time remaining.
# Set ANDROID_SDK_INSTALLER_NO_PROGRESS=1 to keep the old silent behaviour.
# ---------------------------------------------------------------------------

function Test-InlineProgressSupported {
    if (Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_NO_PROGRESS) { return $false }
    if ($Host.Name -like '*ISE*') { return $false }
    try { if ([Console]::IsOutputRedirected) { return $false } } catch { return $false }
    try {
        $ui = $Host.UI.RawUI
        if ($null -eq $ui) { return $false }
        $null = $ui.WindowSize
        return $true
    } catch { return $false }
}

function Get-ProgressLineWidth {
    $width = 0
    try { $width = $Host.UI.RawUI.WindowSize.Width } catch { $width = 0 }
    if ($width -le 0) { try { $width = [Console]::WindowWidth } catch { $width = 0 } }
    if ($width -le 0) { $width = 120 }
    if ($width -gt 240) { $width = 240 }
    return $width
}

function Format-ByteSize {
    param([double]$Bytes)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    if ([double]::IsNaN($Bytes) -or [double]::IsInfinity($Bytes) -or ($Bytes -lt 0)) { return 'unknown' }
    if ($Bytes -ge 1073741824) { return ($Bytes / 1073741824).ToString('0.00', $inv) + ' GB' }
    if ($Bytes -ge 1048576) { return ($Bytes / 1048576).ToString('0.0', $inv) + ' MB' }
    if ($Bytes -ge 1024) { return ($Bytes / 1024).ToString('0', $inv) + ' KB' }
    return ([Math]::Round($Bytes)).ToString('0', $inv) + ' B'
}

function Format-DurationClock {
    param([double]$Seconds)
    if ($Seconds -lt 0 -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { return '--:--' }
    $span = [TimeSpan]::FromSeconds($Seconds)
    if ($span.TotalHours -ge 1) { return ('{0}:{1:00}:{2:00}' -f [int][Math]::Floor($span.TotalHours), $span.Minutes, $span.Seconds) }
    return ('{0:00}:{1:00}' -f [int][Math]::Floor($span.TotalMinutes), $span.Seconds)
}

function Get-TransferPercent {
    # Exact base-10 percentage to two decimal places. Truncating to completed hundredths (0.01%)
    # avoids IEEE-754 binary float drift (where 29/100 * 100 reads as 28.999999999999996 -> 28.99%)
    # and keeps an in-flight download at <= 99.99% until the stream has truly closed and flushed.
    param(
        [double]$ReceivedBytes,
        [double]$TotalBytes,
        [switch]$Completed
    )
    if ($Completed) { return [decimal]100 }
    if (($TotalBytes -le 0) -or [double]::IsNaN($TotalBytes) -or [double]::IsInfinity($TotalBytes)) { return [decimal]-1 }
    if (($ReceivedBytes -le 0) -or [double]::IsNaN($ReceivedBytes) -or [double]::IsInfinity($ReceivedBytes)) { return [decimal]0 }
    if ($ReceivedBytes -ge $TotalBytes) { return [decimal]99.99 }
    try {
        $basisPoints = [Math]::Floor(([decimal]$ReceivedBytes * [decimal]10000) / [decimal]$TotalBytes)
    } catch {
        $basisPoints = [decimal][Math]::Floor(($ReceivedBytes / $TotalBytes) * 10000.0)
    }
    if ($basisPoints -gt 9999) { $basisPoints = [decimal]9999 }
    if ($basisPoints -lt 0) { $basisPoints = [decimal]0 }
    return ($basisPoints / [decimal]100)
}

function Show-TransferProgress {
    param(
        [Parameter(Mandatory = $true)][string]$Activity,
        [Parameter(Mandatory = $true)][double]$ReceivedBytes,
        [double]$TotalBytes = 0,
        [double]$BytesPerSecond = 0,
        [double]$ElapsedSeconds = 0,
        [double]$RemainingSeconds = -1,
        [string]$Counter = '',
        [switch]$Completed
    )
    if (Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_NO_PROGRESS) { return }
    if ($TotalBytes -lt 0) { $TotalBytes = 0 }
    if ($ReceivedBytes -lt 0) { $ReceivedBytes = 0 }
    if ($BytesPerSecond -lt 0) { $BytesPerSecond = 0 }
    if ($ElapsedSeconds -lt 0) { $ElapsedSeconds = 0 }
    $known = $TotalBytes -gt 0
    $percentValue = Get-TransferPercent -ReceivedBytes $ReceivedBytes -TotalBytes $TotalBytes -Completed:$Completed
    $fraction = if ($Completed) { [double]1 } elseif ($known) { [Math]::Min(1, $ReceivedBytes / $TotalBytes) } else { [double]-1 }

    $inv = [Globalization.CultureInfo]::InvariantCulture
    $percentText = if ($percentValue -ge 0) { $percentValue.ToString('0.00', $inv) + '%' } else { '?' }
    $receivedText = Format-ByteSize $ReceivedBytes
    $totalText = if ($known) { Format-ByteSize $TotalBytes } else { 'unknown' }
    $speedText = (Format-ByteSize $BytesPerSecond) + '/s'
    $elapsedText = Format-DurationClock $ElapsedSeconds
    $leftText = Format-DurationClock $RemainingSeconds

    # Fixed-width fields keep the text the same length on every frame, so the bar
    # does not jitter while it is redrawn in place.
    $width = Get-ProgressLineWidth
    if ($width -lt 76) {
        $detail = ('{0,7} {1,9}/{2,9} {3,9} {4,7}' -f $percentText, $receivedText, $totalText, $speedText, $leftText)
    } elseif ($width -lt 112) {
        $detail = ('{0,7}  {1,9} / {2,-10} {3,10}  {4,7} left' -f $percentText, $receivedText, $totalText, $speedText, $leftText)
    } elseif ($Counter) {
        # The file/item counter is more useful than the elapsed clock on busy steps.
        $detail = ('{0,7}  {1,10} / {2,-10}  {3,10}  left {4}' -f $percentText, $receivedText, $totalText, $speedText, $leftText)
    } else {
        $detail = ('{0,7}  {1,10} / {2,-10}  {3,10}  elapsed {4}  left {5}' -f $percentText, $receivedText, $totalText, $speedText, $elapsedText, $leftText)
    }
    if ($Counter) {
        $withCounter = "$detail  ($Counter)"
        if ((($width - 1) - 7 - $withCounter.Length) -ge 8) { $detail = $withCounter }
    }
    $barWidth = ($width - 1) - 7 - $detail.Length
    if ($barWidth -lt 8) { $barWidth = 8 }
    if ($barWidth -gt 42) { $barWidth = 42 }
    $compact = $width -lt 112

    if (-not (Test-InlineProgressSupported)) {
        # Hosts without a real console line (ISE, redirected logs, remoting) get the
        # native PowerShell progress bar with the same numbers in its status text.
        $status = ($detail -replace '\s{2,}', ' ').Trim()
        if ($Counter -and $compact) { $status += " ($Counter)" }
        $percent = if ($Completed) { 100 } elseif ($percentValue -ge 0) { [Math]::Min(99, [int][Math]::Floor([double]$percentValue)) } else { -1 }
        try { Write-Progress -Activity $Activity -Status $status -PercentComplete $percent } catch { }
        if ($Completed) { try { Write-Progress -Activity $Activity -Completed } catch { } }
        return
    }

    # 7 = '    [' + '] ' frame around the bar; the line is padded so the redraw never wraps.
    $budget = ($width - 1) - 7 - $barWidth
    if ($budget -lt 8) { $budget = 8 }
    if ($detail.Length -gt $budget) { $detail = $detail.Substring(0, $budget) }
    $detail = $detail.PadRight($budget)

    $barColor = if ($Completed) { 'Green' } else { 'Cyan' }
    Write-Host "`r    [" -NoNewline -ForegroundColor DarkGray
    if ($fraction -ge 0) {
        if ($Completed) {
            $filled = $barWidth
        } else {
            $filled = [int][Math]::Floor($fraction * $barWidth)
            if ($filled -lt 0) { $filled = 0 }
            # Keep one block visible once started, and leave at least one slot open until finished.
            if (($filled -eq 0) -and ($ReceivedBytes -gt 0)) { $filled = 1 }
            if ($filled -ge $barWidth) { $filled = $barWidth - 1 }
        }
        Write-Host ('#' * $filled) -NoNewline -ForegroundColor $barColor
        Write-Host ('-' * ($barWidth - $filled)) -NoNewline -ForegroundColor DarkGray
    } else {
        # Size unknown: slide a marker so the bar still shows movement and speed.
        $marker = [Math]::Min(3, $barWidth)
        $span = [Math]::Max(1, $barWidth - $marker)
        $position = ([int][Math]::Floor($ElapsedSeconds * 4)) % $span
        Write-Host ('-' * $position) -NoNewline -ForegroundColor DarkGray
        Write-Host ('#' * $marker) -NoNewline -ForegroundColor Yellow
        Write-Host ('-' * [Math]::Max(0, $barWidth - $position - $marker)) -NoNewline -ForegroundColor DarkGray
    }
    Write-Host ('] ' + $detail) -NoNewline -ForegroundColor Gray
    Write-Host "`r" -NoNewline
    $script:InlineProgressActive = $true
}

function Close-InlineProgressLine {
    if ($script:InlineProgressActive) {
        $script:InlineProgressActive = $false
        Write-Host ''
    }
}

function Reset-TransferProgress {
    param([Parameter(Mandatory = $true)][string]$Activity)
    Close-InlineProgressLine
    try { Write-Progress -Activity $Activity -Completed } catch { }
}

function Complete-TransferProgress {
    param([Parameter(Mandatory = $true)][string]$Activity, [string]$Summary)
    Close-InlineProgressLine
    try { Write-Progress -Activity $Activity -Completed } catch { }
    if (-not [string]::IsNullOrWhiteSpace($Summary)) { Write-Host "    [+] $Summary" -ForegroundColor Green }
}

function Get-SmoothedSpeed {
    param([double]$CurrentSmoothedSpeed, [double]$InstantSpeed)
    if ($InstantSpeed -le 0) { return $CurrentSmoothedSpeed }
    if ($CurrentSmoothedSpeed -le 0) { return $InstantSpeed }
    return (0.65 * $CurrentSmoothedSpeed) + (0.35 * $InstantSpeed)
}

function Get-ResponseTotalBytes {
    # Resolves the authoritative byte total of an HTTP transfer across fresh (200) and resumed
    # (206 Partial Content) responses, chunked CDNs, and publisher metadata fallbacks.
    param(
        [double]$ContentLength = -1,
        [AllowNull()][string]$ContentRange = '',
        [AllowNull()][string]$RawContentLength = '',
        [AllowNull()][string]$StoredContentLength = '',
        [AllowNull()][string]$ContentEncoding = '',
        [double]$ExistingBytes = 0,
        [bool]$Resumed = $false,
        [double]$ExpectedBytes = 0
    )
    $offset = if (($ExistingBytes -gt 0) -and $Resumed) { $ExistingBytes } else { [double]0 }
    # RFC 9110 Content-Range ("bytes start-end/total") states the full object size directly,
    # even when a resumed 206 response omits Content-Length.
    if (-not [string]::IsNullOrWhiteSpace($ContentRange) -and ($ContentRange -match '(?i)bytes\s+(?:\d+\s*-\s*\d+|\*)\s*/\s*(?<total>\d+)')) {
        $rangeTotal = [double]0
        if ([double]::TryParse($Matches['total'], [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$rangeTotal) -and ($rangeTotal -gt 0)) {
            return $rangeTotal
        }
    }
    # Compressed wire payloads have a smaller Content-Length than the decoded stream.
    $identityEncoding = [string]::IsNullOrWhiteSpace($ContentEncoding) -or ($ContentEncoding.Trim() -ieq 'identity')
    if ($identityEncoding) {
        if ($ContentLength -gt 0) { return ($ContentLength + $offset) }
        $parsedLength = [double]0
        if (-not [string]::IsNullOrWhiteSpace($RawContentLength) -and
            [double]::TryParse($RawContentLength.Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedLength) -and
            ($parsedLength -gt 0)) {
            return ($parsedLength + $offset)
        }
        # Google Cloud Storage (Flutter infra & Android repository) publishes the stored object byte
        # length here even when an intermediary strips Content-Length for chunked delivery.
        if (-not [string]::IsNullOrWhiteSpace($StoredContentLength) -and
            [double]::TryParse($StoredContentLength.Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedLength) -and
            ($parsedLength -gt 0)) {
            return $parsedLength
        }
    }
    if ($ExpectedBytes -gt $offset) { return $ExpectedBytes }
    return [double]0
}

function Get-PartialDownloadPath {
    param([Parameter(Mandatory = $true)][string]$Destination)
    # Partial transfers live next to the target so a retry can resume instead of starting over.
    return "$Destination.part"
}

function Receive-FileWithProgress {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)][string]$Activity,
        [double]$ExpectedBytes = 0,
        [switch]$Resume
    )
    $destinationDir = Split-Path -Parent $Destination
    if (-not [string]::IsNullOrWhiteSpace($destinationDir) -and -not (Test-Path -LiteralPath $destinationDir -PathType Container)) {
        New-Item -ItemType Directory -Path $destinationDir -Force | Out-Null
    }
    if (Test-Path -LiteralPath $Destination -PathType Leaf) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue }

    $part = Get-PartialDownloadPath $Destination
    $existing = [double]0
    if ($Resume -and (Test-Path -LiteralPath $part -PathType Leaf)) {
        try { $existing = [double](Get-Item -LiteralPath $part).Length } catch { $existing = [double]0 }
    }
    if ($existing -le 0) {
        if (Test-Path -LiteralPath $part -PathType Leaf) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
        $existing = [double]0
    }

    $request = [Net.HttpWebRequest][Net.WebRequest]::Create($Url)
    $request.UserAgent = 'Android-SDK-Installer'
    $request.AllowAutoRedirect = $true
    $request.Timeout = 60000
    $request.ReadWriteTimeout = 300000
    try { $request.AutomaticDecompression = [Net.DecompressionMethods]::None } catch { }
    if ($existing -gt 0) {
        try { $request.AddRange([long]$existing) } catch { $existing = [double]0 }
    }

    $totalBytes = [double]0
    $headerTotalBytes = [double]0
    $receivedBytes = $existing
    $elapsedSeconds = [double]0
    $averageSpeed = [double]0
    $finalUri = $Url
    $response = $request.GetResponse()
    try {
        $status = [Net.HttpStatusCode]::OK
        try { $status = $response.StatusCode } catch { }
        $resumed = ($existing -gt 0) -and ($status -eq [Net.HttpStatusCode]::PartialContent)
        if (-not $resumed) { $existing = [double]0 }
        $contentRange = ''
        $rawContentLength = ''
        $storedContentLength = ''
        $contentEncoding = ''
        try {
            if ($null -ne $response.Headers) {
                $contentRange = [string]$response.Headers['Content-Range']
                $rawContentLength = [string]$response.Headers['Content-Length']
                $storedContentLength = [string]$response.Headers['X-Goog-Stored-Content-Length']
                $contentEncoding = [string]$response.Headers['Content-Encoding']
            }
        } catch { }
        if ([string]::IsNullOrWhiteSpace($contentEncoding)) {
            try { $contentEncoding = [string]$response.ContentEncoding } catch { }
        }
        $headerTotalBytes = Get-ResponseTotalBytes -ContentLength ([double]$response.ContentLength) -ContentRange $contentRange -RawContentLength $rawContentLength -StoredContentLength $storedContentLength -ContentEncoding $contentEncoding -ExistingBytes $existing -Resumed $resumed -ExpectedBytes 0
        $totalBytes = if ($headerTotalBytes -gt 0) { $headerTotalBytes } else { Get-ResponseTotalBytes -ExistingBytes $existing -Resumed $resumed -ExpectedBytes $ExpectedBytes }
        try { if ($null -ne $response.ResponseUri) { $finalUri = [string]$response.ResponseUri } } catch { }
        $source = $response.GetResponseStream()
        try {
            if ($resumed) { $output = [IO.File]::Open($part, [IO.FileMode]::Append, [IO.FileAccess]::Write) }
            else { $output = [IO.File]::Create($part) }
            try {
                # 64 KB reads keep byte counts, percentages, and ETAs responsive even on slower links.
                $buffer = New-Object 'byte[]' 65536
                $clock = [Diagnostics.Stopwatch]::StartNew()
                $received = $existing
                $speed = [double]0
                $lastRender = [double]-1
                $lastSampleAt = [double]0
                $lastSampleBytes = $existing
                Show-TransferProgress -Activity $Activity -ReceivedBytes $received -TotalBytes $totalBytes -BytesPerSecond 0 -ElapsedSeconds 0 -RemainingSeconds -1
                while ($true) {
                    $read = $source.Read($buffer, 0, $buffer.Length)
                    if ($read -le 0) { break }
                    $output.Write($buffer, 0, $read)
                    $received += [double]$read
                    if (($totalBytes -gt 0) -and ($received -gt $totalBytes) -and ($headerTotalBytes -le 0)) {
                        $totalBytes = [double]0
                    }
                    $elapsed = $clock.Elapsed.TotalSeconds
                    if (($elapsed - $lastSampleAt) -ge 0.25) {
                        $window = $elapsed - $lastSampleAt
                        if ($window -gt 0) { $speed = Get-SmoothedSpeed -CurrentSmoothedSpeed $speed -InstantSpeed (($received - $lastSampleBytes) / $window) }
                        $lastSampleAt = $elapsed
                        $lastSampleBytes = $received
                    }
                    if (($elapsed - $lastRender) -ge 0.12) {
                        $lastRender = $elapsed
                        $effectiveSpeed = $speed
                        if (($effectiveSpeed -le 0) -and ($elapsed -gt 0.05) -and ($received -gt $existing)) {
                            $effectiveSpeed = ($received - $existing) / $elapsed
                        }
                        $remaining = if (($totalBytes -gt 0) -and ($effectiveSpeed -gt 2048)) { [Math]::Max(0, ($totalBytes - $received) / $effectiveSpeed) } else { -1 }
                        Show-TransferProgress -Activity $Activity -ReceivedBytes $received -TotalBytes $totalBytes -BytesPerSecond $effectiveSpeed -ElapsedSeconds $elapsed -RemainingSeconds $remaining
                    }
                }
                $output.Flush($true)
                $clock.Stop()
                $seconds = $clock.Elapsed.TotalSeconds
                if (($seconds -gt 0) -and ($received -gt $existing)) {
                    $averageSpeed = ($received - $existing) / $seconds
                    if ($speed -le 0) { $speed = $averageSpeed }
                }
                $finalTotal = if ($totalBytes -gt 0) { $totalBytes } else { $received }
                Show-TransferProgress -Activity $Activity -ReceivedBytes $received -TotalBytes $finalTotal -BytesPerSecond $speed -ElapsedSeconds $seconds -RemainingSeconds 0 -Completed
                $receivedBytes = $received
                $elapsedSeconds = $seconds
            } finally { $output.Dispose() }
        } finally { $source.Dispose() }
    } finally { $response.Close() }

    # Completeness is checked once every stream is closed, so the rename can never race a writer.
    $written = [double]0
    try { if (Test-Path -LiteralPath $part -PathType Leaf) { $written = [double](Get-Item -LiteralPath $part).Length } } catch { $written = [double]0 }
    if ($written -le 0) { throw 'The download produced no data.' }
    $expectedCompleteBytes = if ($headerTotalBytes -gt 0) { $headerTotalBytes } else { $totalBytes }
    if (($expectedCompleteBytes -gt 0) -and ($written -lt $expectedCompleteBytes)) {
        throw "The transfer ended after $(Format-ByteSize $written) of $(Format-ByteSize $expectedCompleteBytes); the next attempt resumes from the partial file."
    }
    Move-Item -LiteralPath $part -Destination $Destination -Force
    return [pscustomobject]@{ Bytes = $written; Seconds = $elapsedSeconds; AverageSpeed = $averageSpeed; Source = $finalUri }
}

function Receive-FileSimple {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Destination
    )
    $client = New-Object Net.WebClient
    try {
        $client.Headers.Add('User-Agent', 'Android-SDK-Installer')
        $client.DownloadFile($Url, $Destination)
    } finally { $client.Dispose() }
    if (-not (Test-Path -LiteralPath $Destination -PathType Leaf)) { throw "The download did not create an output file: $Url" }
    return [pscustomobject]@{ Bytes = [double](Get-Item -LiteralPath $Destination).Length; Seconds = 0; AverageSpeed = 0; Source = $Url }
}

function Get-WebExceptionStatusCode {
    param([System.Exception]$Exception)
    # A refused GetResponse()/DownloadFile() arrives in a catch block as a MethodInvocationException
    # ('Exception calling "GetResponse" with "0" argument(s): "... (404) Not Found."'), so the
    # WebException carrying the HTTP status is an inner exception, never the caught one itself.
    # Testing only the outer exception makes every 404 look transient and burns all the retries.
    $current = $Exception
    while ($null -ne $current) {
        if ($current -is [Net.WebException]) {
            try { if ($null -ne $current.Response) { return [int]$current.Response.StatusCode } } catch { }
            return 0
        }
        $current = $current.InnerException
    }
    return 0
}

function Download-File {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$Url,
        [Parameter(Mandatory = $true, Position = 1)][string]$Destination,
        [Parameter(Position = 2)][string]$Label,
        # Published SHA-256 values are verified when the source offers one; the computed hash is
        # always printed so a suspect download can still be compared by hand.
        [Parameter(Position = 3)][string]$ExpectedSha256 = '',
        [double]$ExpectedBytes = 0,
        [int]$Attempts = 3
    )
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    if ([string]::IsNullOrWhiteSpace($Label)) {
        $Label = ''
        try { $Label = [IO.Path]::GetFileName(([Uri]$Url).AbsolutePath) } catch { $Label = '' }
        if ([string]::IsNullOrWhiteSpace($Label)) { $Label = [IO.Path]::GetFileName($Destination) }
    }
    $activity = "Downloading $Label"
    $part = Get-PartialDownloadPath $Destination
    $totalAttempts = [Math]::Max(1, $Attempts)
    $result = $null
    $lastFailure = ''
    for ($attempt = 1; $attempt -le $totalAttempts; $attempt++) {
        try {
            $result = Receive-FileWithProgress -Url $Url -Destination $Destination -Activity $activity -ExpectedBytes $ExpectedBytes -Resume:($attempt -gt 1)
            break
        } catch {
            $lastFailure = $_.Exception.Message
            Reset-TransferProgress -Activity $activity
            $serverStatus = Get-WebExceptionStatusCode -Exception $_.Exception
            if (($serverStatus -ge 400) -and ($serverStatus -lt 500) -and ($serverStatus -ne 408) -and ($serverStatus -ne 429)) {
                # A missing or forbidden resource will not improve on a retry. Naming the address
                # matters: a mistyped URL is otherwise indistinguishable from a server outage.
                if (Test-Path -LiteralPath $part -PathType Leaf) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
                throw "The server rejected the download of ${Label}: HTTP $serverStatus from $Url. $lastFailure"
            }
            $partialBytes = [double]0
            if (Test-Path -LiteralPath $part -PathType Leaf) { try { $partialBytes = [double](Get-Item -LiteralPath $part).Length } catch { $partialBytes = [double]0 } }
            if ($attempt -lt $totalAttempts) {
                $wait = 5 * $attempt
                if ($partialBytes -gt 0) {
                    Write-Host "[!] Attempt $attempt of $totalAttempts for $Label stopped after $(Format-ByteSize $partialBytes) ($lastFailure). Resuming in $wait second(s)..." -ForegroundColor Yellow
                } else {
                    Write-Host "[!] Attempt $attempt of $totalAttempts for $Label failed ($lastFailure). Retrying in $wait second(s)..." -ForegroundColor Yellow
                }
                Start-Sleep -Seconds $wait
                continue
            }
            if ($partialBytes -gt 0) { throw "The download of $Label stopped after $(Format-ByteSize $partialBytes). $lastFailure" }
            Write-Host "[!] The live progress bar could not start for $Label ($lastFailure). Retrying with a plain download..." -ForegroundColor Yellow
            try { $result = Receive-FileSimple -Url $Url -Destination $Destination }
            catch { throw "The download failed for ${Label} from ${Url}: $($_.Exception.Message)" }
        }
    }
    if ($null -eq $result) { throw "The download of $Label did not complete after $totalAttempts attempt(s). $lastFailure" }
    if (-not (Test-Path -LiteralPath $Destination -PathType Leaf)) { throw 'The download did not create an output file.' }
    if (-not (Test-FileSha256 -Path $Destination -Expected $ExpectedSha256)) {
        $actual = Get-FileSha256 $Destination
        Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
        throw "The SHA-256 of $Label did not match the published value (expected $($ExpectedSha256.ToUpperInvariant()), got $actual). The download was deleted; run the installer again."
    }
    if ($result.Seconds -gt 0) {
        $summary = ('{0} ({1}) downloaded in {2}, average {3}/s' -f $Label, (Format-ByteSize $result.Bytes), (Format-DurationClock $result.Seconds), (Format-ByteSize $result.AverageSpeed))
    } else {
        $summary = ('{0} ({1}) downloaded.' -f $Label, (Format-ByteSize $result.Bytes))
    }
    Complete-TransferProgress -Activity $activity -Summary $summary
    $sha = Get-FileSha256 $Destination
    if ($sha) {
        if ([string]::IsNullOrWhiteSpace($ExpectedSha256)) { Write-Host "    SHA-256 (not verified against a published value): $sha" -ForegroundColor DarkGray }
        else { Write-Host "    SHA-256 verified: $sha" -ForegroundColor DarkGray }
    }
}

function Expand-ZipWithProgress {
    param(
        [Parameter(Mandatory = $true)][string]$LiteralPath,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [Parameter(Mandatory = $true)][string]$Activity
    )
    try { Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue } catch { }
    try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue } catch { }
    if (-not (Test-Path -LiteralPath $LiteralPath -PathType Leaf)) { throw "The archive was not found: $LiteralPath" }
    if (-not (Test-Path -LiteralPath $DestinationPath -PathType Container)) { New-Item -ItemType Directory -Path $DestinationPath -Force | Out-Null }
    $destinationRoot = (Resolve-Path -LiteralPath $DestinationPath).ProviderPath.TrimEnd('\') + '\'

    $archive = [IO.Compression.ZipFile]::OpenRead($LiteralPath)
    try {
        $entries = @($archive.Entries)
        if ($entries.Count -eq 0) { return }
        $safeItems = New-Object 'System.Collections.Generic.List[object]'
        $totalBytes = [double]0
        foreach ($entry in $entries) {
            $relative = $entry.FullName.Replace('\', '/').TrimStart('/')
            if ([string]::IsNullOrWhiteSpace($relative)) { continue }
            $target = [IO.Path]::GetFullPath((Join-Path $destinationRoot ($relative -replace '/', '\')))
            if (-not $target.StartsWith($destinationRoot, [StringComparison]::OrdinalIgnoreCase)) {
                Write-Warning "Skipped an unsafe archive entry: $($entry.FullName)"
                continue
            }
            $isDirectory = $relative.EndsWith('/')
            $safeItems.Add([pscustomobject]@{ Entry = $entry; Target = $target; IsDirectory = $isDirectory })
            if (-not $isDirectory) { $totalBytes += [double]$entry.Length }
        }
        $totalEntries = $safeItems.Count
        if ($totalEntries -eq 0) { return }
        $createdDirectories = @{}
        $buffer = New-Object 'byte[]' 262144
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $doneBytes = [double]0
        $doneEntries = 0
        $speed = [double]0
        $lastRender = [double]-1
        $lastSampleAt = [double]0
        $lastSampleBytes = [double]0
        Show-TransferProgress -Activity $Activity -ReceivedBytes 0 -TotalBytes $totalBytes -BytesPerSecond 0 -ElapsedSeconds 0 -RemainingSeconds -1 -Counter ('{0,6}/{1,5} files' -f 0, $totalEntries)
        foreach ($item in $safeItems) {
            if ($item.IsDirectory) {
                [void][IO.Directory]::CreateDirectory($item.Target)
            } else {
                $targetDirectory = Split-Path -Parent $item.Target
                if (-not $createdDirectories.ContainsKey($targetDirectory)) {
                    [void][IO.Directory]::CreateDirectory($targetDirectory)
                    $createdDirectories[$targetDirectory] = $true
                }
                # Stream large entries in chunks so multi-hundred-MB files (such as JDK lib\modules)
                # advance the percentage smoothly instead of jumping all at once on file close.
                $entryStream = $item.Entry.Open()
                try {
                    $fileStream = [IO.File]::Create($item.Target)
                    try {
                        while ($true) {
                            $read = $entryStream.Read($buffer, 0, $buffer.Length)
                            if ($read -le 0) { break }
                            $fileStream.Write($buffer, 0, $read)
                            $doneBytes += [double]$read
                            $elapsed = $clock.Elapsed.TotalSeconds
                            if (($elapsed - $lastSampleAt) -ge 0.25) {
                                $window = $elapsed - $lastSampleAt
                                if ($window -gt 0) { $speed = Get-SmoothedSpeed -CurrentSmoothedSpeed $speed -InstantSpeed (($doneBytes - $lastSampleBytes) / $window) }
                                $lastSampleAt = $elapsed
                                $lastSampleBytes = $doneBytes
                            }
                            if (($elapsed - $lastRender) -ge 0.12) {
                                $lastRender = $elapsed
                                $effectiveSpeed = if (($speed -le 0) -and ($elapsed -gt 0.05)) { $doneBytes / $elapsed } else { $speed }
                                $remaining = if (($totalBytes -gt 0) -and ($effectiveSpeed -gt 2048)) { [Math]::Max(0, ($totalBytes - $doneBytes) / $effectiveSpeed) } else { -1 }
                                Show-TransferProgress -Activity $Activity -ReceivedBytes $doneBytes -TotalBytes $totalBytes -BytesPerSecond $effectiveSpeed -ElapsedSeconds $elapsed -RemainingSeconds $remaining -Counter ('{0,6}/{1,5} files' -f $doneEntries, $totalEntries)
                            }
                        }
                    } finally { $fileStream.Dispose() }
                } finally { $entryStream.Dispose() }
                try { [IO.File]::SetLastWriteTime($item.Target, $item.Entry.LastWriteTime.DateTime) } catch { }
            }
            $doneEntries++
            $elapsed = $clock.Elapsed.TotalSeconds
            if (($elapsed - $lastSampleAt) -ge 0.25) {
                $window = $elapsed - $lastSampleAt
                if ($window -gt 0) { $speed = Get-SmoothedSpeed -CurrentSmoothedSpeed $speed -InstantSpeed (($doneBytes - $lastSampleBytes) / $window) }
                $lastSampleAt = $elapsed
                $lastSampleBytes = $doneBytes
            }
            if (($elapsed - $lastRender) -ge 0.12) {
                $lastRender = $elapsed
                $effectiveSpeed = if (($speed -le 0) -and ($elapsed -gt 0.05)) { $doneBytes / $elapsed } else { $speed }
                $remaining = if (($totalBytes -gt 0) -and ($effectiveSpeed -gt 2048)) { [Math]::Max(0, ($totalBytes - $doneBytes) / $effectiveSpeed) } else { -1 }
                Show-TransferProgress -Activity $Activity -ReceivedBytes $doneBytes -TotalBytes $totalBytes -BytesPerSecond $effectiveSpeed -ElapsedSeconds $elapsed -RemainingSeconds $remaining -Counter ('{0,6}/{1,5} files' -f $doneEntries, $totalEntries)
            }
        }
        $clock.Stop()
        $seconds = $clock.Elapsed.TotalSeconds
        if (($speed -le 0) -and ($seconds -gt 0) -and ($doneBytes -gt 0)) { $speed = $doneBytes / $seconds }
        Show-TransferProgress -Activity $Activity -ReceivedBytes $doneBytes -TotalBytes $totalBytes -BytesPerSecond $speed -ElapsedSeconds $seconds -RemainingSeconds 0 -Counter ('{0,6}/{1,5} files' -f $doneEntries, $totalEntries) -Completed
        Complete-TransferProgress -Activity $Activity -Summary ("{0} extracted: {1} in {2}" -f $doneEntries, (Format-ByteSize $doneBytes), (Format-DurationClock $seconds))
    } finally { $archive.Dispose() }
}

function Expand-ArchiveWithProgress {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$LiteralPath,
        [Parameter(Mandatory = $true, Position = 1)][string]$DestinationPath,
        [Parameter(Position = 2)][string]$Label
    )
    if ([string]::IsNullOrWhiteSpace($Label)) { $Label = [IO.Path]::GetFileName($LiteralPath) }
    $activity = "Extracting $Label"
    try {
        Expand-ZipWithProgress -LiteralPath $LiteralPath -DestinationPath $DestinationPath -Activity $activity
    } catch {
        Reset-TransferProgress -Activity $activity
        Write-Warning "Progress-based extraction failed ($($_.Exception.Message)); falling back to Expand-Archive."
        if (Test-Path -LiteralPath $DestinationPath -PathType Container) { Remove-Item -LiteralPath $DestinationPath -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $DestinationPath -Force | Out-Null
        Expand-Archive -LiteralPath $LiteralPath -DestinationPath $DestinationPath -Force
        Write-Host '    [+] Extraction finished.' -ForegroundColor Green
    }
}

function Copy-SingleFile {
    param(
        [Parameter(Mandatory = $true)][IO.FileInfo]$File,
        [Parameter(Mandatory = $true)][string]$Target
    )
    [IO.File]::Copy($File.FullName, $Target, $true)
    $attributes = $File.Attributes
    if ((($attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) -and ($attributes -ne [IO.FileAttributes]::Normal)) {
        try { [IO.File]::SetAttributes($Target, $attributes) } catch { }
    }
}

function Copy-TreeWithProgress {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$Source,
        [Parameter(Mandatory = $true, Position = 1)][string]$Destination,
        [Parameter(Position = 2)][string]$Label
    )
    if ([string]::IsNullOrWhiteSpace($Label)) { $Label = 'files' }
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { throw "The source folder was not found: $Source" }
    if (-not (Test-Path -LiteralPath $Destination -PathType Container)) { New-Item -ItemType Directory -Path $Destination -Force | Out-Null }
    $sourceRoot = (Resolve-Path -LiteralPath $Source).ProviderPath.TrimEnd('\')
    $destinationRoot = (Resolve-Path -LiteralPath $Destination).ProviderPath.TrimEnd('\')

    # One enumeration feeds the folder structure, the byte total, and the per-file copy loop.
    $entries = @(Get-ChildItem -LiteralPath $Source -Recurse -Force -ErrorAction SilentlyContinue)
    $directories = @($entries | Where-Object { $_.PSIsContainer })
    $files = @($entries | Where-Object { -not $_.PSIsContainer })
    foreach ($directory in $directories) {
        [void][IO.Directory]::CreateDirectory($destinationRoot + $directory.FullName.Substring($sourceRoot.Length))
    }
    if ($files.Count -eq 0) { return }
    $totalBytes = [double]($files | Measure-Object -Property Length -Sum).Sum

    $activity = "Copying $Label"
    if (Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_NO_PROGRESS) {
        foreach ($file in $files) { Copy-SingleFile -File $file -Target ($destinationRoot + $file.FullName.Substring($sourceRoot.Length)) }
        return
    }

    $buffer = New-Object 'byte[]' 262144
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $doneBytes = [double]0
    $speed = [double]0
    $lastRender = [double]-1
    $lastSampleAt = [double]0
    $lastSampleBytes = [double]0
    $index = 0
    Show-TransferProgress -Activity $activity -ReceivedBytes 0 -TotalBytes $totalBytes -BytesPerSecond 0 -ElapsedSeconds 0 -RemainingSeconds -1 -Counter ('{0,6}/{1,5} files' -f 0, $files.Count)
    foreach ($file in $files) {
        $target = $destinationRoot + $file.FullName.Substring($sourceRoot.Length)
        if ($file.Length -ge 1048576) {
            if (Test-Path -LiteralPath $target -PathType Leaf) {
                try { Set-ItemProperty -LiteralPath $target -Name Attributes -Value ([IO.FileAttributes]::Normal) -ErrorAction SilentlyContinue } catch { }
            }
            $inStream = [IO.File]::OpenRead($file.FullName)
            try {
                $outStream = [IO.File]::Create($target)
                try {
                    while ($true) {
                        $read = $inStream.Read($buffer, 0, $buffer.Length)
                        if ($read -le 0) { break }
                        $outStream.Write($buffer, 0, $read)
                        $doneBytes += [double]$read
                        $elapsed = $clock.Elapsed.TotalSeconds
                        if (($elapsed - $lastSampleAt) -ge 0.25) {
                            $window = $elapsed - $lastSampleAt
                            if ($window -gt 0) { $speed = Get-SmoothedSpeed -CurrentSmoothedSpeed $speed -InstantSpeed (($doneBytes - $lastSampleBytes) / $window) }
                            $lastSampleAt = $elapsed
                            $lastSampleBytes = $doneBytes
                        }
                        if (($elapsed - $lastRender) -ge 0.12) {
                            $lastRender = $elapsed
                            $effectiveSpeed = if (($speed -le 0) -and ($elapsed -gt 0.05)) { $doneBytes / $elapsed } else { $speed }
                            $remaining = if (($totalBytes -gt 0) -and ($effectiveSpeed -gt 2048)) { [Math]::Max(0, ($totalBytes - $doneBytes) / $effectiveSpeed) } else { -1 }
                            Show-TransferProgress -Activity $activity -ReceivedBytes $doneBytes -TotalBytes $totalBytes -BytesPerSecond $effectiveSpeed -ElapsedSeconds $elapsed -RemainingSeconds $remaining -Counter ('{0,6}/{1,5} files' -f $index, $files.Count)
                        }
                    }
                } finally { $outStream.Dispose() }
            } finally { $inStream.Dispose() }
            $attributes = $file.Attributes
            if ((($attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) -and ($attributes -ne [IO.FileAttributes]::Normal)) {
                try { [IO.File]::SetAttributes($target, $attributes) } catch { }
            }
        } else {
            Copy-SingleFile -File $file -Target $target
            $doneBytes += [double]$file.Length
        }
        $index++
        $elapsed = $clock.Elapsed.TotalSeconds
        if (($elapsed - $lastSampleAt) -ge 0.25) {
            $window = $elapsed - $lastSampleAt
            if ($window -gt 0) { $speed = Get-SmoothedSpeed -CurrentSmoothedSpeed $speed -InstantSpeed (($doneBytes - $lastSampleBytes) / $window) }
            $lastSampleAt = $elapsed
            $lastSampleBytes = $doneBytes
        }
        if (($elapsed - $lastRender) -ge 0.12) {
            $lastRender = $elapsed
            $effectiveSpeed = if (($speed -le 0) -and ($elapsed -gt 0.05)) { $doneBytes / $elapsed } else { $speed }
            $remaining = if (($totalBytes -gt 0) -and ($effectiveSpeed -gt 2048)) { [Math]::Max(0, ($totalBytes - $doneBytes) / $effectiveSpeed) } else { -1 }
            Show-TransferProgress -Activity $activity -ReceivedBytes $doneBytes -TotalBytes $totalBytes -BytesPerSecond $effectiveSpeed -ElapsedSeconds $elapsed -RemainingSeconds $remaining -Counter ('{0,6}/{1,5} files' -f $index, $files.Count)
        }
    }
    $clock.Stop()
    $seconds = $clock.Elapsed.TotalSeconds
    if (($speed -le 0) -and ($seconds -gt 0) -and ($doneBytes -gt 0)) { $speed = $doneBytes / $seconds }
    Show-TransferProgress -Activity $activity -ReceivedBytes $doneBytes -TotalBytes $totalBytes -BytesPerSecond $speed -ElapsedSeconds $seconds -RemainingSeconds 0 -Counter ('{0,6}/{1,5} files' -f $files.Count, $files.Count) -Completed
    Complete-TransferProgress -Activity $activity -Summary ("{0} copied: {1} in {2}" -f $files.Count, (Format-ByteSize $doneBytes), (Format-DurationClock $seconds))
}

function Copy-FileWithProgress {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$Source,
        [Parameter(Mandatory = $true, Position = 1)][string]$Destination,
        [Parameter(Position = 2)][string]$Label
    )
    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) { throw "The source file was not found: $Source" }
    if ([string]::IsNullOrWhiteSpace($Label)) { $Label = [IO.Path]::GetFileName($Source) }
    if (Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_NO_PROGRESS) {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
        return
    }
    $activity = "Copying $Label"
    $totalBytes = [double](Get-Item -LiteralPath $Source).Length
    $destinationDir = Split-Path -Parent $Destination
    if (-not [string]::IsNullOrWhiteSpace($destinationDir) -and -not (Test-Path -LiteralPath $destinationDir -PathType Container)) {
        New-Item -ItemType Directory -Path $destinationDir -Force | Out-Null
    }
    $sourceStream = [IO.File]::OpenRead($Source)
    try {
        $output = [IO.File]::Create($Destination)
        try {
            $buffer = New-Object 'byte[]' 262144
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $doneBytes = [double]0
            $speed = [double]0
            $lastRender = [double]-1
            $lastSampleAt = [double]0
            $lastSampleBytes = [double]0
            Show-TransferProgress -Activity $activity -ReceivedBytes 0 -TotalBytes $totalBytes -BytesPerSecond 0 -ElapsedSeconds 0 -RemainingSeconds -1
            while ($true) {
                $read = $sourceStream.Read($buffer, 0, $buffer.Length)
                if ($read -le 0) { break }
                $output.Write($buffer, 0, $read)
                $doneBytes += [double]$read
                $elapsed = $clock.Elapsed.TotalSeconds
                if (($elapsed - $lastSampleAt) -ge 0.25) {
                    $window = $elapsed - $lastSampleAt
                    if ($window -gt 0) { $speed = Get-SmoothedSpeed -CurrentSmoothedSpeed $speed -InstantSpeed (($doneBytes - $lastSampleBytes) / $window) }
                    $lastSampleAt = $elapsed
                    $lastSampleBytes = $doneBytes
                }
                if (($elapsed - $lastRender) -ge 0.12) {
                    $lastRender = $elapsed
                    $effectiveSpeed = if (($speed -le 0) -and ($elapsed -gt 0.05)) { $doneBytes / $elapsed } else { $speed }
                    $remaining = if (($totalBytes -gt 0) -and ($effectiveSpeed -gt 2048)) { [Math]::Max(0, ($totalBytes - $doneBytes) / $effectiveSpeed) } else { -1 }
                    Show-TransferProgress -Activity $activity -ReceivedBytes $doneBytes -TotalBytes $totalBytes -BytesPerSecond $effectiveSpeed -ElapsedSeconds $elapsed -RemainingSeconds $remaining
                }
            }
            $output.Flush($true)
            $clock.Stop()
            $seconds = $clock.Elapsed.TotalSeconds
            if (($speed -le 0) -and ($seconds -gt 0) -and ($doneBytes -gt 0)) { $speed = $doneBytes / $seconds }
            Show-TransferProgress -Activity $activity -ReceivedBytes $doneBytes -TotalBytes $totalBytes -BytesPerSecond $speed -ElapsedSeconds $seconds -RemainingSeconds 0 -Completed
            Complete-TransferProgress -Activity $activity -Summary ("{0} copied in {1}" -f (Format-ByteSize $doneBytes), (Format-DurationClock $seconds))
        } finally { $output.Dispose() }
    } finally { $sourceStream.Dispose() }
}

function Find-ExtractedAndroidTools {
    param([string]$Root)
    $folders = @(Get-CmdlineToolsFolders $Root)
    if ($folders.Count -gt 0) { return $folders[0] }
    return $null
}

function Get-SdkLicenseAnswers {
    param([ValidateSet('y', 'n')][string]$Answer = 'y', [int]$Count = 40)
    # One answer per license prompt, with spares for retries and per-package confirmations.
    $answers = @()
    for ($i = 0; $i -lt $Count; $i++) { $answers += $Answer }
    return $answers
}

function ConvertTo-SdkManagerProxyArguments {
    # sdkmanager ignores the Windows/system proxy and HTTPS_PROXY. Behind a proxy it simply sits on
    # "Loading package information..." and then fails, so the proxy is passed explicitly.
    param([AllowEmptyString()][string]$ProxyUrl = '')
    if ([string]::IsNullOrWhiteSpace($ProxyUrl)) { return @() }
    $text = $ProxyUrl.Trim().Trim([char]'"')
    if ($text -notmatch '^[A-Za-z][A-Za-z0-9+.\-]*://') { $text = 'http://' + $text }
    $uri = $null
    if (-not [Uri]::TryCreate($text, [UriKind]::Absolute, [ref]$uri)) { return @() }
    if ([string]::IsNullOrWhiteSpace($uri.Host)) { return @() }
    $type = 'http'
    if ($uri.Scheme -imatch '^socks') { $type = 'socks' }
    $port = $uri.Port
    if ($port -le 0) { if ($type -eq 'socks') { $port = 1080 } else { $port = 80 } }
    return @("--proxy=$type", "--proxy_host=$($uri.Host)", "--proxy_port=$port")
}

function Get-SdkManagerProxyArguments {
    $candidates = @(
        $env:ANDROID_SDK_INSTALLER_PROXY,
        $env:HTTPS_PROXY, $env:https_proxy,
        $env:HTTP_PROXY, $env:http_proxy
    )
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if ($candidate -imatch '^(none|off|direct)$') { return @() }
        $parsed = @(ConvertTo-SdkManagerProxyArguments $candidate)
        if ($parsed.Count -gt 0) { return $parsed }
    }
    # Fall back to the Windows (Internet Options) proxy, which Java does not read on its own.
    try {
        $target = [Uri]'https://dl.google.com/android/repository/repository2-3.xml'
        $system = [Net.WebRequest]::GetSystemWebProxy()
        if ($null -ne $system -and -not $system.IsBypassed($target)) {
            $proxyUri = $system.GetProxy($target)
            if ($null -ne $proxyUri -and $proxyUri.Host -and ($proxyUri.Host -ine $target.Host)) {
                return @(ConvertTo-SdkManagerProxyArguments $proxyUri.AbsoluteUri)
            }
        }
    } catch { }
    return @()
}

function Get-SdkManagerArguments {
    # Every sdkmanager call starts with the same options, so no call site forgets the SDK root or
    # the proxy.
    param([Parameter(Mandatory = $true)][string]$SdkRoot, [string[]]$Arguments = @())
    return @("--sdk_root=$SdkRoot") + @(Get-SdkManagerProxyArguments) + @($Arguments | Where-Object { $null -ne $_ -and "$_" -ne '' })
}

function Test-LooksLikeSdkRoot {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    foreach ($child in @('platform-tools', 'platforms', 'build-tools', 'cmdline-tools', 'licenses')) {
        if (Test-Path -LiteralPath (Join-Path $Path $child) -PathType Container) { return $true }
    }
    return $false
}

function Initialize-SdkManagerEnvironment {
    # sdkmanager.bat and the Java code behind it read several variables from the process. Each of
    # the cases below makes it fail before it does anything useful:
    #  - ANDROID_SDK_HOME pointing at the SDK itself ("ANDROID_SDK_HOME is set to the root of your SDK")
    #  - ANDROID_HOME and ANDROID_SDK_ROOT pointing at different folders
    #  - JAVA_HOME missing, invalid ("JAVA_HOME is set to an invalid directory"), or an old JDK
    #    (UnsupportedClassVersionError, because current command-line tools need JDK 17+)
    param([Parameter(Mandatory = $true)][string]$SdkRoot)
    $root = Normalize-PathEntry $SdkRoot
    $env:ANDROID_HOME = $root
    $env:ANDROID_SDK_ROOT = $root

    $sdkHome = Normalize-PathEntry ([string]$env:ANDROID_SDK_HOME)
    if ($sdkHome -and (($sdkHome -ieq $root) -or (Test-LooksLikeSdkRoot $sdkHome))) {
        Write-Host "[!] ANDROID_SDK_HOME points at an Android SDK ($sdkHome). sdkmanager refuses to run that way, so it is ignored for this run." -ForegroundColor Yellow
        Write-Host '    ANDROID_SDK_HOME is meant to be the parent of the .android settings folder; remove it from the system environment variables.' -ForegroundColor Gray
        Remove-Item -LiteralPath 'Env:\ANDROID_SDK_HOME' -ErrorAction SilentlyContinue
    }

    $javaHome = Normalize-PathEntry ([string]$env:JAVA_HOME)
    $javaOk = $javaHome -and (Test-Path -LiteralPath (Join-Path $javaHome 'bin\java.exe') -PathType Leaf)
    $jdk = $null
    try { $jdk = Get-JdkInfo } catch { $jdk = $null }
    if ($jdk -and $jdk.Ready -and ((-not $javaOk) -or ($javaHome -ine (Normalize-PathEntry $jdk.JavaHome)))) {
        $env:JAVA_HOME = $jdk.JavaHome
        $javaHome = $jdk.JavaHome
        $javaOk = $true
    } elseif ($javaHome -and -not $javaOk) {
        # A stale JAVA_HOME makes sdkmanager.bat stop at once; without it, java.exe from PATH is used.
        Write-Host "[!] JAVA_HOME ($javaHome) has no bin\java.exe, so it is ignored for this run." -ForegroundColor Yellow
        Remove-Item -LiteralPath 'Env:\JAVA_HOME' -ErrorAction SilentlyContinue
    }
    if ($javaOk) {
        $javaBin = Join-Path $javaHome 'bin'
        $rest = @(([string]$env:Path) -split ';' | Where-Object { $_.Trim() -and ((Normalize-PathEntry $_) -ine $javaBin) })
        $env:Path = (@($javaBin) + $rest) -join ';'
    }
}

function Clear-SdkManagerScratch {
    # A run that was interrupted (Ctrl+C, closed window, lost network) leaves sdkmanager's own
    # download scratch behind, and the next run then fails with "Failed to read or create install
    # properties file" or reuses a corrupt partial archive.
    param([Parameter(Mandatory = $true)][string]$SdkRoot)
    foreach ($name in @('.temp', '.downloadIntermediates')) {
        $path = Join-Path $SdkRoot $name
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { continue }
        try {
            if (((Get-Date) - (Get-Item -LiteralPath $path).LastWriteTime).TotalMinutes -lt 30) { continue }
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
            Write-Host "    Removed stale sdkmanager scratch folder: $path" -ForegroundColor DarkGray
        } catch { }
    }
}

function Get-SdkPackageFolderPath {
    # The folder sdkmanager installs a package into. Used to clear a half-finished copy first.
    param([string]$SdkRoot, [string]$Package)
    $marker = Get-SdkPackageMarkerPath -SdkRoot $SdkRoot -Package $Package
    if ([string]::IsNullOrWhiteSpace($marker)) { return '' }
    $folder = Split-Path -Parent $marker
    if ($Package -imatch '^cmake;') { $folder = Split-Path -Parent $folder }
    if ($Package -imatch '^cmdline-tools;') { return '' }
    return $folder
}

function Remove-PartialSdkPackageFolder {
    # sdkmanager does not repair a folder that exists without its files: it installs the package
    # into "<name>-2" instead ("Observed package id ... in inconsistent location") or fails outright.
    # A folder without its marker file is an interrupted download, so it is removed before a retry.
    param([string]$SdkRoot, [string]$Package)
    $folder = Get-SdkPackageFolderPath -SdkRoot $SdkRoot -Package $Package
    if ([string]::IsNullOrWhiteSpace($folder) -or -not (Test-Path -LiteralPath $folder -PathType Container)) { return $false }
    if (Test-SdkPackagePresent -SdkRoot $SdkRoot -Package $Package) { return $false }
    $rootFull = [IO.Path]::GetFullPath((Normalize-PathEntry $SdkRoot)).TrimEnd('\', '/')
    $folderFull = [IO.Path]::GetFullPath($folder).TrimEnd('\', '/')
    if ($folderFull -ieq $rootFull -or -not $folderFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    try {
        Remove-Item -LiteralPath $folderFull -Recurse -Force -ErrorAction Stop
        Write-Host "    Removed an incomplete copy of $Package before reinstalling it: $folderFull" -ForegroundColor Yellow
        return $true
    } catch {
        Write-Warning "An incomplete copy of $Package could not be removed ($folderFull): $($_.Exception.Message)"
        return $false
    }
}

function Get-SdkLicenseStatusFromText {
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 'Unknown' }
    $ansi = [string][char]27 + '\[[0-9;]*m'
    $clean = ($Text -replace $ansi, '') -replace '\s+', ' '
    if ($clean -match '(?i)all sdk package licenses (?:have been )?accepted') { return 'Accepted' }
    $summary = [regex]::Match($clean, '(?i)(?<count>\d+) of (?<total>\d+) SDK package licenses not accepted')
    if ($summary.Success) {
        if ([int]$summary.Groups['count'].Value -eq 0) { return 'Accepted' }
        return 'NotAccepted'
    }
    if ($clean -match '(?i)SDK package licenses? (?:have )?not (?:been )?accepted') { return 'NotAccepted' }
    return 'Unknown'
}

function Test-SdkLicensesAccepted {
    param([AllowEmptyString()][string]$SdkManager, [Parameter(Mandatory = $true)][string]$SdkRoot)
    if ([string]::IsNullOrWhiteSpace($SdkManager) -or -not (Test-Path -LiteralPath $SdkManager -PathType Leaf)) { return $false }
    # "n" answers keep a verification run from accepting anything on the user's behalf and stop it
    # from waiting forever on a prompt whose text is captured instead of displayed.
    Initialize-SdkManagerEnvironment -SdkRoot $SdkRoot
    $check = Invoke-ExternalCapture -Path $SdkManager -ArgumentList (Get-SdkManagerArguments -SdkRoot $SdkRoot -Arguments @('--licenses')) -Answers (Get-SdkLicenseAnswers 'n')
    $text = (@($check.Output | ForEach-Object { $_.ToString() }) -join "`n")
    $status = Get-SdkLicenseStatusFromText $text
    if ($status -eq 'Unknown') { return ($check.ExitCode -eq 0) }
    return ($status -eq 'Accepted')
}

function Get-SdkLicenseFileHashes {
    # License hashes published by Google. sdkmanager writes these files itself when it accepts a
    # license, so they are only used when the tool cannot record an acceptance.
    return [ordered]@{
        'android-sdk-license'         = @('8933bad161af4178b1185d1a37fbf41ea5269c55', '24333f8a63b6825ea9c5514f83c2829b004d1fee', 'd56f5187479451eabf01fb78af6dfcb131a6481e')
        'android-sdk-preview-license' = @('84831b9409646a918e30573bab4c9c91346d8abd')
        'android-googletv-license'    = @('601085b94cd77f0b54ff86406957099ebe79c4d6')
        'android-sdk-arm-dbt-license' = @('859f317696f67ef3d7f320ef9dff4ae5c47d97a4')
        'google-gdk-license'          = @('33b6a2b64607f11b759f320ef9dff4ae5c47d97a')
    }
}

function Write-SdkLicenseFiles {
    param([Parameter(Mandatory = $true)][string]$SdkRoot)
    $licensesRoot = Join-Path $SdkRoot 'licenses'
    New-Item -ItemType Directory -Path $licensesRoot -Force | Out-Null
    $published = Get-SdkLicenseFileHashes
    $written = @()
    foreach ($name in $published.Keys) {
        $path = Join-Path $licensesRoot $name
        $hashes = @()
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            # Keep hashes sdkmanager already recorded and add the published ones.
            $hashes = @(Get-Content -LiteralPath $path -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        foreach ($hash in $published[$name]) { if ($hashes -notcontains $hash) { $hashes += $hash } }
        Set-Content -LiteralPath $path -Value ($hashes -join [Environment]::NewLine) -Encoding Ascii -Force
        $written += $name
    }
    Write-Host "[+] SDK license files written to $licensesRoot ($($written -join ', '))" -ForegroundColor Green
}

function Accept-SdkLicenses {
    param(
        [AllowEmptyString()][string]$SdkManager,
        [AllowEmptyString()][string]$AndroidCli,
        [Parameter(Mandatory = $true)][string]$SdkRoot,
        [ValidateSet('Auto', 'Review')][string]$Mode = 'Auto'
    )
    if ([string]::IsNullOrWhiteSpace($SdkManager)) {
        if ($AndroidCli) { Write-Warning 'sdkmanager.bat is absent; the Android CLI will manage licenses during package installation.' }
        else { Write-Warning 'No SDK license manager was found, so license acceptance cannot be verified.' }
        return $true
    }

    Initialize-SdkManagerEnvironment -SdkRoot $SdkRoot
    $licenseArgs = @(Get-SdkManagerArguments -SdkRoot $SdkRoot -Arguments @('--licenses'))
    $licensesRoot = Join-Path $SdkRoot 'licenses'
    $recorded = @(Get-ChildItem -LiteralPath $licensesRoot -File -ErrorAction SilentlyContinue)

    # A verification run contacts the package repository, so only spend one up front when license
    # files already exist. A fresh SDK goes straight to acceptance.
    if ($recorded.Count -gt 0) {
        Write-Host "[*] Checking the licenses already recorded under $licensesRoot..." -ForegroundColor Yellow
        if (Test-SdkLicensesAccepted -SdkManager $SdkManager -SdkRoot $SdkRoot) {
            Write-Host '[+] All Android SDK licenses are already accepted.' -ForegroundColor Green
            return $true
        }
    }

    if ($Mode -eq 'Review') {
        if (-not (Test-InteractiveConsoleHost)) {
            # The review path has to be answerable: without a real console the prompts are invisible
            # and every licence would silently default to "no" - or the tool would simply wait forever.
            throw 'Reviewing the Android SDK license prompts needs a real console. Start the installer from Run.bat, or choose Y at the "accept every license" prompt.'
        }
        Write-Host '[*] Review the Android SDK licenses and enter Y at each prompt to accept it.' -ForegroundColor Yellow
        [void](Invoke-ExternalInteractive -Path $SdkManager -ArgumentList $licenseArgs)
    } else {
        Write-Host '[*] Accepting the Android SDK licenses (this refreshes the package catalog and can take a minute)...' -ForegroundColor Yellow
        [void](Invoke-ExternalInteractive -Path $SdkManager -ArgumentList $licenseArgs -Answers (Get-SdkLicenseAnswers 'y'))
    }
    Write-Host '[*] Verifying that every license was recorded...' -ForegroundColor Yellow
    if (Test-SdkLicensesAccepted -SdkManager $SdkManager -SdkRoot $SdkRoot) {
        Write-Host '[+] All Android SDK licenses accepted.' -ForegroundColor Green
        return $true
    }

    if ($Mode -ne 'Auto') {
        # In review mode a declined prompt is a decision. Writing the published hash files here would
        # accept exactly the licenses the user refused, so the choice is respected and reported.
        Write-Warning 'Some Android SDK licenses were declined. Re-run this step and accept them, or install those packages manually.'
        return $false
    }

    Write-Warning 'sdkmanager did not record the accepted licenses. Writing the SDK license files directly...'
    Write-SdkLicenseFiles -SdkRoot $SdkRoot
    Write-Host '[*] Verifying the written license files...' -ForegroundColor Yellow
    if (Test-SdkLicensesAccepted -SdkManager $SdkManager -SdkRoot $SdkRoot) {
        Write-Host '[+] All Android SDK licenses accepted.' -ForegroundColor Green
        return $true
    }

    if (Test-InteractiveConsoleHost) {
        Write-Host '[*] Automatic acceptance did not stick. Review the prompts and enter Y at each one.' -ForegroundColor Yellow
        [void](Invoke-ExternalInteractive -Path $SdkManager -ArgumentList $licenseArgs)
        Write-Host '[*] Verifying that every license was recorded...' -ForegroundColor Yellow
        if (Test-SdkLicensesAccepted -SdkManager $SdkManager -SdkRoot $SdkRoot) {
            Write-Host '[+] All Android SDK licenses accepted.' -ForegroundColor Green
            return $true
        }
    }
    return $false
}

function Get-ShortHash {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 'default' }
    try {
        $md5 = [Security.Cryptography.MD5]::Create()
        $bytes = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))
        return ((@($bytes) | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 12)
    } catch { return 'default' }
}

function Get-SdkPackageNamesFromText {
    param([AllowEmptyString()][string]$Text)
    # `--list` output is the only place sdkmanager exposes the optional NDK/CMake versions, and the
    # newer Android CLI writes the same table with '/' instead of ';' as the version separator.
    $packages = @()
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $ansi = [string][char]27 + '\[[0-9;]*m'
    foreach ($line in ($Text -split "`r?`n")) {
        $clean = $line -replace $ansi, ''
        if ($clean -match '^\s*(?<package>(?:build-tools|cmake|ndk)[;/]\d+(?:\.\d+)+)\s*\|') { $packages += ($Matches['package'] -replace '/', ';') }
    }
    return @($packages | Sort-Object -Unique)
}

function Clear-SdkCatalogCache {
    param([string]$SdkRoot)
    if (Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_NO_CACHE) { return }
    $path = Join-Path (Get-InstallerStateRoot 'cache') ('sdk-catalog-' + (Get-ShortHash $SdkRoot) + '.txt')
    if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}

function Get-AvailableSdkPackages {
    param(
        [AllowEmptyString()][string]$SdkManager = '',
        [AllowEmptyString()][string]$AndroidCli = '',
        [string]$SdkRoot = ''
    )
    $cacheName = 'sdk-catalog-' + (Get-ShortHash $SdkRoot) + '.txt'
    $cached = Read-InstallerCache -Name $cacheName -MaxAgeHours 6
    if ($cached) {
        $fromCache = @(Get-SdkPackageNamesFromText $cached)
        if ($fromCache.Count -gt 0) {
            Write-Host "    SDK package catalog reused from the installer cache ($($fromCache.Count) candidate(s))" -ForegroundColor DarkGray
            return $fromCache
        }
    }
    $output = @()
    $managerUsable = [bool]($SdkManager -and (Test-Path -LiteralPath $SdkManager -PathType Leaf))
    $cliUsable = [bool]($AndroidCli -and (Test-Path -LiteralPath $AndroidCli -PathType Leaf))
    if ($managerUsable) {
        Initialize-SdkManagerEnvironment -SdkRoot $SdkRoot
        $catalogResult = Invoke-ExternalCapture -Path $SdkManager -ArgumentList (Get-SdkManagerArguments -SdkRoot $SdkRoot -Arguments @('--list'))
        $output = @($catalogResult.Output | ForEach-Object { $_.ToString() })
        if ($catalogResult.ExitCode -ne 0) {
            Write-Warning "Could not read the SDK package catalog (sdkmanager exit code $($catalogResult.ExitCode)). Optional NDK/CMake packages may be skipped."
            return @()
        }
    } elseif ($cliUsable) {
        $catalogResult = Invoke-ExternalCapture -Path $AndroidCli -ArgumentList @("--sdk=$SdkRoot", 'sdk', 'list')
        $output = @($catalogResult.Output | ForEach-Object { $_.ToString() })
        if ($catalogResult.ExitCode -ne 0) {
            Write-Warning "Could not read the SDK package catalog (Android CLI exit code $($catalogResult.ExitCode)). Optional NDK/CMake packages may be skipped."
            return @()
        }
    } else {
        return @()
    }
    $text = $output -join "`n"
    $packages = @(Get-SdkPackageNamesFromText $text)
    # Caching a failed or empty listing would hide every optional package for the next six hours.
    if ($packages.Count -gt 0) { Write-InstallerCache -Name $cacheName -Content $text }
    return $packages
}

function Get-LatestSdkPackage {
    param([AllowEmptyCollection()][string[]]$Packages, [string]$Name, [string]$Major = '')
    $results = @()
    foreach ($package in $Packages) {
        if ($package -notmatch "^$([regex]::Escape($Name));(?<v>\d+(?:\.\d+)+)$") { continue }
        $versionText = $Matches['v']
        if ($Major -and $versionText -notmatch "^$([regex]::Escape($Major))\.") { continue }
        $version = [version]'0.0'
        if ([version]::TryParse($versionText, [ref]$version)) { $results += [pscustomobject]@{ Path = $package; Version = $version } }
    }
    if ($results.Count -eq 0) { return $null }
    return ($results | Sort-Object Version -Descending | Select-Object -First 1).Path
}

function Get-SdkPackageMarkerPath {
    param([string]$SdkRoot, [string]$Package)
    # The file that proves a package is usable. Markers, not folder names, are what keep a
    # half-extracted NDK from being treated as installed.
    if ($Package -imatch '^(?<name>build-tools|cmake|ndk);(?<version>.+)$') {
        $name = $Matches['name']
        $version = $Matches['version']
        if ($name -ieq 'ndk') { return (Join-Path $SdkRoot "ndk\$version\source.properties") }
        if ($name -ieq 'cmake') { return (Join-Path $SdkRoot "cmake\$version\bin\cmake.exe") }
        return (Join-Path $SdkRoot "build-tools\$version\aapt2.exe")
    }
    if ($Package -ieq 'platform-tools') { return (Join-Path $SdkRoot 'platform-tools\adb.exe') }
    if ($Package -imatch '^platforms;android-(?<api>.+)$') { return (Join-Path $SdkRoot "platforms\android-$($Matches['api'])\android.jar") }
    if ($Package -imatch '^cmdline-tools;latest$') { return (Join-Path $SdkRoot 'cmdline-tools\latest\bin\sdkmanager.bat') }
    if ($Package -imatch '^emulator$') { return (Join-Path $SdkRoot 'emulator\emulator.exe') }
    if ($Package -imatch '^system-images;(?<image>.+)$') {
        # system-images;android-36;google_apis;x86_64 maps onto the folder hierarchy under the SDK.
        $relative = 'system-images\' + ($Matches['image'] -replace ';', '\') + '\system.img'
        return (Join-Path $SdkRoot $relative)
    }
    return ''
}

function Test-SdkPackagePresent {
    param([string]$SdkRoot, [string]$Package)
    $marker = Get-SdkPackageMarkerPath -SdkRoot $SdkRoot -Package $Package
    if ([string]::IsNullOrWhiteSpace($marker)) { return $false }
    return (Test-Path -LiteralPath $marker -PathType Leaf)
}

function Install-SdkPackages {
    param(
        [AllowEmptyString()][string]$SdkManager,
        [AllowEmptyString()][string]$AndroidCli,
        [string]$SdkRoot,
        [string[]]$Packages,
        # Already-installed packages are skipped, so a fallback never re-downloads a 2 GB NDK.
        [switch]$SkipInstalled
    )
    # Installs run with the console attached so the tool's own progress and any late license prompt
    # stay visible and answerable.
    $wanted = @($Packages | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($SkipInstalled) {
        $pending = @()
        foreach ($package in $wanted) {
            if (Test-SdkPackagePresent -SdkRoot $SdkRoot -Package $package) {
                Write-Host "    Already installed, nothing to download: $package" -ForegroundColor DarkGray
                continue
            }
            $pending += $package
        }
        $wanted = @($pending)
    }
    if ($wanted.Count -eq 0) { return 0 }
    $cliUsable = [bool]($AndroidCli -and (Test-Path -LiteralPath $AndroidCli -PathType Leaf))
    $managerUsable = [bool]($SdkManager -and (Test-Path -LiteralPath $SdkManager -PathType Leaf))
    if (-not $managerUsable -and -not $cliUsable) {
        Write-Warning 'Neither sdkmanager.bat nor the Android CLI is available, so no SDK package can be installed.'
        return 1
    }
    # A half-finished copy of a package makes sdkmanager install it into "<name>-2" or fail, and a
    # stale scratch folder breaks the next download, so both are cleared first.
    Clear-SdkManagerScratch -SdkRoot $SdkRoot
    foreach ($package in $wanted) { $null = Remove-PartialSdkPackageFolder -SdkRoot $SdkRoot -Package $package }
    Initialize-SdkManagerEnvironment -SdkRoot $SdkRoot
    # Without a console an unattended prompt would hang forever. Piping answers is only allowed when
    # the user already accepted every license, so nothing new is agreed on their behalf.
    $answers = @()
    if ((-not (Test-InteractiveConsoleHost)) -and $script:AcceptAllLicensesGranted) { $answers = @(Get-SdkLicenseAnswers 'y' 8) }
    $lastCode = 1
    # sdkmanager comes first: its options, exit codes, and license prompts are documented and stable.
    # The Android CLI is only a fallback when sdkmanager is missing or could not finish the job.
    if ($managerUsable) {
        Write-Host "[*] Installing with sdkmanager: $($wanted -join ', ')" -ForegroundColor Yellow
        $managerArgs = @(Get-SdkManagerArguments -SdkRoot $SdkRoot -Arguments $wanted)
        $lastCode = Invoke-ExternalInteractive -Path $SdkManager -ArgumentList $managerArgs -Answers $answers
        $remaining = @($wanted | Where-Object { -not (Test-SdkPackagePresent -SdkRoot $SdkRoot -Package $_) })
        if ($remaining.Count -eq 0) {
            if ($lastCode -ne 0) { Write-Host "    sdkmanager returned $lastCode, but every requested package is present in $SdkRoot." -ForegroundColor Gray }
            return 0
        }
        if ($lastCode -eq 0) {
            # sdkmanager can exit 0 after printing "Failed to find package"; the files decide.
            Write-Host "[!] sdkmanager finished, but these packages are not on disk: $($remaining -join ', ')" -ForegroundColor Yellow
            $lastCode = 1
        }
        Write-SdkManagerFailureHint -SdkRoot $SdkRoot
        if (-not $cliUsable) { return $lastCode }
        Write-Host "[!] Retrying the missing packages with the Android CLI: $($remaining -join ', ')" -ForegroundColor Yellow
        $wanted = $remaining
    }
    $cliPackages = @($wanted | ForEach-Object { $_ -replace ';', '/' })
    Write-Host "[*] Installing with Android CLI: $($cliPackages -join ', ')" -ForegroundColor Yellow
    $cliArgs = @("--sdk=$SdkRoot", 'sdk', 'install') + $cliPackages
    $lastCode = Invoke-ExternalInteractive -Path $AndroidCli -ArgumentList $cliArgs -Answers $answers
    $remaining = @($wanted | Where-Object { -not (Test-SdkPackagePresent -SdkRoot $SdkRoot -Package $_) })
    if ($remaining.Count -eq 0) {
        if ($lastCode -ne 0) { Write-Host "    The Android CLI returned $lastCode, but every requested package is present in $SdkRoot." -ForegroundColor Gray }
        return 0
    }
    if ($lastCode -eq 0) { $lastCode = 1 }
    return $lastCode
}

function Write-SdkManagerFailureHint {
    # The usual reasons an sdkmanager install fails on Windows, so the user is not left guessing.
    param([string]$SdkRoot)
    Write-Host '    Common causes when sdkmanager fails:' -ForegroundColor Gray
    Write-Host '      - No internet, or a proxy: set ANDROID_SDK_INSTALLER_PROXY=http://host:port (or HTTPS_PROXY) and retry.' -ForegroundColor Gray
    Write-Host '      - JAVA_HOME pointing at an old JDK: the command-line tools need JDK 17 or newer.' -ForegroundColor Gray
    Write-Host "      - Antivirus locking files under $SdkRoot, or too little free disk space." -ForegroundColor Gray
    Write-Host '      - An unaccepted license: run the license step again and answer y.' -ForegroundColor Gray
}

function Get-LatestVersionFolder {
    param(
        [string]$Parent,
        # A version folder only counts when this file is inside it, so a half-extracted package is
        # never advertised as usable (the reason a failed NDK download used to poison ANDROID_NDK_HOME).
        [string]$RequiredFile = ''
    )
    if (-not (Test-Path -LiteralPath $Parent -PathType Container)) { return $null }
    $best = $null
    $bestVersion = $null
    foreach ($dir in (Get-ChildItem -LiteralPath $Parent -Directory -ErrorAction SilentlyContinue)) {
        $version = [version]'0.0'
        if (-not [version]::TryParse($dir.Name, [ref]$version)) { continue }
        if ($RequiredFile -and -not (Test-Path -LiteralPath (Join-Path $dir.FullName $RequiredFile) -PathType Leaf)) { continue }
        if ($null -eq $bestVersion -or $version -gt $bestVersion) { $best = $dir.FullName; $bestVersion = $version }
    }
    return $best
}

function Get-CmdlineToolsBuildMarkerPath {
    param([string]$SdkRoot)
    return (Join-Path $SdkRoot 'cmdline-tools\latest\.installer-build')
}

function Get-InstalledCmdlineToolsBuild {
    param([string]$SdkRoot)
    $path = Get-CmdlineToolsBuildMarkerPath $SdkRoot
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    try { return ([string](Get-Content -LiteralPath $path -Raw -ErrorAction Stop)).Trim() } catch { return '' }
}

function Set-InstalledCmdlineToolsBuild {
    param([string]$SdkRoot, [string]$Build)
    # The zip name carries the build number but no installed file does, so the installer records it.
    try { Set-Content -LiteralPath (Get-CmdlineToolsBuildMarkerPath $SdkRoot) -Value $Build -Encoding Ascii -Force -ErrorAction Stop } catch { }
}

function Get-BackupRoot {
    return (Get-InstallerStateRoot 'backups')
}

function Get-BackupFolders {
    param([string]$Prefix = '')
    $root = Get-BackupRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return @() }
    $filter = '*backup*'
    if ($Prefix) { $filter = "$Prefix.*" }
    return @(Get-ChildItem -LiteralPath $root -Directory -Filter $filter -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
}

function Remove-OldBackups {
    param([string]$Prefix = '', [int]$Keep = 3)
    # Backups used to pile up inside the SDK root, where tools also scan for packages. They now live
    # beside the installer state, and only the newest few are kept.
    $folders = @(Get-BackupFolders -Prefix $Prefix)
    if ($folders.Count -le $Keep) { return }
    foreach ($old in @($folders | Select-Object -Skip $Keep)) {
        try { Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction Stop; Write-Host "    Removed an old backup: $($old.Name)" -ForegroundColor Gray } catch { }
    }
}

function Move-LegacyCmdlineToolsBackups {
    param([string]$ToolsRoot)
    # Older installer runs left "latest.backup-<timestamp>" folders inside C:\Android\cmdline-tools.
    if (-not (Test-Path -LiteralPath $ToolsRoot -PathType Container)) { return 0 }
    $moved = 0
    $root = Get-BackupRoot
    foreach ($folder in (Get-ChildItem -LiteralPath $ToolsRoot -Directory -Filter 'latest.backup-*' -ErrorAction SilentlyContinue)) {
        $stamp = $folder.Name -replace '^latest\.backup-', ''
        $target = Join-Path $root ('cmdline-tools-latest.' + $stamp)
        try { Move-Item -LiteralPath $folder.FullName -Destination $target -ErrorAction Stop; $moved++ } catch { }
    }
    if ($moved -gt 0) { Write-Host "    Moved $moved old command-line tools backup(s) out of $ToolsRoot into $(Get-BackupRoot)" -ForegroundColor Gray }
    return $moved
}

function Get-CmdlineToolsDownloadUrl {
    param([Parameter(Mandatory = $true)][string]$Build)
    # Google's archive name is "commandlinetools-win-<build>_latest.zip": a hyphen before the build,
    # an underscore before "latest". Putting an underscore in place of that hyphen produces a
    # plausible-looking address that only ever answers 404, so the URL is built in this one place
    # (matching the pattern the download page scrape looks for) and its shape is pinned by a test.
    return "https://dl.google.com/android/repository/commandlinetools-win-$($Build.Trim())_latest.zip"
}

function Get-LatestCmdlineToolsInfo {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    # Last known build, used only if the Android developer page cannot be read.
    $fallbackBuild = '15859902'
    $build = ''
    $source = 'Android developer download page'
    if ($env:ANDROID_SDK_INSTALLER_CMDLINE_TOOLS_BUILD -match '^\d+$') {
        $build = $env:ANDROID_SDK_INSTALLER_CMDLINE_TOOLS_BUILD
        $source = 'ANDROID_SDK_INSTALLER_CMDLINE_TOOLS_BUILD'
    } else {
        $cachedText = Read-InstallerCache -Name 'cmdline-tools-build.txt' -MaxAgeHours 168
        $cached = ''
        if ($cachedText) { $cached = ([string]$cachedText).Trim() }
        if ($cached -match '^\d+$') { $build = $cached; $source = 'installer cache' }
    }
    if ([string]::IsNullOrWhiteSpace($build)) {
        Write-Host '[*] Looking up the latest Google command-line tools version...' -ForegroundColor Yellow
        try {
            $page = Invoke-WebRequest -UseBasicParsing -Uri 'https://developer.android.com/studio' -Headers @{ 'User-Agent' = 'Android-SDK-Installer' }
            $hits = @([regex]::Matches([string]$page.Content, 'commandlinetools-win-(\d+)_latest\.zip'))
            $numbers = @($hits | ForEach-Object { [long]$_.Groups[1].Value } | Sort-Object -Descending)
            if ($numbers.Count -gt 0) { $build = [string]$numbers[0] }
            Write-InstallerCache -Name 'cmdline-tools-build.txt' -Content $build
        } catch {
            Write-Warning "Could not read the Android developer download page: $($_.Exception.Message)"
        }
    } else {
        Write-Host "    Latest command-line tools build reused from the $source." -ForegroundColor DarkGray
    }
    if ([string]::IsNullOrWhiteSpace($build)) {
        Write-Warning "Using the fallback command-line tools build $fallbackBuild."
        $build = $fallbackBuild
    }
    Write-Host "[*] Latest command-line tools build: $build" -ForegroundColor Yellow
    return [pscustomobject]@{ Build = $build; Url = (Get-CmdlineToolsDownloadUrl -Build $build) }
}

# ---------------------------------------------------------------------------
# Android Emulator, system images, and virtual devices
# The core install never downloads them: option 4 and the full setup do, on request.
# ---------------------------------------------------------------------------

function Get-EmulatorAbi {
    # Google publishes every system image for one host ABI, so the ABI follows the CPU that runs
    # the emulator. Windows on ARM uses arm64-v8a; everything else uses x86_64.
    param([string]$Architecture = '')
    if ([string]::IsNullOrWhiteSpace($Architecture)) {
        # PROCESSOR_ARCHITECTURE describes the process, not always the machine: a 32-bit process
        # on 64-bit Windows moves the real value to PROCESSOR_ARCHITEW6432, and an x64 PowerShell
        # emulated on Windows on ARM still reports AMD64. PROCESSOR_IDENTIFIER names the CPU
        # ("ARMv8 ..."), so all three are consulted.
        $Architecture = "$env:PROCESSOR_ARCHITECTURE $env:PROCESSOR_ARCHITEW6432 $env:PROCESSOR_IDENTIFIER"
    }
    if ($Architecture -match '(?i)arm') { return 'arm64-v8a' }
    return 'x86_64'
}

function Get-DefaultSystemImage {
    param([int]$Api = 0, [string]$Abi = '')
    if ($Api -le 0) { $Api = $script:ApiLevel }
    if ([string]::IsNullOrWhiteSpace($Abi)) { $Abi = Get-EmulatorAbi }
    return "system-images;android-$Api;google_apis;$Abi"
}

function Test-SystemImagePackage {
    param([string]$Package)
    if ([string]::IsNullOrWhiteSpace($Package)) { return $false }
    return ($Package -match '^system-images;android-\d+;[A-Za-z0-9_.\-]+;[A-Za-z0-9_.\-]+$')
}

function ConvertTo-AvdName {
    # AVD names become file names under %USERPROFILE%\.android\avd, so only [A-Za-z0-9._-] survives.
    param([string]$Name = '', [int]$Api = 0)
    $clean = ([string]$Name).Trim()
    $clean = $clean -replace '[^A-Za-z0-9._-]', '_'
    $clean = $clean -replace '_+', '_'
    $clean = $clean.Trim('_', '.', '-')
    if ([string]::IsNullOrWhiteSpace($clean)) {
        if ($Api -gt 0) { return "Pixel_Api$Api" }
        return 'Pixel_Emulator'
    }
    return $clean
}

function Get-AvdRoot {
    # AVDs belong to the signed-in user. An elevated session started with another administrator's
    # credentials must not create the device in that administrator's profile instead.
    param([string]$ProfilePath = '')
    if ([string]::IsNullOrWhiteSpace($ProfilePath)) {
        $ProfilePath = Get-OriginalUserProfilePath
        if ([string]::IsNullOrWhiteSpace($ProfilePath)) { $ProfilePath = $env:USERPROFILE }
    }
    if ([string]::IsNullOrWhiteSpace($ProfilePath)) { return '' }
    return (Join-Path $ProfilePath '.android\avd')
}

function Get-AvdNames {
    param([string]$AvdRoot = '')
    if ([string]::IsNullOrWhiteSpace($AvdRoot)) { $AvdRoot = Get-AvdRoot }
    if ([string]::IsNullOrWhiteSpace($AvdRoot) -or -not (Test-Path -LiteralPath $AvdRoot -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $AvdRoot -Filter '*.ini' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName } | Sort-Object)
}

function Get-SystemImageFolders {
    # Installed system images as sdkmanager package ids, proven by their system.img. A folder that
    # exists without the image stays unlisted, so a half-finished download is never advertised.
    param([Parameter(Mandatory = $true)][string]$SdkRoot)
    $root = Join-Path $SdkRoot 'system-images'
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return @() }
    $found = @()
    foreach ($apiDir in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
        foreach ($tagDir in (Get-ChildItem -LiteralPath $apiDir.FullName -Directory -ErrorAction SilentlyContinue)) {
            foreach ($abiDir in (Get-ChildItem -LiteralPath $tagDir.FullName -Directory -ErrorAction SilentlyContinue)) {
                if (-not (Test-Path -LiteralPath (Join-Path $abiDir.FullName 'system.img') -PathType Leaf)) { continue }
                $found += ('system-images;' + $apiDir.Name + ';' + $tagDir.Name + ';' + $abiDir.Name)
            }
        }
    }
    return @($found | Sort-Object -Unique)
}

function Get-SdkPackageManagerPaths {
    # One place decides which Android package managers are usable, so no step guesses on its own.
    param([Parameter(Mandatory = $true)][string]$SdkRoot)
    $bin = Join-Path $SdkRoot 'cmdline-tools\latest\bin'
    $sdkManager = Join-Path $bin 'sdkmanager.bat'
    $androidCli = Join-Path $bin 'android.exe'
    $avdManager = Join-Path $bin 'avdmanager.bat'
    $emulator = Join-Path $SdkRoot 'emulator\emulator.exe'
    return [pscustomobject]@{
        Bin        = $bin
        SdkManager = $(if (Test-Path -LiteralPath $sdkManager -PathType Leaf) { $sdkManager } else { '' })
        AndroidCli = $(if (Test-Path -LiteralPath $androidCli -PathType Leaf) { $androidCli } else { '' })
        AvdManager = $(if (Test-Path -LiteralPath $avdManager -PathType Leaf) { $avdManager } else { '' })
        Emulator   = $(if (Test-Path -LiteralPath $emulator -PathType Leaf) { $emulator } else { '' })
    }
}

function Request-SdkLicenseConsent {
    # Option 1, option 4, and the full setup share this prompt, so licenses are always accepted by
    # one explicit decision and never as a side effect of asking for a package.
    param(
        [AllowEmptyString()][string]$SdkManager = '',
        [AllowEmptyString()][string]$AndroidCli = '',
        [Parameter(Mandatory = $true)][string]$SdkRoot,
        [string]$Purpose = 'the Android SDK packages',
        # The full setup already asked in step 1; a second identical prompt adds nothing.
        [switch]$ReuseGranted
    )
    if ($ReuseGranted -and $script:AcceptAllLicensesGranted -and
        (Test-Path -LiteralPath (Join-Path $SdkRoot 'licenses\android-sdk-license') -PathType Leaf)) {
        return $true
    }
    $licenseHint = Get-SdkPackageManagerHint -SdkManager $SdkManager -AndroidCli $AndroidCli -SdkRoot $SdkRoot -Arguments '--licenses'
    Write-Host ''
    Write-Host '[*] Android SDK packages can only be downloaded after their licenses are accepted.' -ForegroundColor Yellow
    Write-Host "    This step needs the licenses for: $Purpose" -ForegroundColor Gray
    $choice = ''
    if (Test-InteractiveConsoleHost) {
        $choice = Read-InstallerInput -Prompt 'Accept every Android SDK license now? (Y = accept all, N = answer each prompt yourself)' -Default 'Y' -Choices 'Y|N'
    } elseif ($env:ANDROID_SDK_INSTALLER_ACCEPT_LICENSES -imatch '^(y|yes|true|1)$') {
        $choice = 'Y'
        Write-Host '[*] ANDROID_SDK_INSTALLER_ACCEPT_LICENSES is set, so every license prompt is answered Y for this unattended run.' -ForegroundColor Yellow
    } else {
        throw 'No console is attached, so the license prompts cannot be answered. Start the installer from Run.bat, or set ANDROID_SDK_INSTALLER_ACCEPT_LICENSES=Y for an unattended run.'
    }
    $mode = 'Auto'
    if ($choice -imatch '^N') { $mode = 'Review' }
    # Installs may only auto-answer a late prompt when the user already agreed to accept all.
    $script:AcceptAllLicensesGranted = ($mode -eq 'Auto')
    $accepted = Accept-SdkLicenses -SdkManager $SdkManager -AndroidCli $AndroidCli -SdkRoot $SdkRoot -Mode $mode
    if (-not $accepted) {
        throw "The Android SDK licenses were not accepted, so nothing was installed. Run $licenseHint, enter Y at each prompt, then try again."
    }
    return $true
}

function New-AndroidAvd {
    param(
        [Parameter(Mandatory = $true)][string]$SystemImage,
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$AvdManager = ''
    )
    if ([string]::IsNullOrWhiteSpace($AvdManager) -or -not (Test-Path -LiteralPath $AvdManager -PathType Leaf)) {
        throw 'avdmanager.bat was not found under cmdline-tools\latest\bin, so a virtual device cannot be created.'
    }
    $avdRoot = Get-AvdRoot
    if ([string]::IsNullOrWhiteSpace($avdRoot)) { throw 'The signed-in user profile could not be located, so an AVD cannot be created.' }
    $androidHome = Split-Path -Parent $avdRoot
    New-Item -ItemType Directory -Path $androidHome -Force | Out-Null

    if (@(Get-AvdNames -AvdRoot $avdRoot) -contains $Name) {
        Write-Host "    The virtual device $Name already exists and is recreated with the requested image." -ForegroundColor Gray
    }

    # avdmanager reads these variables. Pointing them at the signed-in user's profile keeps the AVD
    # visible to the user even when this session runs elevated for a different administrator.
    Initialize-SdkManagerEnvironment -SdkRoot $script:SdkRoot
    $savedUserHome = $env:ANDROID_USER_HOME
    $savedAvdHome = $env:ANDROID_AVD_HOME
    $savedSdkHome = $env:ANDROID_SDK_HOME
    $env:ANDROID_USER_HOME = $androidHome
    $env:ANDROID_AVD_HOME = $avdRoot
    # Older command-line tools read the deprecated ANDROID_SDK_HOME (the folder that contains
    # .android) instead of ANDROID_USER_HOME.
    $env:ANDROID_SDK_HOME = (Split-Path -Parent $androidHome)
    try {
        # A Pixel device profile gives the AVD a realistic screen, camera, and RAM default. Older
        # command-line tools may not list one, in which case avdmanager's own default is used.
        $deviceId = ''
        $deviceResult = Invoke-ExternalCapture -Path $AvdManager -ArgumentList @('list', 'device', '-c')
        foreach ($candidate in @($deviceResult.Output | ForEach-Object { $_.ToString().Trim() })) {
            if ($candidate -match '^pixel_(\d+|tablet|c)$') { $deviceId = $candidate; break }
            if (-not $deviceId -and ($candidate -match '^pixel')) { $deviceId = $candidate }
        }
        $avdArgs = @('create', 'avd', '-n', $Name, '-k', $SystemImage, '--force')
        if ($deviceId) { $avdArgs += @('-d', $deviceId) }
        # "Do you wish to create a custom hardware profile? [no]" must be answered, or an
        # unattended run would wait for input forever.
        $answers = @('no', 'no', 'no')
        if (Test-InteractiveConsoleHost) {
            $code = Invoke-ExternalInteractive -Path $AvdManager -ArgumentList $avdArgs -Answers $answers
        } else {
            $code = (Invoke-ExternalCapture -Path $AvdManager -ArgumentList $avdArgs -Answers $answers).ExitCode
        }
        if ($code -ne 0) { throw "avdmanager could not create $Name (exit code $code)." }
    } finally {
        $env:ANDROID_USER_HOME = $savedUserHome
        $env:ANDROID_AVD_HOME = $savedAvdHome
        $env:ANDROID_SDK_HOME = $savedSdkHome
    }

    $ini = Join-Path $avdRoot "$Name.ini"
    $folder = Join-Path $avdRoot "$Name.avd"
    if (-not (Test-Path -LiteralPath $ini -PathType Leaf) -or -not (Test-Path -LiteralPath $folder -PathType Container)) {
        throw "avdmanager finished, but the AVD files for $Name were not created under $avdRoot."
    }
    Grant-OriginalUserModifyAccess $avdRoot
    return [pscustomobject]@{ Name = $Name; Ini = $ini; Folder = $folder; AvdRoot = $avdRoot }
}

function Install-Emulator {
    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host '          Android Emulator + Virtual Device               ' -ForegroundColor Cyan
    Write-Host '=========================================================' -ForegroundColor Cyan

    $null = Resolve-AndroidSdkRoot -Quiet
    $sdkRoot = $script:SdkRoot
    Write-Host "[*] Android SDK root: $sdkRoot" -ForegroundColor Cyan
    $paths = Get-SdkPackageManagerPaths -SdkRoot $sdkRoot
    if (-not $paths.SdkManager -and -not $paths.AndroidCli) {
        throw 'The Android command-line tools are not installed yet. Install them with option 1, then choose this option again.'
    }
    # sdkmanager and avdmanager are Java programs.
    Ensure-Jdk

    $image = [string]$script:SystemImageOverride
    if ([string]::IsNullOrWhiteSpace($image)) { $image = Get-DefaultSystemImage -Api $script:ApiLevel }
    $image = $image.Trim().Trim([char]'"')
    if (-not (Test-SystemImagePackage $image)) {
        throw "The system image package id is not valid: $image. Use the system-images;<android-api>;<tag>;<abi> form, for example system-images;android-$script:ApiLevel;google_apis;x86_64."
    }
    $avdName = ConvertTo-AvdName -Name $script:AvdNameOverride -Api $script:ApiLevel
    $skipAvd = Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_NO_AVD

    Write-Host ''
    Write-Host "[*] Emulator:      $sdkRoot\emulator" -ForegroundColor Yellow
    Write-Host "[*] System image:  $image" -ForegroundColor Yellow
    if ($skipAvd) { Write-Host '[*] Virtual device: skipped (ANDROID_SDK_INSTALLER_NO_AVD is set)' -ForegroundColor Yellow }
    else { Write-Host "[*] Virtual device: $avdName" -ForegroundColor Yellow }
    Write-Host '    The Emulator needs hardware virtualization (Hyper-V/WHPX or AEHD) to run fast.' -ForegroundColor Gray

    Assert-DiskSpace -Path $sdkRoot -RequiredBytes 4GB -Label 'the Android Emulator and its system image'
    $null = Request-SdkLicenseConsent -SdkManager $paths.SdkManager -AndroidCli $paths.AndroidCli -SdkRoot $sdkRoot -Purpose "the Emulator and $image" -ReuseGranted

    Write-Host ''
    Write-Host '[Step 1/3] Installing the Emulator and the system image' -ForegroundColor Cyan
    $packages = @('platform-tools', 'emulator', $image)
    $code = Install-SdkPackages $paths.SdkManager $paths.AndroidCli $sdkRoot $packages -SkipInstalled
    if ($code -ne 0) {
        $installHint = Get-SdkPackageManagerHint -SdkManager $paths.SdkManager -AndroidCli $paths.AndroidCli -SdkRoot $sdkRoot
        throw "The Emulator installation failed (exit code $code). Check the network connection and retry with: $installHint install `"emulator`" `"$image`""
    }

    Write-Host ''
    Write-Host '[Step 2/3] Verifying the installed files' -ForegroundColor Cyan
    $paths = Get-SdkPackageManagerPaths -SdkRoot $sdkRoot
    $missing = @($packages | Where-Object { -not (Test-SdkPackagePresent -SdkRoot $sdkRoot -Package $_) })
    if ($missing.Count -gt 0) { throw "The Emulator step finished, but these packages are missing or incomplete on disk: $($missing -join ', ')." }
    if (-not $paths.Emulator) { throw "emulator.exe was not found under $sdkRoot\emulator after the install." }

    # PATH is a decision, not a side effect. The core installer never adds the Emulator; this
    # option asks, and an unattended run follows ANDROID_SDK_INSTALLER_EMULATOR_PATH.
    $emulatorBin = Join-Path $sdkRoot 'emulator'
    $addToPath = $false
    if ($env:ANDROID_SDK_INSTALLER_EMULATOR_PATH -imatch '^(y|yes|true|1)$') { $addToPath = $true }
    elseif ($env:ANDROID_SDK_INSTALLER_EMULATOR_PATH -imatch '^(n|no|false|0)$') { $addToPath = $false }
    elseif (Test-InteractiveConsoleHost) {
        $answer = Read-InstallerInput -Prompt "Add $emulatorBin to Machine PATH so 'emulator' works in any terminal? (Y/N)" -Default 'Y' -Choices 'Y|N'
        $addToPath = ($answer -match '^(?i)y')
    }
    if ($addToPath) {
        Add-PathEntry $emulatorBin 'Machine'
        Broadcast-EnvironmentChange
        Write-Host "[+] $emulatorBin added to Machine PATH." -ForegroundColor Green
    } else {
        Write-Host "[*] $emulatorBin was left out of PATH. Run the emulator with its full path." -ForegroundColor Gray
    }

    Write-Host ''
    Write-Host '[Step 3/3] Creating the virtual device' -ForegroundColor Cyan
    $avd = $null
    if ($skipAvd) {
        Write-Host '    Skipped; ANDROID_SDK_INSTALLER_NO_AVD is set.' -ForegroundColor Gray
    } else {
        $avd = New-AndroidAvd -SystemImage $image -Name $avdName -AvdManager $paths.AvdManager
        Write-Host "[+] Virtual device ready: $($avd.Name)" -ForegroundColor Green
    }

    # A missing accelerator is a warning, not a failure: the Emulator still installs, and the user
    # can enable WHPX/AEHD or run on a slower software-rendered device.
    $accelOutput = @()
    $accelCode = 0
    try {
        $accel = Invoke-ExternalCapture -Path $paths.Emulator -ArgumentList @('-accel-check')
        $accelCode = $accel.ExitCode
        $accelOutput = @($accel.Output | ForEach-Object { $_.ToString() } | Where-Object { $_.Trim() })
    } catch { $accelCode = 1 }
    if ($accelCode -ne 0) {
        Write-Host ''
        Write-Warning 'Hardware acceleration for the Emulator is not available yet. Enable Windows Hypervisor Platform (WHPX) or install AEHD, then restart Windows.'
        foreach ($line in ($accelOutput | Select-Object -First 4)) { Write-Host "    $line" -ForegroundColor DarkGray }
    }

    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host 'ANDROID EMULATOR INSTALLATION VERIFIED' -ForegroundColor Green
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host "Emulator: $($paths.Emulator)"
    Write-Host "System image: $image"
    if ($avd) {
        Write-Host "Virtual device: $($avd.Name)"
        Write-Host "    $($avd.Folder)"
        $launch = 'emulator'
        if (-not $addToPath) { $launch = "`"$($paths.Emulator)`"" }
        Write-Host "Start it with: $launch -avd $($avd.Name)" -ForegroundColor Yellow
    } else {
        Write-Host 'No virtual device was created; create one later in Android Studio or with avdmanager.' -ForegroundColor Gray
    }
    if ($accelCode -ne 0) { Write-Host 'Hardware acceleration still needs to be enabled before the device boots quickly.' -ForegroundColor Yellow }
    Write-Host 'Open a new terminal before using the emulator command.' -ForegroundColor Yellow
}

function Install-AndroidSdk {
    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host '        Java SDK + Android SDK Installation               ' -ForegroundColor Cyan
    Write-Host '=========================================================' -ForegroundColor Cyan

    # An ANDROID_HOME that already points at a working SDK must be respected, not replaced.
    $null = Resolve-AndroidSdkRoot
    Write-Host ''
    Write-Host "[*] Android SDK root: $script:SdkRoot   (Android API $script:ApiLevel)" -ForegroundColor Cyan

    Write-Host ''
    Write-Host "[Step 1/4] Java SDK: Eclipse Temurin JDK $script:JdkMinMajor" -ForegroundColor Cyan
    # Automatically install Temurin JDK 17 when no JDK inside the supported range is present.
    Ensure-Jdk -AutoInstall

    Write-Host ''
    Write-Host '[Step 2/4] Android command-line tools (latest Google release)' -ForegroundColor Cyan
    $tools = Get-LatestCmdlineToolsInfo
    $toolsRoot = Join-Path $script:SdkRoot 'cmdline-tools'
    $latest = Join-Path $toolsRoot 'latest'
    $work = ''
    $backup = ''
    $toolsSkipped = $false
    try {
        $installedBuild = Get-InstalledCmdlineToolsBuild $script:SdkRoot
        if ($installedBuild -and ($installedBuild -eq $tools.Build) -and (Test-CmdlineToolsDirectory $latest)) {
            # Nothing about the previous run needs repeating: same build, usable tools folder.
            $toolsSkipped = $true
            Write-Host "[+] Command-line tools build $installedBuild is already installed; the download, staging, and backup are skipped." -ForegroundColor Green
        } else {
            $work = Join-Path $env:TEMP ('AndroidSdkInstaller-' + [guid]::NewGuid().ToString('N'))
            $zip = Join-Path $work 'commandlinetools.zip'
            $extract = Join-Path $work 'extract'
            $stage = Join-Path $work 'latest-staged'
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            Assert-DiskSpace -Path $env:TEMP -RequiredBytes 1GB -Label 'the command-line tools download and extraction'
            Assert-DiskSpace -Path $script:SdkRoot -RequiredBytes 500MB -Label 'the command-line tools installation'
            if ((Split-Path -Qualifier $env:TEMP) -ine (Split-Path -Qualifier $script:SdkRoot)) {
                Write-Host "[!] TEMP is on $(Split-Path -Qualifier $env:TEMP) and the SDK on $(Split-Path -Qualifier $script:SdkRoot): the download needs room on both." -ForegroundColor Yellow
            }
            Write-Host '[*] Downloading Android command-line tools...' -ForegroundColor Yellow
            Download-File $tools.Url $zip 'Android command-line tools'
            if ((Get-Item -LiteralPath $zip).Length -lt 1048576) { throw 'The command-line tools download is too small to be a valid archive.' }
            New-Item -ItemType Directory -Path $extract -Force | Out-Null
            Write-Host '[*] Extracting Android command-line tools...' -ForegroundColor Yellow
            Expand-ArchiveWithProgress -LiteralPath $zip -DestinationPath $extract -Label 'Android command-line tools'
            $toolsSource = Find-ExtractedAndroidTools $extract
            if (-not $toolsSource) { throw 'The downloaded ZIP does not contain a cmdline-tools folder with sdkmanager.bat or android.exe.' }

            New-Item -ItemType Directory -Path $stage -Force | Out-Null
            Write-Host '[*] Staging the extracted command-line tools...' -ForegroundColor Yellow
            Copy-TreeWithProgress -Source $toolsSource -Destination $stage -Label 'Android command-line tools'
            if (-not (Test-CmdlineToolsDirectory $stage)) { throw 'The downloaded folder does not contain usable Android command-line tools.' }

            New-Item -ItemType Directory -Path $toolsRoot -Force | Out-Null
            $null = Move-LegacyCmdlineToolsBackups $toolsRoot
            if (Test-Path -LiteralPath $latest -PathType Container) {
                # Backups belong outside the SDK root, or the package managers keep scanning them.
                $backup = Join-Path (Get-BackupRoot) ('cmdline-tools-latest.' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
                Write-Host "[*] Preserving old command-line tools at $backup" -ForegroundColor Yellow
                Move-Item -LiteralPath $latest -Destination $backup
            }
            try { Move-Item -LiteralPath $stage -Destination $latest }
            catch {
                if ($backup -and (Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $latest)) { Move-Item -LiteralPath $backup -Destination $latest -ErrorAction SilentlyContinue }
                throw
            }
            Set-InstalledCmdlineToolsBuild -SdkRoot $script:SdkRoot -Build $tools.Build
            Remove-OldBackups -Prefix 'cmdline-tools-latest' -Keep 3
        }

        New-Item -ItemType Directory -Path $script:SdkRoot -Force | Out-Null
        Grant-OriginalUserModifyAccess $script:SdkRoot
        Set-AndroidEnvironment

        Write-Host ''
        Write-Host '[Step 3/4] Android SDK packages' -ForegroundColor Cyan
        $alreadyThere = @(Get-InstalledSdkPackagesOnDisk $script:SdkRoot)
        if ($alreadyThere.Count -gt 0) {
            Write-Host "    Recorded in this SDK already: $($alreadyThere -join ', ')" -ForegroundColor DarkGray
        }
        $bin = Join-Path $latest 'bin'
        $sdkManager = Join-Path $bin 'sdkmanager.bat'
        $androidCli = Join-Path $bin 'android.exe'
        if (-not (Test-Path -LiteralPath $sdkManager -PathType Leaf)) { $sdkManager = '' }
        if (-not (Test-Path -LiteralPath $androidCli -PathType Leaf)) { $androidCli = '' }
        if (-not $sdkManager -and -not $androidCli) { throw 'No usable SDK package manager was found after extraction.' }
        $licenseHint = Get-SdkPackageManagerHint -SdkManager $sdkManager -AndroidCli $androidCli -SdkRoot $script:SdkRoot -Arguments '--licenses'
        $installHint = Get-SdkPackageManagerHint -SdkManager $sdkManager -AndroidCli $androidCli -SdkRoot $script:SdkRoot

        $null = Request-SdkLicenseConsent -SdkManager $sdkManager -AndroidCli $androidCli -SdkRoot $script:SdkRoot -Purpose "Android Platform $script:ApiLevel, Build Tools, NDK, and CMake"

        $available = @(Get-AvailableSdkPackages -SdkManager $sdkManager -AndroidCli $androidCli -SdkRoot $script:SdkRoot)
        $buildTools = Get-LatestSdkPackage $available 'build-tools' "$script:ApiLevel"
        if (-not $buildTools) { $buildTools = Get-LatestSdkPackage $available 'build-tools' }
        # A guessed version must never sink an otherwise good install: when it is the only reason the
        # core install failed, the core packages are retried without it and the file check reports it.
        $buildToolsGuessed = $false
        $buildToolsFromGuess = $false
        if (-not $buildTools) {
            $buildTools = "build-tools;$script:ApiLevel.0.0"
            $buildToolsGuessed = $true
            $buildToolsFromGuess = $true
            Write-Host "[!] The package catalog was not readable, so $buildTools is tried directly." -ForegroundColor Yellow
        }
        $corePackages = @('platform-tools', "platforms;android-$script:ApiLevel", $buildTools)
        $coreCode = Install-SdkPackages $sdkManager $androidCli $script:SdkRoot $corePackages -SkipInstalled
        if (($coreCode -ne 0) -and $sdkManager -and -not (Test-SdkLicensesAccepted -SdkManager $sdkManager -SdkRoot $script:SdkRoot)) {
            # A declined license surfaces as a failed install, so offer the prompts once more.
            Write-Host '[!] Some licenses are still unaccepted. Enter Y at each prompt, then the install runs again.' -ForegroundColor Yellow
            if (Accept-SdkLicenses -SdkManager $sdkManager -AndroidCli $androidCli -SdkRoot $script:SdkRoot -Mode 'Review') {
                $coreCode = Install-SdkPackages $sdkManager $androidCli $script:SdkRoot $corePackages -SkipInstalled
            }
        }
        if (($coreCode -ne 0) -and $buildToolsGuessed) {
            Write-Host "[!] $buildTools could not be resolved from the catalog, so the core packages are installed without it." -ForegroundColor Yellow
            $corePackages = @('platform-tools', "platforms;android-$script:ApiLevel")
            $coreCode = Install-SdkPackages $sdkManager $androidCli $script:SdkRoot $corePackages -SkipInstalled
            $buildToolsGuessed = $false
        }
        if ($coreCode -ne 0) { throw "Core SDK installation failed (exit code $coreCode). Check network access and the license prompts: $licenseHint" }
        # platform-tools did not exist during the Step 2 call above, so its PATH entry was skipped.
        # Persist PATH now that the core packages are installed, so a later verification failure
        # cannot leave platform-tools (adb) missing from Machine PATH. Step 4 repeats this (idempotent).
        Set-AndroidEnvironment
        # Recorded packages are cached on disk by another step, so drop that entry now that the core
        # packages landed; the in-memory list below is still the remote catalog read above.
        Clear-SdkCatalogCache $script:SdkRoot

        $native = @()
        # CMake 4 removed the pre-3.5 compatibility mode that most Android NDK projects still declare,
        # so the AGP-era 3.x release is preferred even when a newer one is in the catalog.
        $cmake = Get-LatestSdkPackage $available 'cmake' "$script:CMakePreferredMajor"
        if (-not $cmake) { $cmake = Get-LatestSdkPackage $available 'cmake' }
        if ($cmake) { $native += $cmake }
        $ndk = Get-LatestSdkPackage $available 'ndk'
        if ($ndk) { $native += $ndk }
        $nativeWanted = @($native)
        $nativeCode = 0
        if ($native.Count -gt 0) {
            Assert-DiskSpace -Path $script:SdkRoot -RequiredBytes 4GB -Label 'the NDK and CMake installation'
            $nativeCode = Install-SdkPackages $sdkManager $androidCli $script:SdkRoot $native -SkipInstalled
        } else {
            Write-Host '[!] The package catalog offered no NDK/CMake versions; projects with native code may need them later.' -ForegroundColor Yellow
        }

        Write-Host ''
        Write-Host '[Step 4/4] Setting environment variables and PATH entries' -ForegroundColor Cyan
        Set-AndroidEnvironment
        Broadcast-EnvironmentChange

        # Every claim below is checked on disk: reporting success for files that were never written is
        # the failure mode that left this installer saying "VERIFIED" after a failed NDK download.
        $coreWanted = @('platform-tools', "platforms;android-$script:ApiLevel", $buildTools)
        $coreMissing = @($coreWanted | Where-Object { -not (Test-SdkPackagePresent -SdkRoot $script:SdkRoot -Package $_) })
        if ($buildToolsFromGuess) {
            # A Build Tools version guessed without a readable catalog must not sink an otherwise good
            # install, so it is reported with the optional packages instead of failing the whole run.
            $guessedMissing = @($coreMissing | Where-Object { $_ -ieq $buildTools })
            if ($guessedMissing.Count -gt 0) {
                $coreMissing = @($coreMissing | Where-Object { $_ -ine $buildTools })
                $nativeWanted = @($nativeWanted) + $guessedMissing
                Write-Host "[!] $buildTools is not available either, so Build Tools were left for you to pick." -ForegroundColor Yellow
            }
        }
        if ($coreMissing.Count -gt 0) {
            $quoted = '"' + ($coreMissing -join '" "') + '"'
            throw "SDK verification failed. Missing or incomplete: $($coreMissing -join ', '). Repair with: $installHint install $quoted"
        }
        $nativeOk = @($nativeWanted | Where-Object { Test-SdkPackagePresent -SdkRoot $script:SdkRoot -Package $_ })
        $nativeMissing = @($nativeWanted | Where-Object { -not (Test-SdkPackagePresent -SdkRoot $script:SdkRoot -Package $_) })
        $partialFolders = @(Get-PartialSdkPackageFolders -SdkRoot $script:SdkRoot)

        Write-Host ''
        Write-Host '=========================================================' -ForegroundColor Cyan
        if ($nativeMissing.Count -eq 0) {
            Write-Host 'JAVA + ANDROID SDK INSTALLATION VERIFIED' -ForegroundColor Green
        } else {
            Write-Host 'ANDROID SDK INSTALLATION PARTIAL - CORE OK, NATIVE PACKAGES MISSING' -ForegroundColor Yellow
        }
        Write-Host '=========================================================' -ForegroundColor Cyan
        Write-Host "JAVA_HOME: $([Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine'))"
        Write-Host "SDK root: $script:SdkRoot"
        Write-Host "Command-line tools build: $($tools.Build)$(if ($toolsSkipped) { ' (reused, not re-downloaded)' })"
        if ($buildToolsFromGuess) {
            Write-Host "Verified: Temurin JDK $script:JdkMinMajor, platform-tools, and Android API $script:ApiLevel (Build Tools were not resolved from the catalog)."
        } else {
            Write-Host "Verified: Temurin JDK $script:JdkMinMajor, platform-tools, Android API $script:ApiLevel, and $buildTools."
        }
        if ($nativeOk.Count -gt 0) { Write-Host "Verified NDK/CMake: $($nativeOk -join ', ')" -ForegroundColor Green }
        if ($nativeMissing.Count -gt 0) {
            $quoted = '"' + ($nativeMissing -join '" "') + '"'
            Write-Host "Not installed (exit code $nativeCode): $($nativeMissing -join ', ')" -ForegroundColor Yellow
            Write-Host "    Retry with: $installHint install $quoted" -ForegroundColor Yellow
            Write-Host '    A project without native code builds fine without these two packages.' -ForegroundColor Gray
        }
        if ($nativeWanted.Count -eq 0) { Write-Host 'NDK/CMake: not offered by the package catalog, so nothing was attempted.' -ForegroundColor Gray }
        if ($partialFolders.Count -gt 0) {
            Write-Host "Incomplete package folders were ignored, not advertised: $($partialFolders -join ', ')" -ForegroundColor Yellow
            Write-Host '    The next run of this option removes them before reinstalling those packages.' -ForegroundColor Gray
        }
        if ($backup) { Write-Host "Previous command-line tools backup: $backup" -ForegroundColor Gray }
        Write-Host 'JAVA_HOME, ANDROID_HOME, ANDROID_SDK_ROOT, and Machine PATH have been configured.' -ForegroundColor Green
        Write-Host 'Open a new terminal before building.' -ForegroundColor Yellow
    } finally {
        if ($work -and (Test-Path -LiteralPath $work -PathType Container)) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Install-Flutter {
    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host ("            Flutter Installation ($script:FlutterRoot)").PadRight(57) -ForegroundColor Cyan
    Write-Host '=========================================================' -ForegroundColor Cyan
    Ensure-Jdk
    $git = Ensure-GitForWindows
    $source = Read-FlutterSource -OfferDownload
    if ($null -eq $source) { Write-Host 'Cancelled.' -ForegroundColor Yellow; return }

    $work = Join-Path $env:TEMP ('FlutterInstaller-' + [guid]::NewGuid().ToString('N'))
    $zip = Join-Path $work 'flutter.zip'
    $extract = Join-Path $work 'extract'
    $stage = Join-Path $work 'flutter-staged'
    $backup = ''
    Assert-DiskSpace -Path $script:FlutterRoot -RequiredBytes 4GB -Label 'the Flutter SDK installation'
    if ($source.Kind -ne 'Folder') { Assert-DiskSpace -Path $env:TEMP -RequiredBytes 4GB -Label 'the Flutter download and extraction' }
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        if ($source.Kind -eq 'Url') {
            Write-Host '[*] Downloading Flutter to a temporary folder...' -ForegroundColor Yellow
            $expectedSha = ''
            if ($source.PSObject.Properties['Sha256']) { $expectedSha = [string]$source.Sha256 }
            $expectedBytes = [double]0
            if ($source.PSObject.Properties['Size'] -and ($source.Size -gt 0)) { $expectedBytes = [double]$source.Size }
            Download-File $source.Path $zip 'Flutter SDK' -ExpectedSha256 $expectedSha -ExpectedBytes $expectedBytes
        } elseif ($source.Kind -eq 'Zip') {
            Write-Host '[*] Copying the ZIP to a temporary folder. The source file will not be deleted.' -ForegroundColor Yellow
            Copy-FileWithProgress -Source $source.Path -Destination $zip -Label $source.Name
        } else { $flutterSource = $source.Path }

        if ($source.Kind -ne 'Folder') {
            if ((Get-Item -LiteralPath $zip).Length -lt 1048576) { throw 'The selected file is too small to be a Flutter SDK ZIP.' }
            New-Item -ItemType Directory -Path $extract -Force | Out-Null
            Write-Host '[*] Extracting Flutter. The progress bar shows the size, speed, and time left...' -ForegroundColor Yellow
            Expand-ArchiveWithProgress -LiteralPath $zip -DestinationPath $extract -Label 'Flutter SDK'
            $folders = @(Get-FlutterFolders $extract)
            if ($folders.Count -eq 0) { throw 'The ZIP does not contain a Flutter SDK with bin\flutter.bat.' }
            $flutterSource = $folders[0]
        }
        if (-not (Test-Path -LiteralPath (Join-Path $flutterSource 'bin\flutter.bat') -PathType Leaf)) { throw 'The selected folder does not contain bin\flutter.bat.' }

        if ($source.Kind -eq 'Folder') {
            New-Item -ItemType Directory -Path $stage -Force | Out-Null
            Write-Host '[*] Staging the selected Flutter folder...' -ForegroundColor Yellow
            Copy-TreeWithProgress -Source $flutterSource -Destination $stage -Label 'Flutter SDK'
        } else { Move-Item -LiteralPath $flutterSource -Destination $stage }
        if (-not (Test-Path -LiteralPath (Join-Path $stage 'bin\flutter.bat') -PathType Leaf)) { throw 'Flutter staging verification failed.' }

        if (Test-Path -LiteralPath $script:FlutterRoot -PathType Container) {
            $backup = "$($script:FlutterRoot).backup-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff')"
            Write-Host "[*] Preserving the previous Flutter SDK at $backup" -ForegroundColor Yellow
            Move-Item -LiteralPath $script:FlutterRoot -Destination $backup
        }
        try { Move-Item -LiteralPath $stage -Destination $script:FlutterRoot }
        catch {
            if ($backup -and (Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $script:FlutterRoot)) { Move-Item -LiteralPath $backup -Destination $script:FlutterRoot -ErrorAction SilentlyContinue }
            throw
        }

        Grant-OriginalUserModifyAccess $script:FlutterRoot
        Add-GitSafeDirectory $git $script:FlutterRoot
        [Environment]::SetEnvironmentVariable('FLUTTER_ROOT', $script:FlutterRoot, 'Machine')
        Set-OriginalUserEnvironmentVariable -Name 'FLUTTER_ROOT' -Value $script:FlutterRoot
        $env:FLUTTER_ROOT = $script:FlutterRoot
        $flutterBin = Join-Path $script:FlutterRoot 'bin'
        Add-PathEntry $flutterBin 'Machine'
        try { Add-PathEntry $flutterBin 'User' } catch { }
        Broadcast-EnvironmentChange
        $flutterBat = Join-Path $flutterBin 'flutter.bat'
        $null = Resolve-AndroidSdkRoot -Quiet
        $sdkPlatform = Join-Path $script:SdkRoot "platforms\android-$script:ApiLevel\android.jar"

        if (Test-Path -LiteralPath $sdkPlatform -PathType Leaf) {
            Set-AndroidEnvironment
            Write-Host '[*] Connecting Flutter to C:\Android...' -ForegroundColor Yellow
            $configCode = Invoke-ExternalInteractive -Path $flutterBat -ArgumentList @('config', '--android-sdk', $script:SdkRoot)
            if ($configCode -ne 0) { Write-Warning "Flutter could not save the SDK path (exit code $configCode); ANDROID_HOME is still set." }
            # Flutter re-asks "Accept? (y/N)" for every license. Answering on the user's behalf is only
            # allowed when the licenses are already recorded (option 1 asked first) or the unattended
            # opt-in is set - otherwise the prompts are shown, or the step is skipped with a warning.
            $licensesRecorded = Test-Path -LiteralPath (Join-Path $script:SdkRoot 'licenses\android-sdk-license') -PathType Leaf
            $acceptForUser = ($env:ANDROID_SDK_INSTALLER_ACCEPT_LICENSES -imatch '^(y|yes|true|1)$')
            $flutterAnswers = @()
            if ($licensesRecorded -or $acceptForUser) { $flutterAnswers = @(Get-SdkLicenseAnswers 'y') }
            if ((-not $licensesRecorded) -and (-not $acceptForUser) -and (-not (Test-InteractiveConsoleHost))) {
                Write-Warning "Android SDK licenses are not recorded under $script:SdkRoot and no console is attached, so Flutter was not asked to accept them. Run option 1 first, or set ANDROID_SDK_INSTALLER_ACCEPT_LICENSES=Y."
            } else {
                Write-Host '[*] Confirming the Android SDK licenses through Flutter...' -ForegroundColor Yellow
                $licenseCode = Invoke-ExternalInteractive -Path $flutterBat -ArgumentList @('doctor', '--android-licenses') -Answers $flutterAnswers
                if ($licenseCode -ne 0) { Write-Warning "Flutter's license check returned $licenseCode. Review its output and the SDK license files." }
            }
        } else {
            Write-Warning "Android Platform $script:ApiLevel was not found in $script:SdkRoot. Run Android SDK Installation first to build Android apps with Flutter."
        }

        Add-PathEntry $flutterBin 'Machine'
        try { Add-PathEntry $flutterBin 'User' } catch { }
        Refresh-ProcessPath
        Broadcast-EnvironmentChange
        # The first flutter run downloads the Dart SDK and the engine artifacts into bin\cache.
        Assert-DiskSpace -Path $script:FlutterRoot -RequiredBytes 2GB -Label 'the Flutter tool, Dart SDK, and engine artifacts'
        Write-Host '[*] Verifying Flutter installation...' -ForegroundColor Yellow
        $versionCode = Invoke-ExternalInteractive -Path $flutterBat -ArgumentList @('--version')
        if ($versionCode -ne 0) { throw "flutter --version failed (exit code $versionCode). Files remain in $script:FlutterRoot for troubleshooting." }
        if (Test-Path -LiteralPath $sdkPlatform -PathType Leaf) {
            Write-Host '[*] Running flutter doctor -v...' -ForegroundColor Yellow
            $doctorCode = Invoke-ExternalInteractive -Path $flutterBat -ArgumentList @('doctor', '-v')
            if ($doctorCode -ne 0) { Write-Warning "flutter doctor reported unresolved checks (exit code $doctorCode); Flutter itself passed the version check." }
        }
        Write-Host ''
        Write-Host '=========================================================' -ForegroundColor Cyan
        Write-Host 'FLUTTER INSTALLATION VERIFIED' -ForegroundColor Green
        Write-Host '=========================================================' -ForegroundColor Cyan
        Write-Host "Flutter root: $script:FlutterRoot"
        Write-Host 'FLUTTER_ROOT and Machine PATH have been configured.' -ForegroundColor Green
        if ($backup) { Write-Host "Previous Flutter backup: $backup" -ForegroundColor Gray }
        Write-Host 'Open a new terminal before using Flutter.' -ForegroundColor Yellow
    } finally {
        if (Test-Path -LiteralPath $work -PathType Container) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Get-CheckEnvironmentVariable {
    param([Parameter(Mandatory = $true)][string]$Name)
    return [pscustomobject]@{
        Process = [Environment]::GetEnvironmentVariable($Name, 'Process')
        Machine = [Environment]::GetEnvironmentVariable($Name, 'Machine')
        User = [Environment]::GetEnvironmentVariable($Name, 'User')
    }
}

function Write-EnvironmentCheckResult {
    param([ValidateSet('OK', 'WARN', 'MISSING')][string]$Status, [string]$Message)
    $color = if ($Status -eq 'OK') { 'Green' } elseif ($Status -eq 'WARN') { 'Yellow' } else { 'Red' }
    Write-Host "[$Status] $Message" -ForegroundColor $color
}

function Get-EffectiveScopePathEntries {
    param([ValidateSet('Machine', 'User', 'Process')][string]$Scope)
    if ($Scope -eq 'Process') {
        $procVal = [Environment]::GetEnvironmentVariable('Path', 'Process')
        if ([string]::IsNullOrWhiteSpace($procVal)) { return @() }
        $procEntries = @()
        foreach ($piece in ($procVal -split ';')) {
            $clean = $piece.Trim().Trim([char]'"')
            if (-not [string]::IsNullOrWhiteSpace($clean)) { $procEntries += $clean }
        }
        return @($procEntries)
    }
    $rawInfo = Get-RawPathVariable -Scope $Scope
    $rawVal = [string]$rawInfo.Value
    if ([string]::IsNullOrWhiteSpace($rawVal)) { return @() }
    $entries = @()
    foreach ($piece in ($rawVal -split ';')) {
        $clean = $piece.Trim().Trim([char]'"')
        if ([string]::IsNullOrWhiteSpace($clean)) { continue }
        # Windows only expands %VAR% placeholders when the registry value kind is REG_EXPAND_SZ.
        if ([bool]$rawInfo.Expandable) {
            $entries += [Environment]::ExpandEnvironmentVariables($clean)
        } else {
            $entries += $clean
        }
    }
    return @($entries)
}

function Get-PathEntryScopes {
    param([string]$Entry)
    if ([string]::IsNullOrWhiteSpace($Entry)) { return @() }
    $expected = Normalize-PathEntry ([Environment]::ExpandEnvironmentVariables($Entry.Trim().Trim([char]'"')))
    $foundScopes = @()
    foreach ($scope in @('Machine', 'User', 'Process')) {
        foreach ($resolvedEntry in @(Get-EffectiveScopePathEntries -Scope $scope)) {
            if ((Normalize-PathEntry $resolvedEntry) -ieq $expected) {
                $foundScopes += $scope
                break
            }
        }
    }
    return @($foundScopes)
}

function Write-EnvironmentPathEntryCheck {
    param([string]$Entry, [string]$Label)
    if ([string]::IsNullOrWhiteSpace($Entry)) {
        Write-EnvironmentCheckResult 'MISSING' "$Label cannot be checked because its directory is unknown."
        return
    }
    $scopes = @(Get-PathEntryScopes $Entry)
    if ($scopes -contains 'Machine' -or $scopes -contains 'User') {
        Write-EnvironmentCheckResult 'OK' "$Label is present in $($scopes -join ', ') PATH."
    } elseif ($scopes -contains 'Process') {
        Write-EnvironmentCheckResult 'WARN' "$Label is present only in this process PATH; it may not persist in a new terminal."
    } else {
        Write-EnvironmentCheckResult 'MISSING' "$Label is not present in Machine, User, or Process PATH: $Entry"
    }
}

function Find-EnvironmentPathExecutable {
    param([string[]]$Names)
    foreach ($scope in @('Process', 'Machine', 'User')) {
        foreach ($directory in @(Get-EffectiveScopePathEntries -Scope $scope)) {
            if ($directory -match '(?i)\\WindowsApps(?:\\|$)' -or -not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
            foreach ($name in $Names) {
                $candidate = Join-Path $directory $name
                if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                    $pathScopes = @(Get-PathEntryScopes $directory)
                    $scopeText = $pathScopes -join ', '
                    if ([string]::IsNullOrWhiteSpace($scopeText)) { $scopeText = $scope }
                    return [pscustomobject]@{ Path = $candidate; Scope = $scopeText; Directory = $directory; Name = $name }
                }
            }
        }
    }
    return $null
}

function Get-EffectiveCheckValue {
    param([Parameter(Mandatory = $true)]$Values)
    if (-not [string]::IsNullOrWhiteSpace($Values.Process)) { return $Values.Process }
    if (-not [string]::IsNullOrWhiteSpace($Values.Machine)) { return $Values.Machine }
    if (-not [string]::IsNullOrWhiteSpace($Values.User)) { return $Values.User }
    return ''
}

function Write-EnvironmentVariableCheck {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)]$Values)
    if (-not [string]::IsNullOrWhiteSpace($Values.Machine)) {
        Write-EnvironmentCheckResult 'OK' "$Name is set at Machine scope: $($Values.Machine)"
    } elseif (-not [string]::IsNullOrWhiteSpace($Values.User)) {
        Write-EnvironmentCheckResult 'WARN' "$Name is set at User scope only: $($Values.User)"
    } elseif (-not [string]::IsNullOrWhiteSpace($Values.Process)) {
        Write-EnvironmentCheckResult 'WARN' "$Name is set in the current process only: $($Values.Process)"
    } else {
        Write-EnvironmentCheckResult 'MISSING' "$Name is not set."
    }
}

function Test-JavaPathConfigured {
    $values = Get-CheckEnvironmentVariable 'JAVA_HOME'
    $effectiveHome = Get-EffectiveCheckValue $values
    if ([string]::IsNullOrWhiteSpace($effectiveHome)) { return $false }
    $cleanHome = Normalize-PathEntry ($effectiveHome.Trim().Trim([char]'"'))
    if ([string]::IsNullOrWhiteSpace($cleanHome)) { return $false }
    $javaBin = Join-Path $cleanHome 'bin'
    if (-not (Test-Path -LiteralPath (Join-Path $javaBin 'java.exe') -PathType Leaf)) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $javaBin 'javac.exe') -PathType Leaf)) { return $false }
    $scopes = @(Get-PathEntryScopes $javaBin)
    if (-not (($scopes -contains 'Machine') -or ($scopes -contains 'User'))) { return $false }
    $javaCmd = Find-EnvironmentPathExecutable @('java.exe')
    return ($null -ne $javaCmd)
}

function Repair-JavaEnvironmentIfNeeded {
    try {
        $jdk = Get-JdkInfo
        if (-not $jdk.Ready) { return $false }
        if (Test-JavaPathConfigured) { return $false }
        Set-JavaEnvironment -JavaHome $jdk.JavaHome
        return $true
    } catch {
        return $false
    }
}

function Repair-InstalledToolEnvironment {
    $repaired = @()
    $jdk = Get-JdkInfo
    if ($jdk.Ready -and (-not (Test-JavaPathConfigured))) {
        Set-JavaEnvironment -JavaHome $jdk.JavaHome
        $repaired += "JAVA_HOME & JAVA_HOME\bin ($($jdk.JavaHome))"
    }

    $androidCheck = Get-EffectiveCheckValue (Get-CheckEnvironmentVariable 'ANDROID_HOME')
    if ([string]::IsNullOrWhiteSpace($androidCheck)) { $androidCheck = $script:SdkRoot }
    if (Test-AndroidSdkRoot $androidCheck) {
        $platformScopes = @(Get-PathEntryScopes (Join-Path $androidCheck 'platform-tools'))
        $androidHomeMachine = [Environment]::GetEnvironmentVariable('ANDROID_HOME', 'Machine')
        if ([string]::IsNullOrWhiteSpace($androidHomeMachine) -or (-not ($platformScopes -contains 'Machine'))) {
            Set-AndroidEnvironment
            $repaired += "ANDROID_HOME & Android SDK PATH ($script:SdkRoot)"
        }
    }

    $flutterCheck = Get-EffectiveCheckValue (Get-CheckEnvironmentVariable 'FLUTTER_ROOT')
    if ([string]::IsNullOrWhiteSpace($flutterCheck)) { $flutterCheck = $script:FlutterRoot }
    $flutterBinDir = Join-Path $flutterCheck 'bin'
    if (Test-Path -LiteralPath (Join-Path $flutterBinDir 'flutter.bat') -PathType Leaf) {
        $flutterScopes = @(Get-PathEntryScopes $flutterBinDir)
        $flutterHomeMachine = [Environment]::GetEnvironmentVariable('FLUTTER_ROOT', 'Machine')
        if ([string]::IsNullOrWhiteSpace($flutterHomeMachine) -or (-not ($flutterScopes -contains 'Machine'))) {
            [Environment]::SetEnvironmentVariable('FLUTTER_ROOT', $flutterCheck, 'Machine')
            Set-OriginalUserEnvironmentVariable -Name 'FLUTTER_ROOT' -Value $flutterCheck
            $env:FLUTTER_ROOT = $flutterCheck
            Add-PathEntry $flutterBinDir 'Machine'
            try { Add-PathEntry $flutterBinDir 'User' } catch { }
            $repaired += "FLUTTER_ROOT & Flutter PATH ($flutterCheck)"
        }
    }

    if ($repaired.Count -gt 0) {
        Refresh-ProcessPath
        Broadcast-EnvironmentChange
    }
    return @($repaired)
}

function Show-EnvironmentPathStatus {
    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host '         Environment Variables and PATH Check            ' -ForegroundColor Cyan
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host 'This check inspects Machine, User, and Process environment settings without downloading or installing tools.' -ForegroundColor Gray

    foreach ($regScope in @('Machine', 'User')) {
        $rawPathInfo = Get-RawPathVariable -Scope $regScope
        if ((-not [string]::IsNullOrWhiteSpace($rawPathInfo.Value)) -and (-not [bool]$rawPathInfo.Expandable)) {
            Write-EnvironmentCheckResult 'WARN' "$regScope PATH is stored as REG_SZ instead of REG_EXPAND_SZ, so %VAR% entries such as %JAVA_HOME%\bin are not expanded by Windows."
        }
    }

    Write-Host ''
    Write-Host '--- Java / JDK ---' -ForegroundColor Yellow
    $javaHomeValues = Get-CheckEnvironmentVariable 'JAVA_HOME'
    Write-EnvironmentVariableCheck 'JAVA_HOME' $javaHomeValues
    $javaHome = Get-EffectiveCheckValue $javaHomeValues
    $javaCommand = Find-EnvironmentPathExecutable @('java.exe')
    $javacCommand = Find-EnvironmentPathExecutable @('javac.exe')
    if ($javaHome) {
        $javaBin = Join-Path $javaHome 'bin'
        $javaFile = Join-Path $javaBin 'java.exe'
        $javacFile = Join-Path $javaBin 'javac.exe'
        if ((Test-Path -LiteralPath $javaFile -PathType Leaf) -and (Test-Path -LiteralPath $javacFile -PathType Leaf)) {
            Write-EnvironmentCheckResult 'OK' 'JAVA_HOME points to a JDK containing java.exe and javac.exe.'
        } else {
            Write-EnvironmentCheckResult 'MISSING' "JAVA_HOME does not contain both bin\java.exe and bin\javac.exe: $javaHome"
        }
        Write-EnvironmentPathEntryCheck $javaBin 'JAVA_HOME\bin'
    } else {
        $installedJdk = Get-JdkInfo
        if ($installedJdk.Ready) {
            Write-EnvironmentCheckResult 'WARN' "JDK $($installedJdk.Major) is already installed at $($installedJdk.JavaHome), but JAVA_HOME is not set."
        } elseif ($javaCommand) {
            Write-EnvironmentCheckResult 'WARN' "java.exe is on $($javaCommand.Scope) PATH, but JAVA_HOME is not set."
        }
    }
    if ($javaCommand) { Write-EnvironmentCheckResult 'OK' "java.exe is available from PATH: $($javaCommand.Path)" }
    else { Write-EnvironmentCheckResult 'MISSING' 'java.exe was not found in Machine, User, or Process PATH.' }
    if ($javacCommand) { Write-EnvironmentCheckResult 'OK' "javac.exe is available from PATH: $($javacCommand.Path)" }
    else { Write-EnvironmentCheckResult 'MISSING' 'javac.exe was not found in Machine, User, or Process PATH.' }

    Write-Host ''
    Write-Host '--- Git for Windows ---' -ForegroundColor Yellow
    $gitCommand = Find-EnvironmentPathExecutable @('git.exe')
    $gitFolder = ''
    if ($gitCommand) {
        $gitFolder = Split-Path -Parent $gitCommand.Path
        Write-EnvironmentCheckResult 'OK' "git.exe is available from $($gitCommand.Scope) PATH: $($gitCommand.Path)"
    } else {
        # Git may be installed with a PATH entry that this shell has not picked up yet, so look in
        # the default install folders before reporting it missing.
        $gitCandidates = @((Join-Path $env:ProgramFiles 'Git\cmd\git.exe'), (Join-Path $env:ProgramFiles 'Git\bin\git.exe'))
        if (${env:ProgramFiles(x86)}) { $gitCandidates += (Join-Path ${env:ProgramFiles(x86)} 'Git\cmd\git.exe') }
        $gitInstalled = @($gitCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
        if ($gitInstalled) {
            $gitFolder = Split-Path -Parent $gitInstalled
            Write-EnvironmentCheckResult 'WARN' "Git for Windows is installed at $gitInstalled, but its folder is not on PATH yet. Open a new terminal."
        } else {
            Write-EnvironmentCheckResult 'WARN' 'Git for Windows was not found. Flutter needs it; option 2 installs it when you accept the prompt.'
        }
    }
    if ($gitFolder) { Write-EnvironmentPathEntryCheck $gitFolder 'the Git folder' }

    Write-Host ''
    Write-Host '--- Python ---' -ForegroundColor Yellow
    $pythonCommand = Find-EnvironmentPathExecutable @('python.exe', 'python3.exe')
    if ($pythonCommand) {
        Write-EnvironmentCheckResult 'OK' "Python is available from $($pythonCommand.Scope) PATH: $($pythonCommand.Path)"
    } else {
        $pythonLauncher = Find-EnvironmentPathExecutable @('py.exe')
        if ($pythonLauncher) {
            Write-EnvironmentCheckResult 'WARN' "The Python launcher is on PATH ($($pythonLauncher.Path)), but python.exe/python3.exe is not."
        } else {
            Write-EnvironmentCheckResult 'MISSING' 'python.exe/python3.exe was not found in Machine, User, or Process PATH. Python is not installed by this installer.'
        }
    }

    Write-Host ''
    Write-Host '--- Android SDK ---' -ForegroundColor Yellow
    $androidHomeValues = Get-CheckEnvironmentVariable 'ANDROID_HOME'
    $androidSdkRootValues = Get-CheckEnvironmentVariable 'ANDROID_SDK_ROOT'
    Write-EnvironmentVariableCheck 'ANDROID_HOME' $androidHomeValues
    Write-EnvironmentVariableCheck 'ANDROID_SDK_ROOT' $androidSdkRootValues
    $androidRoot = Get-EffectiveCheckValue $androidHomeValues
    if ([string]::IsNullOrWhiteSpace($androidRoot)) { $androidRoot = Get-EffectiveCheckValue $androidSdkRootValues }
    if ([string]::IsNullOrWhiteSpace($androidRoot)) { $androidRoot = $script:SdkRoot }
    if (Test-Path -LiteralPath $androidRoot -PathType Container) {
        Write-EnvironmentCheckResult 'OK' "Android SDK directory exists: $androidRoot"
    } else {
        Write-EnvironmentCheckResult 'MISSING' "Android SDK directory does not exist: $androidRoot"
    }
    $platformTools = Join-Path $androidRoot 'platform-tools'
    $adb = Join-Path $platformTools 'adb.exe'
    if (Test-Path -LiteralPath $adb -PathType Leaf) { Write-EnvironmentCheckResult 'OK' "Android platform-tools found: $adb" }
    else { Write-EnvironmentCheckResult 'MISSING' "adb.exe was not found: $adb" }
    Write-EnvironmentPathEntryCheck $platformTools 'Android platform-tools'
    $cmdlineBin = Join-Path $androidRoot 'cmdline-tools\latest\bin'
    $sdkManager = Join-Path $cmdlineBin 'sdkmanager.bat'
    $androidCli = Join-Path $cmdlineBin 'android.exe'
    if ((Test-Path -LiteralPath $sdkManager -PathType Leaf) -or (Test-Path -LiteralPath $androidCli -PathType Leaf)) {
        Write-EnvironmentCheckResult 'OK' 'Android command-line package manager is installed.'
    } else {
        Write-EnvironmentCheckResult 'MISSING' "sdkmanager.bat or android.exe was not found under $cmdlineBin"
    }
    Write-EnvironmentPathEntryCheck $cmdlineBin 'Android command-line tools'
    $managerHint = Get-SdkPackageManagerHint -SdkManager $sdkManager -AndroidCli $androidCli -SdkRoot $androidRoot
    $sdkLicenses = Join-Path $androidRoot 'licenses'
    if (Test-Path -LiteralPath (Join-Path $sdkLicenses 'android-sdk-license') -PathType Leaf) {
        $licenseCount = @(Get-ChildItem -LiteralPath $sdkLicenses -File -ErrorAction SilentlyContinue).Count
        Write-EnvironmentCheckResult 'OK' "Accepted SDK licenses are recorded under $sdkLicenses ($licenseCount file(s))"
    } else {
        Write-EnvironmentCheckResult 'MISSING' "No accepted SDK licenses were found under $sdkLicenses. Run: $managerHint --licenses"
    }

    # The packages themselves, because an environment that looks configured can still be missing the
    # Build Tools or a half-extracted NDK that Gradle will refuse to use.
    $buildToolsFolder = Get-LatestVersionFolder (Join-Path $androidRoot 'build-tools') 'aapt2.exe'
    $ndkFolder = Get-LatestVersionFolder (Join-Path $androidRoot 'ndk') 'source.properties'
    $cmakeFolder = Get-LatestVersionFolder (Join-Path $androidRoot 'cmake') 'bin\cmake.exe'
    $buildToolsPackage = ''
    if ($buildToolsFolder) { $buildToolsPackage = 'build-tools;' + (Split-Path -Leaf $buildToolsFolder) }
    $ndkPackage = ''
    if ($ndkFolder) { $ndkPackage = 'ndk;' + (Split-Path -Leaf $ndkFolder) }
    $cmakePackage = ''
    if ($cmakeFolder) { $cmakePackage = 'cmake;' + (Split-Path -Leaf $cmakeFolder) }
    $components = @(
        [pscustomobject]@{ Package = 'platform-tools'; Label = 'Android platform-tools (adb)'; Required = $true },
        [pscustomobject]@{ Package = "platforms;android-$script:ApiLevel"; Label = "Android Platform $script:ApiLevel"; Required = $true },
        [pscustomobject]@{ Package = $buildToolsPackage; Label = 'Android Build Tools'; Required = $true },
        [pscustomobject]@{ Package = $ndkPackage; Label = 'NDK (only needed for C/C++ code)'; Required = $false },
        [pscustomobject]@{ Package = $cmakePackage; Label = 'CMake (only needed for C/C++ code)'; Required = $false }
    )
    foreach ($component in $components) {
        $label = $component.Label
        if ([string]::IsNullOrWhiteSpace($component.Package)) {
            $suffix = ''
            if (-not $component.Required) { $suffix = ' is not installed, which is fine for projects without native code.' }
            else { $suffix = " is not installed. Repair with: $managerHint install" }
            Write-EnvironmentCheckResult $(if ($component.Required) { 'MISSING' } else { 'WARN' }) "$label$suffix"
            continue
        }
        if (Test-SdkPackagePresent -SdkRoot $androidRoot -Package $component.Package) {
            Write-EnvironmentCheckResult 'OK' "$label is installed: $($component.Package)"
        } else {
            Write-EnvironmentCheckResult 'MISSING' "$label is incomplete: $($component.Package) has no usable files on disk. Reinstall it with: $managerHint install `"$($component.Package)`""
        }
    }
    $partialFolders = @(Get-PartialSdkPackageFolders -SdkRoot $androidRoot)
    if ($partialFolders.Count -gt 0) {
        Write-EnvironmentCheckResult 'MISSING' "Incomplete package folder(s) are present: $($partialFolders -join ', '). Delete them before reinstalling those packages, or they may be treated as installed."
    }
    $ndkHomeValue = Get-EffectiveCheckValue (Get-CheckEnvironmentVariable 'ANDROID_NDK_HOME')
    if ($ndkHomeValue -and -not $ndkFolder) {
        Write-EnvironmentCheckResult 'WARN' "ANDROID_NDK_HOME points at $ndkHomeValue, but no complete NDK is installed there. Run option 1 to refresh the environment."
    } elseif ($ndkFolder -and [string]::IsNullOrWhiteSpace($ndkHomeValue)) {
        Write-EnvironmentCheckResult 'WARN' "An NDK is installed at $ndkFolder, but ANDROID_NDK_HOME is not set. Run option 1 to refresh the environment."
    }

    # The Emulator and its images are optional, so they are reported honestly instead of making a
    # missing PATH entry look like a broken installation.
    $emulatorRoot = Join-Path $androidRoot 'emulator'
    $emulatorExe = Join-Path $emulatorRoot 'emulator.exe'
    if (Test-Path -LiteralPath $emulatorExe -PathType Leaf) {
        Write-EnvironmentCheckResult 'OK' "The Android Emulator is installed: $emulatorExe"
        $emulatorScopes = @(Get-PathEntryScopes $emulatorRoot)
        if ($emulatorScopes.Count -gt 0) {
            Write-Host "[INFO] The Emulator folder appears in $($emulatorScopes -join ', ') PATH, so the 'emulator' command works in a new terminal." -ForegroundColor Gray
        } else {
            Write-Host "[INFO] The Emulator is installed but its folder is not on PATH. Android Studio and Flutter reach it through ANDROID_HOME; run option 4 again to add it, or use the full path." -ForegroundColor Gray
        }
    } else {
        $emulatorInstall = "$managerHint install `"emulator`" `"$(Get-DefaultSystemImage -Api $script:ApiLevel)`""
        Write-EnvironmentCheckResult 'WARN' "The Android Emulator is not installed. Run option 4 to add it, or install it manually with: $emulatorInstall"
    }
    $systemImages = @(Get-SystemImageFolders -SdkRoot $androidRoot)
    if ($systemImages.Count -gt 0) {
        Write-EnvironmentCheckResult 'OK' "Emulator system image(s) installed: $($systemImages -join ', ')"
    } elseif (Test-Path -LiteralPath $emulatorExe -PathType Leaf) {
        Write-EnvironmentCheckResult 'WARN' 'The Emulator is installed without a system image, so no virtual device can boot. Run option 4 to add one.'
    }
    $avdNames = @(Get-AvdNames)
    if ($avdNames.Count -gt 0) {
        Write-EnvironmentCheckResult 'OK' "Virtual device(s) available: $($avdNames -join ', ')"
    } elseif (Test-Path -LiteralPath $emulatorExe -PathType Leaf) {
        Write-EnvironmentCheckResult 'WARN' 'No virtual device (AVD) exists yet. Run option 4, or create one in Android Studio.'
    }

    Write-Host ''
    Write-Host '--- Flutter ---' -ForegroundColor Yellow
    $flutterRootValues = Get-CheckEnvironmentVariable 'FLUTTER_ROOT'
    Write-EnvironmentVariableCheck 'FLUTTER_ROOT' $flutterRootValues
    $flutterRoot = Get-EffectiveCheckValue $flutterRootValues
    if ([string]::IsNullOrWhiteSpace($flutterRoot)) { $flutterRoot = $script:FlutterRoot }
    $flutterBin = Join-Path $flutterRoot 'bin'
    $flutterBat = Join-Path $flutterBin 'flutter.bat'
    if (Test-Path -LiteralPath $flutterBat -PathType Leaf) {
        Write-EnvironmentCheckResult 'OK' "Flutter SDK found: $flutterBat"
    } else {
        Write-EnvironmentCheckResult 'MISSING' "flutter.bat was not found: $flutterBat"
    }
    Write-EnvironmentPathEntryCheck $flutterBin 'Flutter bin'
    $flutterCommand = Find-EnvironmentPathExecutable @('flutter.bat', 'flutter.exe')
    if ($flutterCommand) { Write-EnvironmentCheckResult 'OK' "Flutter command is available from PATH: $($flutterCommand.Path)" }
    else { Write-EnvironmentCheckResult 'MISSING' 'Flutter command was not found in Machine, User, or Process PATH.' }

    Write-Host ''
    $repairCandidates = @()
    $detectedJdk = Get-JdkInfo
    if ($detectedJdk.Ready -and (-not (Test-JavaPathConfigured))) {
        $repairCandidates += "Java $($detectedJdk.Major) ($($detectedJdk.JavaHome))"
    }
    if ((Test-AndroidSdkRoot $androidRoot) -and ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('ANDROID_HOME', 'Machine')) -or (-not (@(Get-PathEntryScopes $platformTools) -contains 'Machine')))) {
        $repairCandidates += "Android SDK ($androidRoot)"
    }
    if ((Test-Path -LiteralPath $flutterBat -PathType Leaf) -and ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('FLUTTER_ROOT', 'Machine')) -or (-not (@(Get-PathEntryScopes $flutterBin) -contains 'Machine')))) {
        $repairCandidates += "Flutter SDK ($flutterRoot)"
    }
    if ($repairCandidates.Count -gt 0) {
        Write-Host "[!] Missing environment variables or PATH entries were detected for already-installed tools: $($repairCandidates -join ', ')" -ForegroundColor Yellow
        $shouldRepair = $false
        if (-not [string]::IsNullOrWhiteSpace($env:ANDROID_SDK_INSTALLER_REPAIR_ENV)) {
            $shouldRepair = Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_REPAIR_ENV
        } elseif (Test-InteractiveConsoleHost) {
            $shouldRepair = (Read-InstallerInput -Prompt 'Repair missing environment variables and PATH entries now? (Y/N)' -Default 'Y' -Choices 'Y|N') -match '(?i)^y'
        }
        if ($shouldRepair) {
            $fixedItems = @(Repair-InstalledToolEnvironment)
            foreach ($fixed in $fixedItems) {
                Write-EnvironmentCheckResult 'OK' "Repaired environment and PATH for $fixed"
            }
        }
    }
    Write-Host 'Machine and User PATH changes may require a newly opened terminal.' -ForegroundColor Gray
}

function Get-SetupStatus {
    # Read-only snapshot for the menu. It deliberately does not call Resolve-AndroidSdkRoot: that
    # would answer option 1's "reuse the SDK that is already configured?" question in advance.
    param([switch]$IncludeAvd)
    $parts = @()
    $jdk = Get-JdkInfo
    if ($jdk.Ready) {
        if (Test-JavaPathConfigured) {
            $parts += [pscustomobject]@{ Text = "Java $($jdk.Major) OK"; Color = 'Green' }
        } else {
            $parts += [pscustomobject]@{ Text = "Java $($jdk.Major) (PATH missing)"; Color = 'Yellow' }
        }
    }
    elseif ($jdk.NewerMajor -gt 0) { $parts += [pscustomobject]@{ Text = "Java $($jdk.NewerMajor) only"; Color = 'Yellow' } }
    else { $parts += [pscustomobject]@{ Text = 'Java missing'; Color = 'Red' } }

    $sdkRoot = [Environment]::GetEnvironmentVariable('ANDROID_HOME', 'Machine')
    if ([string]::IsNullOrWhiteSpace($sdkRoot)) { $sdkRoot = [Environment]::GetEnvironmentVariable('ANDROID_HOME', 'User') }
    if ([string]::IsNullOrWhiteSpace($sdkRoot)) { $sdkRoot = $script:SdkRoot }
    $adb = Join-Path $sdkRoot 'platform-tools\adb.exe'
    $platform = Join-Path $sdkRoot "platforms\android-$script:ApiLevel\android.jar"
    if (Test-Path -LiteralPath $platform -PathType Leaf) { $parts += [pscustomobject]@{ Text = "SDK $script:ApiLevel OK"; Color = 'Green' } }
    elseif (Test-Path -LiteralPath $adb -PathType Leaf) { $parts += [pscustomobject]@{ Text = 'SDK partial'; Color = 'Yellow' } }
    else { $parts += [pscustomobject]@{ Text = 'SDK missing'; Color = 'Red' } }

    if (Test-Path -LiteralPath (Join-Path $script:FlutterRoot 'bin\flutter.bat') -PathType Leaf) {
        $parts += [pscustomobject]@{ Text = 'Flutter OK'; Color = 'Green' }
    } else {
        $parts += [pscustomobject]@{ Text = 'Flutter missing'; Color = 'DarkGray' }
    }

    if (Test-Path -LiteralPath (Join-Path $sdkRoot 'emulator\emulator.exe') -PathType Leaf) {
        $parts += [pscustomobject]@{ Text = 'Emulator OK'; Color = 'Green' }
    } else {
        $parts += [pscustomobject]@{ Text = 'Emulator missing'; Color = 'DarkGray' }
    }
    if ($IncludeAvd) {
        $avdCount = @(Get-AvdNames).Count
        if ($avdCount -gt 0) { $parts += [pscustomobject]@{ Text = "$avdCount AVD(s)"; Color = 'Green' } }
        else { $parts += [pscustomobject]@{ Text = 'No AVD'; Color = 'DarkGray' } }
    }
    return $parts
}

function Write-SetupStatusLine {
    $parts = @(Get-SetupStatus -IncludeAvd)
    Write-Host '  Status: ' -NoNewline -ForegroundColor Gray
    for ($i = 0; $i -lt $parts.Count; $i++) {
        if ($i -gt 0) { Write-Host ' | ' -NoNewline -ForegroundColor DarkGray }
        Write-Host $parts[$i].Text -NoNewline -ForegroundColor $parts[$i].Color
    }
    Write-Host ''
}

function Install-Everything {
    # One run for the whole toolchain. Each step is attempted even when an earlier one failed, so a
    # single problem (a blocked license, a missing network route) does not cost the other tools.
    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host '                 Full Toolchain Setup                    ' -ForegroundColor Cyan
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host 'This runs the Android SDK, Flutter, and Emulator steps in order.' -ForegroundColor Gray

    $steps = @(
        [pscustomobject]@{ Name = 'Java SDK + Android SDK'; Action = { Install-AndroidSdk } },
        [pscustomobject]@{ Name = 'Flutter SDK'; Action = { Install-Flutter } },
        [pscustomobject]@{ Name = 'Android Emulator + AVD'; Action = { Install-Emulator } }
    )
    $results = @()
    $index = 0
    foreach ($step in $steps) {
        $index++
        Write-Host ''
        Write-Host '---------------------------------------------------------' -ForegroundColor DarkGray
        Write-Host "  Step $index of $($steps.Count): $($step.Name)" -ForegroundColor Cyan
        Write-Host '---------------------------------------------------------' -ForegroundColor DarkGray
        try {
            & $step.Action
            $results += [pscustomobject]@{ Name = $step.Name; Ok = $true; Error = '' }
        } catch {
            $script:FailureCount++
            Close-InlineProgressLine
            $message = $_.Exception.Message
            Write-Host "[X] $($step.Name) failed: $message" -ForegroundColor Red
            $results += [pscustomobject]@{ Name = $step.Name; Ok = $false; Error = $message }
        }
    }

    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    $failed = @($results | Where-Object { -not $_.Ok })
    if ($failed.Count -eq 0) { Write-Host 'FULL TOOLCHAIN SETUP COMPLETE' -ForegroundColor Green }
    else { Write-Host "FULL TOOLCHAIN SETUP FINISHED WITH $($failed.Count) FAILED STEP(S)" -ForegroundColor Yellow }
    Write-Host '=========================================================' -ForegroundColor Cyan
    foreach ($result in $results) {
        if ($result.Ok) { Write-Host "  [+] $($result.Name)" -ForegroundColor Green }
        else { Write-Host "  [X] $($result.Name): $($result.Error)" -ForegroundColor Red }
    }
    if ($failed.Count -eq 0) {
        Write-Host ''
        Write-Host 'Open a new terminal, then verify the whole toolchain:' -ForegroundColor Yellow
        Write-Host '  java -version' -ForegroundColor Gray
        Write-Host '  adb version' -ForegroundColor Gray
        Write-Host '  flutter doctor -v' -ForegroundColor Gray
    } elseif ($failed.Count -lt $results.Count) {
        Write-Host ''
        Write-Host 'The steps that passed are installed. Re-run the failed step from the menu, then use option 3 to see what is still missing.' -ForegroundColor Yellow
    }
}

Clear-StaleInstallerWorkDirs
# An unattended run selects its step through the environment and then leaves the menu on its own.
$pendingChoice = [string]$env:ANDROID_SDK_INSTALLER_CHOICE
if ($pendingChoice.Trim() -ne '3') {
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
}

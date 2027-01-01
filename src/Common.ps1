# Console, process, cache, registry, and disk helpers.
# Dot-sourced by Android_SDK.ps1.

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

# PATH, environment variables, and folder permissions.
# Dot-sourced by Android_SDK.ps1.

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

function Test-UserWritableToolPath {
    # The Android and Flutter folders are writable by the signed-in user. A Machine PATH entry there
    # would let any non-admin process plant a program that an elevated session later runs.
    param([AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $target = Normalize-PathEntry ([Environment]::ExpandEnvironmentVariables($Path.Trim().Trim([char]'"')))
    $roots = @($script:SdkRoot, $script:FlutterRoot, 'C:\Android', 'C:\flutter',
        [Environment]::GetEnvironmentVariable('ANDROID_HOME', 'Machine'),
        [Environment]::GetEnvironmentVariable('FLUTTER_ROOT', 'Machine'))
    $protected = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}) |
        Where-Object { $_ } | ForEach-Object { Normalize-PathEntry $_ }
    foreach ($root in $roots) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        $clean = Normalize-PathEntry $root
        # A drive root or a system folder is never a tool root, whatever a variable claims.
        if (($clean -match '^[A-Za-z]:\\?$') -or ($protected -contains $clean)) { continue }
        if (($target -ieq $clean) -or $target.StartsWith($clean + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-OriginalUserIsInteractive {
    # False for service accounts, and when the installer was started under an account other than the
    # one signed in at the console: moving PATH entries there would take the tools away from the user.
    if ($script:OriginalUserSid -match '^S-1-5-(18|19|20)$') { return $false }
    try {
        $name = [string](Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).UserName
        if ([string]::IsNullOrWhiteSpace($name)) { return $true }
        $sid = (New-Object Security.Principal.NTAccount($name)).Translate([Security.Principal.SecurityIdentifier]).Value
        return ($sid -eq $script:OriginalUserSid)
    } catch { return $true }
}

function Move-ToolEntriesToUserPath {
    # Migrates the Machine PATH entries written by earlier installer versions. The User PATH is
    # written first, so a failure never leaves a tool missing from both.
    $machine = Get-RawPathVariable -Scope 'Machine'
    $items = @(([string]$machine.Value) -split ';' | Where-Object { $_.Trim() })
    $moved = @($items | Where-Object { Test-UserWritableToolPath $_ })
    if ($moved.Count -eq 0) { return @() }
    if (-not (Test-OriginalUserIsInteractive)) {
        Write-Warning "Machine PATH still holds user-writable folders ($($moved -join ', ')). Run Run.bat from the signed-in user's own session to move them."
        return @()
    }
    foreach ($entry in $moved) { Add-PathEntry -Entry ([Environment]::ExpandEnvironmentVariables($entry)) -Scope 'User' }
    $kept = @($items | Where-Object { $moved -notcontains $_ })
    if (-not (Set-RawPathVariable -Scope 'Machine' -Value ($kept -join ';') -Expandable $true)) {
        throw 'The Machine PATH could not be written.'
    }
    return @($moved)
}

function Add-PathEntry {
    param(
        [Parameter(Mandatory = $true)][string]$Entry,
        [ValidateSet('User', 'Machine')][string]$Scope = 'Machine',
        [switch]$Prepend
    )
    $wanted = Normalize-PathEntry $Entry
    if (-not $wanted) { return }
    if (($Scope -eq 'Machine') -and (Test-UserWritableToolPath $Entry)) { $Scope = 'User' }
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

function Get-JavaEnvironmentProblems {
    # Reads back what a new terminal will actually get, not what this session holds in memory.
    $problems = @()
    foreach ($scope in @('Machine', 'User')) {
        $value = [string][Environment]::GetEnvironmentVariable('JAVA_HOME', $scope)
        # An elevated session may belong to another account, whose User scope is not the one to check.
        if (($scope -eq 'User') -and [string]::IsNullOrWhiteSpace($value)) { continue }
        if ([string]::IsNullOrWhiteSpace($value)) { $problems += "$scope JAVA_HOME is not set"; continue }
        if (-not (Test-Path -LiteralPath (Join-Path $value 'bin\java.exe') -PathType Leaf)) {
            $problems += "$scope JAVA_HOME has no bin\java.exe: $value"
            continue
        }
        if (@(Get-PathEntryScopes (Join-Path $value 'bin')) -notcontains 'Machine') { $problems += "$value\bin is not in Machine PATH" }
    }
    return @($problems | Select-Object -Unique)
}

function Confirm-JavaEnvironment {
    # Last step of the SDK install: JAVA_HOME and PATH must be in place, or the run is not a success.
    param([Parameter(Mandatory = $true)][string]$JavaHome)
    $problems = @(Get-JavaEnvironmentProblems)
    if ($problems.Count -gt 0) {
        Write-Host "[!] Repairing the Java environment: $($problems -join '; ')" -ForegroundColor Yellow
        Set-JavaEnvironment -JavaHome $JavaHome
        $problems = @(Get-JavaEnvironmentProblems)
        if ($problems.Count -gt 0) { throw "The Java environment could not be set: $($problems -join '; ')" }
    }
    $code = Invoke-ExternalToHost -Path (Join-Path $JavaHome 'bin\java.exe') -ArgumentList @('-version')
    if ($code -ne 0) { throw "java.exe under $JavaHome did not run (exit code $code)." }
    Write-Host "[+] Java environment verified: JAVA_HOME=$JavaHome" -ForegroundColor Green
}

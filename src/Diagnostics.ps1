# Environment check, repair, and the full setup.
# Dot-sourced by Android_SDK.ps1.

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
        if ([string]::IsNullOrWhiteSpace($androidHomeMachine) -or (-not ($platformScopes -contains 'User'))) {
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
        if ([string]::IsNullOrWhiteSpace($flutterHomeMachine) -or (-not ($flutterScopes -contains 'User'))) {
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
    if ((Test-AndroidSdkRoot $androidRoot) -and ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('ANDROID_HOME', 'Machine')) -or (-not (@(Get-PathEntryScopes $platformTools) -contains 'User')))) {
        $repairCandidates += "Android SDK ($androidRoot)"
    }
    if ((Test-Path -LiteralPath $flutterBat -PathType Leaf) -and ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('FLUTTER_ROOT', 'Machine')) -or (-not (@(Get-PathEntryScopes $flutterBin) -contains 'User')))) {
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

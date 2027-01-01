# Emulator, Android SDK, and Flutter installation steps.
# Dot-sourced by Android_SDK.ps1.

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
        $answer = Read-InstallerInput -Prompt "Add $emulatorBin to your User PATH so 'emulator' works in any terminal? (Y/N)" -Default 'Y' -Choices 'Y|N'
        $addToPath = ($answer -match '^(?i)y')
    }
    if ($addToPath) {
        Add-PathEntry $emulatorBin 'Machine'
        Broadcast-EnvironmentChange
        Write-Host "[+] $emulatorBin added to your User PATH." -ForegroundColor Green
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
    Confirm-JavaEnvironment -JavaHome $env:JAVA_HOME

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
            Assert-CmdlineToolsChecksum -Path $zip -Url $tools.Url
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
        Write-Host 'JAVA_HOME, ANDROID_HOME, ANDROID_SDK_ROOT, and PATH have been configured.' -ForegroundColor Green
        $refresh = Join-Path (Split-Path -Parent $PSScriptRoot) 'RefreshEnv.cmd'
        Write-Host "Terminals that are already open do not see these. In Command Prompt run: call `"$refresh`"" -ForegroundColor Yellow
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
        Write-Host 'FLUTTER_ROOT and your User PATH have been configured.' -ForegroundColor Green
        if ($backup) { Write-Host "Previous Flutter backup: $backup" -ForegroundColor Gray }
        Write-Host 'Open a new terminal before using Flutter.' -ForegroundColor Yellow
    } finally {
        if (Test-Path -LiteralPath $work -PathType Container) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

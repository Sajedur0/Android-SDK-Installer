# sdkmanager, licenses, package catalog, and command-line tools.
# Dot-sourced by Android_SDK.ps1.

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

function ConvertFrom-SdkRepositoryXml {
    # Returns the published checksum of one archive from Google's SDK repository manifest, or $null.
    param([Parameter(Mandatory = $true)][string]$Content, [Parameter(Mandatory = $true)][string]$FileName)
    $document = [xml]$Content
    foreach ($node in $document.SelectNodes("//*[local-name()='complete']")) {
        $url = $node.SelectSingleNode("*[local-name()='url']")
        $checksum = $node.SelectSingleNode("*[local-name()='checksum']")
        if (-not $url -or -not $checksum -or ($url.InnerText.Trim() -ne $FileName)) { continue }
        $hash = $checksum.InnerText.Trim()
        if ($hash -match '^[0-9A-Fa-f]{40}$') { return [pscustomobject]@{ Algorithm = 'SHA1'; Hash = $hash } }
        if ($hash -match '^[0-9A-Fa-f]{64}$') { return [pscustomobject]@{ Algorithm = 'SHA256'; Hash = $hash } }
    }
    return $null
}

function Assert-CmdlineToolsChecksum {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Url)
    $fileName = [IO.Path]::GetFileName(([Uri]$Url).AbsolutePath)
    $published = $null
    try {
        $manifest = Invoke-WebRequest -UseBasicParsing -Uri 'https://dl.google.com/android/repository/repository2-3.xml' -Headers @{ 'User-Agent' = 'Android-SDK-Installer' }
        $published = ConvertFrom-SdkRepositoryXml -Content ([string]$manifest.Content) -FileName $fileName
    } catch {
        Write-Warning "Could not read Google's SDK repository manifest: $($_.Exception.Message)"
    }
    if ($published) {
        $actual = (Get-FileHash -LiteralPath $Path -Algorithm $published.Algorithm).Hash
        if ($actual -ine $published.Hash) {
            throw "The $($published.Algorithm) of $fileName did not match Google's published value (expected $($published.Hash), got $actual). Run the installer again."
        }
        Write-Host "    $($published.Algorithm) verified against Google's repository manifest." -ForegroundColor DarkGray
        return
    }
    Write-Warning "No published checksum was found for $fileName, so the download cannot be verified."
    $allow = Test-InstallerFlag $env:ANDROID_SDK_INSTALLER_ALLOW_UNVERIFIED
    if (-not $allow -and (Test-InteractiveConsoleHost)) {
        $allow = (Read-InstallerInput -Prompt 'Install it without verification? (y/N)' -Default 'N' -Choices 'Y|N') -match '(?i)^y'
    }
    if (-not $allow) { throw "$fileName was not installed because it could not be verified. Set ANDROID_SDK_INSTALLER_ALLOW_UNVERIFIED=1 to override." }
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

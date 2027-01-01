# JDK, Git, and Flutter source discovery.
# Dot-sourced by Android_SDK.ps1.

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
    # The assets API publishes the SHA-256 and exact byte size next to the link. Without a checksum
    # nothing is downloaded: this installer runs what it fetches as administrator.
    param([string]$AdoptiumArch)
    $feature = $script:JdkMinMajor
    $result = [pscustomobject]@{ Url = ''; Sha256 = ''; Size = [double]0 }
    try {
        $api = "https://api.adoptium.net/v3/assets/latest/$feature/hotspot?architecture=$AdoptiumArch&image_type=jdk&os=windows&vendor=eclipse"
        $releases = @(Invoke-RestMethod -Uri $api -Headers @{ 'User-Agent' = 'Android-SDK-Installer' } -ErrorAction Stop)
        foreach ($entry in $releases) {
            $binary = $entry.binary
            if (-not $binary -or -not $binary.package -or -not $binary.package.link -or -not $binary.package.checksum) { continue }
            $result.Sha256 = [string]$binary.package.checksum
            if ($binary.package.size -gt 0) { $result.Size = [double]$binary.package.size }
            $result.Url = [string]$binary.package.link
            return $result
        }
    } catch {
        throw "The Adoptium release API was not reachable, so the JDK cannot be verified: $($_.Exception.Message). Try again later, or install JDK $feature yourself."
    }
    throw "The Adoptium release API returned no Windows JDK with a checksum. Try again later, or install JDK $feature yourself."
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
        x64   = [pscustomobject]@{ Name = 'Git-2.56.0.2-64-bit.exe'; Url = 'https://github.com/git-for-windows/git/releases/download/v2.56.0.windows.2/Git-2.56.0.2-64-bit.exe'; Sha256 = '52188f917b378f00c70ec136bcf090005f30d44fbc4eba0bce759cc6592d60f6' }
        arm64 = [pscustomobject]@{ Name = 'Git-2.56.0.2-arm64.exe'; Url = 'https://github.com/git-for-windows/git/releases/download/v2.56.0.windows.2/Git-2.56.0.2-arm64.exe'; Sha256 = 'b9ced78ce371577dc966f50ae571909d6731e36d31065d35c8efa21544c58bf0' }
    }
    $fallback = $pinned.x64
    if ($Arch -eq 'arm64') { $fallback = $pinned.arm64 }
    $result = [pscustomobject]@{ Name = [string]$fallback.Name; Url = [string]$fallback.Url; Sha256 = [string]$fallback.Sha256; Size = [double]0; Source = 'pinned release' }
    try {
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest' -Headers @{ 'User-Agent' = 'Android-SDK-Installer' } -ErrorAction Stop
        foreach ($item in @($release.assets)) {
            $name = [string]$item.name
            $wanted = $false
            if ($Arch -eq 'arm64') { $wanted = ($name -match '(?i)^Git-.+-arm64\.exe$') }
            else { $wanted = (($name -match '(?i)^Git-.+-64-bit\.exe$') -and ($name -notmatch '(?i)(busybox|mingit|portable|tar)')) }
            if (-not $wanted) { continue }
            # An asset without a published digest cannot be verified, so the pinned one is used.
            if (-not ([string]$item.digest).StartsWith('sha256:')) { break }
            $result.Name = $name
            $result.Url = [string]$item.browser_download_url
            if ($item.digest) { $result.Sha256 = ([string]$item.digest).Replace('sha256:', '') }
            if ($item.size -gt 0) { $result.Size = [double]$item.size }
            $result.Source = 'GitHub release API'
            return $result
        }
        Write-Warning 'The latest Git for Windows release has no verifiable installer asset; using the pinned release.'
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

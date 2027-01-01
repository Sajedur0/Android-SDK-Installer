# Progress display, downloads, extraction, and copies.
# Dot-sourced by Android_SDK.ps1.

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

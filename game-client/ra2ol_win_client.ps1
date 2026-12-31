<#
.SYNOPSIS
    RA2Cloud lightweight LAN lobby polling client for Windows (zero external dependencies).
.DESCRIPTION
    Place this script in the Windows HTRA2Game directory and run:
      powershell -ExecutionPolicy Bypass -File .\ra2ol_win_client.ps1 -Server http://<LAN_IP>:16080
    Long-polls GET /api/launch?target=<id>&name=<name>&timeout=<sec>, writes
    spawn.ini / mp.dat / spawner.xdp into the game directory, decodes Base64 cmd,
    launches gamemd-spawn.exe -SPAWN, and posts stats.dmp to POST /api/done/<job_id>.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Server,

    [string]$Name = $env:COMPUTERNAME,

    [string]$Target = "",

    [string]$Token = $env:RA2OL_API_TOKEN,

    [string]$GameDir = (Get-Location).Path,

    [string]$WineBin = $env:RA2OL_WINE_BIN,

    [int]$PollTimeout = 25,

    [switch]$Once
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$isLinuxHost = [bool](Get-Variable -Name IsLinux -ValueOnly -ErrorAction SilentlyContinue)
if (-not $WineBin -and $isLinuxHost) {
    if (Test-Path -LiteralPath "/opt/wine-10.0/bin/wine" -PathType Leaf) {
        $WineBin = "/opt/wine-10.0/bin/wine"
    } else {
        $wineCmd = Get-Command "wine" -ErrorAction SilentlyContinue
        if ($wineCmd) {
            $WineBin = $wineCmd.Source
        }
    }
}

$Server = $Server.TrimEnd("/")
if (-not $Name) {
    $Name = "WinPlayer"
}
if (-not $Target) {
    $safeHost = ($env:COMPUTERNAME -replace "[^A-Za-z0-9_-]", "")
    if (-not $safeHost) { $safeHost = "pc" }
    $suffix = ([Guid]::NewGuid().ToString("N")).Substring(0, 4)
    $Target = "win-$safeHost-$suffix"
}

if (-not (Test-Path -LiteralPath $GameDir -PathType Container)) {
    throw "GameDir does not exist: $GameDir"
}

$exeCheck = Join-Path $GameDir "gamemd-spawn.exe"
if (-not (Test-Path -LiteralPath $exeCheck -PathType Leaf)) {
    Write-Warning "gamemd-spawn.exe not found in $GameDir (place this script in HTRA2Game or pass -GameDir)."
}

function Get-AuthHeaders {
    $h = @{}
    if ($Token) {
        $h["Authorization"] = "Bearer $Token"
    }
    return $h
}

function Decode-Base64Cmd {
    param([string]$CmdField)
    if (-not $CmdField) {
        return "gamemd-spawn.exe -SPAWN"
    }
    try {
        $bytes = [Convert]::FromBase64String($CmdField)
        $decoded = [Text.Encoding]::UTF8.GetString($bytes).Trim()
        if ($decoded) {
            return $decoded
        }
    } catch {
        # Fallback if a legacy server sent a plain command string
    }
    return $CmdField.Trim()
}

function Split-CommandLine {
    param([string]$CmdLine)
    $trimmed = $CmdLine.Trim()
    if ($trimmed.StartsWith('"')) {
        $endQuote = $trimmed.IndexOf('"', 1)
        if ($endQuote -gt 1) {
            $exe = $trimmed.Substring(1, $endQuote - 1)
            $rest = $trimmed.Substring($endQuote + 1).Trim()
            return @($exe, $rest)
        }
    }
    $space = $trimmed.IndexOf(' ')
    if ($space -lt 0) {
        return @($trimmed, "")
    }
    return @($trimmed.Substring(0, $space), $trimmed.Substring($space + 1).Trim())
}

function Send-DoneReport {
    param(
        [string]$JobId,
        [int]$ExitCode,
        [string]$StatsB64
    )
    $doneUrl = "$Server/api/done/$JobId"
    $payload = @{
        rc = $ExitCode
        stats_dmp = $StatsB64
    } | ConvertTo-Json -Compress
    $headers = Get-AuthHeaders
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $resp = Invoke-WebRequest -UseBasicParsing -Method Post -Uri $doneUrl `
                -Headers $headers -ContentType "application/json" -Body $payload -TimeoutSec 15
            Write-Host "[ra2ol-win] /api/done/$JobId -> HTTP $([int]$resp.StatusCode) (rc=$ExitCode, stats_b64=$($StatsB64.Length))"
            return
        } catch {
            Write-Warning "[ra2ol-win] /api/done/$JobId attempt $attempt failed: $($_.Exception.Message)"
            Start-Sleep -Seconds 2
        }
    }
}

function Convert-TunnelIpForWineStub {
    param([string]$Path)
    # Under Linux/Wine with binkw64=builtin (empty stub via WINEDLLPATH), Windows Binkw64.dll
    # does not run to rewrite integer [Tunnel] Ip= back to dotted IPv4. Normalize signed/unsigned
    # 32-bit integer [Tunnel] Ip= values to dotted IPv4 while preserving already-dotted IPv4.
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $text = $latin1.GetString($bytes)
    $lines = $text -split "(?<=`n)"
    $inTunnel = $false
    $changed = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $body = $line.TrimEnd("`r", "`n")
        $eol = $line.Substring($body.Length)
        $t = $body.Trim()
        if ($t.StartsWith("[") -and $t.EndsWith("]")) {
            $inTunnel = ($t -ieq "[Tunnel]")
            continue
        }
        if (-not $inTunnel) { continue }
        $m = [regex]::Match($body, '^(\s*Ip\s*=\s*)(-?\d+)(\s*)$', 'IgnoreCase')
        if (-not $m.Success) { continue }
        $val = [int64]0
        if (-not [int64]::TryParse($m.Groups[2].Value, [ref]$val)) { continue }
        if ($val -lt ([int64]-2147483648) -or $val -gt ([int64]4294967295)) { continue }
        $u = [int64]($val -band ([int64]4294967295))
        $dotted = "{0}.{1}.{2}.{3}" -f ([int](($u -shr 24) -band 255)), ([int](($u -shr 16) -band 255)), ([int](($u -shr 8) -band 255)), ([int]($u -band 255))
        $lines[$i] = $m.Groups[1].Value + $dotted + $m.Groups[3].Value + $eol
        $changed = $true
        Write-Host "[ra2ol-win] [Tunnel] Ip=$($m.Groups[2].Value) -> Ip=$dotted (dotted IPv4 for Wine binkw64 stub)"
    }
    if ($changed) {
        [IO.File]::WriteAllBytes($Path, $latin1.GetBytes(($lines -join "")))
    }
}

function Convert-TunnelIpForBinkw64 {
    param([string]$Path, [string]$GameDir)
    # Windows HTPlatform Binkw64.dll parses [Tunnel] Ip= as a big-endian decimal uint32
    # and rewrites spawn.ini in place (192.168.1.190 -> 0.0.0.192). Pre-convert a dotted
    # [Tunnel] Ip= to that decimal form. Pure digits are left unchanged (idempotent).
    # Only the [Tunnel] section is touched; [OtherN] Ip= is never modified.
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $bink = Join-Path $GameDir "Binkw64.dll"
    if (-not (Test-Path -LiteralPath $bink -PathType Leaf)) {
        Write-Host "[ra2ol-win] Binkw64.dll not found in $GameDir; [Tunnel] Ip= left unchanged"
        return
    }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $text = $latin1.GetString($bytes)
    $lines = $text -split "(?<=`n)"
    $inTunnel = $false
    $changed = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $body = $line.TrimEnd("`r", "`n")
        $eol = $line.Substring($body.Length)
        $t = $body.Trim()
        if ($t.StartsWith("[") -and $t.EndsWith("]")) {
            $inTunnel = ($t -ieq "[Tunnel]")
            continue
        }
        if (-not $inTunnel) { continue }
        $m = [regex]::Match($body, '^(\s*Ip\s*=\s*)(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(\s*)$', 'IgnoreCase')
        if (-not $m.Success) { continue }
        $oct = @()
        $ok = $true
        for ($k = 2; $k -le 5; $k++) {
            $v = [int]$m.Groups[$k].Value
            if ($v -gt 255) { $ok = $false }
            $oct += $v
        }
        if (-not $ok) {
            Write-Warning "[ra2ol-win] [Tunnel] Ip=$($m.Groups[2].Value).$($m.Groups[3].Value).$($m.Groups[4].Value).$($m.Groups[5].Value) is not a valid IPv4; left unchanged"
            continue
        }
        $u = ([uint64]$oct[0] * 16777216) + ([uint64]$oct[1] * 65536) + ([uint64]$oct[2] * 256) + [uint64]$oct[3]
        $before = "$($oct[0]).$($oct[1]).$($oct[2]).$($oct[3])"
        $lines[$i] = $m.Groups[1].Value + $u.ToString([Globalization.CultureInfo]::InvariantCulture) + $m.Groups[6].Value + $eol
        $changed = $true
        Write-Host "[ra2ol-win] [Tunnel] Ip=$before -> Ip=$u (big-endian uint32 for Binkw64.dll)"
    }
    if ($changed) {
        [IO.File]::WriteAllBytes($Path, $latin1.GetBytes(($lines -join "")))
    } else {
        Write-Host "[ra2ol-win] [Tunnel] Ip= needs no uint32 conversion (already numeric, absent, or not dotted IPv4)"
    }
}

function Show-SpawnIniNetwork {
    param([string]$Path, [string]$Stage)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-Warning "[ra2ol-win] spawn.ini not found ($Stage): $Path"
        return
    }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [Text.Encoding]::GetEncoding(28591).GetString($bytes)
    $crlf = ([regex]::Matches($text, "`r`n")).Count
    $lf = ([regex]::Matches($text, "`n")).Count
    Write-Host "[ra2ol-win] spawn.ini ($Stage): $Path size=$($bytes.Length)B bom=$bom crlf=$crlf lf=$lf mtime=$((Get-Item -LiteralPath $Path).LastWriteTime.ToString('HH:mm:ss'))"
    $section = ""
    foreach ($line in ($text -split "`n")) {
        $t = $line.Trim()
        if ($t.StartsWith("[") -and $t.EndsWith("]")) { $section = $t; continue }
        if ($section -eq "[Tunnel]" -or $section.StartsWith("[Other", [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($t) { Write-Host "[ra2ol-win]   $section $t" }
        } elseif ($section -eq "[Settings]" -and ($t -like "Port=*" -or $t -like "Name=*" -or $t -like "Protocol=*")) {
            Write-Host "[ra2ol-win]   $section $t"
        }
    }
    if ($text -notmatch '(?im)^\s*\[Tunnel\]') {
        Write-Host "[ra2ol-win]   (no [Tunnel] section: LAN direct mode, or spawn.ini was not produced by the lobby)"
    }
}

function Show-NetworkAdapters {
    try {
        $addrs = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object { $_.OperationalStatus -eq 'Up' }
        foreach ($nic in $addrs) {
            $ips = @($nic.GetIPProperties().UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.Address.ToString() })
            if ($ips.Count -gt 0) {
                Write-Host "[ra2ol-win] NIC '$($nic.Name)' ($($nic.NetworkInterfaceType)): $($ips -join ', ')"
            }
        }
    } catch {
        Write-Warning "[ra2ol-win] Could not list network adapters: $($_.Exception.Message)"
    }
    try {
        $routes = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop | Sort-Object RouteMetric
        foreach ($r in $routes) {
            Write-Host "[ra2ol-win] Default route via $($r.NextHop) if=$($r.InterfaceAlias) metric=$($r.RouteMetric)"
        }
    } catch {
        # Get-NetRoute is unavailable on older PowerShell; adapter list above is enough.
    }
}

function Test-TunnelUdp {
    param([string]$Path)
    # Sends one CnCNet tunnel keepalive-style datagram (src_id=0, dst_id=0) to the
    # [Tunnel] endpoint in spawn.ini and waits briefly for any reply. Diagnostic only.
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $text = [IO.File]::ReadAllText($Path)
    $m = [regex]::Match($text, '(?ims)^\s*\[Tunnel\]\s*$(.*?)(?=^\s*\[|\z)')
    if (-not $m.Success) {
        Write-Host "[ra2ol-win] UDP probe skipped: spawn.ini has no [Tunnel] section"
        return
    }
    $ipm = [regex]::Match($m.Groups[1].Value, '(?im)^\s*Ip\s*=\s*(\S+)')
    $pm = [regex]::Match($m.Groups[1].Value, '(?im)^\s*Port\s*=\s*(\d+)')
    if (-not $ipm.Success -or -not $pm.Success) {
        Write-Warning "[ra2ol-win] UDP probe skipped: [Tunnel] Ip/Port missing"
        return
    }
    $tip = $ipm.Groups[1].Value
    if ($tip -match '^-?\d+$') {
        $parsedTip = [int64]0
        if ([int64]::TryParse($tip, [ref]$parsedTip) -and $parsedTip -ge ([int64]-2147483648) -and $parsedTip -le ([int64]4294967295)) {
            $u = [int64]($parsedTip -band ([int64]4294967295))
            $tip = "{0}.{1}.{2}.{3}" -f ([int](($u -shr 24) -band 255)), ([int](($u -shr 16) -band 255)), ([int](($u -shr 8) -band 255)), ([int]($u -band 255))
        }
    }
    $tport = [int]$pm.Groups[1].Value
    $udp = $null
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout = 1500
        $payload = [byte[]](0, 0, 0, 0)
        [void]$udp.Send($payload, $payload.Length, $tip, $tport)
        $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        try {
            [void]$udp.Receive([ref]$remote)
            Write-Host "[ra2ol-win] UDP probe to tunnel ${tip}:${tport}: sent, reply received from $remote"
        } catch {
            Write-Host "[ra2ol-win] UDP probe to tunnel ${tip}:${tport}: sent (relay does not reply to probes; check the lobby UDP relay panel: 'all UDP sources' should list this PC)"
        }
    } catch {
        Write-Warning "[ra2ol-win] UDP probe to tunnel ${tip}:${tport} failed: $($_.Exception.Message)"
    } finally {
        if ($udp) { $udp.Close() }
    }
}

Write-Host "[ra2ol-win] Server=$Server Target=$Target Name=$Name GameDir=$GameDir"
Show-NetworkAdapters
Write-Host "[ra2ol-win] Waiting for match from lobby... (Ctrl+C to quit)"

while ($true) {
    $encTarget = [Uri]::EscapeDataString($Target)
    $encName = [Uri]::EscapeDataString($Name)
    $pollUrl = "$Server/api/launch?target=$encTarget&name=$encName&timeout=$PollTimeout&platform=win"

    $resp = $null
    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Method Get -Uri $pollUrl `
            -Headers (Get-AuthHeaders) -TimeoutSec ($PollTimeout + 10)
    } catch {
        Write-Warning "[ra2ol-win] Poll failed: $($_.Exception.Message). Retrying in 2s..."
        Start-Sleep -Seconds 2
        continue
    }

    $statusCode = [int]$resp.StatusCode
    if ($statusCode -eq 204 -or -not $resp.Content) {
        continue
    }
    if ($statusCode -ne 200) {
        Write-Warning "[ra2ol-win] Unexpected HTTP $statusCode from /api/launch. Retrying in 2s..."
        Start-Sleep -Seconds 2
        continue
    }

    $job = $resp.Content | ConvertFrom-Json
    $jobId = [string]$job.job_id
    if (-not $jobId) {
        Write-Warning "[ra2ol-win] Received job without job_id, skipping."
        continue
    }
    Write-Host "[ra2ol-win] Received job_id=$jobId"

    # Wait briefly if a previous gamemd-spawn.exe instance is still shutting down
    for ($w = 0; $w -lt 10; $w++) {
        $prev = @(Get-Process -Name "gamemd-spawn", "gamemd-spawn.exe" -ErrorAction SilentlyContinue)
        if ($prev.Count -eq 0) { break }
        Write-Warning "[ra2ol-win] Previous gamemd-spawn.exe still exiting, waiting..."
        Start-Sleep -Milliseconds 500
    }

    # Remove stale stats.dmp before launching a new match
    $statsPath = Join-Path $GameDir "stats.dmp"
    if (Test-Path -LiteralPath $statsPath -PathType Leaf) {
        Remove-Item -LiteralPath $statsPath -Force -ErrorAction SilentlyContinue
    }

    # Write job files (spawn.ini, mp.dat, spawner.xdp, ...), never overwriting with 0 bytes
    $written = 0
    $sizes = @()
    if ($null -ne $job.files) {
        foreach ($prop in $job.files.PSObject.Properties) {
            $fname = [string]$prop.Name
            if ($fname -match '[/\\]' -or $fname -eq ".." -or $fname.Contains("..")) {
                Write-Warning "[ra2ol-win] Skipping unsafe filename: $fname"
                continue
            }
            $bytes = [Convert]::FromBase64String([string]$prop.Value)
            if ($bytes.Length -eq 0) {
                Write-Warning "[ra2ol-win] Skipping empty file from server to protect local copy: $fname"
                continue
            }
            $dst = Join-Path $GameDir $fname
            [IO.File]::WriteAllBytes($dst, $bytes)
            $sizes += "$fname=$($bytes.Length)B"
            $written++
        }
    }
    Write-Host "[ra2ol-win] Wrote $written file(s) to $GameDir ($($sizes -join ', '))"
    $spawnPath = Join-Path $GameDir "spawn.ini"
    Show-SpawnIniNetwork -Path $spawnPath -Stage "after write"
    if ($WineBin -and $env:WINEDLLPATH) {
        Convert-TunnelIpForWineStub -Path $spawnPath
    } else {
        Convert-TunnelIpForBinkw64 -Path $spawnPath -GameDir $GameDir
    }
    Show-SpawnIniNetwork -Path $spawnPath -Stage "before launch"
    Test-TunnelUdp -Path $spawnPath

    $cmdLine = Decode-Base64Cmd -CmdField ([string]$job.cmd)
    $parts = Split-CommandLine -CmdLine $cmdLine
    $exeName = $parts[0]
    $exeArgs = $parts[1]
    if ($isLinuxHost -and $exeName -match '^[A-Za-z]:\\') {
        $exeName = ($exeName -split '[\\/]')[-1]
    }
    $exePath = Join-Path $GameDir $exeName
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        $exePath = $exeName
    }

    if ($WineBin) {
        Write-Host "[ra2ol-win] Launching via Wine ($WineBin): $exePath $exeArgs"
    } else {
        Write-Host "[ra2ol-win] Launching: $exePath $exeArgs"
    }
    $exitCode = -1
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        if ($WineBin) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $WineBin
            $psi.WorkingDirectory = $GameDir
            $psi.UseShellExecute = $false
            $wineArgTokens = @($exePath)
            if ($exeArgs) {
                $wineArgTokens += @($exeArgs -split '\s+' | Where-Object { $_ -ne "" })
            }
            if ($psi.PSObject.Properties.Match("ArgumentList").Count -gt 0) {
                foreach ($tok in $wineArgTokens) {
                    [void]$psi.ArgumentList.Add([string]$tok)
                }
            } else {
                $psi.Arguments = (($wineArgTokens | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' ')
            }
            $proc = [System.Diagnostics.Process]::Start($psi)
            $proc.WaitForExit()
            $exitCode = [int]$proc.ExitCode
        } else {
            $spArgs = @{
                FilePath = $exePath
                WorkingDirectory = $GameDir
                Wait = $true
                PassThru = $true
            }
            if ($exeArgs) {
                $spArgs["ArgumentList"] = $exeArgs
            }
            $proc = Start-Process @spArgs
            $exitCode = [int]$proc.ExitCode
        }
        $sw.Stop()
        $elapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        Write-Host "[ra2ol-win] Game exited: rc=$exitCode elapsed=${elapsedSec}s"
        if ($elapsedSec -lt 2.0) {
            Write-Warning "[ra2ol-win] Game exited in ${elapsedSec}s (<2s)! Check for leftover gamemd-spawn.exe mutex, invalid mp.dat/spawner.xdp, or spawn.ini errors."
        }
        Show-SpawnIniNetwork -Path (Join-Path $GameDir "spawn.ini") -Stage "after game exit"
        Start-Sleep -Milliseconds 500
    } catch {
        Write-Warning "[ra2ol-win] Failed to launch game: $($_.Exception.Message)"
        $exitCode = -1
    }

    $statsB64 = ""
    if (Test-Path -LiteralPath $statsPath -PathType Leaf) {
        $sbytes = [IO.File]::ReadAllBytes($statsPath)
        if ($sbytes.Length -gt 0) {
            $statsB64 = [Convert]::ToBase64String($sbytes)
        }
    } else {
        Write-Warning "[ra2ol-win] stats.dmp not found after exit (rc=$exitCode)"
    }

    Send-DoneReport -JobId $jobId -ExitCode $exitCode -StatsB64 $statsB64

    if ($Once) {
        break
    }
}

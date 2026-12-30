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

    [string]$Token = "",

    [string]$GameDir = (Get-Location).Path,

    [int]$PollTimeout = 25,

    [switch]$Once
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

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

Write-Host "[ra2ol-win] Server=$Server Target=$Target Name=$Name GameDir=$GameDir"
Write-Host "[ra2ol-win] Waiting for match from lobby... (Ctrl+C to quit)"

while ($true) {
    $encTarget = [Uri]::EscapeDataString($Target)
    $encName = [Uri]::EscapeDataString($Name)
    $pollUrl = "$Server/api/launch?target=$encTarget&name=$encName&timeout=$PollTimeout"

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
        $prev = Get-Process -Name "gamemd-spawn" -ErrorAction SilentlyContinue
        if (-not $prev) { break }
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

    $cmdLine = Decode-Base64Cmd -CmdField ([string]$job.cmd)
    $parts = Split-CommandLine -CmdLine $cmdLine
    $exeName = $parts[0]
    $exeArgs = $parts[1]
    $exePath = Join-Path $GameDir $exeName
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        $exePath = $exeName
    }

    Write-Host "[ra2ol-win] Launching: $exePath $exeArgs"
    $exitCode = -1
    try {
        $spArgs = @{
            FilePath = $exePath
            WorkingDirectory = $GameDir
            Wait = $true
            PassThru = $true
        }
        if ($exeArgs) {
            $spArgs["ArgumentList"] = $exeArgs
        }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $proc = Start-Process @spArgs
        $sw.Stop()
        $exitCode = [int]$proc.ExitCode
        $elapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        Write-Host "[ra2ol-win] Game exited: rc=$exitCode elapsed=${elapsedSec}s"
        if ($elapsedSec -lt 2.0) {
            Write-Warning "[ra2ol-win] Game exited in ${elapsedSec}s (<2s)! Check for leftover gamemd-spawn.exe mutex, invalid mp.dat/spawner.xdp, or spawn.ini errors."
        }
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

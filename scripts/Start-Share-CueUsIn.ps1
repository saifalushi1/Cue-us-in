param([switch]$Worker)

$ErrorActionPreference = 'Stop'
$cueRoot = Split-Path -Parent $PSScriptRoot

function Start-LoggedProcess($FilePath, $Arguments, [switch]$ReadError) {
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = $Arguments
    $startInfo.WorkingDirectory = $cueRoot
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = -not $ReadError
    $startInfo.RedirectStandardError = $ReadError.IsPresent
    [System.Diagnostics.Process]::Start($startInfo)
}

function Invoke-QuickTunnel($Cloudflared, $Origin, $Server) {
    Write-Host 'Requesting a Cloudflare Quick Tunnel...'
    $tunnel = Start-LoggedProcess $Cloudflared "tunnel --no-autoupdate --url $Origin" -ReadError
    try {
        $startup = [System.Diagnostics.Stopwatch]::StartNew()
        $publicUrl = $null
        $connected = $false
        $rateLimited = $false
        $pending = $tunnel.StandardError.ReadLineAsync()
        while (-not $Server.HasExited -and ($connected -or $startup.Elapsed.TotalSeconds -lt 90)) {
            if (-not $pending.Wait(200)) { continue }
            $line = $pending.Result
            if ($null -eq $line) { break }
            Write-Host $line
            $pending = $tunnel.StandardError.ReadLineAsync()
            if ($line -match 'quick tunnel provisioning failed.*\b429\b') { $rateLimited = $true }
            if ($line -match 'https://[a-z0-9-]+\.trycloudflare\.com') { $publicUrl = $Matches[0] }
            if (-not $connected -and $publicUrl -and $line -match 'Registered tunnel connection') {
                Write-Host "Open $publicUrl, create a room there, and copy its invite." -ForegroundColor Green
                $connected = $true
            }
        }
        return $rateLimited
    } finally {
        if (-not $tunnel.HasExited) {
            try { $tunnel.Kill() } catch [System.InvalidOperationException] { if (-not $tunnel.HasExited) { throw } }
            $tunnel.WaitForExit()
        }
        $tunnel.Dispose()
    }
}

try {
    if (-not $Worker) {
        Add-Type -Path (Join-Path $PSScriptRoot 'WindowsJob.cs')
        exit ([CueUsIn.WindowsLauncher]::Run($cueRoot, (Join-Path $PSHOME 'powershell.exe'), $PSCommandPath))
    }

    Set-Location -LiteralPath $cueRoot
    Write-Host 'Cue Us In: close this window or press Ctrl+C to stop the server and the tunnel.'
    & npm.cmd run build
    if ($LASTEXITCODE -ne 0) { throw 'The build failed. Check the output above.' }

    $server = Start-LoggedProcess $env:ComSpec '/d /c npm.cmd start'
    $startup = [System.Diagnostics.Stopwatch]::StartNew()
    $serverOutput = $server.StandardOutput
    $origin = $null
    while ($startup.Elapsed.TotalSeconds -lt 60) {
        $pending = $serverOutput.ReadLineAsync()
        if (-not $pending.Wait([Math]::Max(0, 60000 - [int]$startup.ElapsedMilliseconds))) { break }
        $line = $pending.Result
        if ($null -eq $line) { throw 'The server stopped before it was ready. Check the output above.' }
        Write-Host $line
        if ($line -match '^Cue Us In is ready: http://localhost:(\d+)$') {
            $origin = "http://127.0.0.1:$($Matches[1])"
            break
        }
    }
    if (-not $origin) { throw 'The server took more than one minute to start.' }

    # Drain future server output while cloudflared is running.
    $serverOutput.ReadToEndAsync() | Out-Null
    $cloudflared = Get-Command cloudflared.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cloudflared) {
        $retryDelays = @(15, 30)
        for ($attempt = 0; -not $server.HasExited; $attempt++) {
            $rateLimited = Invoke-QuickTunnel $cloudflared.Source $origin $server
            if (-not $rateLimited) { break }
            if ($attempt -eq $retryDelays.Count) {
                Write-Host 'Cloudflare returned HTTP 429 on all three attempts. Try sharing again later.' -ForegroundColor Yellow
                break
            }
            $delay = $retryDelays[$attempt]
            Write-Host "Cloudflare returned HTTP 429. Retrying in $delay seconds..." -ForegroundColor Yellow
            if ($server.WaitForExit($delay * 1000)) { break }
        }
    } else {
        Write-Host 'Install cloudflared and reopen this launcher to share a room.' -ForegroundColor Yellow
    }

    if (-not $server.HasExited) {
        Write-Host "Public sharing is offline. Local Cue Us In is still available at $origin." -ForegroundColor Yellow
        $server.WaitForExit()
    }
    throw 'The Cue Us In server stopped.'
} catch {
    Write-Host ('Cue Us In: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}

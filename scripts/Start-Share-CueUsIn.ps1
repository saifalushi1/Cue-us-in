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

function Invoke-ShareTunnel($Client, $Arguments, $Server, [switch]$Cloudflare) {
    $tunnel = Start-LoggedProcess $Client $Arguments -ReadError:$Cloudflare
    try {
        $startup = [System.Diagnostics.Stopwatch]::StartNew()
        $publicUrl = $null
        $connected = $false
        $output = if ($Cloudflare) { $tunnel.StandardError } else { $tunnel.StandardOutput }
        $pending = $output.ReadLineAsync()
        while (-not $Server.HasExited -and ($connected -or $startup.Elapsed.TotalSeconds -lt 90)) {
            if (-not $pending.Wait(200)) { continue }
            $line = $pending.Result
            if ($null -eq $line) { break }
            $pending = $output.ReadLineAsync()
            if ($Cloudflare) {
                Write-Host $line
                if ($line -match 'quick tunnel provisioning failed.*\b429\b') {
                    Write-Host 'Cloudflare rate-limited tunnel creation (HTTP 429).' -ForegroundColor Yellow
                    break
                }
                if ($line -match 'https://[a-z0-9-]+\.trycloudflare\.com') { $publicUrl = $Matches[0] }
                if ($line -notmatch 'Registered tunnel connection') { continue }
            } elseif ($line.StartsWith('{')) {
                $event = ConvertFrom-Json -InputObject $line -ErrorAction SilentlyContinue
                if ($event.type -ne 'run.localhost.tunnel.registered') { continue }
                $address = $event.data.address
                if ($address -match '^[a-z0-9-]+\.(?:app\.)?lhr\.life$') { $publicUrl = "https://$address" }
            }
            if (-not $connected -and $publicUrl) {
                Write-Host "Open $publicUrl, create a room there, and copy its invite." -ForegroundColor Green
                $connected = $true
            }
        }
        return $connected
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
            $port = $Matches[1]
            $origin = "http://127.0.0.1:$port"
            break
        }
    }
    if (-not $origin) { throw 'The server took more than one minute to start.' }

    # Drain future server output while cloudflared is running.
    $serverOutput.ReadToEndAsync() | Out-Null
    $cloudflared = Get-Command cloudflared.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $shared = $false
    if ($cloudflared) {
        Write-Host 'Requesting a Cloudflare Quick Tunnel...'
        $shared = Invoke-ShareTunnel $cloudflared.Source "tunnel --no-autoupdate --url $origin" $server -Cloudflare
    }

    if (-not $shared -and -not $server.HasExited) {
        $ssh = Get-Command ssh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($ssh) {
            Write-Host 'Trying the localhost.run HTTPS fallback...'
            $sshArguments = '-F none -n -T -o BatchMode=yes -o ExitOnForwardFailure=yes ' +
                '-o ConnectTimeout=12 -o ServerAliveInterval=20 -o ServerAliveCountMax=3 ' +
                '-o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 ' +
                '-o GlobalKnownHostsFile=none -o UserKnownHostsFile=scripts/localhost-run.known_hosts ' +
                "-o PubkeyAuthentication=no -R 80:127.0.0.1:$port nokey@localhost.run -- --output json"
            Invoke-ShareTunnel $ssh.Source $sshArguments $server | Out-Null
        } else {
            Write-Host 'Enable Windows OpenSSH Client to use the localhost.run fallback.' -ForegroundColor Yellow
        }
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

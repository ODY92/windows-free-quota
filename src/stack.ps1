# Brings up the two long-lived processes: gost (SOCKS5 WARP -> HTTP proxy) and
# the bridge itself. Idempotent: already-running processes are left alone.
param(
    [switch]$Restart,
    [int]$TimeoutSeconds = 40
)

. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-DataDirs

function Stop-Managed {
    param([string]$PidFile, [string]$Label)
    if (Test-PidFile -Path $PidFile) {
        $procId = [int](Get-Content -LiteralPath $PidFile -Raw).Trim()
        try {
            Stop-Process -Id $procId -Force -ErrorAction Stop
            Write-RotatorLog "stack: stopped $Label (pid $procId)"
        } catch { }
    }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
}

$gostPid = Join-Path $StateDir 'gost.pid'
$bridgePid = Join-Path $StateDir 'bridge.pid'

if ($Restart) {
    Stop-Managed -PidFile $bridgePid -Label 'bridge'
    Stop-Managed -PidFile $gostPid -Label 'gost'
}

# --- gost: HTTP proxy on 8898 in front of the WARP SOCKS5 endpoint ---
if (-not (Test-PidFile -Path $gostPid) -and -not (Test-TcpPort -Port $GostPort)) {
    $gost = Get-GostPath
    if (-not $gost) {
        Write-RotatorLog "stack: gost.exe introuvable — relance install.ps1"
        throw "gost.exe introuvable. Relance install.ps1."
    }
    $p = Start-Process -FilePath $gost -ArgumentList @(
        '-L', "http://127.0.0.1:$GostPort",
        '-F', $WarpSocks
    ) -WindowStyle Hidden -PassThru `
      -RedirectStandardOutput $GostLog -RedirectStandardError $GostErr
    Set-Content -LiteralPath $gostPid -Value $p.Id -Encoding ASCII
    Write-RotatorLog "stack: gost started (pid $($p.Id)) http=$GostPort -> $WarpSocks"
} else {
    Write-RotatorLog "stack: gost deja actif"
}

# --- bridge: Bun server on 20129 ---
if (-not (Test-PidFile -Path $bridgePid) -and -not (Test-TcpPort -Port $BridgePort)) {
    $bun = Get-BunPath
    if (-not $bun) {
        Write-RotatorLog "stack: bun.exe introuvable — relance install.ps1"
        throw "bun.exe introuvable. Relance install.ps1."
    }
    if (-not (Test-Path -LiteralPath (Join-Path $BridgeDir 'server.js'))) {
        throw "server.js absent de $BridgeDir. Relance install.ps1."
    }
    $p = Start-Process -FilePath $bun -ArgumentList @('server.js') `
        -WorkingDirectory $BridgeDir -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $BridgeLog -RedirectStandardError $BridgeErr
    Set-Content -LiteralPath $bridgePid -Value $p.Id -Encoding ASCII
    Write-RotatorLog "stack: bridge started (pid $($p.Id)) on $BridgeUrl"
} else {
    Write-RotatorLog "stack: bridge deja actif"
}

# gost comes up in a second or two; the bridge needs it reachable for its probe.
if (-not (Wait-ForPort -Port $GostPort -TimeoutSeconds $TimeoutSeconds)) {
    Write-RotatorLog "stack: WARN port $GostPort ne repond pas (WARP connecte ? warp-cli --accept-tos connect)"
}
if (-not (Wait-ForPort -Port $BridgePort -TimeoutSeconds $TimeoutSeconds)) {
    Write-RotatorLog "stack: ERREUR port $BridgePort ne repond pas — voir $BridgeErr"
    throw "Le bridge n'a pas demarre. Voir $BridgeErr"
}

$h = Get-BridgeHealth
if ($h) {
    $pool = Get-PoolState -Health $h
    Write-RotatorLog "stack: health ok — pool=$($pool.HasPool) sorties=$($pool.Enabled) en cooldown=$($pool.Cooling)"
} else {
    Write-RotatorLog "stack: bridge ecoute mais /health ne repond pas encore"
}

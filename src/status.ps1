# Prints what the stack is actually doing right now: processes, egress IPs,
# pool state and per-egress accounting as the bridge sees it.
. (Join-Path $PSScriptRoot 'common.ps1')

function Show-EgressIp {
    param([string]$Label, [string]$Proxy)
    $ip = Get-EgressIp -Proxy $Proxy
    if ($ip) { Write-Host ("  {0,-22} {1}" -f $Label, $ip) }
    else { Write-Host ("  {0,-22} injoignable" -f $Label) }
}

Write-Host ''
Write-Host 'Processus'
$gostPid = Join-Path $StateDir 'gost.pid'
$bridgePid = Join-Path $StateDir 'bridge.pid'
$gostOk = (Test-PidFile -Path $gostPid) -or (Test-TcpPort -Port $GostPort)
$bridgeOk = (Test-PidFile -Path $bridgePid) -or (Test-TcpPort -Port $BridgePort)
Write-Host ("  {0,-22} {1}" -f 'gost (8898)', $(if ($gostOk) { 'actif' } else { 'arrete' }))
Write-Host ("  {0,-22} {1}" -f 'bridge (20129)', $(if ($bridgeOk) { 'actif' } else { 'arrete' }))
$warp = Get-WarpCliPath
if ($warp) {
    $status = (& $warp --accept-tos status 2>$null) -join ' '
    Write-Host ("  {0,-22} {1}" -f 'WARP', $status.Trim())
} else {
    Write-Host ("  {0,-22} {1}" -f 'WARP', 'warp-cli.exe absent')
}

Write-Host ''
Write-Host 'Sorties'
Show-EgressIp 'WARP (proxy 8898)' $WarpHttp
Show-EgressIp 'machine (direct)' $null

$h = Get-BridgeHealth
if (-not $h) {
    Write-Host ''
    Write-Host 'Bridge : /health ne repond pas.'
    Write-Host "  voir $BridgeErr"
    exit 1
}

$pool = Get-PoolState -Health $h
Write-Host ''
Write-Host 'Pool'
Write-Host ("  {0,-22} {1}" -f 'sorties actives', $pool.Enabled)
Write-Host ("  {0,-22} {1}" -f 'en cooldown', $pool.Cooling)
if ($pool.AllCooling) {
    Write-Host ("  {0,-22} {1}" -f 'reset dans', "$($pool.MinCooldownMinutes) min")
}
if ($h.egress.proxy.pool.entries) {
    foreach ($e in $h.egress.proxy.pool.entries) {
        $label = $e.id
        if (-not $label) { $label = $e.host }
        $state = 'ready'
        if ($e.cooldownMsLeft -gt 0) { $state = "cooldown $([int][math]::Floor($e.cooldownMsLeft / 60000))min" }
        elseif (-not $e.enabled) { $state = 'desactive' }
        Write-Host ("   - {0,-18} {1}" -f $label, $state)
    }
}

if ($h.egress.usage.perEgress) {
    Write-Host ''
    Write-Host 'Compteurs du bridge'
    foreach ($k in $h.egress.usage.perEgress.PSObject.Properties.Name) {
        $u = $h.egress.usage.perEgress.$k
        $sent = [math]::Round($u.requestBytes / 1MB, 1)
        $recv = [math]::Round($u.responseBytes / 1MB, 1)
        Write-Host ("  {0,-24} {1} req, {2} ok, {3} Mo envoyes, {4} Mo recus" -f $k, $u.requests, $u.okRequests, $sent, $recv)
    }
}

$log = Join-Path $StateDir 'rotator.log'
if (Test-Path -LiteralPath $log) {
    Write-Host ''
    Write-Host 'Dernieres lignes du rotateur'
    Get-Content -LiteralPath $log -Tail 8 | ForEach-Object { Write-Host "  $_" }
}

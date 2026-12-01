# rotator.ps1 - keeps the WARP egress alive and stops burning quota when the
# daily reset has not happened yet.
#
# Rotation is only useful when a fresh WARP IP means a fresh allowance. When the
# upstream answers 429 with a long Retry-After, the allowance is daily and no
# rotation brings it back, so the right move is to wait. Both cases are decided
# here from measurement, never from an assumption.
param(
    [switch]$Once,
    [switch]$SelfTest,
    [int]$IntervalSeconds = 60,
    [int]$CooldownSeconds = 300,
    [int]$MaxPerHour = 6,
    [int]$DailyWaitMinutes = 15
)

. (Join-Path $PSScriptRoot 'common.ps1')

# --- state files -------------------------------------------------------------

function Read-State {
    param([string]$Name, [string]$Default)
    $p = Join-Path $StateDir $Name
    if (Test-Path -LiteralPath $p) {
        $v = (Get-Content -LiteralPath $p -Raw -ErrorAction SilentlyContinue)
        if ($v -and $v.Trim()) { return $v.Trim() }
    }
    return $Default
}

function Write-State {
    param([string]$Name, [string]$Value)
    Set-Content -LiteralPath (Join-Path $StateDir $Name) -Value $Value -Encoding ASCII
}

function Get-EpochNow { return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

function Get-Net24 {
    param([string]$Ip)
    if (-not $Ip) { return '' }
    $parts = $Ip.Split('.')
    if ($parts.Count -ne 4) { return '' }
    return ($parts[0..2] -join '.')
}

# --- probe -------------------------------------------------------------------

function Get-ProbeModel {
    try {
        $m = Invoke-RestMethod -Uri "$BridgeUrl/v1/models" -TimeoutSec 5 -ErrorAction Stop
        foreach ($item in $m.data) { if ($item.id) { return [string]$item.id } }
    } catch { }
    return ''
}

# One minimal request: the only proof that a reset actually gave the allowance back.
function Invoke-Probe {
    $model = Get-ProbeModel
    if (-not $model) { return [pscustomobject]@{ Code = ''; Model = '' } }
    $tmp = Join-Path $env:TEMP ("ofq-probe-" + [guid]::NewGuid().ToString('N') + ".json")
    $payload = @{
        model      = $model
        max_tokens = 1
        messages   = @(@{ role = 'user'; content = 'ok' })
    } | ConvertTo-Json -Depth 5 -Compress
    [System.IO.File]::WriteAllText($tmp, $payload, (New-Object System.Text.UTF8Encoding($false)))
    $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 60 `
        -H 'Content-Type: application/json' --data-binary "@$tmp" `
        "$BridgeUrl/v1/chat/completions" 2>$null
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Code = (($code -join '').Trim()); Model = $model }
}

# --- limits ------------------------------------------------------------------

function Get-RotationBudget {
    $now = Get-EpochNow
    $start = [int64](Read-State 'hour_start' '0')
    $count = [int](Read-State 'hour_count' '0')
    if (($now - $start) -ge 3600) { $start = $now; $count = 0 }
    return [pscustomobject]@{ Now = $now; HourStart = $start; Count = $count; Allowed = ($count -lt $MaxPerHour) }
}

function Test-Backoff {
    $until = [int64](Read-State 'backoff_until' '0')
    return @{ Blocked = ((Get-EpochNow) -lt $until); Until = $until }
}

# --- one rotation ------------------------------------------------------------

function Invoke-Rotation {
    param([string]$Reason)

    $warp = Get-WarpCliPath
    if (-not $warp) {
        Write-RotatorLog "rotate: warp-cli.exe introuvable — rotation impossible"
        return $false
    }

    $budget = Get-RotationBudget
    if (-not $budget.Allowed) {
        Write-RotatorLog "skip: $($budget.Count) rotations cette heure (plafond $MaxPerHour)"
        return $false
    }

    $last = [int64](Read-State 'last_rotation' '0')
    $since = $budget.Now - $last
    if ($last -gt 0 -and $since -lt $CooldownSeconds) {
        Write-RotatorLog "skip: cooldown ($since s sur ${CooldownSeconds}s)"
        return $false
    }

    $before = Get-EgressIp -Proxy $WarpHttp
    $fromText = 'inconnue'
    if ($before) { $fromText = $before }
    Write-RotatorLog "quota epuise — rotation WARP ($Reason), IP avant: $fromText"

    Write-State 'hour_start' ([string]$budget.HourStart)
    Write-State 'hour_count' ([string]($budget.Count + 1))
    Write-State 'last_rotation' ([string]$budget.Now)

    & $warp --accept-tos disconnect 2>&1 | Out-Null
    Start-Sleep -Seconds 2
    & $warp --accept-tos connect 2>&1 | Out-Null

    $after = ''
    for ($i = 0; $i -lt 12; $i++) {
        Start-Sleep -Seconds 3
        $after = Get-EgressIp -Proxy $WarpHttp
        if ($after -and $after -ne $before) { break }
    }

    $b24 = Get-Net24 $before
    $a24 = Get-Net24 $after
    if ($after -and $after -ne $before) {
        if ($b24 -and ($b24 -eq $a24)) {
            Write-RotatorLog "egress $before -> $after (meme /24 $a24 — seau probablement identique)"
        } else {
            Write-RotatorLog "OK: egress $fromText -> $after"
        }
    } else {
        $afterText = 'inconnue'
        if ($after) { $afterText = $after }
        Write-RotatorLog "WARN: egress toujours $afterText — meme seau ou tunnel KO"
    }

    # The cooldown recorded by the bridge belongs to the previous WARP IP; it must
    # not survive a rotation, or the new IP inherits a 429 it never received.
    $health = Join-Path $BridgeDir 'pool-health.json'
    if (Test-Path -LiteralPath $health) {
        Remove-Item -LiteralPath $health -Force -ErrorAction SilentlyContinue
        Write-RotatorLog "rotate: pool-health.json efface (cooldown de l'ancienne IP)"
    }
    try {
        & (Join-Path $PSScriptRoot 'stack.ps1') -Restart | Out-Null
    } catch {
        Write-RotatorLog "rotate: redemarrage du bridge echoue — $($_.Exception.Message)"
    }

    $t0 = Get-Date
    $probe = Invoke-Probe
    $dt = [int]((Get-Date) - $t0).TotalSeconds
    if ($probe.Code -eq '200') {
        Remove-Item -LiteralPath (Join-Path $StateDir 'backoff_until') -Force -ErrorAction SilentlyContinue
        Write-RotatorLog "verify: PASS http=200 en ${dt}s (modele $($probe.Model)) — reset reel"
        return $true
    }
    Write-State 'backoff_until' ([string]((Get-EpochNow) + 300))
    $codeText = 'aucun'
    if ($probe.Code) { $codeText = $probe.Code }
    Write-RotatorLog "verify: FAIL http=$codeText en ${dt}s — reset non prouve, backoff 300s"
    return $false
}

# --- self test ---------------------------------------------------------------

function Invoke-SelfTest {
    $script:SelfTestFailures = 0
    function Check {
        param([string]$Label, [bool]$Ok)
        if ($Ok) { Write-Host "ok   $Label" } else { Write-Host "FAIL $Label"; $script:SelfTestFailures++ }
    }

    $cooling = [pscustomobject]@{ enabled = $true; cooldownMsLeft = 3600000 }
    $ready = [pscustomobject]@{ enabled = $true; cooldownMsLeft = 0 }
    $off = [pscustomobject]@{ enabled = $false; cooldownMsLeft = 0 }

    $allCooling = [pscustomobject]@{ egress = [pscustomobject]@{ proxy = [pscustomobject]@{ pool = [pscustomobject]@{ entries = @($cooling, $cooling) } } } }
    $mixed = [pscustomobject]@{ egress = [pscustomobject]@{ proxy = [pscustomobject]@{ pool = [pscustomobject]@{ entries = @($cooling, $ready) } } } }
    $empty = [pscustomobject]@{ egress = [pscustomobject]@{ proxy = [pscustomobject]@{ pool = [pscustomobject]@{ entries = @() } } } }
    $disabled = [pscustomobject]@{ egress = [pscustomobject]@{ proxy = [pscustomobject]@{ pool = [pscustomobject]@{ entries = @($off) } } } }

    $s = Get-PoolState -Health $allCooling
    Check 'deux sorties en cooldown -> AllCooling' ($s.AllCooling -and $s.Enabled -eq 2 -and $s.Cooling -eq 2 -and $s.MinCooldownMinutes -eq 60)
    $s = Get-PoolState -Health $mixed
    Check 'une sortie prete -> pas AllCooling' ((-not $s.AllCooling) -and $s.Enabled -eq 2 -and $s.Cooling -eq 1)
    $s = Get-PoolState -Health $empty
    Check 'pool vide -> HasPool faux' (-not $s.HasPool)
    $s = Get-PoolState -Health $disabled
    Check 'sorties desactivees -> HasPool faux' (-not $s.HasPool)
    $s = Get-PoolState -Health $null
    Check 'health nul -> pas de plantage' (-not $s.HasPool)

    Check 'net24 IPv4' ((Get-Net24 '104.28.211.7') -eq '104.28.211')
    Check 'net24 IPv6 vide' ((Get-Net24 '2a09:bac5::1') -eq '')
    Check 'net24 vide' ((Get-Net24 '') -eq '')

    if ($script:SelfTestFailures -eq 0) { Write-Host 'selftest ok'; return 0 }
    return 1
}

# --- entry point -------------------------------------------------------------

if ($SelfTest) { exit (Invoke-SelfTest) }

Initialize-DataDirs

if ($Once) {
    $null = Invoke-Rotation -Reason 'demande manuelle'
    exit 0
}

Write-RotatorLog "watch start — intervalle=${IntervalSeconds}s cooldown=${CooldownSeconds}s plafond=${MaxPerHour}/h"

$lastNotice = ''
while ($true) {
    $health = Get-BridgeHealth

    if (-not $health) {
        Write-RotatorLog 'bridge injoignable — relance de la pile'
        try { & (Join-Path $PSScriptRoot 'stack.ps1') | Out-Null } catch { Write-RotatorLog "stack: $($_.Exception.Message)" }
        Start-Sleep -Seconds $IntervalSeconds
        continue
    }

    $pool = Get-PoolState -Health $health

    if ($pool.AllCooling) {
        # Every egress holds a known release time: that is the upstream saying when
        # the allowance comes back. Rotating now would only cost a bridge restart.
        $notice = "quota epuise — reset dans $($pool.MinCooldownMinutes) min (toutes les sorties en cooldown)"
        if ($notice -ne $lastNotice) {
            Write-RotatorLog "skip: $notice"
            $lastNotice = $notice
        }
        Start-Sleep -Seconds $IntervalSeconds
        continue
    }
    $lastNotice = ''

    # WARP down while the pool still has a live egress: the tunnel needs repair,
    # not a new IP. One reconnect is enough, and the cooldown stops a loop.
    $warpIp = Get-EgressIp -Proxy $WarpHttp
    if (-not $warpIp) {
        $backoff = Test-Backoff
        $last = [int64](Read-State 'last_rotation' '0')
        if (-not $backoff.Blocked -and (($(Get-EpochNow) - $last) -ge $CooldownSeconds)) {
            $null = Invoke-Rotation -Reason 'tunnel WARP injoignable'
        }
        Start-Sleep -Seconds $IntervalSeconds
        continue
    }

    $prev = Read-State 'last_ip' ''
    if ($prev -and ($prev -ne $warpIp)) {
        Write-RotatorLog "egress WARP: $prev -> $warpIp (changement externe)"
    }
    Write-State 'last_ip' $warpIp

    Start-Sleep -Seconds $IntervalSeconds
}

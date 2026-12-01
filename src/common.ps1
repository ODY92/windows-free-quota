# Shared paths and helpers. Dot-source this file: ". $PSScriptRoot\common.ps1"
$ErrorActionPreference = 'Stop'

$DataDir    = Join-Path $env:LOCALAPPDATA 'windows-free-quota'
$BridgeDir  = Join-Path $DataDir 'bridge'
$StateDir   = Join-Path $DataDir 'state'
$LogDir     = Join-Path $DataDir 'logs'
$BridgeUrl  = 'http://127.0.0.1:20129'
$WarpHttp   = 'http://127.0.0.1:8898'
$WarpSocks  = 'socks5://127.0.0.1:40000'
$GostPort   = 8898
$BridgePort = 20129
$BridgeLog  = Join-Path $LogDir 'bridge.log'
$BridgeErr  = Join-Path $LogDir 'bridge.err.log'
$GostLog    = Join-Path $LogDir 'gost.log'
$GostErr    = Join-Path $LogDir 'gost.err.log'
$RotatorLog = Join-Path $StateDir 'rotator.log'

# Windows PowerShell 5.1 writes a one-element array as a bare value, so
# instructions:["x"] would become instructions:"x" and fail schema validation.
# Put the brackets back for that key only.
function ConvertTo-ConfigJson {
    param($Document)
    $json = $Document | ConvertTo-Json -Depth 100
    return [regex]::Replace($json, '("instructions"\s*:\s*)"((?:[^"\\]|\\.)*)"', '$1["$2"]')
}

function Initialize-DataDirs {
    foreach ($d in @($BridgeDir, $StateDir, $LogDir)) {
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
        }
    }
}

function Write-RotatorLog {
    param([string]$Message)
    $line = "$(Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK') $Message"
    Add-Content -LiteralPath $RotatorLog -Value $line -Encoding UTF8
}

function Find-Tool {
    param([string]$Name, [string[]]$Candidates)
    foreach ($c in $Candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    return $null
}

function Get-BunPath {
    Find-Tool 'bun.exe' @(
        (Join-Path $env:ProgramFiles 'Bun\bun.exe'),
        (Join-Path $env:LOCALAPPDATA 'bun\bun.exe'),
        (Join-Path $env:USERPROFILE '.bun\bin\bun.exe')
    )
}

function Get-GostPath {
    Find-Tool 'gost.exe' @(
        (Join-Path $env:ProgramFiles 'gost\gost.exe'),
        (Join-Path $env:LOCALAPPDATA 'gost\gost.exe')
    )
}

function Get-WarpCliPath {
    $candidates = @()
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Cloudflare\Cloudflare WARP\warp-cli.exe') }
    $x86 = ${env:ProgramFiles(x86)}
    if ($x86) { $candidates += (Join-Path $x86 'Cloudflare\Cloudflare WARP\warp-cli.exe') }
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Cloudflare\Cloudflare WARP\warp-cli.exe') }
    Find-Tool 'warp-cli.exe' $candidates
}

function Get-BridgeHealth {
    try {
        return Invoke-RestMethod -Uri "$BridgeUrl/health" -TimeoutSec 5 -ErrorAction Stop
    } catch {
        return $null
    }
}

# Pool state as the bridge reports it. Pure: no side effects, so it can be tested.
function Get-PoolState {
    param($Health)
    $r = [pscustomobject]@{
        HasPool            = $false
        Enabled            = 0
        Cooling            = 0
        AllCooling         = $false
        MinCooldownMinutes = 0
    }
    if (-not $Health) { return $r }
    if (-not $Health.egress) { return $r }
    if (-not $Health.egress.proxy) { return $r }
    $pool = $Health.egress.proxy.pool
    if (-not $pool -or -not $pool.entries) { return $r }
    $entries = @($pool.entries | Where-Object { $_.enabled })
    if ($entries.Count -eq 0) { return $r }
    $cooling = @($entries | Where-Object { $_.cooldownMsLeft -gt 0 })
    $r.HasPool = $true
    $r.Enabled = $entries.Count
    $r.Cooling = $cooling.Count
    $r.AllCooling = ($cooling.Count -eq $entries.Count)
    if ($cooling.Count -gt 0) {
        $min = ($cooling | Measure-Object -Property cooldownMsLeft -Minimum).Minimum
        $r.MinCooldownMinutes = [int][math]::Floor([double]$min / 60000)
    }
    return $r
}

# Egress IP seen by the internet, through the given proxy when one is given.
# Empty string means the probe failed (tunnel down, DNS, timeout).
function Get-EgressIp {
    param([string]$Proxy)
    $a = @('-4', '-s', '--max-time', '10')
    if ($Proxy) { $a += @('--proxy', $Proxy) }
    $a += 'https://api.ipify.org'
    $out = & curl.exe @a 2>$null
    if (-not $out) { return '' }
    return (($out -join '').Trim())
}

function Test-TcpPort {
    param([int]$Port)
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $c.Connect('127.0.0.1', $Port)
        $c.Close()
        return $true
    } catch {
        return $false
    }
}

function Test-PidFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $raw = (Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue)
    if (-not $raw) { return $false }
    $procId = 0
    if (-not [int]::TryParse($raw.Trim(), [ref]$procId)) { return $false }
    return [bool](Get-Process -Id $procId -ErrorAction SilentlyContinue)
}

function Wait-ForPort {
    param([int]$Port, [int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-TcpPort -Port $Port) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

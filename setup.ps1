#Requires -Version 5.1
<#
  setup.ps1 — real installation. Called by install.ps1 once the archive is in
  %LOCALAPPDATA%\windows-free-quota\app. Safe to re-run: every step checks what
  already exists before installing anything.

  Installs: Bun (runs the bridge), gost (SOCKS5 -> HTTP in front of WARP),
  Cloudflare WARP (second egress IP), then the bridge, the OpenCode provider
  block and two scheduled tasks.
#>
[CmdletBinding()]
param(
    [switch]$SkipWarp,
    [switch]$WarpOnly,
    [switch]$NoTasks,
    [switch]$NoAgents,
    [string]$RepoUrl = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Pinned versions, verified on 2026-12-01 against the GitHub release assets.
$BunVersion = '1.4.5'
$BunUrl = "https://github.com/oven-sh/bun/releases/download/bun-v$BunVersion/bun-windows-x64.zip"
$GostVersion = '3.3.3'
$GostUrl = "https://github.com/go-gost/gost/releases/download/v$GostVersion/gost_${GostVersion}_windows_amd64.zip"
# Fallback only: winget is the normal path. URL and hash come from the winget
# manifest manifests/c/Cloudflare/Warp/26.9.3927.0.
$WarpMsiUrl = 'https://downloads.cloudflareclient.com/v1/download/windows/version/2026.9.3927.0'

$SourceDir = $PSScriptRoot
. (Join-Path $SourceDir 'src\common.ps1')

function Step {
    param([string]$Text)
    Write-Host "`n$Text" -ForegroundColor Cyan
}

function Ok {
    param([string]$Text)
    Write-Host "   ok  $Text" -ForegroundColor Green
}

function Warn {
    param([string]$Text)
    Write-Host "   !!  $Text" -ForegroundColor Yellow
}

function Add-ToMachinePath {
    param([string]$Dir)
    $current = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $parts = @()
    if ($current) { $parts = @($current.Split(';') | Where-Object { $_ -and $_.Trim() }) }
    if (-not ($parts | Where-Object { $_.TrimEnd('\') -ieq $Dir.TrimEnd('\') })) {
        [Environment]::SetEnvironmentVariable('Path', ((@($parts) + $Dir) -join ';'), 'Machine')
    }
    if (-not ($env:Path.Split(';') | Where-Object { $_.TrimEnd('\') -ieq $Dir.TrimEnd('\') })) {
        $env:Path = "$env:Path;$Dir"
    }
}

function Install-FromZip {
    param([string]$Url, [string]$ExeName, [string]$Destination)
    $tmp = Join-Path $env:TEMP ("ofq-x-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $zip = Join-Path $tmp 'pkg.zip'
        Invoke-WebRequest -Uri $Url -OutFile $zip -UseBasicParsing
        Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
        $exe = Get-ChildItem -LiteralPath $tmp -Recurse -Filter $ExeName | Select-Object -First 1
        if (-not $exe) { throw "$ExeName absent de l'archive $Url" }
        New-Item -ItemType Directory -Path (Split-Path -Parent $Destination) -Force | Out-Null
        Copy-Item -LiteralPath $exe.FullName -Destination $Destination -Force
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- 1. prerequisites --------------------------------------------------------

Step '[1/8] Verification du systeme'
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw "Architecture $($env:PROCESSOR_ARCHITECTURE) non supportee: ce paquet est x64 uniquement."
}
Ok "Windows x64, PowerShell $($PSVersionTable.PSVersion)"

if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
    Warn "curl.exe absent: les sondes de quota echoueront. Il vient avec Windows 10 1803+."
} else {
    Ok 'curl.exe present'
}

Initialize-DataDirs
Ok "Dossiers prets sous $DataDir"

# --- 2. Bun ------------------------------------------------------------------

Step '[2/8] Bun (moteur du bridge)'
$bun = Get-BunPath
if ($bun) {
    Ok "deja installe: $bun"
} else {
    $dest = Join-Path $env:ProgramFiles 'Bun'
    Install-FromZip -Url $BunUrl -ExeName 'bun.exe' -Destination (Join-Path $dest 'bun.exe')
    Add-ToMachinePath $dest
    $bun = Join-Path $dest 'bun.exe'
    Ok "installe: $bun (v$BunVersion)"
}

# --- 3. gost -----------------------------------------------------------------

Step '[3/8] gost (SOCKS5 WARP -> proxy HTTP)'
$gost = Get-GostPath
if ($gost) {
    Ok "deja installe: $gost"
} else {
    $dest = Join-Path $env:ProgramFiles 'gost'
    Install-FromZip -Url $GostUrl -ExeName 'gost.exe' -Destination (Join-Path $dest 'gost.exe')
    Add-ToMachinePath $dest
    $gost = Join-Path $dest 'gost.exe'
    Ok "installe: $gost (v$GostVersion)"
}

# --- 4. WARP -----------------------------------------------------------------

if ($SkipWarp) {
    Step '[4/8] WARP — ignore (-SkipWarp)'
    Warn 'le pool ne contiendra que la sortie directe'
} else {
    Step '[4/8] Cloudflare WARP'
    $warp = Get-WarpCliPath
    if ($warp) {
        Ok "deja installe: $warp"
    } else {
        $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
        if ($winget) {
            Write-Host '   installation par winget (Cloudflare.Warp)...'
            & winget install --id Cloudflare.Warp --exact --silent --disable-interactivity `
                --accept-package-agreements --accept-source-agreements 2>&1 | Out-Null
        }
        $warp = Get-WarpCliPath
        if (-not $warp) {
            Write-Host '   winget indisponible ou sans effet: MSI direct...'
            $msi = Join-Path $env:TEMP 'ofq-warp.msi'
            Invoke-WebRequest -Uri $WarpMsiUrl -OutFile $msi -UseBasicParsing
            $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$msi`"", '/qn', '/norestart') -Wait -PassThru
            Remove-Item -LiteralPath $msi -Force -ErrorAction SilentlyContinue
            if ($p.ExitCode -ne 0) { Warn "msiexec code $($p.ExitCode)" }
            Start-Sleep -Seconds 3
            $warp = Get-WarpCliPath
        }
        if (-not $warp) { throw "warp-cli.exe introuvable apres installation. Installe WARP a la main puis relance." }
        Ok "installe: $warp"
    }

    # Registration, proxy mode, connection. `mode proxy` turns WARP into a local
    # SOCKS5 endpoint on 40000; it is the only mode that exposes a proxy.
    & $warp --accept-tos registration show 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host '   enregistrement du client...'
        & $warp --accept-tos registration new 2>&1 | Out-Null
    }
    & $warp --accept-tos mode proxy 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "warp-cli refuse 'mode proxy' sur ce build. Ouvre l'app WARP, Preferences > Advanced > Mode = Proxy, puis relance setup.ps1."
    }
    & $warp --accept-tos connect 2>&1 | Out-Null

    if (-not (Wait-ForPort -Port 40000 -TimeoutSeconds 45)) {
        throw "WARP ne repond pas sur 127.0.0.1:40000. Ouvre l'app WARP et connecte-toi, puis relance setup.ps1."
    }
    $warpIp = Get-EgressIp -Proxy 'socks5h://127.0.0.1:40000'
    if ($warpIp) { Ok "WARP connecte, sortie $warpIp" } else { Warn 'WARP ecoute mais la sortie ne repond pas encore' }
}

# --- 5. bridge files ---------------------------------------------------------

Step '[5/8] Bridge (copie des fichiers)'
$srcBridge = Join-Path $SourceDir 'bridge'
if (-not (Test-Path -LiteralPath (Join-Path $srcBridge 'server.js'))) {
    throw "bridge\server.js absent de $SourceDir"
}
Copy-Item -Path (Join-Path $srcBridge '*') -Destination $BridgeDir -Recurse -Force
Ok "fichiers copies dans $BridgeDir"

$warpReady = $false
if (-not $SkipWarp) { $warpReady = (Get-WarpCliPath) -and (Test-TcpPort -Port 40000) }

$pool = @()
if ($warpReady) {
    $pool += @{ id = 'warp'; label = 'WARP (gost 8898)'; url = $WarpHttp }
}
if (-not $WarpOnly) {
    $pool += @{ id = 'host'; label = 'IP de la machine'; direct = $true }
}
if ($pool.Count -eq 0) {
    throw 'Aucune sortie disponible: WARP absent et -WarpOnly demande.'
}

$proxyPath = Join-Path $BridgeDir 'proxy.json'
if (Test-Path -LiteralPath $proxyPath) {
    $bak = "$proxyPath.bak." + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $proxyPath -Destination $bak -Force
    Ok "proxy.json existant sauvegarde en $(Split-Path -Leaf $bak)"
}
$proxyDoc = @{ pool = $pool; strategy = 'priority-failover' } | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText($proxyPath, $proxyDoc, (New-Object System.Text.UTF8Encoding($false)))
$labels = ($pool | ForEach-Object { $_.id }) -join ' -> '
Ok "pool ecrit: $labels (priority-failover)"

# --- 6. OpenCode provider ----------------------------------------------------

Step '[6/8] Configuration OpenCode'
$cfgDir = Join-Path $env:USERPROFILE '.config\opencode'
$cfgPath = Join-Path $cfgDir 'opencode.json'
$providerSrc = Join-Path $SourceDir 'config\opencode-provider.json'
$provider = Get-Content -LiteralPath $providerSrc -Raw | ConvertFrom-Json

if (-not (Test-Path -LiteralPath $cfgDir)) { New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null }

if (Test-Path -LiteralPath $cfgPath) {
    $bak = "$cfgPath.bak." + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $cfgPath -Destination $bak -Force
    Ok "config existante sauvegardee en $(Split-Path -Leaf $bak)"
    $doc = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
} else {
    $doc = [pscustomobject]@{ '$schema' = 'https://opencode.ai/config.json' }
    Ok "config creee: $cfgPath"
}

# OpenCode v1 uses `provider` (singular); v2 uses `providers`. Follow whatever
# the file already uses so an existing config keeps working.
$key = 'providers'
$names = @($doc.PSObject.Properties.Name)
if (-not ($names -contains 'providers')) {
    if ($names -contains 'provider') { $key = 'provider' }
}
if (-not (@($doc.PSObject.Properties.Name) -contains $key)) {
    $doc | Add-Member -NotePropertyName $key -NotePropertyValue ([pscustomobject]@{})
}
$doc.$key | Add-Member -NotePropertyName 'free-bridge' -NotePropertyValue $provider -Force

# --- prompt systeme, charge automatiquement au demarrage de chaque session ---
$agentsSrc = Join-Path $SourceDir 'config\AGENTS.md'
$agentsDst = Join-Path $cfgDir 'AGENTS.md'
if ($NoAgents) {
    Warn 'AGENTS.md non installe (-NoAgents)'
} elseif (Test-Path -LiteralPath $agentsSrc) {
    if (Test-Path -LiteralPath $agentsDst) {
        $bakA = "$agentsDst.bak." + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item -LiteralPath $agentsDst -Destination $bakA -Force
        Ok "AGENTS.md existant sauvegarde en $(Split-Path -Leaf $bakA)"
    }
    Copy-Item -LiteralPath $agentsSrc -Destination $agentsDst -Force
    # AGENTS.md du dossier de config est deja decouvert par OpenCode ;
    # `instructions` l'ajoute explicitement pour qu'il soit charge partout,
    # y compris dans un projet qui a son propre AGENTS.md.
    $current = @()
    if (@($doc.PSObject.Properties.Name) -contains 'instructions') { $current = @($doc.instructions) }
    if (-not ($current -contains $agentsDst)) { $current += $agentsDst }
    if (@($doc.PSObject.Properties.Name) -contains 'instructions') {
        $doc.instructions = $current
    } else {
        $doc | Add-Member -NotePropertyName 'instructions' -NotePropertyValue $current
    }
    Ok "AGENTS.md installe et declare dans 'instructions'"
}

$json = ConvertTo-ConfigJson $doc
[System.IO.File]::WriteAllText($cfgPath, $json, (New-Object System.Text.UTF8Encoding($false)))
Ok "provider 'free-bridge' ecrit sous '$key' (10 modeles, baseURL $BridgeUrl/v1)"

# --- 7. scheduled tasks ------------------------------------------------------

if ($NoTasks) {
    Step '[7/8] Taches planifiees — ignorees (-NoTasks)'
} else {
    Step '[7/8] Taches planifiees (demarrage a l ouverture de session)'
    $ps = (Get-Command powershell.exe).Source
    $stackScript = Join-Path $SourceDir 'src\stack.ps1'
    $rotatorScript = Join-Path $SourceDir 'src\rotator.ps1'
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

    $specs = @(
        @{ Name = 'OpenCodeFreeBridge'; Script = $stackScript; Desc = 'Bridge OpenAI-compatible local (127.0.0.1:20129) + gost vers WARP' },
        @{ Name = 'OpenCodeFreeRotator'; Script = $rotatorScript; Desc = 'Surveille le WARP et le quota, rotation gardee' }
    )
    foreach ($s in $specs) {
        $action = New-ScheduledTaskAction -Execute $ps -Argument (
            '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $s.Script
        )
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
        Register-ScheduledTask -TaskName $s.Name -Action $action -Trigger $trigger -Settings $settings `
            -Principal $principal -Description $s.Desc -Force | Out-Null
        Ok "$($s.Name) enregistree"
    }
}

# --- 8. start and verify -----------------------------------------------------

Step '[8/8] Demarrage et verification'
& (Join-Path $SourceDir 'src\stack.ps1') -Restart | Out-Null
if (-not (NoTasks)) { Start-ScheduledTask -TaskName 'OpenCodeFreeRotator' -ErrorAction SilentlyContinue | Out-Null }

$deadline = (Get-Date).AddSeconds(60)
$health = $null
while ((Get-Date) -lt $deadline) {
    $health = Get-BridgeHealth
    if ($health) { break }
    Start-Sleep -Seconds 2
}
if (-not $health) { throw "Le bridge ne repond pas sur $BridgeUrl/health. Voir $BridgeErr" }
Ok "bridge en ligne sur $BridgeUrl"

$modelProbe = ''
try {
    $models = Invoke-RestMethod -Uri "$BridgeUrl/v1/models" -TimeoutSec 10
    foreach ($m in $models.data) { if ($m.id) { $modelProbe = [string]$m.id; break } }
} catch { }

if ($modelProbe) {
    $tmp = Join-Path $env:TEMP ("ofq-check-" + [guid]::NewGuid().ToString('N') + '.json')
    $payload = @{ model = $modelProbe; max_tokens = 1; messages = @(@{ role = 'user'; content = 'ok' }) } |
        ConvertTo-Json -Depth 5 -Compress
    [System.IO.File]::WriteAllText($tmp, $payload, (New-Object System.Text.UTF8Encoding($false)))
    $code = (& curl.exe -s -o NUL -w '%{http_code}' --max-time 90 -H 'Content-Type: application/json' `
            --data-binary "@$tmp" "$BridgeUrl/v1/chat/completions" 2>$null) -join ''
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    if ($code.Trim() -eq '200') {
        Ok "requete reelle: 200 ($modelProbe) — le chemin complet fonctionne"
    } else {
        Warn "requete reelle: http=$($code.Trim()) — chaine installee, mais le quota amont refuse pour l'instant"
        Warn '  ce n est pas une erreur d installation: voir src\status.ps1 et le log du rotateur'
    }
} else {
    Warn 'liste de modeles indisponible: verification par requete reelle non faite'
}

Write-Host ''
Write-Host '== Installation terminee ==' -ForegroundColor Green
Write-Host ''
$statusPath = Join-Path $SourceDir 'src\status.ps1'
$rotPath = Join-Path $SourceDir 'src\rotator.ps1'
$uninstPath = Join-Path $SourceDir 'uninstall.ps1'
Write-Host "  Etat       : powershell -File `"$statusPath`""
Write-Host "  Rotation   : powershell -File `"$rotPath`" -Once"
Write-Host "  Desinstall : powershell -File `"$uninstPath`""
Write-Host ''
if ($RepoUrl) { Write-Host "  Source    : $RepoUrl" }
Write-Host '  Dans OpenCode, choisis un modele du provider "OpenCode Free Bridge".'
Write-Host ''

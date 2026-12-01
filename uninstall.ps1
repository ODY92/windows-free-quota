#Requires -Version 5.1
<#
  uninstall.ps1 — removes the tasks, the processes and (optionally) the files.
  WARP, gost and Bun are left installed by default: other software may use them,
  and removing WARP would drop the machine's own DNS protection.
#>
[CmdletBinding()]
param(
    [switch]$KeepData,
    [switch]$RemoveTools
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'src\common.ps1')

Write-Host ''
Write-Host '== Desinstallation ==' -ForegroundColor Cyan

foreach ($task in @('OpenCodeFreeRotator', 'OpenCodeFreeBridge')) {
    $t = Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    if ($t) {
        Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
        Write-Host "   tache $task supprimee"
    }
}

foreach ($pair in @(@{ File = 'bridge.pid'; Label = 'bridge' }, @{ File = 'gost.pid'; Label = 'gost' })) {
    $pidFile = Join-Path $StateDir $pair.File
    if (Test-PidFile -Path $pidFile) {
        $procId = [int](Get-Content -LiteralPath $pidFile -Raw).Trim()
        Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        Write-Host "   $($pair.Label) arrete (pid $procId)"
    }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
}

# Config: drop only our provider block, keep everything else.
$cfgPath = Join-Path (Join-Path $env:USERPROFILE '.config\opencode') 'opencode.json'
$agentsPath = Join-Path (Join-Path $env:USERPROFILE '.config\opencode') 'AGENTS.md'
if (Test-Path -LiteralPath $cfgPath) {
    $bak = "$cfgPath.bak." + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $cfgPath -Destination $bak -Force
    try {
        $doc = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
        foreach ($key in @('providers', 'provider')) {
            if (@($doc.PSObject.Properties.Name) -contains $key) {
                $doc.$key.PSObject.Properties.Remove('free-bridge')
            }
        }
        if (@($doc.PSObject.Properties.Name) -contains 'instructions') {
            $kept = @($doc.instructions | Where-Object { $_ -ne $agentsPath })
            $doc.instructions = $kept
        }
        [System.IO.File]::WriteAllText($cfgPath, (ConvertTo-ConfigJson $doc), (New-Object System.Text.UTF8Encoding($false)))
        Write-Host "   provider 'free-bridge' retire de opencode.json (sauvegarde $(Split-Path -Leaf $bak))"
    } catch {
        Write-Host "   opencode.json illisible, non modifie. Sauvegarde: $bak"
    }
}

if (Test-Path -LiteralPath $agentsPath) {
    Remove-Item -LiteralPath $agentsPath -Force -ErrorAction SilentlyContinue
    Write-Host "   AGENTS.md retire de $agentsPath"
}

if ($RemoveTools) {
    foreach ($path in @(
            (Join-Path $env:ProgramFiles 'gost'),
            (Join-Path $env:ProgramFiles 'Bun')
        )) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "   supprime: $path"
        }
    }
    Write-Host '   WARP n est jamais desinstalle automatiquement (composant systeme).'
}

if ($KeepData) {
    Write-Host "   fichiers conserves dans $DataDir"
} else {
    if (Test-Path -LiteralPath $DataDir) {
        Remove-Item -LiteralPath $DataDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "   supprime: $DataDir"
    }
}

Write-Host ''
Write-Host 'Termine.' -ForegroundColor Green
Write-Host ''

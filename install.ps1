#Requires -Version 5.1
<#
  install.ps1 — bootstrapper, one command.

  Downloads the repository archive, unpacks it under
  %LOCALAPPDATA%\windows-free-quota\app, then hands over to setup.ps1.
  Elevates itself because Bun, gost and WARP land in Program Files.

  One command (elevation prompt follows):
    powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/ODY92/windows-free-quota/main/install.ps1 -OutFile $env:TEMP\ofq-install.ps1; & $env:TEMP\ofq-install.ps1"
#>
[CmdletBinding()]
param(
    [string]$Repo = 'ODY92/windows-free-quota',
    [string]$Ref = 'main',
    [switch]$SkipWarp,
    [switch]$WarpOnly,
    [switch]$NoTasks,
    [switch]$NoAgents
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$OneLiner = 'powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/' + $Repo + '/' + $Ref + '/install.ps1 -OutFile $env:TEMP\ofq-install.ps1; & $env:TEMP\ofq-install.ps1"'

if (-not (Test-Admin)) {
    $self = $PSCommandPath
    if (-not $self -or -not (Test-Path -LiteralPath $self)) {
        Write-Host "Ce script doit tourner depuis un fichier pour pouvoir s'elever en administrateur." -ForegroundColor Yellow
        Write-Host 'Lance exactement :'
        Write-Host "  $OneLiner"
        exit 1
    }
    Write-Host 'Demande des droits administrateur...' -ForegroundColor Cyan
    $forward = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$self`"", '-Repo', $Repo, '-Ref', $Ref)
    if ($SkipWarp) { $forward += '-SkipWarp' }
    if ($WarpOnly) { $forward += '-WarpOnly' }
    if ($NoTasks) { $forward += '-NoTasks' }
    if ($NoAgents) { $forward += '-NoAgents' }
    $proc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -PassThru -Wait -ArgumentList $forward
    exit $proc.ExitCode
}

$DataRoot = Join-Path $env:LOCALAPPDATA 'windows-free-quota'
$AppDir = Join-Path $DataRoot 'app'
$stage = Join-Path $env:TEMP ("ofq-" + [guid]::NewGuid().ToString('N'))

Write-Host ''
Write-Host '== OpenCode free quota — installation ==' -ForegroundColor Cyan
Write-Host "   depot    : $Repo ($Ref)"
Write-Host "   cible    : $DataRoot"

try {
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    $zip = Join-Path $stage 'repo.zip'
    $url = "https://github.com/$Repo/archive/refs/heads/$Ref.zip"
    Write-Host "`n[1/3] Telechargement de l'archive..." -ForegroundColor Cyan
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing

    Write-Host '[2/3] Extraction...' -ForegroundColor Cyan
    Expand-Archive -LiteralPath $zip -DestinationPath $stage -Force
    $inner = Get-ChildItem -LiteralPath $stage -Directory | Select-Object -First 1
    if (-not $inner) { throw "Archive inattendue: aucun dossier a la racine." }
    if (-not (Test-Path -LiteralPath (Join-Path $inner.FullName 'setup.ps1'))) {
        throw "setup.ps1 absent de l'archive. Le depot ne correspond pas a l'installeur."
    }

    # Only the program folder is replaced. Bridge config and state live in
    # ..\bridge and ..\state, so a reinstall keeps the running setup.
    if (Test-Path -LiteralPath $AppDir) { Remove-Item -LiteralPath $AppDir -Recurse -Force }
    New-Item -ItemType Directory -Path $AppDir -Force | Out-Null
    Copy-Item -Path (Join-Path $inner.FullName '*') -Destination $AppDir -Recurse -Force

    Write-Host '[3/3] Installation des composants...' -ForegroundColor Cyan
    $setupArgs = @{ RepoUrl = "https://github.com/$Repo" }
    if ($SkipWarp) { $setupArgs['SkipWarp'] = $true }
    if ($WarpOnly) { $setupArgs['WarpOnly'] = $true }
    if ($NoTasks) { $setupArgs['NoTasks'] = $true }
    if ($NoAgents) { $setupArgs['NoAgents'] = $true }
    & (Join-Path $AppDir 'setup.ps1') @setupArgs
} finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
}

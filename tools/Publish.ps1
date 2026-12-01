#requires -Version 5.1
<#
    Publishes the FrameLab bootstrap.

    Preferred flow (GitHub Releases):
      1. tools\Build.ps1
      2. tools\Publish.ps1 -Repo <utente>/<repo> -Tag v2.0.0

    The stable one-liner is:
      irm https://github.com/<utente>/<repo>/releases/latest/download/win.ps1 | iex

    Without gh installed the script prints the manual steps.
#>
[CmdletBinding()]
param(
    [string]$Repo = '',
    [string]$Tag = '',
    [switch]$Draft,
    [switch]$Check
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$dist = Join-Path $root 'dist'
$brand = Get-Content -LiteralPath (Join-Path $root 'app\data\brand.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$version = [string]$brand.version
$name = [string]$brand.name
if (-not $Tag) { $Tag = 'v' + $version }

$win = Join-Path $dist 'win.ps1'
$zip = Join-Path $dist ("{0}-{1}.zip" -f $name, $version)
if (-not (Test-Path -LiteralPath $win)) { throw 'dist\win.ps1 mancante. Esegui prima tools\Build.ps1.' }
if (-not (Test-Path -LiteralPath $zip)) { throw ('{0} mancante. Esegui prima tools\Build.ps1.' -f $zip) }

$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
$gh = Get-Command gh -ErrorAction SilentlyContinue

Write-Host ("{0} {1}" -f $name, $version) -ForegroundColor Cyan
Write-Host ('Bootstrap : {0} ({1:N1} KB)' -f $win, ((Get-Item -LiteralPath $win).Length / 1KB))
Write-Host ('Pacchetto : {0} ({1:N1} KB)' -f $zip, ((Get-Item -LiteralPath $zip).Length / 1KB))
Write-Host ('SHA256    : {0}' -f $hash)
Write-Host ''

if ($Check -or -not $gh) {
    if (-not $gh) {
        Write-Host 'gh (GitHub CLI) non installato. Pubblicazione manuale:' -ForegroundColor Yellow
        Write-Host '  1. Crea una release su https://github.com/<utente>/<repo>/releases/new'
        Write-Host ('     Tag: {0}' -f $Tag)
        Write-Host ('  2. Allega {0}' -f (Split-Path -Leaf $zip))
        Write-Host ('  3. Allega {0}' -f (Split-Path -Leaf $win))
        Write-Host ''
        Write-Host 'One-liner stabile dopo la pubblicazione:'
        Write-Host ('  irm https://github.com/<utente>/<repo>/releases/latest/download/win.ps1 | iex') -ForegroundColor Green
    } else {
        Write-Host 'gh disponibile. Per pubblicare:' -ForegroundColor Green
        Write-Host ('  tools\Publish.ps1 -Repo <utente>/<repo> -Tag {0}' -f $Tag)
    }
    return
}

if (-not $Repo) {
    throw 'Specifica -Repo <utente>/<repo>.'
}

$notes = @"
$name $version

- Piano energetico hardware-aware (Intel, AMD, X3D, laptop AC/DC)
- Catalogo tweak reversibile con backup registro e sessioni JSON
- Rilevamento giochi Steam/Epic/Riot/Battle.net
- Nessuna telemetria, nessuna disattivazione di VBS/HVCI/Defender

Installazione:
irm https://github.com/$Repo/releases/latest/download/win.ps1 | iex
"@

$args = @(
    'release', 'create', $Tag,
    '--repo', $Repo,
    '--title', ("{0} {1}" -f $name, $version),
    '--notes', $notes
)
if ($Draft) { $args += '--draft' }
$args += $zip
$args += $win

Write-Host ('Creazione release {0} su {1}...' -f $Tag, $Repo)
& gh @args
if ($LASTEXITCODE -ne 0) { throw ('gh release create ha restituito {0}' -f $LASTEXITCODE) }

Write-Host ''
Write-Host 'Pubblicato. One-liner:' -ForegroundColor Green
Write-Host ('  irm https://github.com/{0}/releases/latest/download/win.ps1 | iex' -f $Repo)
Write-Host ''
Write-Host 'Aggiorna website e installUrl in app\data\brand.json, poi ricostruisci se vuoi che l''app mostri l''URL definitivo.'

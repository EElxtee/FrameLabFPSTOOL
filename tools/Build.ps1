#requires -Version 5.1
<#
    FrameLab build pipeline.

    Produces:
      dist\FrameLab-<version>.zip   portable package
      dist\win.ps1                  self-contained one-liner bootstrap
      FrameLab.exe                  native launcher (root, for local runs)

    Usage:
      powershell -NoProfile -ExecutionPolicy Bypass -File tools\Build.ps1
#>
[CmdletBinding()]
param(
    [switch]$SkipExe,
    [switch]$SkipValidate
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$app = Join-Path $root 'app'
$dist = Join-Path $root 'dist'
$stage = Join-Path $dist 'stage'
$assets = Join-Path $app 'assets'

$brand = Get-Content -LiteralPath (Join-Path $app 'data\brand.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$version = [string]$brand.version
$name = [string]$brand.name
if (-not $version) { throw 'brand.json: campo version mancante.' }
if (-not $name) { $name = 'FrameLab' }

Write-Host ("=== {0} {1} ===" -f $name, $version) -ForegroundColor Cyan

if (-not $SkipValidate) {
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $app 'modules') -Filter '*.psm1')) {
        $tokens = $null
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors) | Out-Null
        if (@($errors).Count -gt 0) {
            throw ("Errore di sintassi in {0}: {1} (riga {2})" -f $file.Name, $errors[0].Message, $errors[0].Extent.StartLineNumber)
        }
    }
    foreach ($json in @(Get-ChildItem -LiteralPath (Join-Path $app 'data') -Filter '*.json')) {
        Get-Content -LiteralPath $json.FullName -Raw -Encoding UTF8 | ConvertFrom-Json | Out-Null
    }
    foreach ($xaml in @(Get-ChildItem -LiteralPath (Join-Path $app 'ui') -Filter '*.xaml')) {
        [xml](Get-Content -LiteralPath $xaml.FullName -Raw -Encoding UTF8) | Out-Null
    }
    Write-Host 'Validazione sorgenti OK' -ForegroundColor Green
}

$icon = Join-Path $assets 'FrameLab.ico'
if (-not (Test-Path -LiteralPath $icon)) {
    Write-Host 'Generazione icona...'
    & (Join-Path $PSScriptRoot 'New-Icon.ps1')
}

$exeOut = Join-Path $root ($name + '.exe')
if (-not $SkipExe) {
    $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $csc)) {
        $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
    }
    if (-not (Test-Path -LiteralPath $csc)) { throw 'csc.exe non trovato: .NET Framework 4 richiesto.' }
    $needExe = $true
    if (Test-Path -LiteralPath $exeOut) {
        $exeTime = (Get-Item -LiteralPath $exeOut).LastWriteTimeUtc
        $srcTime = (Get-Item -LiteralPath (Join-Path $PSScriptRoot 'Launcher.cs')).LastWriteTimeUtc
        $manTime = (Get-Item -LiteralPath (Join-Path $PSScriptRoot 'app.manifest')).LastWriteTimeUtc
        $icoTime = (Get-Item -LiteralPath $icon).LastWriteTimeUtc
        $needExe = ($srcTime -gt $exeTime) -or ($manTime -gt $exeTime) -or ($icoTime -gt $exeTime)
    }
    if ($needExe) {
        Write-Host 'Compilazione FrameLab.exe...'
        & $csc /nologo /target:winexe /platform:anycpu /optimize+ `
            /win32icon:$icon `
            /win32manifest:(Join-Path $PSScriptRoot 'app.manifest') `
            /out:$exeOut `
            (Join-Path $PSScriptRoot 'Launcher.cs') | Out-Null
        if ($LASTEXITCODE -ne 0) { throw ('csc.exe ha restituito {0}' -f $LASTEXITCODE) }
    }
    if (-not (Test-Path -LiteralPath $exeOut)) { throw 'FrameLab.exe non generato.' }
}

if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
$pkg = Join-Path $stage $name
$appStage = Join-Path $pkg 'app'
New-Item -ItemType Directory -Path $appStage -Force | Out-Null

Copy-Item -LiteralPath $exeOut -Destination $pkg
Copy-Item -LiteralPath (Join-Path $app 'FrameLab.ps1') -Destination $appStage
foreach ($dir in @('modules', 'ui', 'data', 'assets')) {
    Copy-Item -LiteralPath (Join-Path $app $dir) -Destination (Join-Path $appStage $dir) -Recurse
}
$pngPreview = Join-Path $appStage 'assets\FrameLab.png'
if (Test-Path -LiteralPath $pngPreview) { Remove-Item -LiteralPath $pngPreview -Force }
foreach ($extra in @('README.md', 'LICENSE.txt')) {
    $p = Join-Path $root $extra
    if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination $pkg }
}

if (-not (Test-Path -LiteralPath $dist)) { New-Item -ItemType Directory -Path $dist -Force | Out-Null }
$zip = Join-Path $dist ("{0}-{1}.zip" -f $name, $version)
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory(
    $stage,
    $zip,
    [System.IO.Compression.CompressionLevel]::Optimal,
    $false)

$bytes = [System.IO.File]::ReadAllBytes($zip)
$sha = [System.Security.Cryptography.SHA256]::Create()
try {
    $hash = (($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '')
} finally { $sha.Dispose() }
$b64 = [Convert]::ToBase64String($bytes)

$sb = New-Object System.Text.StringBuilder
for ($i = 0; $i -lt $b64.Length; $i += 120) {
    $len = [Math]::Min(120, $b64.Length - $i)
    [void]$sb.AppendLine($b64.Substring($i, $len))
}
$payload = $sb.ToString().TrimEnd()

$template = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'win.template.ps1') -Raw -Encoding UTF8
$bootstrap = $template.Replace('@@VERSION@@', $version).Replace('@@HASH@@', $hash).Replace('@@PAYLOAD@@', $payload)
$win = Join-Path $dist 'win.ps1'
[System.IO.File]::WriteAllText($win, $bootstrap, (New-Object System.Text.UTF8Encoding($false)))

$tokens = $null
$errors = $null
[System.Management.Automation.Language.Parser]::ParseFile($win, [ref]$tokens, [ref]$errors) | Out-Null
if (@($errors).Count -gt 0) {
    throw ("win.ps1 generato non valido: {0} (riga {1})" -f $errors[0].Message, $errors[0].Extent.StartLineNumber)
}

Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host ('Pacchetto : {0} ({1:N1} KB)' -f $zip, ((Get-Item -LiteralPath $zip).Length / 1KB))
Write-Host ('Bootstrap : {0} ({1:N1} KB)' -f $win, ((Get-Item -LiteralPath $win).Length / 1KB))
Write-Host ('SHA256    : {0}' -f $hash)
Write-Host ('Versione  : {0}' -f $version)
Write-Host 'Build completata.' -ForegroundColor Green

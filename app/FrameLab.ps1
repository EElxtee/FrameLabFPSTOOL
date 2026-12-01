#requires -Version 5.1
<#
    FrameLab entry point.
    Launched by dist\win.ps1 as a hidden STA process, or directly for
    development. Never terminates the caller shell: every failure path uses
    return, not exit.
#>
[CmdletBinding()]
param(
    [switch]$Preview,
    [switch]$Elevated,
    [switch]$Screenshot,
    [string]$Page = 'dashboard',
    [string]$ScreenshotPath = '',
    [switch]$NoMutex
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSCommandPath
$modules = Join-Path $root 'modules'

try {
    Import-Module (Join-Path $modules 'FrameLab.Core.psm1') -Force
    Import-Module (Join-Path $modules 'FrameLab.Hardware.psm1') -Force
    Import-Module (Join-Path $modules 'FrameLab.Engine.psm1') -Force
    Import-Module (Join-Path $modules 'FrameLab.UI.psm1') -Force
} catch {
    try {
        Add-Type -AssemblyName PresentationFramework
        [System.Windows.MessageBox]::Show(("FrameLab non riesce a caricare i moduli.`n`n{0}" -f $_.Exception.Message), 'FrameLab', 'OK', 'Error') | Out-Null
    } catch { }
    return
}

Set-FLEntryPath -Path $PSCommandPath

# WPF requires an STA thread. The bootstrap already passes -STA; this is a
# safety net for direct launches from a normal console.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', ('"{0}"' -f $PSCommandPath))
    if ($Preview) { $args += '-Preview' }
    if ($Elevated) { $args += '-Elevated' }
    if ($Screenshot) { $args += '-Screenshot'; $args += '-Page'; $args += $Page }
    if ($ScreenshotPath) { $args += '-ScreenshotPath'; $args += ('"{0}"' -f $ScreenshotPath) }
    try { Start-Process -FilePath $exe -ArgumentList $args | Out-Null } catch { }
    return
}

$isAdmin = $false
try { $isAdmin = Test-FLAdmin } catch { $isAdmin = $false }

$previewMode = [bool]$Preview
if (-not $isAdmin) { $previewMode = $true }
if ($env:FRAMELAB_PREVIEW -eq '1') { $previewMode = $true }

try {
    $paths = Initialize-FLEnvironment -Preview:$previewMode -Force
    Initialize-FLLog -Name 'app' -Preview:$previewMode
} catch { $paths = $null }

$pidFiles = @()
if (-not $NoMutex -and -not $Screenshot) {
    $single = $true
    try { $single = Initialize-FLSingleInstance -Preview:$previewMode } catch { $single = $true }
    if (-not $single) {
        try {
            Add-Type -AssemblyName PresentationFramework
            [System.Windows.MessageBox]::Show('FrameLab e gia in esecuzione.', 'FrameLab', 'OK', 'Information') | Out-Null
        } catch { }
        return
    }
}

if ($null -ne $paths) {
    $pidFiles += (Join-Path $env:LOCALAPPDATA 'FrameLab\app.pid')
    $pidFiles += (Join-Path $paths.Base 'app.pid')
    $pidFiles = @($pidFiles | Select-Object -Unique)
    foreach ($pf in $pidFiles) {
        try {
            $dir = Split-Path -Parent $pf
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Set-Content -LiteralPath $pf -Value $PID -Encoding ASCII
        } catch { }
    }
}

try {
    Start-FLApp -Preview:$previewMode -Screenshot:$Screenshot -Page $Page -ScreenshotPath $ScreenshotPath
} catch {
    try { Write-FLException -Context 'Avvio UI' -ErrorRecord $_ } catch { }
    if (-not $Screenshot) {
        try {
            Add-Type -AssemblyName PresentationFramework
            [System.Windows.MessageBox]::Show(("FrameLab si e chiuso in modo imprevisto.`n`n{0}`n`nLog: {1}" -f $_.Exception.Message, (Get-FLPaths).Logs), 'FrameLab', 'OK', 'Error') | Out-Null
        } catch { }
    }
} finally {
    try { Close-FLSingleInstance } catch { }
    foreach ($pf in $pidFiles) {
        try {
            if (Test-Path -LiteralPath $pf) {
                $stored = (Get-Content -LiteralPath $pf -Raw).Trim()
                if ($stored -eq [string]$PID) { Remove-Item -LiteralPath $pf -Force -ErrorAction SilentlyContinue }
            }
        } catch { }
    }
}

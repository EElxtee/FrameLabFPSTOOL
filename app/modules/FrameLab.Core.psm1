#requires -Version 5.1
<#
    FrameLab Core
    -------------
    Foundation layer: paths, logging, settings, registry access, backup
    sessions, restore engine, elevation and process helpers.

    Everything here is hardware-agnostic. Nothing in this file assumes a
    specific CPU, GPU, Windows build or locale.
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Module state
# ---------------------------------------------------------------------------
$script:AppRoot      = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$script:Brand        = $null
$script:Paths        = $null
$script:Settings     = $null
$script:LogFile      = $null
$script:SessionLog   = $null
$script:LogSink      = $null
$script:IsPreview    = $false
$script:IsElevated   = $false
$script:Mutex        = $null
$script:SessionCache = $null

$script:RegHives = @{
    'HKLM' = [Microsoft.Win32.RegistryHive]::LocalMachine
    'HKCU' = [Microsoft.Win32.RegistryHive]::CurrentUser
    'HKCR' = [Microsoft.Win32.RegistryHive]::ClassesRoot
    'HKU'  = [Microsoft.Win32.RegistryHive]::Users
    'HKCC' = [Microsoft.Win32.RegistryHive]::CurrentConfig
}

# ---------------------------------------------------------------------------
# Brand / paths
# ---------------------------------------------------------------------------
function Get-FLBrand {
    if ($script:Brand) { return $script:Brand }
    $file = Join-Path $script:AppRoot 'data\brand.json'
    $default = [pscustomobject]@{
        name        = 'FrameLab'
        product     = 'FrameLab Pro'
        version     = '2.0.0'
        tagline     = 'Precision tuning for competitive gaming'
        website     = 'https://framelab.pro'
        installUrl  = 'https://framelab.pro/win'
        supportEmail= 'support@framelab.pro'
        publisher   = 'FrameLab'
        copyright   = '(c) 2026 FrameLab'
    }
    if (Test-Path -LiteralPath $file) {
        try {
            $loaded = Read-FLJson -Path $file
            foreach ($p in $default.PSObject.Properties) {
                if ($null -ne $loaded.PSObject.Properties[$p.Name]) {
                    $default.($p.Name) = [string]$loaded.($p.Name)
                }
            }
        } catch {
            # Brand file must never prevent the app from starting.
        }
    }
    $script:Brand = $default
    return $script:Brand
}

function Initialize-FLEnvironment {
    param(
        [switch]$Preview,
        [switch]$Force
    )

    if ($script:Paths -and -not $Force) { return $script:Paths }

    $script:IsPreview = [bool]$Preview
    $brand = Get-FLBrand

    if ($Preview) {
        $base = Join-Path $env:LOCALAPPDATA 'FrameLabPreview'
    } else {
        $base = Join-Path $env:ProgramData 'FrameLab'
    }

    $paths = [pscustomobject]@{
        Base        = $base
        Logs        = Join-Path $base 'logs'
        Sessions    = Join-Path $base 'sessions'
        Backups     = Join-Path $base 'backups'
        Cache       = Join-Path $base 'cache'
        Settings    = Join-Path $base 'settings.json'
        License     = Join-Path $base 'license.json'
        Trial       = Join-Path $base 'trial.json'
        Reports     = Join-Path $base 'reports'
    }

    foreach ($dir in @($paths.Base, $paths.Logs, $paths.Sessions, $paths.Backups, $paths.Cache, $paths.Reports)) {
        if (-not (Test-Path -LiteralPath $dir)) {
            try { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            catch {
                # Last-resort fallback: user-writable location. This keeps the
                # UI usable even when ProgramData is locked down by policy.
                $fallback = Join-Path $env:LOCALAPPDATA 'FrameLab'
                $paths.Base = $fallback
                $paths.Logs = Join-Path $fallback 'logs'
                $paths.Sessions = Join-Path $fallback 'sessions'
                $paths.Backups = Join-Path $fallback 'backups'
                $paths.Cache = Join-Path $fallback 'cache'
                $paths.Settings = Join-Path $fallback 'settings.json'
                $paths.License = Join-Path $fallback 'license.json'
                $paths.Trial = Join-Path $fallback 'trial.json'
                $paths.Reports = Join-Path $fallback 'reports'
                foreach ($d2 in @($paths.Base, $paths.Logs, $paths.Sessions, $paths.Backups, $paths.Cache, $paths.Reports)) {
                    if (-not (Test-Path -LiteralPath $d2)) { New-Item -ItemType Directory -Path $d2 -Force | Out-Null }
                }
                break
            }
        }
    }

    $script:Paths = $paths
    return $paths
}

function Get-FLPaths {
    if (-not $script:Paths) { Initialize-FLEnvironment | Out-Null }
    return $script:Paths
}

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------
function Get-FLTimestamp {
    param([switch]$ForFile)
    if ($ForFile) { return (Get-Date).ToString('yyyyMMdd-HHmmss') }
    return (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
}

function Get-FLShortHash {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        return (($hash[0..5] | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally {
        $sha.Dispose()
    }
}

function Get-FLFileHash {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Format-FLBytes {
    param([double]$Bytes)
    if ($null -eq $Bytes -or $Bytes -lt 0) { return 'n/d' }
    if ($Bytes -ge 1TB) { return ('{0:N1} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N0} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function ConvertTo-FLSlug {
    param([string]$Text)
    if (-not $Text) { return 'item' }
    $s = $Text.ToLowerInvariant()
    $s = [regex]::Replace($s, '[^a-z0-9]+', '-')
    $s = $s.Trim('-')
    if ($s.Length -gt 40) { $s = $s.Substring(0, 40).Trim('-') }
    if (-not $s) { $s = 'item' }
    return $s
}

function Read-FLJson {
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$Depth = 40
    )
    if (-not (Test-Path -LiteralPath $Path)) { throw "File non trovato: $Path" }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}

function Write-FLJson {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Object,
        [int]$Depth = 40
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $json = $Object | ConvertTo-Json -Depth $Depth
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-FLFreeSpace {
    param([string]$Drive = $env:SystemDrive)
    try {
        $d = Get-PSDrive -Name $Drive.TrimEnd(':') -ErrorAction Stop
        return [pscustomobject]@{
            Used  = [double]$d.Used
            Free  = [double]$d.Free
            Total = [double]($d.Used + $d.Free)
        }
    } catch {
        return [pscustomobject]@{ Used = 0; Free = 0; Total = 0 }
    }
}

function Test-FLAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Set-FLEntryPath {
    param([string]$Path)
    $script:EntryPath = $Path
}

function Start-FLElevated {
    param([string[]]$ExtraArgs = @())
    $entry = $script:EntryPath
    if (-not $entry) { $entry = $PSCommandPath }
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $args = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden',
        '-File', ('"{0}"' -f $entry), '-Elevated'
    )
    if ($ExtraArgs.Count -gt 0) { $args += $ExtraArgs }
    try {
        Start-Process -FilePath $exe -Verb RunAs -ArgumentList $args -ErrorAction Stop | Out-Null
        return $true
    } catch {
        return $false
    }
}

function Initialize-FLSingleInstance {
    param([switch]$Preview)
    $name = if ($Preview) { 'Local\FrameLabPreview' } else { 'Global\FrameLab' }
    try {
        $created = $false
        $mutex = New-Object System.Threading.Mutex($true, $name, [ref]$created)
        if (-not $created) {
            $mutex.Dispose()
            return $false
        }
        $script:Mutex = $mutex
        return $true
    } catch {
        # If the mutex cannot be created, never block the app: better to run
        # twice than to fail to start.
        return $true
    }
}

function Close-FLSingleInstance {
    if ($script:Mutex) {
        try { $script:Mutex.ReleaseMutex() } catch { }
        try { $script:Mutex.Dispose() } catch { }
        $script:Mutex = $null
    }
}

function Invoke-FLNative {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSeconds = 0
    )
    $out = ''
    $code = 0
    try {
        if ($TimeoutSeconds -gt 0) {
            $p = Start-Process -FilePath $FilePath -ArgumentList $Arguments -NoNewWindow -PassThru -RedirectStandardOutput ([IO.Path]::GetTempFileName()) -RedirectStandardError ([IO.Path]::GetTempFileName())
            if (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
                try { $p.Kill() } catch { }
                return [pscustomobject]@{ ExitCode = -1; Output = 'Timeout' }
            }
            $code = $p.ExitCode
        } else {
            $out = (& $FilePath @Arguments 2>&1 | Out-String)
            $code = $LASTEXITCODE
        }
    } catch {
        $out = $_.Exception.Message
        $code = -1
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $out.Trim() }
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
function Initialize-FLLog {
    param(
        [string]$Name = 'framelab',
        [switch]$Preview
    )
    $paths = Get-FLPaths
    $file = Join-Path $paths.Logs ("{0}.log" -f $Name)
    if (Test-Path -LiteralPath $file) {
        try {
            $len = (Get-Item -LiteralPath $file).Length
            if ($len -gt 4MB) {
                $old = "$file.1"
                if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force }
                Move-Item -LiteralPath $file -Destination $old -Force
            }
        } catch { }
    }
    $script:LogFile = $file
    if ($Preview) {
        Write-FLLog -Level 'INFO' -Message 'Sessione DEMO: nessuna modifica verra applicata al sistema.'
    }
}

function Set-FLLogSink {
    param([scriptblock]$Sink)
    $script:LogSink = $Sink
}

function Write-FLLog {
    param(
        [ValidateSet('INFO','OK','WARN','ERR','DEBUG','STEP')]
        [string]$Level = 'INFO',
        [Parameter(Mandatory)][string]$Message,
        [string]$Category = ''
    )
    $entry = [pscustomobject]@{
        Time     = Get-Date
        Level    = $Level
        Message  = $Message
        Category = $Category
    }
    $line = '[{0}] [{1}] {2}' -f $entry.Time.ToString('yyyy-MM-dd HH:mm:ss'), $Level.PadRight(4), $Message
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
    }
    if ($script:SessionLog) {
        try { Add-Content -LiteralPath $script:SessionLog -Value $line -Encoding UTF8 } catch { }
    }
    if ($script:LogSink) {
        try { & $script:LogSink $entry } catch { }
    }
}

function Write-FLException {
    param(
        [Parameter(Mandatory)][string]$Context,
        [Parameter(Mandatory)]$ErrorRecord
    )
    $msg = "${Context}: $($ErrorRecord.Exception.Message)"
    Write-FLLog -Level 'ERR' -Message $msg
    if ($ErrorRecord.ScriptStackTrace) {
        Write-FLLog -Level 'DEBUG' -Message $ErrorRecord.ScriptStackTrace
    }
}

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
function Get-FLDefaultSettings {
    return [pscustomobject]@{
        AutoRestorePoint = $true
        ConfirmApply     = $true
        DryRun           = $false
        ShowAdvanced     = $false
        CloseAppsAfter   = $false
        CreateShortcut   = $false
        Accent           = 'violet'
        FirstRun         = $true
        LastPage         = 'dashboard'
    }
}

function Get-FLSettings {
    if ($script:Settings) { return $script:Settings }
    $defaults = Get-FLDefaultSettings
    $paths = Get-FLPaths
    if (Test-Path -LiteralPath $paths.Settings) {
        try {
            $saved = Read-FLJson -Path $paths.Settings
            foreach ($p in $defaults.PSObject.Properties) {
                if ($null -ne $saved.PSObject.Properties[$p.Name]) {
                    $val = $saved.($p.Name)
                    if ($val -is [bool]) { $defaults.($p.Name) = $val }
                    elseif ($val -is [string]) { $defaults.($p.Name) = $val }
                    elseif ($val -is [int] -or $val -is [long]) { $defaults.($p.Name) = $val }
                }
            }
        } catch {
            Write-FLLog -Level 'WARN' -Message "Impostazioni non leggibili, uso i valori predefiniti."
        }
    }
    $script:Settings = $defaults
    return $script:Settings
}

function Save-FLSettings {
    param($Settings)
    if ($Settings) { $script:Settings = $Settings }
    if (-not $script:Settings) { return }
    try {
        Write-FLJson -Path (Get-FLPaths).Settings -Object $script:Settings
    } catch {
        Write-FLLog -Level 'WARN' -Message "Impossibile salvare le impostazioni: $($_.Exception.Message)"
    }
}

function Get-FLSetting {
    param([Parameter(Mandatory)][string]$Name)
    $s = Get-FLSettings
    if ($null -ne $s.PSObject.Properties[$Name]) { return $s.$Name }
    return $null
}

function Set-FLSetting {
    param(
        [Parameter(Mandatory)][string]$Name,
        $Value
    )
    $s = Get-FLSettings
    if ($null -ne $s.PSObject.Properties[$Name]) {
        $s.$Name = $Value
        Save-FLSettings -Settings $s
    }
}

# ---------------------------------------------------------------------------
# Registry layer
# ---------------------------------------------------------------------------
function Split-FLRegistryPath {
    param([Parameter(Mandatory)][string]$Path)
    if ($Path -notmatch '^(HKLM|HKCU|HKCR|HKU|HKCC)\\(.+)$') {
        throw "Percorso di registro non valido: $Path"
    }
    return [pscustomobject]@{
        Hive   = $matches[1]
        SubKey = $matches[2]
        Full   = $Path
    }
}

function Open-FLRegistryKey {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Writable
    )
    $parts = Split-FLRegistryPath -Path $Path
    $view = [Microsoft.Win32.RegistryView]::Default
    if ([Environment]::Is64BitOperatingSystem) { $view = [Microsoft.Win32.RegistryView]::Registry64 }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($script:RegHives[$parts.Hive], $view)
    try {
        $key = $base.OpenSubKey($parts.SubKey, [bool]$Writable)
        return $key
    } finally {
        $base.Dispose()
    }
}

function Get-FLRegistryValue {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )
    $key = $null
    try {
        $key = Open-FLRegistryKey -Path $Path
        if ($null -eq $key) {
            return [pscustomobject]@{ KeyExists = $false; Exists = $false; Value = $null; Type = $null }
        }
        $names = $key.GetValueNames()
        if ($names -notcontains $Name) {
            return [pscustomobject]@{ KeyExists = $true; Exists = $false; Value = $null; Type = $null }
        }
        $value = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $kind = $key.GetValueKind($Name)
        return [pscustomobject]@{
            KeyExists = $true
            Exists    = $true
            Value     = $value
            Type      = $kind.ToString()
        }
    } catch {
        return [pscustomobject]@{ KeyExists = $false; Exists = $false; Value = $null; Type = $null; Error = $_.Exception.Message }
    } finally {
        if ($key) { $key.Dispose() }
    }
}

function Set-FLRegistryValue {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)]$Data
    )
    $key = Open-FLRegistryKey -Path $Path -Writable
    if ($null -eq $key) {
        $parts = Split-FLRegistryPath -Path $Path
        $view = [Microsoft.Win32.RegistryView]::Default
        if ([Environment]::Is64BitOperatingSystem) { $view = [Microsoft.Win32.RegistryView]::Registry64 }
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($script:RegHives[$parts.Hive], $view)
        try {
            $key = $base.CreateSubKey($parts.SubKey)
        } finally {
            $base.Dispose()
        }
    }
    if ($null -eq $key) { throw "Impossibile aprire la chiave: $Path" }
    try {
        switch ($Type.ToUpperInvariant()) {
            'REG_DWORD'  {
                $n = ConvertTo-FLComparable -Value $Data -Type 'REG_DWORD'
                if ($null -eq $n) { throw "Valore DWORD non valido: $Data" }
                if ($n -gt 2147483647) { $n = $n - 4294967296 }
                $key.SetValue($Name, [int]$n, [Microsoft.Win32.RegistryValueKind]::DWord)
            }
            'REG_QWORD'  { $key.SetValue($Name, [uint64]$Data, [Microsoft.Win32.RegistryValueKind]::QWord) }
            'REG_SZ'     { $key.SetValue($Name, [string]$Data, [Microsoft.Win32.RegistryValueKind]::String) }
            'REG_EXPAND_SZ' { $key.SetValue($Name, [string]$Data, [Microsoft.Win32.RegistryValueKind]::ExpandString) }
            'REG_MULTI_SZ' {
                if ($Data -is [array]) { $key.SetValue($Name, [string[]]$Data, [Microsoft.Win32.RegistryValueKind]::MultiString) }
                else { $key.SetValue($Name, [string[]]@([string]$Data), [Microsoft.Win32.RegistryValueKind]::MultiString) }
            }
            'REG_BINARY' {
                if ($Data -is [byte[]]) { $key.SetValue($Name, $Data, [Microsoft.Win32.RegistryValueKind]::Binary) }
                else { $key.SetValue($Name, [Convert]::FromBase64String([string]$Data), [Microsoft.Win32.RegistryValueKind]::Binary) }
            }
            default { throw "Tipo di registro non supportato: $Type" }
        }
    } finally {
        $key.Dispose()
    }
}

function Remove-FLRegistryValue {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )
    $key = Open-FLRegistryKey -Path $Path -Writable
    if ($null -eq $key) { return $false }
    try {
        $names = $key.GetValueNames()
        if ($names -notcontains $Name) { return $true }
        $key.DeleteValue($Name, $false)
        return $true
    } finally {
        $key.Dispose()
    }
}

function ConvertTo-FLComparable {
    param($Value, [string]$Type)
    if ($null -eq $Value) { return $null }
    if ($Type -match 'DWORD|QWORD') {
        try {
            $n = [int64]0
            if ($Value -is [string] -and $Value.Trim().StartsWith('0x')) {
                $n = [Convert]::ToInt64($Value.Trim().Substring(2), 16)
            } else {
                $n = [int64]$Value
            }
            if ($Type -match 'DWORD') {
                # Registry DWORDs are signed in .NET; normalize to the
                # unsigned 32-bit value used by the catalog.
                if ($n -lt 0) { $n = $n + 4294967296 }
                if ($n -gt 4294967295) { $n = $n % 4294967296 }
            }
            return $n
        } catch { return $null }
    }
    return [string]$Value
}

function Test-FLRegistryMatch {
    param(
        [Parameter(Mandatory)]$Current,
        [Parameter(Mandatory)]$Op
    )
    if (-not $Current.Exists) { return $false }
    $type = [string]$Op.type
    $target = $Op.data
    $cmp = 'eq'
    if ($null -ne $Op.PSObject.Properties['compare']) { $cmp = [string]$Op.compare }
    if ($null -ne $Op.PSObject.Properties['merge'] -and [string]$Op.merge -eq 'kv') {
        if (-not $Current.Exists) { return $false }
        $pairs = ConvertFrom-FLKvString -Text ([string]$Current.Value)
        foreach ($pair in (ConvertFrom-FLKvString -Text ([string]$target)).GetEnumerator()) {
            if (-not $pairs.ContainsKey($pair.Key)) { return $false }
            if ([string]$pairs[$pair.Key] -ne [string]$pair.Value) { return $false }
        }
        return $true
    }
    if ($type -match 'DWORD|QWORD') {
        $a = ConvertTo-FLComparable -Value $Current.Value -Type $type
        $b = ConvertTo-FLComparable -Value $target -Type $type
        if ($null -eq $a -or $null -eq $b) { return $false }
        switch ($cmp) {
            'eq' { return ($a -eq $b) }
            'le' { return ($a -le $b) }
            'ge' { return ($a -ge $b) }
            'lt' { return ($a -lt $b) }
            'gt' { return ($a -gt $b) }
            default { return ($a -eq $b) }
        }
    }
    $sa = [string]$Current.Value
    $sb = [string]$target
    switch ($cmp) {
        'contains' { return ($sa.IndexOf($sb, [StringComparison]::OrdinalIgnoreCase) -ge 0) }
        'containsall' {
            foreach ($part in ($sb -split ';')) {
                if ($part -and $sa.IndexOf($part, [StringComparison]::OrdinalIgnoreCase) -lt 0) { return $false }
            }
            return $true
        }
        default { return ($sa.Equals($sb, [StringComparison]::OrdinalIgnoreCase)) }
    }
}

function ConvertFrom-FLKvString {
    param([string]$Text)
    $map = @{}
    if (-not $Text) { return $map }
    foreach ($part in ($Text -split ';')) {
        if (-not $part) { continue }
        $idx = $part.IndexOf('=')
        if ($idx -lt 0) { $map[$part.Trim()] = ''; continue }
        $k = $part.Substring(0, $idx).Trim()
        $v = $part.Substring($idx + 1).Trim()
        if ($k) { $map[$k] = $v }
    }
    return $map
}

function Merge-FLKvString {
    param(
        [string]$Current,
        [string]$Update
    )
    $map = ConvertFrom-FLKvString -Text $Current
    foreach ($pair in (ConvertFrom-FLKvString -Text $Update).GetEnumerator()) {
        $map[$pair.Key] = $pair.Value
    }
    $parts = @()
    foreach ($k in ($map.Keys | Sort-Object)) {
        if ([string]::IsNullOrEmpty([string]$map[$k])) { $parts += $k }
        else { $parts += ("{0}={1}" -f $k, $map[$k]) }
    }
    return (($parts -join ';') + ';')
}

function Format-FLRegistryValue {
    param($Value, [string]$Type)
    if ($null -eq $Value) { return '(assente)' }
    if ($Type -match 'DWORD|QWORD') {
        $n = ConvertTo-FLComparable -Value $Value -Type $Type
        if ($null -ne $n) {
            if ($n -gt 9) { return ('{0} (0x{1:X})' -f $n, $n) }
            return [string]$n
        }
    }
    if ($Value -is [array]) { return ($Value -join ', ') }
    if ($Value -is [byte[]]) { return ('0x' + (($Value | ForEach-Object { $_.ToString('x2') }) -join '')) }
    return [string]$Value
}

function Export-FLRegistryKey {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Destination
    )
    $key = Open-FLRegistryKey -Path $Path
    if ($null -eq $key) { return $false }
    $key.Dispose()
    $dir = Split-Path -Parent $Destination
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $r = Invoke-FLNative -FilePath 'reg.exe' -Arguments @('export', $Path, $Destination, '/y')
    return ($r.ExitCode -eq 0)
}

# ---------------------------------------------------------------------------
# Sessions / backups
# ---------------------------------------------------------------------------
function New-FLSession {
    param(
        [Parameter(Mandatory)][string]$Name,
        $SystemProfile = $null
    )
    $paths = Get-FLPaths
    $id = '{0}-{1}' -f (Get-Date).ToString('yyyyMMdd-HHmmss'), (Get-Random -Minimum 0x1000 -Maximum 0xFFFF).ToString('x4')
    $dir = Join-Path $paths.Sessions $id
    $regDir = Join-Path $dir 'registry'
    New-Item -ItemType Directory -Path $regDir -Force | Out-Null
    $brand = Get-FLBrand
    $session = [pscustomobject]@{
        schema    = 2
        id        = $id
        name      = $Name
        started   = (Get-Date).ToString('o')
        finished  = $null
        status    = 'open'
        app       = $brand.product
        version   = $brand.version
        machine   = $env:COMPUTERNAME
        user      = $env:USERNAME
        system    = $SystemProfile
        items     = @()
        log       = 'session.log'
        Dir       = $dir
    }
    $script:SessionLog = Join-Path $dir 'session.log'
    Save-FLSession -Session $session
    Write-FLLog -Level 'STEP' -Message "Sessione creata: $id ($Name)"
    return $session
}

function Save-FLSession {
    param([Parameter(Mandatory)]$Session)
    $paths = Get-FLPaths
    $dir = Join-Path $paths.Sessions $Session.id
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $Session.finished = (Get-Date).ToString('o')
    $file = Join-Path $dir 'session.json'
    Write-FLJson -Path $file -Object $Session
    $script:SessionCache = $null
}

function Get-FLSessions {
    param([switch]$Refresh)
    if ($script:SessionCache -and -not $Refresh) { return $script:SessionCache }
    $paths = Get-FLPaths
    $list = @()
    if (Test-Path -LiteralPath $paths.Sessions) {
        foreach ($dir in (Get-ChildItem -LiteralPath $paths.Sessions -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
            $file = Join-Path $dir.FullName 'session.json'
            if (-not (Test-Path -LiteralPath $file)) { continue }
            try {
                $s = Read-FLJson -Path $file
                $items = @($s.items)
                $applied = @($items | Where-Object { $_.status -in @('applied','partial') }).Count
                $restored = @($items | Where-Object { $_.status -eq 'restored' }).Count
                $s | Add-Member -NotePropertyName Dir -NotePropertyValue $dir.FullName -Force
                $s | Add-Member -NotePropertyName ItemCount -NotePropertyValue $items.Count -Force
                $s | Add-Member -NotePropertyName AppliedCount -NotePropertyValue $applied -Force
                $s | Add-Member -NotePropertyName RestoredCount -NotePropertyValue $restored -Force
                $list += $s
            } catch {
                Write-FLLog -Level 'WARN' -Message "Sessione illeggibile: $($dir.Name)"
            }
        }
    }
    $script:SessionCache = $list
    return $list
}

function Get-FLProvenance {
    $map = @{}
    foreach ($s in (Get-FLSessions -Refresh)) {
        foreach ($item in @($s.items)) {
            if ($item.status -in @('applied','partial')) {
                if (-not $map.ContainsKey([string]$item.tweakId)) {
                    $map[[string]$item.tweakId] = $s
                }
            }
        }
    }
    return $map
}

function Add-FLSessionItem {
    param(
        [Parameter(Mandatory)]$Session,
        [Parameter(Mandatory)]$Item
    )
    $items = @($Session.items)
    $items += $Item
    $Session.items = $items
    Save-FLSession -Session $Session
}

function Backup-FLSessionRegistry {
    param(
        [Parameter(Mandatory)]$Session,
        [Parameter(Mandatory)][string]$RegistryPath,
        [Parameter(Mandatory)][string]$Tag
    )
    $key = Open-FLRegistryKey -Path $RegistryPath
    if ($null -eq $key) { return $null }
    $key.Dispose()
    $safe = ConvertTo-FLSlug -Text $Tag
    $file = Join-Path (Join-Path $Session.Dir 'registry') ("{0}-{1}.reg" -f $safe, (Get-FLShortHash -Text $RegistryPath))
    if (Export-FLRegistryKey -Path $RegistryPath -Destination $file) { return $file }
    return $null
}

function Set-FLSessionDir {
    param($Session)
    if ($null -eq $Session.PSObject.Properties['Dir'] -or -not $Session.Dir) {
        $Session | Add-Member -NotePropertyName Dir -NotePropertyValue (Join-Path (Get-FLPaths).Sessions $Session.id) -Force
    }
}

function Restore-FLSessionItem {
    param(
        [Parameter(Mandatory)]$Item,
        [switch]$Preview
    )
    $result = [pscustomobject]@{ Restored = 0; Failed = 0; Manual = @(); Errors = @() }
    if ($Item.status -notin @('applied','partial')) { return $result }

    switch ([string]$Item.kind) {
        'REG_SET' {
            foreach ($op in @($Item.ops)) {
                if ($null -eq $op.PSObject.Properties['applied'] -or -not $op.applied) { continue }
                try {
                    if ($op.existed) {
                        if (-not $Preview) {
                            Set-FLRegistryValue -Path $op.path -Name $op.name -Type $op.type -Data $op.before
                        }
                        Write-FLLog -Level 'OK' -Message ("Ripristinato: {0} = {1}" -f $op.name, (Format-FLRegistryValue -Value $op.before -Type $op.type))
                    } else {
                        if (-not $Preview) { Remove-FLRegistryValue -Path $op.path -Name $op.name | Out-Null }
                        Write-FLLog -Level 'OK' -Message ("Rimosso valore aggiunto: {0}" -f $op.name)
                    }
                    $result.Restored++
                } catch {
                    $result.Failed++
                    $result.Errors += $_.Exception.Message
                    Write-FLLog -Level 'ERR' -Message ("Ripristino fallito: {0} - {1}" -f $op.name, $_.Exception.Message)
                }
            }
        }
        'SERVICE' {
            try {
                if (-not $Preview) {
                    $svc = Get-Service -Name $Item.service -ErrorAction Stop
                    $before = $Item.beforeStartType
                    $name = [string]$before
                    if ($null -ne $Item.PSObject.Properties['beforeStartType']) {
                        $num = 0
                        if ([int]::TryParse([string]$before, [ref]$num)) {
                            switch ($num) {
                                0 { $name = 'Boot' }
                                1 { $name = 'System' }
                                2 { $name = 'Automatic' }
                                3 { $name = 'Manual' }
                                4 { $name = 'Disabled' }
                                default { $name = 'Manual' }
                            }
                        }
                    }
                    $svc | Set-Service -StartupType $name -ErrorAction Stop
                    $wasRunning = $false
                    if ($null -ne $Item.PSObject.Properties['wasRunning']) { $wasRunning = [bool]$Item.wasRunning }
                    if ($wasRunning) { Start-Service -Name $Item.service -ErrorAction SilentlyContinue }
                }
                Write-FLLog -Level 'OK' -Message ("Servizio {0}: avvio {1}" -f $Item.service, $Item.beforeStartType)
                $result.Restored++
            } catch {
                $result.Failed++
                $result.Errors += $_.Exception.Message
                Write-FLLog -Level 'ERR' -Message ("Servizio {0}: ripristino fallito - {1}" -f $Item.service, $_.Exception.Message)
            }
        }
        'FSUTIL' {
            try {
                if (-not $Preview) {
                    $r = Invoke-FLNative -FilePath 'fsutil.exe' -Arguments @('behavior', 'set', $Item.setting, [string]$Item.before)
                    if ($r.ExitCode -ne 0) { throw $r.Output }
                }
                Write-FLLog -Level 'OK' -Message ("fsutil {0} = {1}" -f $Item.setting, $Item.before)
                $result.Restored++
            } catch {
                $result.Failed++
                $result.Errors += $_.Exception.Message
                Write-FLLog -Level 'ERR' -Message ("fsutil {0}: ripristino fallito - {1}" -f $Item.setting, $_.Exception.Message)
            }
        }
        'POWER' {
            try {
                if (-not $Preview) {
                    if ($Item.previousPlan) {
                        $r = Invoke-FLNative -FilePath 'powercfg.exe' -Arguments @('/setactive', [string]$Item.previousPlan)
                        if ($r.ExitCode -ne 0) { throw $r.Output }
                    }
                    if ($Item.customPlan) {
                        Invoke-FLNative -FilePath 'powercfg.exe' -Arguments @('/delete', [string]$Item.customPlan) | Out-Null
                    }
                    if ($Item.overlayBefore -and (Get-FLIsWindows11)) {
                        Invoke-FLNative -FilePath 'powercfg.exe' -Arguments @('/overlaysetactive', [string]$Item.overlayBefore) | Out-Null
                    }
                }
                Write-FLLog -Level 'OK' -Message 'Piano energetico originale ripristinato.'
                $result.Restored++
            } catch {
                $result.Failed++
                $result.Errors += $_.Exception.Message
                Write-FLLog -Level 'ERR' -Message ("Piano energetico: ripristino fallito - {0}" -f $_.Exception.Message)
            }
        }
        'PS' {
            try {
                $ok = Restore-FLPsAction -Item $Item -Preview:$Preview
                if ($ok) { $result.Restored++ } else { $result.Failed++ }
            } catch {
                $result.Failed++
                $result.Errors += $_.Exception.Message
                Write-FLLog -Level 'ERR' -Message ("Azione {0}: ripristino fallito - {1}" -f $Item.action, $_.Exception.Message)
            }
        }
        'APPX' {
            $result.Manual += $Item.name
            Write-FLLog -Level 'WARN' -Message ("{0}: reinstallazione manuale dallo Store (non automatica)." -f $Item.name)
        }
        default {
            $result.Manual += $Item.name
            Write-FLLog -Level 'WARN' -Message ("Tipo non ripristinabile automaticamente: {0}" -f $Item.kind)
        }
    }
    return $result
}

function Restore-FLSession {
    param(
        [Parameter(Mandatory)]$Session,
        [switch]$Preview
    )
    Set-FLSessionDir -Session $Session
    $summary = [pscustomobject]@{ Restored = 0; Failed = 0; Manual = @(); Items = 0 }
    $items = @($Session.items)
    [array]::Reverse($items)
    foreach ($item in $items) {
        if ($item.status -notin @('applied','partial')) { continue }
        $summary.Items++
        Write-FLLog -Level 'STEP' -Message ("Ripristino {0} - {1}" -f $item.tweakId, $item.name)
        $r = Restore-FLSessionItem -Item $item -Preview:$Preview
        $summary.Restored += $r.Restored
        $summary.Failed += $r.Failed
        $summary.Manual += $r.Manual
        if ($r.Failed -eq 0) {
            $item.status = 'restored'
            $item | Add-Member -NotePropertyName restoredAt -NotePropertyValue (Get-Date).ToString('o') -Force
        } else {
            $item.status = 'partial'
        }
    }
    $remaining = @($Session.items | Where-Object { $_.status -in @('applied','partial') }).Count
    $Session.status = if ($remaining -eq 0) { 'restored' } else { 'partial' }
    if (-not $Preview) { Save-FLSession -Session $Session }
    return $summary
}

function Restore-FLCategory {
    param(
        [Parameter(Mandatory)][string]$Category,
        [switch]$Preview
    )
    $summary = [pscustomobject]@{ Restored = 0; Failed = 0; Sessions = 0; Manual = @() }
    foreach ($s in (Get-FLSessions -Refresh)) {
        $touched = $false
        $items = @($s.items)
        [array]::Reverse($items)
        foreach ($item in $items) {
            if ([string]$item.category -ne $Category) { continue }
            if ($item.status -notin @('applied','partial')) { continue }
            $touched = $true
            $r = Restore-FLSessionItem -Item $item -Preview:$Preview
            $summary.Restored += $r.Restored
            $summary.Failed += $r.Failed
            $summary.Manual += $r.Manual
            if ($r.Failed -eq 0) {
                $item.status = 'restored'
                $item | Add-Member -NotePropertyName restoredAt -NotePropertyValue (Get-Date).ToString('o') -Force
            } else { $item.status = 'partial' }
        }
        if ($touched) {
            $summary.Sessions++
            $remaining = @($s.items | Where-Object { $_.status -in @('applied','partial') }).Count
            $s.status = if ($remaining -eq 0) { 'restored' } else { 'partial' }
            if (-not $Preview) { Save-FLSession -Session $s }
        }
    }
    return $summary
}

function Restore-FLAll {
    param([switch]$Preview)
    $summary = [pscustomobject]@{ Restored = 0; Failed = 0; Sessions = 0; Manual = @() }
    foreach ($s in (Get-FLSessions -Refresh)) {
        $applied = @($s.items | Where-Object { $_.status -in @('applied','partial') }).Count
        if ($applied -eq 0) { continue }
        $r = Restore-FLSession -Session $s -Preview:$Preview
        $summary.Restored += $r.Restored
        $summary.Failed += $r.Failed
        $summary.Manual += $r.Manual
        $summary.Sessions++
    }
    # Orphan cleanup: if a session file was lost, still remove FrameLab plans.
    if (-not $Preview) {
        foreach ($plan in (Get-FLFrameLabPowerPlans)) {
            Invoke-FLNative -FilePath 'powercfg.exe' -Arguments @('/delete', $plan.Guid) | Out-Null
        }
    }
    return $summary
}

function Get-FLFrameLabPowerPlans {
    $r = Invoke-FLNative -FilePath 'powercfg.exe' -Arguments @('/list')
    $plans = @()
    foreach ($line in ($r.Output -split "`r?`n")) {
        if ($line -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s+\((.*)\)') {
            $name = $matches[2]
            if ($name -match 'FrameLab') {
                $plans += [pscustomobject]@{ Guid = $matches[1]; Name = $name }
            }
        }
    }
    return $plans
}

function Get-FLPendingReboot {
    $checks = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
        'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\PendingFileRenameOperations'
    )
    foreach ($c in $checks) {
        if (Test-Path -LiteralPath $c) { return $true }
    }
    return $false
}

function Get-FLIsWindows11 {
    try { return ([Environment]::OSVersion.Version.Build -ge 22000) } catch { return $false }
}

function Get-FLWindowsBuild {
    try { return [int][Environment]::OSVersion.Version.Build } catch { return 0 }
}

# ---------------------------------------------------------------------------
# Export
# ---------------------------------------------------------------------------
Export-ModuleMember -Function @(
    'Get-FLBrand','Initialize-FLEnvironment','Get-FLPaths','Get-FLTimestamp',
    'Get-FLShortHash','Get-FLFileHash','Format-FLBytes','ConvertTo-FLSlug',
    'Read-FLJson','Write-FLJson','Get-FLFreeSpace','Test-FLAdmin','Start-FLElevated','Set-FLEntryPath',
    'Initialize-FLSingleInstance','Close-FLSingleInstance','Invoke-FLNative',
    'Initialize-FLLog','Set-FLLogSink','Write-FLLog','Write-FLException',
    'Get-FLSettings','Save-FLSettings','Get-FLSetting','Set-FLSetting',
    'Split-FLRegistryPath','Open-FLRegistryKey','Get-FLRegistryValue',
    'Set-FLRegistryValue','Remove-FLRegistryValue','Test-FLRegistryMatch',
    'ConvertFrom-FLKvString','Merge-FLKvString','Format-FLRegistryValue',
    'Export-FLRegistryKey','New-FLSession','Save-FLSession','Get-FLSessions',
    'Get-FLProvenance','Add-FLSessionItem','Backup-FLSessionRegistry',
    'Restore-FLSessionItem','Restore-FLSession','Restore-FLCategory','Restore-FLAll',
    'Get-FLFrameLabPowerPlans','Get-FLPendingReboot','Get-FLIsWindows11',
    'Get-FLWindowsBuild'
)

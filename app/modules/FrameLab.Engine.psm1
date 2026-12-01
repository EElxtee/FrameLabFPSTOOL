#requires -Version 5.1
<#
    FrameLab Engine
    ---------------
    Catalog expansion, state detection, apply/restore for every tweak kind,
    hardware-aware power plans, cleanup, Appx debloat and report export.

    The engine is intentionally defensive: a missing service, an unsupported
    GPU feature or a locked registry key must degrade to "non disponibile"
    instead of breaking the whole page.
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:AppRoot      = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$script:Catalog      = $null
$script:CategoryMap  = $null
$script:StateCache   = @{}
$script:StateCacheAt = [datetime]::MinValue
$script:FsutilCache  = @{}
$script:Journal      = $null
$script:AppxCache    = $null

# Power scheme constants (documented by Microsoft).
$script:Power = @{
    Balanced        = '381b4222-f694-41f0-9685-ff5bb260df2e'
    HighPerformance = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
    UltimateOverlay = 'ded574b5-45a0-4f42-8737-46345c09c238'
    SubProcessor    = '54533251-82be-4824-96c1-47b60b740d00'
    SubDisk         = '0012ee47-9041-4b5d-9b77-535fba8b1442'
    SubPciExpress   = '501a4d13-42af-4429-9fd1-a8218c268e20'
    SubUsb          = '2a737441-1930-4402-8d77-b2bebba308a3'
    MinState        = '893dee8e-2bef-41e0-89c6-b55d0929964c'
    MaxState        = 'bc5038f7-23e0-4960-96da-33abaf5935ec'
    BoostMode       = 'be337238-0d82-4146-a960-4f3749d470c7'
    MinCores        = '0cc5b647-c1df-4637-891a-dec35c318583'
    Epp             = '36687f9e-e3a5-4dbf-b1dc-15eb381c6863'
    SysCool         = '94d3a615-a899-4ac5-ae2b-e4d8f634367f'
    DiskIdle        = '6738e2c4-e8a5-4a42-b16a-e040e769756e'
    Aspm            = 'ee12f906-d277-404b-b6da-e5fa1a576df5'
    UsbSuspend      = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Get-FLEProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    if ($null -eq $p.Value) { return $Default }
    return $p.Value
}

function Clear-FLStateCache {
    $script:StateCache = @{}
    $script:StateCacheAt = [datetime]::MinValue
    $script:FsutilCache = @{}
    $script:AppxCache = $null
}

function Get-FLCatalogPath {
    return (Join-Path $script:AppRoot 'data\tweaks.json')
}

function Get-FLCatalog {
    param([switch]$Refresh)
    if ($script:Catalog -and -not $Refresh) { return $script:Catalog }
    $path = Get-FLCatalogPath
    $cat = Read-FLJson -Path $path
    if ($null -eq $cat) { throw "Catalogo vuoto: $path" }
    foreach ($name in @('categories','profiles','tweaks')) {
        if ($null -eq $cat.PSObject.Properties[$name]) { throw "Catalogo non valido: manca '$name'" }
    }
    $ids = @{}
    foreach ($t in @($cat.tweaks)) {
        foreach ($field in @('id','category','name','kind','risk')) {
            if ($null -eq $t.PSObject.Properties[$field]) { throw "Tweak non valido: manca '$field' in $($t.id)" }
        }
        $id = [string]$t.id
        if ($ids.ContainsKey($id)) { throw "ID tweak duplicato: $id" }
        $ids[$id] = $true
        if ([string]$t.kind -eq 'REG_SET') {
            $ops = @()
            if ($null -ne $t.PSObject.Properties['ops']) { $ops = @($t.ops) }
            if ($ops.Count -eq 0) { throw "Tweak $id senza ops" }
        }
    }
    $map = @{}
    foreach ($c in @($cat.categories)) { $map[[string]$c.id] = [string]$c.name }
    $script:CategoryMap = $map
    $script:Catalog = $cat
    return $script:Catalog
}

function Get-FLCategoryName {
    param([string]$Id)
    if (-not $script:CategoryMap) { Get-FLCatalog | Out-Null }
    if ($script:CategoryMap.ContainsKey($Id)) { return $script:CategoryMap[$Id] }
    return $Id
}

function Expand-FLCatalog {
    param(
        $Catalog,
        $SystemProfile
    )
    $games = @()
    if ($SystemProfile -and $null -ne $SystemProfile.PSObject.Properties['Games']) {
        $games = @($SystemProfile.Games)
    }
    $result = @()
    foreach ($t in @($Catalog.tweaks)) {
        $expand = [string](Get-FLEProp $t 'expand' '')
        if ($expand -ne 'games') { $result += $t; continue }
        $pool = $games
        if ([bool](Get-FLEProp $t 'competitiveOnly' $false)) {
            $pool = @($games | Where-Object { [bool](Get-FLEProp $_ 'Competitive' $false) })
        }
        foreach ($g in $pool) {
            $copy = $t.PSObject.Copy()
            $slug = ConvertTo-FLSlug -Text ([string](Get-FLEProp $g 'Name' 'game'))
            $copy | Add-Member -NotePropertyName Id -NotePropertyValue ("{0}-{1}" -f $t.id, $slug) -Force
            $copy | Add-Member -NotePropertyName StaticId -NotePropertyValue ([string]$t.id) -Force
            $copy | Add-Member -NotePropertyName Name -NotePropertyValue (([string]$t.name).Replace('{game}', [string](Get-FLEProp $g 'Name' 'Gioco'))) -Force
            $copy | Add-Member -NotePropertyName Desc -NotePropertyValue (([string]$t.desc).Replace('{game}', [string](Get-FLEProp $g 'Name' 'Gioco'))) -Force
            $copy | Add-Member -NotePropertyName Game -NotePropertyValue $g -Force
            $result += $copy
        }
    }
    return $result
}

function Resolve-FLTweakAvailability {
    param($Tweak, $SystemProfile)
    $available = $true
    $reason = ''
    $requiresAdmin = $false
    $minBuild = [int](Get-FLEProp $Tweak 'minBuild' 0)
    if ($minBuild -gt 0 -and [int]$SystemProfile.OS.Build -lt $minBuild) {
        $available = $false
        $reason = "Richiede Windows build $minBuild o superiore"
    }
    $requires = @()
    if ($null -ne $Tweak.PSObject.Properties['requires']) { $requires = @($Tweak.requires) }
    foreach ($req in $requires) {
        if (-not $req) { continue }
        switch ([string]$req) {
            'admin' { $requiresAdmin = $true }
            'hags' {
                if (-not [bool]$SystemProfile.GPU.SupportsHAGS) {
                    $available = $false; $reason = 'HAGS non supportato da questa GPU'
                }
            }
            'ssd' {
                if (-not [bool]$SystemProfile.Storage.IsSSD) {
                    $available = $false; $reason = 'Richiede un SSD'
                }
            }
            'defender' {
                if ([string]$SystemProfile.Security.AVName -notmatch 'Defender') {
                    $available = $false; $reason = 'Windows Defender non attivo'
                }
            }
            'game' {
                if (@($SystemProfile.Games).Count -eq 0) {
                    $available = $false; $reason = 'Nessun gioco rilevato'
                }
            }
            'laptop' {
                if (-not [bool]$SystemProfile.Computer.IsLaptop) {
                    $available = $false; $reason = 'Solo per laptop'
                }
            }
            'desktop' {
                if ([bool]$SystemProfile.Computer.IsLaptop) {
                    $available = $false; $reason = 'Solo per desktop'
                }
            }
        }
    }
    if ([string]$Tweak.kind -eq 'POWER' -and [bool]$SystemProfile.OS.IsServer) {
        $available = $false
        $reason = 'Piano energetico non gestito su Windows Server'
    }
    return [pscustomobject]@{ Available = $available; Reason = $reason; RequiresAdmin = $requiresAdmin }
}

function Get-FLTweakRecommended {
    param($Tweak, $SystemProfile, [bool]$Available = $true)
    if (-not $Available) { return $false }
    $rec = [string](Get-FLEProp $Tweak 'recommended' 'never')
    switch ($rec) {
        'always'  { return $true }
        'never'   { return $false }
        'hags'    { return [bool]$SystemProfile.GPU.SupportsHAGS }
        'desktop' { return (-not [bool]$SystemProfile.Computer.IsLaptop) }
        'ram32'   { return ([double]$SystemProfile.RAM.TotalGB -ge 30) }
        'ssd'     { return [bool]$SystemProfile.Storage.IsSSD }
        'game'    { return (@($SystemProfile.Games).Count -gt 0) }
        default   { return $false }
    }
}

function Get-FLServiceStartType {
    param([string]$Service)
    $reg = Get-FLRegistryValue -Path ("HKLM\SYSTEM\CurrentControlSet\Services\{0}" -f $Service) -Name 'Start'
    if (-not $reg.Exists) { return $null }
    return [int]$reg.Value
}

function Get-FLServiceStartName {
    param([int]$Start)
    switch ($Start) {
        0 { return 'Boot' }
        1 { return 'System' }
        2 { return 'Automatic' }
        3 { return 'Manual' }
        4 { return 'Disabled' }
        default { return 'Unknown' }
    }
}

function Get-FLServiceStartLabel {
    param([int]$Start)
    switch ($Start) {
        0 { return 'Avvio' }
        1 { return 'Sistema' }
        2 { return 'Automatico' }
        3 { return 'Manuale' }
        4 { return 'Disattivato' }
        default { return 'Sconosciuto' }
    }
}

function Get-FLFsutilValue {
    param([string]$Setting)
    if ($script:FsutilCache.ContainsKey($Setting)) { return $script:FsutilCache[$Setting] }
    $r = Invoke-FLNative -FilePath 'fsutil.exe' -Arguments @('behavior', 'query', $Setting)
    if ($r.ExitCode -ne 0) { return $null }
    $values = @()
    foreach ($m in [regex]::Matches($r.Output, '=\s*(\d+)')) { $values += [int]$m.Groups[1].Value }
    if ($values.Count -eq 0) {
        foreach ($m in [regex]::Matches($r.Output, ':\s*(\d+)')) { $values += [int]$m.Groups[1].Value }
    }
    if ($values.Count -eq 0) { return $null }
    $script:FsutilCache[$Setting] = $values[0]
    return $values[0]
}

function Get-FLStateJournal {
    if ($null -ne $script:Journal) { return $script:Journal }
    $script:Journal = @{}
    $file = Join-Path (Get-FLPaths).Base 'state.json'
    if (Test-Path -LiteralPath $file) {
        try {
            $j = Read-FLJson -Path $file
            foreach ($p in $j.PSObject.Properties) { $script:Journal[$p.Name] = $p.Value }
        } catch { }
    }
    return $script:Journal
}

function Save-FLStateJournal {
    try {
        $file = Join-Path (Get-FLPaths).Base 'state.json'
        Write-FLJson -Path $file -Object $script:Journal
    } catch { }
}

function Set-FLStateEntry {
    param([string]$Id, [string]$Status, [string]$Detail)
    $j = Get-FLStateJournal
    $j[$Id] = [pscustomobject]@{
        status = $Status
        detail = $Detail
        at     = (Get-Date).ToString('o')
    }
    Save-FLStateJournal
}

function Remove-FLStateEntry {
    param([string]$Id)
    $j = Get-FLStateJournal
    if ($j.ContainsKey($Id)) {
        $j.Remove($Id)
        Save-FLStateJournal
    }
}

function Get-FLStateEntry {
    param([string]$Id)
    $j = Get-FLStateJournal
    if ($j.ContainsKey($Id)) { return $j[$Id] }
    return $null
}

function Get-FLNetAdapterRegistryState {
    $result = @()
    $adapters = @()
    try { $adapters = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' }) } catch { }
    if ($adapters.Count -eq 0) { return $result }
    $base = 'HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
    $root = $null
    try { $root = Open-FLRegistryKey -Path $base } catch { }
    if ($null -eq $root) { return $result }
    try {
        $subNames = @($root.GetSubKeyNames() | Where-Object { $_ -match '^\d{4}$' })
        foreach ($adapter in $adapters) {
            $guid = [string](Get-FLEProp $adapter 'InterfaceGuid' '')
            $desc = [string](Get-FLEProp $adapter 'InterfaceDescription' '')
            $foundName = $null
            $foundPnp = $null
            $foundExists = $false
            foreach ($n in $subNames) {
                $sub = $null
                try { $sub = $root.OpenSubKey($n) } catch { continue }
                if ($null -eq $sub) { continue }
                try {
                    $inst = [string]$sub.GetValue('NetCfgInstanceId', '')
                    $driver = [string]$sub.GetValue('DriverDesc', '')
                    $match = ($guid -and $inst -eq $guid)
                    if (-not $match -and $desc -and $driver -eq $desc) { $match = $true }
                    if ($match) {
                        $foundName = $n
                        $foundExists = ($sub.GetValueNames() -contains 'PnPCapabilities')
                        if ($foundExists) { $foundPnp = [int]$sub.GetValue('PnPCapabilities', 0) }
                        break
                    }
                } finally { $sub.Dispose() }
            }
            if ($foundName) {
                $result += [pscustomobject]@{
                    AdapterName = [string](Get-FLEProp $adapter 'Name' $desc)
                    Description = $desc
                    KeyPath     = ("{0}\{1}" -f $base, $foundName)
                    Existed     = $foundExists
                    Value       = $foundPnp
                }
            }
        }
    } finally { $root.Dispose() }
    return $result
}

function Get-FLMemoryAgentState {
    param([string]$Name)
    $reg = Get-FLRegistryValue -Path 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' -Name $Name
    if ($reg.Exists) {
        return [pscustomobject]@{ Known = $true; Enabled = ([int]$reg.Value -ne 0); Source = 'registry' }
    }
    try {
        $agent = Get-MMAgent -ErrorAction Stop
        $value = [bool]$agent.$Name
        return [pscustomobject]@{ Known = $true; Enabled = $value; Source = 'mmagent' }
    } catch { }
    return [pscustomobject]@{ Known = $false; Enabled = $null; Source = 'none' }
}

# ---------------------------------------------------------------------------
# State detection
# ---------------------------------------------------------------------------
function Get-FLTweakStateCore {
    param($Tweak, $SystemProfile)
    $kind = [string]$Tweak.kind
    $state = [pscustomobject]@{ Status = 'unknown'; Detail = '' }

    switch ($kind) {
        'REG_SET' {
            $ops = @($Tweak.ops)
            $matched = 0
            $details = @()
            foreach ($op in $ops) {
                $cur = Get-FLRegistryValue -Path ([string]$op.path) -Name ([string]$op.name)
                $ok = Test-FLRegistryMatch -Current $cur -Op $op
                if ($ok) { $matched++ }
                $details += ("{0}: {1}" -f $op.name, (Format-FLRegistryValue -Value $cur.Value -Type ([string]$op.type)))
            }
            if ($matched -eq $ops.Count) { $state.Status = 'applied' }
            elseif ($matched -eq 0) { $state.Status = 'notapplied' }
            else { $state.Status = 'partial' }
            $state.Detail = ($details -join ' | ')
        }
        'SERVICE' {
            $svc = [string]$Tweak.service
            $cur = Get-FLServiceStartType -Service $svc
            if ($null -eq $cur) {
                $state.Status = 'unavailable'
                $state.Detail = "Servizio $svc non presente"
            } else {
                $target = [int]$Tweak.start
                if ($cur -ge $target) { $state.Status = 'applied' } else { $state.Status = 'notapplied' }
                $state.Detail = ("Avvio: {0} (obiettivo: {1})" -f (Get-FLServiceStartLabel -Start $cur), (Get-FLServiceStartLabel -Start $target))
            }
        }
        'FSUTIL' {
            $setting = [string]$Tweak.setting
            $cur = Get-FLFsutilValue -Setting $setting
            if ($null -eq $cur) {
                $state.Status = 'unknown'
                $state.Detail = 'Impossibile leggere fsutil'
            } else {
                $target = [int]$Tweak.value
                if ($cur -eq $target) { $state.Status = 'applied' } else { $state.Status = 'notapplied' }
                $state.Detail = ("Valore: {0} (obiettivo: {1})" -f $cur, $target)
            }
        }
        'PS' {
            $action = [string]$Tweak.action
            switch ($action) {
                'MemoryCompression' {
                    $mm = Get-FLMemoryAgentState -Name 'MemoryCompression'
                    if ($mm.Known) {
                        if ($mm.Enabled) { $state.Status = 'notapplied' } else { $state.Status = 'applied' }
                        $state.Detail = if ($mm.Enabled) { 'Compressione memoria attiva' } else { 'Compressione memoria disattivata' }
                    } else {
                        $j = Get-FLStateEntry -Id ([string]$Tweak.id)
                        if ($j -and [string]$j.status -eq 'applied') {
                            $state.Status = 'applied'; $state.Detail = 'Applicato da FrameLab'
                        } else {
                            $state.Status = 'unknown'; $state.Detail = 'Richiede amministratore per la verifica'
                        }
                    }
                }
                'PageCombining' {
                    $mm = Get-FLMemoryAgentState -Name 'PageCombining'
                    if ($mm.Known) {
                        if ($mm.Enabled) { $state.Status = 'notapplied' } else { $state.Status = 'applied' }
                        $state.Detail = if ($mm.Enabled) { 'Page combining attivo' } else { 'Page combining disattivato' }
                    } else {
                        $j = Get-FLStateEntry -Id ([string]$Tweak.id)
                        if ($j -and [string]$j.status -eq 'applied') {
                            $state.Status = 'applied'; $state.Detail = 'Applicato da FrameLab'
                        } else {
                            $state.Status = 'unknown'; $state.Detail = 'Richiede amministratore per la verifica'
                        }
                    }
                }
                'NetAdapterPower' {
                    $rows = @(Get-FLNetAdapterRegistryState)
                    if ($rows.Count -eq 0) {
                        $state.Status = 'unknown'
                        $state.Detail = 'Nessuna scheda di rete fisica attiva'
                    } else {
                        $off = @($rows | Where-Object { $_.Existed -and [int]$_.Value -eq 24 })
                        if ($off.Count -eq $rows.Count) { $state.Status = 'applied' }
                        elseif ($off.Count -eq 0) { $state.Status = 'notapplied' }
                        else { $state.Status = 'partial' }
                        $state.Detail = (($rows | ForEach-Object { "{0}: {1}" -f $_.AdapterName, $(if ($_.Existed) { $_.Value } else { 'default' }) }) -join ' | ')
                    }
                }
                'DefenderExclusion' {
                    $roots = @()
                    foreach ($g in @($SystemProfile.Games)) {
                        $r = [string](Get-FLEProp $g 'Root' '')
                        if ($r) { $roots += $r }
                    }
                    if ($roots.Count -eq 0) {
                        $state.Status = 'unavailable'
                        $state.Detail = 'Nessuna cartella di gioco da escludere'
                    } else {
                        try {
                            $pref = Get-MpPreference -ErrorAction Stop
                            $excluded = @($pref.ExclusionPath)
                            $hit = 0
                            foreach ($r in $roots) {
                                foreach ($e in $excluded) {
                                    if ([string]$e -and ([string]$e).TrimEnd('\') -ieq $r.TrimEnd('\')) { $hit++; break }
                                }
                            }
                            if ($hit -eq $roots.Count) { $state.Status = 'applied' }
                            elseif ($hit -eq 0) { $state.Status = 'notapplied' }
                            else { $state.Status = 'partial' }
                            $state.Detail = ("{0} di {1} cartelle escluse" -f $hit, $roots.Count)
                        } catch {
                            $state.Status = 'unknown'
                            $state.Detail = 'Richiede amministratore per la verifica'
                        }
                    }
                }
                default {
                    $state.Status = 'unknown'
                    $state.Detail = "Azione sconosciuta: $action"
                }
            }
        }
        'POWER' {
            $name = [string]$SystemProfile.Power.ActiveName
            if ($name -match 'FrameLab') {
                $state.Status = 'applied'
            } else {
                $state.Status = 'notapplied'
            }
            $state.Detail = ("Piano attivo: {0}" -f $name)
        }
        'GAME_EXE_GPU' {
            $exe = [string](Get-FLEProp $Tweak.Game 'Exe' '')
            if (-not $exe) {
                $state.Status = 'unavailable'; $state.Detail = 'Eseguibile non disponibile'
            } else {
                $reg = Get-FLRegistryValue -Path 'HKCU\Software\Microsoft\DirectX\UserGpuPreferences' -Name $exe
                if ($reg.Exists -and ([string]$reg.Value -match 'GpuPreference\s*=\s*2')) {
                    $state.Status = 'applied'
                } else {
                    $state.Status = 'notapplied'
                }
                $state.Detail = if ($reg.Exists) { [string]$reg.Value } else { 'Nessuna preferenza impostata' }
            }
        }
        'GAME_EXE_FSO' {
            $exe = [string](Get-FLEProp $Tweak.Game 'Exe' '')
            if (-not $exe) {
                $state.Status = 'unavailable'; $state.Detail = 'Eseguibile non disponibile'
            } else {
                $reg = Get-FLRegistryValue -Path 'HKCU\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers' -Name $exe
                if ($reg.Exists -and ([string]$reg.Value -match 'DISABLEDXMAXIMIZEDWINDOWEDMODE')) {
                    $state.Status = 'applied'
                } else {
                    $state.Status = 'notapplied'
                }
                $state.Detail = if ($reg.Exists) { [string]$reg.Value } else { 'Nessun layer impostato' }
            }
        }
        default {
            $state.Status = 'unknown'
            $state.Detail = "Tipo non riconosciuto: $kind"
        }
    }
    return $state
}

function Get-FLTweakView {
    param($Tweak, $SystemProfile, [switch]$Refresh)
    $avail = Resolve-FLTweakAvailability -Tweak $Tweak -SystemProfile $SystemProfile
    $cacheKey = [string]$Tweak.id
    $state = $null
    $cacheValid = ($script:StateCache.ContainsKey($cacheKey) -and ((Get-Date) - $script:StateCacheAt).TotalSeconds -lt 20)
    if ($cacheValid -and -not $Refresh) {
        $state = $script:StateCache[$cacheKey]
    } else {
        $state = Get-FLTweakStateCore -Tweak $Tweak -SystemProfile $SystemProfile
        $script:StateCache[$cacheKey] = $state
        $script:StateCacheAt = Get-Date
    }
    $status = [string]$state.Status
    if (-not $avail.Available) { $status = 'unavailable' }
    $recommended = Get-FLTweakRecommended -Tweak $Tweak -SystemProfile $SystemProfile -Available $avail.Available
    if ([string]$Tweak.id -like 'GPU03-*' -and -not ([bool]$SystemProfile.GPU.IsHybrid -or [bool]$SystemProfile.Computer.IsLaptop)) {
        $recommended = $false
    }
    $impact = @()
    if ($null -ne $Tweak.PSObject.Properties['impact']) { $impact = @($Tweak.impact) }
    $tags = @()
    if ($null -ne $Tweak.PSObject.Properties['tags']) { $tags = @($Tweak.tags) }
    $profiles = @()
    if ($null -ne $Tweak.PSObject.Properties['profiles']) { $profiles = @($Tweak.profiles) }
    return [pscustomobject]@{
        Tweak        = $Tweak
        Id           = [string]$Tweak.id
        StaticId     = [string](Get-FLEProp $Tweak 'StaticId' ([string]$Tweak.id))
        Name         = [string]$Tweak.name
        Desc         = [string](Get-FLEProp $Tweak 'desc' '')
        Why          = [string](Get-FLEProp $Tweak 'why' '')
        Category     = [string]$Tweak.category
        CategoryName = Get-FLCategoryName -Id ([string]$Tweak.category)
        Kind         = [string]$Tweak.kind
        Risk         = [string]$Tweak.risk
        Impact       = $impact
        Tags         = $tags
        Profiles     = $profiles
        Reboot       = [bool](Get-FLEProp $Tweak 'reboot' $false)
        Game         = Get-FLEProp $Tweak 'Game' $null
        Available    = [bool]$avail.Available
        Reason       = [string]$avail.Reason
        RequiresAdmin= [bool]$avail.RequiresAdmin
        Recommended  = [bool]$recommended
        Status       = $status
        Detail       = [string]$state.Detail
        Applied      = ($status -eq 'applied')
    }
}

function Get-FLTweakViews {
    param(
        $SystemProfile,
        [string]$ProfileId = '',
        [string]$Category = '',
        [switch]$Refresh
    )
    $cat = Get-FLCatalog
    $tweaks = @(Expand-FLCatalog -Catalog $cat -SystemProfile $SystemProfile)
    $profile = $null
    if ($ProfileId) {
        $profile = @($cat.profiles | Where-Object { [string]$_.id -eq $ProfileId } | Select-Object -First 1)
        if ($profile.Count -eq 0) { throw "Profilo non trovato: $ProfileId" }
        $profile = $profile[0]
    }
    $views = @()
    foreach ($t in $tweaks) {
        if ($Category -and [string]$t.category -ne $Category) { continue }
        if ($profile) {
            $cats = @($profile.categories)
            if ($cats -notcontains [string]$t.category) { continue }
            $exclude = @()
            if ($null -ne $profile.PSObject.Properties['exclude']) { $exclude = @($profile.exclude) }
            $sid = [string](Get-FLEProp $t 'StaticId' ([string]$t.id))
            if ($exclude -contains [string]$t.id -or $exclude -contains $sid) { continue }
        }
        $views += Get-FLTweakView -Tweak $t -SystemProfile $SystemProfile -Refresh:$Refresh
    }
    return $views
}

function Get-FLProfileById {
    param([string]$Id)
    $cat = Get-FLCatalog
    $p = @($cat.profiles | Where-Object { [string]$_.id -eq $Id } | Select-Object -First 1)
    if ($p.Count -eq 0) { throw "Profilo non trovato: $Id" }
    return $p[0]
}

function Get-FLTweakById {
    param([string]$Id, $SystemProfile)
    $cat = Get-FLCatalog
    $tweaks = @(Expand-FLCatalog -Catalog $cat -SystemProfile $SystemProfile)
    $t = @($tweaks | Where-Object { [string]$_.id -eq $Id } | Select-Object -First 1)
    if ($t.Count -eq 0) { throw "Tweak non trovato: $Id" }
    return $t[0]
}

function Invoke-FLTweakById {
    param([string]$Id, $SystemProfile, [switch]$Preview, [switch]$Force, $Session = $null)
    $t = Get-FLTweakById -Id $Id -SystemProfile $SystemProfile
    $ownSession = $false
    if (-not $Preview -and $null -eq $Session) {
        $view = Get-FLTweakView -Tweak $t -SystemProfile $SystemProfile
        if ($view.Available -and $view.Status -ne 'applied') {
            $Session = New-FLSession -Name (("Tweak: {0}" -f $t.name)) -SystemProfile $SystemProfile
            $ownSession = $true
        }
    }
    $r = Invoke-FLTweak -Tweak $t -SystemProfile $SystemProfile -Session $Session -Preview:$Preview -Force:$Force
    if ($ownSession -and $Session) {
        if (@($Session.items).Count -eq 0) {
            try { if (Test-Path -LiteralPath $Session.Dir) { Remove-Item -LiteralPath $Session.Dir -Recurse -Force } } catch { }
        } else {
            $Session.status = if ($r.status -eq 'applied') { 'applied' } else { 'partial' }
            Save-FLSession -Session $Session
        }
    }
    return $r
}

function Restore-FLSessionById {
    param([string]$Id, [switch]$Preview)
    $s = @(Get-FLSessions -Refresh | Where-Object { [string]$_.id -eq $Id } | Select-Object -First 1)
    if ($s.Count -eq 0) { throw "Sessione non trovata: $Id" }
    return (Restore-FLSession -Session $s[0] -Preview:$Preview)
}

function Get-FLProfilePreview {
    param([string]$ProfileId, $SystemProfile)
    $profile = Get-FLProfileById -Id $ProfileId
    $views = @(Get-FLTweakViews -SystemProfile $SystemProfile -ProfileId $ProfileId)
    $apply = @($views | Where-Object { $_.Available -and $_.Status -ne 'applied' })
    $already = @($views | Where-Object { $_.Status -eq 'applied' })
    $unavailable = @($views | Where-Object { -not $_.Available })
    return [pscustomobject]@{
        Profile     = $profile
        Total       = $views.Count
        Apply       = $apply.Count
        Already     = $already.Count
        Unavailable = $unavailable.Count
        Views       = $views
        ToApply     = $apply
    }
}

# ---------------------------------------------------------------------------
# Registry backup helper
# ---------------------------------------------------------------------------
function Backup-FLTweakKeys {
    param($Session, $Paths, [string]$Tag)
    if ($null -eq $Session) { return }
    foreach ($p in $Paths) {
        try { Backup-FLSessionRegistry -Session $Session -RegistryPath $p -Tag $Tag | Out-Null } catch { }
    }
}

# ---------------------------------------------------------------------------
# Apply
# ---------------------------------------------------------------------------
function New-FLTweakItem {
    param($Tweak, [switch]$Preview)
    return [pscustomobject]@{
        tweakId    = [string]$Tweak.id
        staticId   = [string](Get-FLEProp $Tweak 'StaticId' ([string]$Tweak.id))
        name       = [string]$Tweak.name
        category   = [string]$Tweak.category
        kind       = [string]$Tweak.kind
        status     = 'pending'
        preview    = [bool]$Preview
        appliedAt  = (Get-Date).ToString('o')
        restoredAt = $null
        error      = ''
        reboot     = [bool](Get-FLEProp $Tweak 'reboot' $false)
        ops        = @()
    }
}

function Invoke-FLRegistryOps {
    param($Tweak, $Session, [switch]$Preview)
    $ops = @($Tweak.ops)
    $backed = @{}
    $result = @()
    $errors = @()
    foreach ($op in $ops) {
        $path = [string]$op.path
        $name = [string]$op.name
        $type = [string]$op.type
        $cur = Get-FLRegistryValue -Path $path -Name $name
        $entry = [pscustomobject]@{
            path    = $path
            name    = $name
            type    = $type
            before  = $cur.Value
            existed = [bool]$cur.Exists
            applied = $false
            skipped = $false
        }
        $already = Test-FLRegistryMatch -Current $cur -Op $op
        if ($already) {
            $entry.skipped = $true
            $result += $entry
            continue
        }
        try {
            if (-not $Preview) {
                if (-not $backed.ContainsKey($path)) {
                    Backup-FLTweakKeys -Session $Session -Paths @($path) -Tag ([string]$Tweak.id)
                    $backed[$path] = $true
                }
                $merge = [string](Get-FLEProp $op 'merge' '')
                if ($merge -eq 'kv') {
                    $newValue = Merge-FLKvString -Current ([string]$cur.Value) -Update ([string]$op.data)
                    Set-FLRegistryValue -Path $path -Name $name -Type $type -Data $newValue
                } else {
                    Set-FLRegistryValue -Path $path -Name $name -Type $type -Data $op.data
                }
            }
            $entry.applied = $true
            $result += $entry
        } catch {
            $errors += ("{0}: {1}" -f $name, $_.Exception.Message)
            $result += $entry
        }
    }
    return [pscustomobject]@{ Ops = $result; Errors = $errors }
}

function Invoke-FLServiceTweak {
    param($Tweak, $Session, [switch]$Preview)
    $svcName = [string]$Tweak.service
    $cur = Get-FLServiceStartType -Service $svcName
    if ($null -eq $cur) { throw "Servizio $svcName non presente" }
    $target = [int]$Tweak.start
    $item = [pscustomobject]@{
        kind            = 'SERVICE'
        service         = $svcName
        beforeStartType = $cur
        targetStart     = $target
        wasRunning      = $false
        applied         = $false
    }
    if ($cur -ge $target) { return [pscustomobject]@{ Item = $item; Skipped = $true; Errors = @() } }
    $svc = Get-Service -Name $svcName -ErrorAction Stop
    $item.wasRunning = ($svc.Status -eq 'Running')
    if (-not $Preview) {
        $targetName = Get-FLServiceStartName -Start $target
        Set-Service -Name $svcName -StartupType $targetName -ErrorAction Stop
        if ($target -eq 4) {
            try { Stop-Service -Name $svcName -Force -ErrorAction Stop } catch { }
        }
    }
    $item.applied = $true
    return [pscustomobject]@{ Item = $item; Skipped = $false; Errors = @() }
}

function Invoke-FLFsutilTweak {
    param($Tweak, [switch]$Preview)
    $setting = [string]$Tweak.setting
    $target = [int]$Tweak.value
    $cur = Get-FLFsutilValue -Setting $setting
    $item = [pscustomobject]@{
        kind    = 'FSUTIL'
        setting = $setting
        before  = $cur
        target  = $target
        applied = $false
    }
    if ($null -ne $cur -and $cur -eq $target) { return [pscustomobject]@{ Item = $item; Skipped = $true; Errors = @() } }
    if (-not $Preview) {
        $r = Invoke-FLNative -FilePath 'fsutil.exe' -Arguments @('behavior', 'set', $setting, [string]$target)
        if ($r.ExitCode -ne 0) { throw ("fsutil {0}: {1}" -f $setting, $r.Output) }
        $script:FsutilCache.Remove($setting)
    }
    $item.applied = $true
    return [pscustomobject]@{ Item = $item; Skipped = $false; Errors = @() }
}

function Invoke-FLPowerTweak {
    param($SystemProfile, [switch]$Preview)
    $plan = Set-FLPowerPlan -SystemProfile $SystemProfile -Preview:$Preview
    $item = [pscustomobject]@{
        kind          = 'POWER'
        previousPlan  = [string]$plan.PreviousPlan
        customPlan    = [string]$plan.Guid
        overlayBefore = [string]$plan.PreviousOverlay
        overlaySet    = [string]$plan.Overlay
        planName      = [string]$plan.Name
        applied       = $true
    }
    return [pscustomobject]@{ Item = $item; Skipped = $false; Errors = @() }
}

function Invoke-FLPsTweak {
    param($Tweak, $SystemProfile, $Session, [switch]$Preview)
    $action = [string]$Tweak.action
    $item = [pscustomobject]@{
        kind    = 'PS'
        action  = $action
        before  = $null
        added   = @()
        applied = $false
    }
    switch ($action) {
        'MemoryCompression' {
            $mm = Get-FLMemoryAgentState -Name 'MemoryCompression'
            if (-not $mm.Known -and -not $Preview) { throw 'Impossibile leggere lo stato della compressione memoria' }
            $item.before = [bool]$mm.Enabled
            if ($mm.Known -and -not $mm.Enabled) { return [pscustomobject]@{ Item = $item; Skipped = $true; Errors = @() } }
            if (-not $Preview) { Disable-MMAgent -MemoryCompression -ErrorAction Stop }
            $item.applied = $true
        }
        'PageCombining' {
            $mm = Get-FLMemoryAgentState -Name 'PageCombining'
            if (-not $mm.Known -and -not $Preview) { throw 'Impossibile leggere lo stato di page combining' }
            $item.before = [bool]$mm.Enabled
            if ($mm.Known -and -not $mm.Enabled) { return [pscustomobject]@{ Item = $item; Skipped = $true; Errors = @() } }
            if (-not $Preview) { Disable-MMAgent -PageCombining -ErrorAction Stop }
            $item.applied = $true
        }
        'NetAdapterPower' {
            $rows = @(Get-FLNetAdapterRegistryState)
            if ($rows.Count -eq 0) { throw 'Nessuna scheda di rete fisica attiva' }
            $ops = @()
            $errors = @()
            $backed = @{}
            foreach ($row in $rows) {
                $entry = [pscustomobject]@{
                    path    = [string]$row.KeyPath
                    name    = 'PnPCapabilities'
                    type    = 'REG_DWORD'
                    before  = $row.Value
                    existed = [bool]$row.Existed
                    applied = $false
                    skipped = $false
                }
                if ($row.Existed -and [int]$row.Value -eq 24) {
                    $entry.skipped = $true
                    $ops += $entry
                    continue
                }
                try {
                    if (-not $Preview) {
                        if (-not $backed.ContainsKey($row.KeyPath)) {
                            Backup-FLTweakKeys -Session $Session -Paths @($row.KeyPath) -Tag ([string]$Tweak.id)
                            $backed[$row.KeyPath] = $true
                        }
                        Set-FLRegistryValue -Path $row.KeyPath -Name 'PnPCapabilities' -Type 'REG_DWORD' -Data 24
                    }
                    $entry.applied = $true
                } catch {
                    $errors += ("{0}: {1}" -f $row.AdapterName, $_.Exception.Message)
                }
                $ops += $entry
            }
            $item.ops = $ops
            $item.applied = (@($ops | Where-Object { $_.applied -or $_.skipped }).Count -eq $ops.Count)
            $item.before = @($rows | ForEach-Object { [pscustomobject]@{ Adapter = $_.AdapterName; Value = $_.Value; Existed = $_.Existed } })
            # NetAdapterPower is stored as registry operations so the generic
            # restore engine can roll it back without a special case.
            $item.kind = 'REG_SET'
            if ($errors.Count -gt 0) {
                return [pscustomobject]@{ Item = $item; Skipped = $false; Errors = $errors }
            }
        }
        'DefenderExclusion' {
            $roots = @()
            foreach ($g in @($SystemProfile.Games)) {
                $r = [string](Get-FLEProp $g 'Root' '')
                if ($r) { $roots += $r }
            }
            if ($roots.Count -eq 0) { throw 'Nessuna cartella di gioco da escludere' }
            $pref = $null
            if (-not $Preview) { $pref = Get-MpPreference -ErrorAction Stop }
            $excluded = @()
            if ($pref) { $excluded = @($pref.ExclusionPath) }
            $added = @()
            foreach ($r in $roots) {
                $isThere = $false
                foreach ($e in $excluded) {
                    if ([string]$e -and ([string]$e).TrimEnd('\') -ieq $r.TrimEnd('\')) { $isThere = $true; break }
                }
                if ($isThere) { continue }
                if (-not $Preview) { Add-MpPreference -ExclusionPath $r -ErrorAction Stop }
                $added += $r
            }
            $item.added = $added
            if ($added.Count -eq 0) { return [pscustomobject]@{ Item = $item; Skipped = $true; Errors = @() } }
            $item.applied = $true
        }
        default { throw "Azione PS non supportata: $action" }
    }
    return [pscustomobject]@{ Item = $item; Skipped = $false; Errors = @() }
}

function Invoke-FLTweak {
    param(
        $Tweak,
        $SystemProfile,
        $Session = $null,
        [switch]$Preview,
        [switch]$Force
    )
    if (-not $Preview -and -not (Test-FLAdmin)) {
        throw 'FrameLab richiede privilegi di amministratore per applicare le modifiche.'
    }
    $item = New-FLTweakItem -Tweak $Tweak -Preview:$Preview
    $avail = Resolve-FLTweakAvailability -Tweak $Tweak -SystemProfile $SystemProfile
    if (-not $avail.Available) {
        $item.status = 'skipped'
        $item.error = $avail.Reason
        return $item
    }
    $current = Get-FLTweakStateCore -Tweak $Tweak -SystemProfile $SystemProfile
    if ($current.Status -eq 'applied' -and -not $Force) {
        $item.status = 'already'
        $item.error = ''
        return $item
    }

    $outcome = $null
    try {
        switch ([string]$Tweak.kind) {
            'REG_SET'          { $outcome = Invoke-FLRegistryOps -Tweak $Tweak -Session $Session -Preview:$Preview }
            'SERVICE'          { $outcome = Invoke-FLServiceTweak -Tweak $Tweak -Session $Session -Preview:$Preview }
            'FSUTIL'           { $outcome = Invoke-FLFsutilTweak -Tweak $Tweak -Preview:$Preview }
            'POWER'            { $outcome = Invoke-FLPowerTweak -SystemProfile $SystemProfile -Preview:$Preview }
            'PS'               { $outcome = Invoke-FLPsTweak -Tweak $Tweak -SystemProfile $SystemProfile -Session $Session -Preview:$Preview }
            'GAME_EXE_GPU' {
                $exe = [string](Get-FLEProp $Tweak.Game 'Exe' '')
                if (-not $exe) { throw 'Eseguibile del gioco non disponibile' }
                $ops = @([pscustomobject]@{
                    path = 'HKCU\Software\Microsoft\DirectX\UserGpuPreferences'
                    name = $exe
                    type = 'REG_SZ'
                    data = 'GpuPreference=2;'
                    merge = 'kv'
                })
                $shim = [pscustomobject]@{ id = [string]$Tweak.id; ops = $ops }
                $outcome = Invoke-FLRegistryOps -Tweak $shim -Session $Session -Preview:$Preview
            }
            'GAME_EXE_FSO' {
                $exe = [string](Get-FLEProp $Tweak.Game 'Exe' '')
                if (-not $exe) { throw 'Eseguibile del gioco non disponibile' }
                $regPath = 'HKCU\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
                $cur = Get-FLRegistryValue -Path $regPath -Name $exe
                $before = if ($cur.Exists) { [string]$cur.Value } else { $null }
                $entry = [pscustomobject]@{
                    path    = $regPath
                    name    = $exe
                    type    = 'REG_SZ'
                    before  = $before
                    existed = [bool]$cur.Exists
                    applied = $false
                    skipped = $false
                }
                if ($cur.Exists -and ([string]$cur.Value -match 'DISABLEDXMAXIMIZEDWINDOWEDMODE')) {
                    $entry.skipped = $true
                } else {
                    if (-not $Preview) {
                        Backup-FLTweakKeys -Session $Session -Paths @($regPath) -Tag ([string]$Tweak.id)
                        $newValue = 'DISABLEDXMAXIMIZEDWINDOWEDMODE'
                        if ($cur.Exists -and ([string]$cur.Value).Trim()) {
                            $newValue = ([string]$cur.Value).Trim() + ' DISABLEDXMAXIMIZEDWINDOWEDMODE'
                        } else {
                            $newValue = '~ DISABLEDXMAXIMIZEDWINDOWEDMODE'
                        }
                        Set-FLRegistryValue -Path $regPath -Name $exe -Type 'REG_SZ' -Data $newValue
                    }
                    $entry.applied = $true
                }
                $outcome = [pscustomobject]@{ Ops = @($entry); Errors = @() }
            }
            default { throw "Tipo non supportato: $($Tweak.kind)" }
        }
    } catch {
        $item.status = 'failed'
        $item.error = $_.Exception.Message
        Write-FLLog -Level 'ERR' -Message ("{0}: {1}" -f $Tweak.id, $_.Exception.Message)
        return $item
    }

    $ops = @()
    if ($null -ne $outcome.PSObject.Properties['Ops']) { $ops = @($outcome.Ops) }
    $item.ops = $ops
    $errors = @()
    if ($null -ne $outcome.PSObject.Properties['Errors']) { $errors = @($outcome.Errors) }
    if ($null -ne $outcome.PSObject.Properties['Item'] -and $outcome.Item) {
        foreach ($p in $outcome.Item.PSObject.Properties) {
            $item | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force
        }
    }
    # Game executable tweaks are persisted as registry operations so the
    # generic restore engine can undo them without dedicated code.
    if ([string]$Tweak.kind -in @('GAME_EXE_GPU','GAME_EXE_FSO')) { $item.kind = 'REG_SET' }
    $skipped = [bool](Get-FLEProp $outcome 'Skipped' $false)

    if ($errors.Count -gt 0) {
        $item.status = 'partial'
        $item.error = ($errors -join '; ')
        Write-FLLog -Level 'WARN' -Message ("{0}: applicato parzialmente - {1}" -f $Tweak.id, $item.error)
    } else {
        $item.status = 'applied'
        if ($skipped) { $item.error = '' }
        Write-FLLog -Level 'OK' -Message ("{0}: {1}" -f $Tweak.id, $Tweak.name)
    }

    if ($item.status -eq 'applied') {
        if (-not $Preview) { Set-FLStateEntry -Id ([string]$Tweak.id) -Status 'applied' -Detail ([string]$Tweak.name) }
    }
    if ($Session -and -not $Preview -and $item.status -in @('applied','partial')) {
        Add-FLSessionItem -Session $Session -Item $item
    }
    Clear-FLStateCache
    return $item
}

# ---------------------------------------------------------------------------
# Power plan
# ---------------------------------------------------------------------------
function Invoke-PowerCfg {
    param([string[]]$Arguments)
    $r = Invoke-FLNative -FilePath 'powercfg.exe' -Arguments $Arguments
    if ($r.ExitCode -ne 0) { throw ("powercfg {0}: {1}" -f ($Arguments -join ' '), $r.Output) }
    return $r.Output
}

function Set-FLPowerValue {
    param(
        [string]$Guid,
        [string]$Sub,
        [string]$Setting,
        [int]$Ac,
        $Dc = $null
    )
    if ($null -eq $Dc) { $Dc = $Ac }
    Invoke-PowerCfg -Arguments @('/setacvalueindex', $Guid, $Sub, $Setting, [string]$Ac) | Out-Null
    Invoke-PowerCfg -Arguments @('/setdcvalueindex', $Guid, $Sub, $Setting, [string]$Dc) | Out-Null
}

function Set-FLPowerPlan {
    param($SystemProfile, [switch]$Preview)
    $previous = [string]$SystemProfile.Power.ActiveGuid
    if (-not $previous) {
        $r = Invoke-FLNative -FilePath 'powercfg.exe' -Arguments @('/getactivescheme')
        if ($r.Output -match '([0-9a-fA-F-]{36})') { $previous = $matches[1] }
    }
    $isLaptop = [bool]$SystemProfile.Computer.IsLaptop
    $isAMD = [bool]$SystemProfile.CPU.IsAMD
    $isX3D = [bool]$SystemProfile.CPU.IsX3D
    $overlayBefore = [string]$SystemProfile.Power.OverlayGuid
    if (-not $overlayBefore) {
        try {
            $o = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -ErrorAction SilentlyContinue
            $overlayBefore = [string](Get-FLEProp $o 'ActiveOverlayAcPowerScheme' '')
        } catch { }
    }

    $base = $script:Power.HighPerformance
    if ($isLaptop -or $isAMD) { $base = $script:Power.Balanced }

    if ($Preview) {
        return [pscustomobject]@{
            Guid = '00000000-0000-0000-0000-000000000000'
            Name = 'FrameLab Gaming (demo)'
            PreviousPlan = $previous
            PreviousOverlay = $overlayBefore
            Overlay = ''
            Base = $base
            Preview = $true
        }
    }

    $out = Invoke-PowerCfg -Arguments @('/duplicatescheme', $base)
    $m = [regex]::Match($out, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
    if (-not $m.Success) { throw 'powercfg non ha restituito il GUID del nuovo piano' }
    $guid = $m.Value

    try {
        Invoke-PowerCfg -Arguments @('/changename', $guid, 'FrameLab Gaming', 'Piano creato da FrameLab') | Out-Null
        if ($isLaptop) {
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.MinState -Ac 5 -Dc 0
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.MaxState -Ac 100 -Dc 100
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.BoostMode -Ac 2 -Dc 1
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.MinCores -Ac 100 -Dc 50
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.Epp -Ac 0 -Dc 50
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.SysCool -Ac 1 -Dc 0
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubDisk -Setting $script:Power.DiskIdle -Ac 0 -Dc 600
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubPciExpress -Setting $script:Power.Aspm -Ac 0 -Dc 1
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubUsb -Setting $script:Power.UsbSuspend -Ac 0 -Dc 1
        } elseif ($isAMD) {
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.MinState -Ac 5 -Dc 5
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.MaxState -Ac 100 -Dc 100
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.BoostMode -Ac 2 -Dc 2
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.SysCool -Ac 1 -Dc 1
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubDisk -Setting $script:Power.DiskIdle -Ac 0 -Dc 0
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubPciExpress -Setting $script:Power.Aspm -Ac 0 -Dc 0
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubUsb -Setting $script:Power.UsbSuspend -Ac 0 -Dc 0
        } else {
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.MinState -Ac 5 -Dc 5
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.MaxState -Ac 100 -Dc 100
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.BoostMode -Ac 2 -Dc 2
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.MinCores -Ac 100 -Dc 100
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.Epp -Ac 0 -Dc 0
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubProcessor -Setting $script:Power.SysCool -Ac 1 -Dc 1
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubDisk -Setting $script:Power.DiskIdle -Ac 0 -Dc 0
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubPciExpress -Setting $script:Power.Aspm -Ac 0 -Dc 0
            Set-FLPowerValue -Guid $guid -Sub $script:Power.SubUsb -Setting $script:Power.UsbSuspend -Ac 0 -Dc 0
        }
        Invoke-PowerCfg -Arguments @('/setactive', $guid) | Out-Null
        $overlay = ''
        if ((Get-FLIsWindows11) -and -not $isLaptop) {
            try {
                Invoke-PowerCfg -Arguments @('/overlaysetactive', $script:Power.UltimateOverlay) | Out-Null
                $overlay = $script:Power.UltimateOverlay
            } catch {
                Write-FLLog -Level 'WARN' -Message ("Overlay prestazioni non disponibile: {0}" -f $_.Exception.Message)
            }
        }
        return [pscustomobject]@{
            Guid = $guid
            Name = 'FrameLab Gaming'
            PreviousPlan = $previous
            PreviousOverlay = $overlayBefore
            Overlay = $overlay
            Base = $base
            Preview = $false
        }
    } catch {
        try { Invoke-PowerCfg -Arguments @('/delete', $guid) | Out-Null } catch { }
        throw
    }
}

# ---------------------------------------------------------------------------
# Restore helpers (called by Core)
# ---------------------------------------------------------------------------
function Restore-FLPsAction {
    param($Item, [switch]$Preview)
    $action = [string]$Item.action
    switch ($action) {
        'MemoryCompression' {
            if (-not $Preview) {
                if ([bool]$Item.before) { Enable-MMAgent -MemoryCompression -ErrorAction Stop }
                else { Disable-MMAgent -MemoryCompression -ErrorAction Stop }
            }
            Write-FLLog -Level 'OK' -Message 'Compressione memoria ripristinata.'
            return $true
        }
        'PageCombining' {
            if (-not $Preview) {
                if ([bool]$Item.before) { Enable-MMAgent -PageCombining -ErrorAction Stop }
                else { Disable-MMAgent -PageCombining -ErrorAction Stop }
            }
            Write-FLLog -Level 'OK' -Message 'Page combining ripristinato.'
            return $true
        }
        'DefenderExclusion' {
            foreach ($path in @($Item.added)) {
                if (-not $path) { continue }
                if (-not $Preview) { Remove-MpPreference -ExclusionPath $path -ErrorAction Stop }
                Write-FLLog -Level 'OK' -Message ("Esclusione rimossa: {0}" -f $path)
            }
            return $true
        }
        default {
            Write-FLLog -Level 'WARN' -Message ("Ripristino PS non supportato: {0}" -f $action)
            return $false
        }
    }
}

function Restore-FLTweak {
    param([string]$TweakId, [switch]$Preview)
    $sessions = @(Get-FLSessions -Refresh)
    foreach ($s in $sessions) {
        $items = @($s.items)
        [array]::Reverse($items)
        foreach ($item in $items) {
            if ([string]$item.tweakId -ne $TweakId) { continue }
            if ($item.status -notin @('applied','partial')) { continue }
            $r = Restore-FLSessionItem -Item $item -Preview:$Preview
            if ($r.Failed -eq 0) {
                $item.status = 'restored'
                $item | Add-Member -NotePropertyName restoredAt -NotePropertyValue (Get-Date).ToString('o') -Force
            } else {
                $item.status = 'partial'
            }
            $remaining = @($s.items | Where-Object { $_.status -in @('applied','partial') }).Count
            $s.status = if ($remaining -eq 0) { 'restored' } else { 'partial' }
            if (-not $Preview) { Save-FLSession -Session $s }
            Remove-FLStateEntry -Id $TweakId
            Clear-FLStateCache
            return $r
        }
    }
    return [pscustomobject]@{ Restored = 0; Failed = 0; Manual = @(); Errors = @(); Message = 'Nessuna modifica da ripristinare' }
}

# ---------------------------------------------------------------------------
# Profiles
# ---------------------------------------------------------------------------
function New-FLRestorePoint {
    param([string]$Description = 'FrameLab')
    try {
        Checkpoint-Computer -Description $Description -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
        return [pscustomobject]@{ Created = $true; Message = 'Punto di ripristino creato.' }
    } catch {
        Write-FLLog -Level 'WARN' -Message ("Punto di ripristino non creato: {0}" -f $_.Exception.Message)
        return [pscustomobject]@{ Created = $false; Message = $_.Exception.Message }
    }
}

function Invoke-FLProfile {
    param(
        [string]$ProfileId,
        $SystemProfile,
        [switch]$Preview,
        [switch]$SkipRestorePoint
    )
    if (-not $Preview -and -not (Test-FLAdmin)) {
        throw 'FrameLab richiede privilegi di amministratore.'
    }
    $profile = Get-FLProfileById -Id $ProfileId
    $views = @(Get-FLTweakViews -SystemProfile $SystemProfile -ProfileId $ProfileId -Refresh)
    $targets = @($views | Where-Object { $_.Available -and $_.Status -ne 'applied' })
    $started = Get-Date
    $session = $null
    $restorePoint = $null
    if (-not $Preview) {
        $session = New-FLSession -Name ("Profilo {0}" -f $profile.name) -SystemProfile $SystemProfile
        if (-not $SkipRestorePoint -and (Get-FLSetting 'AutoRestorePoint')) {
            $restorePoint = New-FLRestorePoint -Description ("FrameLab - Profilo {0}" -f $profile.name)
            $session | Add-Member -NotePropertyName restorePoint -NotePropertyValue $restorePoint -Force
        }
    }
    $results = @()
    foreach ($v in $targets) {
        $r = Invoke-FLTweak -Tweak $v.Tweak -SystemProfile $SystemProfile -Session $session -Preview:$Preview
        $results += $r
    }
    $applied = @($results | Where-Object { $_.status -eq 'applied' }).Count
    $failed = @($results | Where-Object { $_.status -eq 'failed' }).Count
    $partial = @($results | Where-Object { $_.status -eq 'partial' }).Count
    $skipped = @($results | Where-Object { $_.status -eq 'skipped' }).Count
    $already = @($views | Where-Object { $_.Status -eq 'applied' }).Count
    if ($session) {
        $session.status = if ($failed -eq 0 -and $partial -eq 0) { 'applied' } else { 'partial' }
        $session | Add-Member -NotePropertyName summary -NotePropertyValue ([pscustomobject]@{
            applied = $applied; failed = $failed; partial = $partial; skipped = $skipped; already = $already
        }) -Force
        Save-FLSession -Session $session
    }
    Clear-FLStateCache
    return [pscustomobject]@{
        Profile      = [string]$profile.id
        ProfileName  = [string]$profile.name
        SessionId    = if ($session) { [string]$session.id } else { '' }
        Preview      = [bool]$Preview
        Started      = $started.ToString('o')
        Finished     = (Get-Date).ToString('o')
        Applied      = $applied
        Failed       = $failed
        Partial      = $partial
        Skipped      = $skipped
        Already      = $already
        Total        = $views.Count
        RestorePoint = $restorePoint
        Results      = $results
    }
}

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------
function Get-FLFolderSize {
    param([string]$Path)
    if (-not $Path) { return 0 }
    try {
        if (-not (Test-Path -LiteralPath $Path -ErrorAction Stop)) { return 0 }
    } catch { return 0 }
    $sum = 0
    try {
        $items = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue
        foreach ($i in $items) { $sum += [double]$i.Length }
    } catch { }
    return $sum
}

function Get-FLRecycleBinSize {
    try {
        $shell = New-Object -ComObject Shell.Application
        $bin = $shell.Namespace(0xA)
        $sum = 0
        foreach ($item in @($bin.Items())) { $sum += [double]$item.Size }
        return $sum
    } catch { return 0 }
}

function Invoke-FLCleanup {
    param([string[]]$Ids, [switch]$Preview)
    $targets = @(
        [pscustomobject]@{ Id = 'usertemp'; Name = 'File temporanei utente'; Path = $env:TEMP; Type = 'folder' },
        [pscustomobject]@{ Id = 'wintemp'; Name = 'File temporanei Windows'; Path = (Join-Path $env:SystemRoot 'Temp'); Type = 'folder' },
        [pscustomobject]@{ Id = 'wucache'; Name = 'Cache Windows Update'; Path = (Join-Path $env:SystemRoot 'SoftwareDistribution\Download'); Type = 'folder' },
        [pscustomobject]@{ Id = 'docache'; Name = 'Cache Delivery Optimization'; Path = (Join-Path $env:SystemRoot 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache'); Type = 'folder' },
        [pscustomobject]@{ Id = 'wer'; Name = 'Report errori Windows'; Path = (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue'); Type = 'folder' },
        [pscustomobject]@{ Id = 'werarchive'; Name = 'Archivio report errori'; Path = (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive'); Type = 'folder' },
        [pscustomobject]@{ Id = 'recycle'; Name = 'Cestino'; Path = ''; Type = 'recycle' }
    )
    if ($Ids -and @($Ids).Count -gt 0) {
        $targets = @($targets | Where-Object { $Ids -contains [string]$_.Id })
    }
    $items = @()
    $total = 0
    foreach ($t in $targets) {
        $size = 0
        if ($t.Type -eq 'recycle') {
            $size = Get-FLRecycleBinSize
        } else {
            $size = Get-FLFolderSize -Path $t.Path
        }
        $status = 'skipped'
        $detail = ''
        if ($size -le 0) {
            $detail = 'Gia vuoto'
        } elseif ($Preview) {
            $status = 'preview'
            $detail = 'Verra liberato'
            $total += $size
        } else {
            try {
                if ($t.Type -eq 'recycle') {
                    Clear-RecycleBin -Force -ErrorAction Stop
                } else {
                    $exists = $false
                    try { $exists = Test-Path -LiteralPath $t.Path -ErrorAction Stop } catch { $exists = $false }
                    if ($exists) {
                        Get-ChildItem -LiteralPath $t.Path -Force -ErrorAction SilentlyContinue | ForEach-Object {
                            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
                        }
                    }
                }
                $status = 'cleaned'
                $detail = 'Pulito'
                $total += $size
            } catch {
                $status = 'failed'
                $detail = $_.Exception.Message
            }
        }
        $items += [pscustomobject]@{
            Id     = $t.Id
            Name   = $t.Name
            Path   = $t.Path
            Bytes  = $size
            Size   = Format-FLBytes -Bytes $size
            Status = $status
            Detail = $detail
        }
    }
    if (-not $Preview) {
        try { Invoke-FLNative -FilePath 'ipconfig.exe' -Arguments @('/flushdns') | Out-Null } catch { }
    }
    Clear-FLStateCache
    return [pscustomobject]@{
        Items = $items
        TotalBytes = $total
        Total = Format-FLBytes -Bytes $total
        Preview = [bool]$Preview
        At = (Get-Date).ToString('o')
    }
}

# ---------------------------------------------------------------------------
# Appx debloat
# ---------------------------------------------------------------------------
function Get-FLAppxCatalog {
    return @(
        [pscustomobject]@{ Id = 'Clipchamp.Clipchamp'; Name = 'Clipchamp'; Desc = 'Editor video integrato di Windows'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.BingNews'; Name = 'Notizie'; Desc = 'App Notizie e feed MSN'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.BingWeather'; Name = 'Meteo'; Desc = 'App Meteo'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.MicrosoftSolitaireCollection'; Name = 'Solitaire'; Desc = 'Raccolta di giochi di carte'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.GetHelp'; Name = 'Get Help'; Desc = 'Assistenza Microsoft'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.Getstarted'; Name = 'Tips'; Desc = 'Suggerimenti e tour di Windows'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.MicrosoftOfficeHub'; Name = 'Office Hub'; Desc = 'Hub Office preinstallato'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.SkypeApp'; Name = 'Skype'; Desc = 'Client Skype'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.ZuneMusic'; Name = 'Media Player'; Desc = 'Lettore musicale moderno'; Risk = 'medium' },
        [pscustomobject]@{ Id = 'Microsoft.ZuneVideo'; Name = 'Film e TV'; Desc = 'Lettore video e acquisti'; Risk = 'medium' },
        [pscustomobject]@{ Id = 'Microsoft.Microsoft3DViewer'; Name = '3D Viewer'; Desc = 'Visualizzatore modelli 3D'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.Print3D'; Name = 'Print 3D'; Desc = 'Stampa 3D'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.OneConnect'; Name = 'Mobile Plans'; Desc = 'Piani dati mobili'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.MixedReality.Portal'; Name = 'Mixed Reality'; Desc = 'Portale realtà mista'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.Wallet'; Name = 'Wallet'; Desc = 'Portafoglio digitale'; Risk = 'low' },
        [pscustomobject]@{ Id = 'Microsoft.People'; Name = 'Persone'; Desc = 'Rubrica e contatti'; Risk = 'medium' }
    )
}

function Get-FLAppxState {
    param([switch]$Refresh)
    if ($script:AppxCache -and -not $Refresh) { return $script:AppxCache }
    $installed = @()
    try { $installed = @(Get-AppxPackage -ErrorAction SilentlyContinue) } catch { }
    $result = @()
    foreach ($a in (Get-FLAppxCatalog)) {
        $pkg = @($installed | Where-Object { [string]$_.Name -like $a.Id } | Select-Object -First 1)
        $isInstalled = ($pkg.Count -gt 0)
        $result += [pscustomobject]@{
            Id = $a.Id
            Name = $a.Name
            Desc = $a.Desc
            Risk = $a.Risk
            Installed = $isInstalled
            PackageFullName = if ($isInstalled) { [string]$pkg[0].PackageFullName } else { '' }
        }
    }
    $script:AppxCache = $result
    return $result
}

function Remove-FLAppx {
    param([string[]]$Ids, [switch]$Preview)
    if (-not $Preview -and -not (Test-FLAdmin)) { throw 'Serve amministratore per rimuovere le app.' }
    $state = @(Get-FLAppxState -Refresh)
    $results = @()
    foreach ($id in $Ids) {
        $app = @($state | Where-Object { [string]$_.Id -eq $id } | Select-Object -First 1)
        if ($app.Count -eq 0) { continue }
        $app = $app[0]
        if (-not $app.Installed) {
            $results += [pscustomobject]@{ Id = $id; Name = $app.Name; Status = 'absent'; Detail = 'Gia rimossa' }
            continue
        }
        if ($Preview) {
            $results += [pscustomobject]@{ Id = $id; Name = $app.Name; Status = 'preview'; Detail = 'Verrà rimossa' }
            continue
        }
        try {
            Remove-AppxPackage -Package $app.PackageFullName -ErrorAction Stop
            $results += [pscustomobject]@{ Id = $id; Name = $app.Name; Status = 'removed'; Detail = 'Rimossa' }
        } catch {
            $results += [pscustomobject]@{ Id = $id; Name = $app.Name; Status = 'failed'; Detail = $_.Exception.Message }
        }
    }
    $script:AppxCache = $null
    return $results
}

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
function Get-FLReportHtml {
    param($SystemProfile)
    $brand = Get-FLBrand
    $health = $SystemProfile.Health
    $views = @(Get-FLTweakViews -SystemProfile $SystemProfile)
    $applied = @($views | Where-Object { $_.Status -eq 'applied' })
    $sessions = @(Get-FLSessions -Refresh)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!DOCTYPE html><html lang="it"><head><meta charset="utf-8">')
    [void]$sb.AppendLine("<title>$($brand.product) - Report</title>")
    [void]$sb.AppendLine('<style>')
    [void]$sb.AppendLine('body{font-family:Segoe UI,system-ui,sans-serif;background:#0A0D12;color:#E6EDF7;margin:0;padding:40px}')
    [void]$sb.AppendLine('.wrap{max-width:980px;margin:0 auto}h1{font-size:28px;margin:0 0 4px}h2{font-size:18px;margin:28px 0 10px;color:#22D3EE}')
    [void]$sb.AppendLine('.muted{color:#8A9BB3}.card{background:#11161F;border:1px solid #222C3A;border-radius:14px;padding:18px;margin:12px 0}')
    [void]$sb.AppendLine('.score{font-size:52px;font-weight:700;color:#7C5CFF}.grid{display:grid;grid-template-columns:1fr 1fr;gap:12px}')
    [void]$sb.AppendLine('table{width:100%;border-collapse:collapse;font-size:13px}td,th{text-align:left;padding:7px 6px;border-bottom:1px solid #222C3A}')
    [void]$sb.AppendLine('.ok{color:#34D399}.bad{color:#F87171}.warn{color:#FBBF24}code{color:#22D3EE}')
    [void]$sb.AppendLine('</style></head><body><div class="wrap">')
    [void]$sb.AppendLine("<h1>$($brand.product)</h1><div class='muted'>$($brand.tagline) - Report generato il $(Get-FLTimestamp)</div>")
    [void]$sb.AppendLine("<div class='card'><div class='score'>$($health.Score)/100</div><div>$($health.Grade)</div><div class='muted'>$($health.Passed) controlli superati, $($health.Failed) da migliorare</div></div>")
    [void]$sb.AppendLine('<h2>Sistema</h2><div class="card"><table>')
    $rows = @(
        @('OS', ("{0} {1} (build {2})" -f $SystemProfile.OS.Caption, $SystemProfile.OS.DisplayVersion, $SystemProfile.OS.BuildFull)),
        @('CPU', ("{0} - {1} core / {2} thread" -f $SystemProfile.CPU.Name, $SystemProfile.CPU.Cores, $SystemProfile.CPU.Threads)),
        @('GPU', ("{0} - {1} GB VRAM" -f $SystemProfile.GPU.Name, $SystemProfile.GPU.VRAMGB)),
        @('RAM', ("{0} GB {1} {2} MT/s ({3} canali)" -f $SystemProfile.RAM.TotalGB, $SystemProfile.RAM.Type, $SystemProfile.RAM.ConfiguredSpeedMTs, $SystemProfile.RAM.Channels)),
        @('Storage', ("{0} - {1} {2}" -f $SystemProfile.Storage.Name, $SystemProfile.Storage.MediaType, $SystemProfile.Storage.BusType)),
        @('Display', ("{0} @ {1} Hz (max {2} Hz)" -f $SystemProfile.Display.Resolution, $SystemProfile.Display.CurrentHz, $SystemProfile.Display.MaxHz)),
        @('Power', [string]$SystemProfile.Power.ActiveName),
        @('Security', ("VBS {0} - HVCI {1} - Secure Boot {2}" -f $SystemProfile.Security.VBSStatus, $SystemProfile.Security.HVCI, $SystemProfile.Security.SecureBoot))
    )
    foreach ($r in $rows) {
        [void]$sb.AppendLine("<tr><th>$([System.Net.WebUtility]::HtmlEncode($r[0]))</th><td>$([System.Net.WebUtility]::HtmlEncode([string]$r[1]))</td></tr>")
    }
    [void]$sb.AppendLine('</table></div>')
    [void]$sb.AppendLine('<h2>Opportunita</h2><div class="card"><table>')
    foreach ($o in @($health.Opportunities)) {
        [void]$sb.AppendLine("<tr><td>$([System.Net.WebUtility]::HtmlEncode([string]$o.Title))</td><td class='warn'>$([System.Net.WebUtility]::HtmlEncode([string]$o.Detail))</td><td>+$($o.Weight)</td></tr>")
    }
    [void]$sb.AppendLine('</table></div>')
    [void]$sb.AppendLine('<h2>Tweak attivi</h2><div class="card"><table>')
    foreach ($v in $applied) {
        [void]$sb.AppendLine("<tr><td><code>$([System.Net.WebUtility]::HtmlEncode($v.Id))</code></td><td>$([System.Net.WebUtility]::HtmlEncode($v.Name))</td><td class='ok'>$($v.Status)</td></tr>")
    }
    [void]$sb.AppendLine('</table></div>')
    [void]$sb.AppendLine('<h2>Sessioni</h2><div class="card"><table>')
    foreach ($s in $sessions) {
        [void]$sb.AppendLine("<tr><td>$([System.Net.WebUtility]::HtmlEncode([string]$s.id))</td><td>$([System.Net.WebUtility]::HtmlEncode([string]$s.name))</td><td>$($s.AppliedCount) applicati</td><td>$([System.Net.WebUtility]::HtmlEncode([string]$s.status))</td></tr>")
    }
    [void]$sb.AppendLine('</table></div>')
    [void]$sb.AppendLine("<div class='muted' style='margin-top:24px'>$($brand.copyright) - Nessuna telemetria. Report generato localmente.</div>")
    [void]$sb.AppendLine('</div></body></html>')
    return $sb.ToString()
}

function Export-FLReport {
    param($SystemProfile, [string]$Path = '')
    if (-not $Path) {
        $dir = (Get-FLPaths).Reports
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $Path = Join-Path $dir ("FrameLab-Report-{0}.html" -f (Get-FLTimestamp -ForFile))
    }
    $html = Get-FLReportHtml -SystemProfile $SystemProfile
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $html, (New-Object System.Text.UTF8Encoding($false)))
    return $Path
}

# ---------------------------------------------------------------------------
# Recommendations for dashboard
# ---------------------------------------------------------------------------
function Get-FLRecommendedActions {
    param($SystemProfile, [int]$Limit = 6)
    $actions = @()
    foreach ($o in @($SystemProfile.Health.Opportunities)) {
        $actions += [pscustomobject]@{
            Title    = [string]$o.Title
            Detail   = [string]$o.Detail
            Page     = [string]$o.FixPage
            TweakId  = [string]$o.FixTweak
            Weight   = [int]$o.Weight
            Kind     = 'health'
        }
    }
    $views = @(Get-FLTweakViews -SystemProfile $SystemProfile)
    foreach ($v in @($views | Where-Object { $_.Recommended -and $_.Status -ne 'applied' -and $_.Available })) {
        $actions += [pscustomobject]@{
            Title    = $v.Name
            Detail   = $v.Desc
            Page     = 'tweaks'
            TweakId  = $v.Id
            Weight   = 3
            Kind     = 'tweak'
        }
    }
    return @($actions | Sort-Object -Property @{ Expression = { $_.Weight }; Descending = $true } | Select-Object -First $Limit)
}

Export-ModuleMember -Function @(
    'Get-FLCatalog','Get-FLCatalogPath','Expand-FLCatalog','Get-FLCategoryName',
    'Resolve-FLTweakAvailability','Get-FLTweakRecommended','Get-FLTweakView','Get-FLTweakViews',
    'Get-FLProfileById','Get-FLProfilePreview','Get-FLTweakStateCore',
    'Get-FLTweakById','Invoke-FLTweakById','Restore-FLSessionById',
    'Invoke-FLTweak','Invoke-FLProfile','Set-FLPowerPlan','New-FLRestorePoint',
    'Restore-FLPsAction','Restore-FLTweak','Clear-FLStateCache',
    'Invoke-FLCleanup','Get-FLAppxCatalog','Get-FLAppxState','Remove-FLAppx',
    'Get-FLReportHtml','Export-FLReport','Get-FLRecommendedActions',
    'Get-FLNetAdapterRegistryState','Get-FLServiceStartType','Get-FLServiceStartName','Get-FLServiceStartLabel'
)

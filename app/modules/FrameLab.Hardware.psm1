#requires -Version 5.1
<#
    FrameLab Hardware
    -----------------
    Hardware and OS detection with defensive fallbacks. This module must
    never throw because a sensor, WMI class or vendor driver is missing.
    Every value has a documented fallback and the UI degrades gracefully.
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:CimCache = @{}
$script:GameCache = $null

# ---------------------------------------------------------------------------
# Defensive helpers
# ---------------------------------------------------------------------------
function Get-FLProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    if ($null -eq $p.Value) { return $Default }
    return $p.Value
}

function Get-FLCim {
    param(
        [Parameter(Mandatory)][string]$Class,
        [string]$Namespace = 'root\cimv2',
        [switch]$Refresh
    )
    $key = "$Namespace|$Class"
    if (-not $Refresh -and $script:CimCache.ContainsKey($key)) {
        return $script:CimCache[$key]
    }
    $result = @()
    try {
        $result = @(Get-CimInstance -ClassName $Class -Namespace $Namespace -ErrorAction Stop)
    } catch {
        $result = @()
    }
    $script:CimCache[$key] = $result
    return $result
}

function Get-FLRegValueSafe {
    param([string]$Path, [string]$Name)
    try { return Get-FLRegistryValue -Path $Path -Name $Name } catch {
        return [pscustomobject]@{ KeyExists = $false; Exists = $false; Value = $null; Type = $null }
    }
}

function ConvertTo-FLDateSafe {
    param($Value)
    if ($null -eq $Value) { return $null }
    try {
        if ($Value -is [datetime]) { return $Value }
        if ($Value -is [Management.ManagementDateTimeConverter]) { return [Management.ManagementDateTimeConverter]::ToDateTime($Value) }
        return [Management.ManagementDateTimeConverter]::ToDateTime([string]$Value)
    } catch { return $null }
}

# ---------------------------------------------------------------------------
# OS
# ---------------------------------------------------------------------------
function Get-FLOSInfo {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $build = 0
    $ubr = 0
    $displayVersion = ''
    $edition = ''
    $productName = ''
    try {
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $build = [int](Get-FLProp $cv 'CurrentBuildNumber' 0)
        $ubr = [int](Get-FLProp $cv 'UBR' 0)
        $displayVersion = [string](Get-FLProp $cv 'DisplayVersion' '')
        $edition = [string](Get-FLProp $cv 'EditionID' '')
        $productName = [string](Get-FLProp $cv 'ProductName' '')
    } catch { }

    if ($build -le 0) { $build = [int][Environment]::OSVersion.Version.Build }
    $isWin11 = $build -ge 22000
    $support = 'unsupported'
    if ($build -ge 22621) { $support = 'full' }
    elseif ($build -ge 22000) { $support = 'supported' }
    elseif ($build -ge 19041) { $support = 'limited' }

    $productType = [int](Get-FLProp $os 'ProductType' 1)
    $isServer = ($productType -ne 1)
    $isARM = ([string]$env:PROCESSOR_ARCHITECTURE -eq 'ARM64')

    $install = $null
    try { $install = ConvertTo-FLDateSafe (Get-FLProp $os 'InstallDate') } catch { }
    $boot = $null
    try { $boot = ConvertTo-FLDateSafe (Get-FLProp $os 'LastBootUpTime') } catch { }
    $uptime = $null
    if ($boot) { $uptime = (Get-Date) - $boot }

    $isInsider = $false
    try {
        $sel = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\WindowsSelfHost\UI\Selection' -ErrorAction SilentlyContinue
        $ring = [string](Get-FLProp $sel 'Ring' '')
        $branch = ''
        $app = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\WindowsSelfHost\Applicability' -ErrorAction SilentlyContinue
        $branch = [string](Get-FLProp $app 'BranchName' '')
        if ($ring -match 'External|Internal|Beta|Dev|Canary' -or $branch -match 'prerelease|rs_') { $isInsider = $true }
    } catch { }

    $locale = 'it-IT'
    try { $locale = (Get-Culture).Name } catch { }

    $caption = [string](Get-FLProp $os 'Caption' ("Windows " + $(if ($isWin11) { '11' } else { '10' })))
    if (-not $displayVersion) { $displayVersion = if ($isWin11) { 'Windows 11' } else { 'Windows 10' } }

    return [pscustomobject]@{
        Caption        = $caption
        ProductName    = $productName
        Build          = $build
        UBR            = $ubr
        BuildFull      = ('{0}.{1}' -f $build, $ubr)
        DisplayVersion = $displayVersion
        Edition        = $edition
        IsWindows11    = $isWin11
        IsWindows10    = (-not $isWin11)
        IsServer       = $isServer
        IsARM          = $isARM
        IsInsider      = $isInsider
        SupportLevel   = $support
        InstallDate    = $install
        LastBoot       = $boot
        Uptime         = $uptime
        Locale         = $locale
        Architecture   = [string](Get-FLProp $os 'OSArchitecture' $env:PROCESSOR_ARCHITECTURE)
        TotalRAMBytes  = [double](Get-FLProp $os 'TotalVisibleMemorySize' 0) * 1KB
        FreeRAMBytes   = [double](Get-FLProp $os 'FreePhysicalMemory' 0) * 1KB
    }
}

# ---------------------------------------------------------------------------
# Computer identity / laptop / VM
# ---------------------------------------------------------------------------
function Get-FLComputerInfo {
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
    $encl = Get-CimInstance Win32_SystemEnclosure -ErrorAction SilentlyContinue
    $model = [string](Get-FLProp $cs 'Model' '')
    $manufacturer = [string](Get-FLProp $cs 'Manufacturer' '')
    $chassis = @()
    foreach ($c in @(Get-FLProp $encl 'ChassisTypes' @())) { $chassis += [int]$c }
    $laptopChassis = @(8,9,10,11,14,30,31,32)
    $isLaptopChassis = $false
    foreach ($c in $chassis) { if ($laptopChassis -contains $c) { $isLaptopChassis = $true } }

    $batteries = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
    $battery = $batteries | Select-Object -First 1
    $hasBattery = ($batteries.Count -gt 0)
    $isLaptop = ($isLaptopChassis -or $hasBattery)
    # A desktop with a UPS may expose a battery; chassis type wins when it is
    # clearly a desktop.
    $desktopChassis = @(3,4,5,6,7,15,16)
    $isDesktopChassis = $false
    foreach ($c in $chassis) { if ($desktopChassis -contains $c) { $isDesktopChassis = $true } }
    if ($isDesktopChassis -and -not $isLaptopChassis) { $isLaptop = $false }

    $isVM = $false
    $vmText = "$manufacturer $model $([string](Get-FLProp $bios 'SerialNumber' ''))"
    if ($vmText -match 'VirtualBox|VMware|Virtual Machine|Hyper-V|Parallels|QEMU|Xen|Bochs|Virtio') { $isVM = $true }
    if ([string](Get-FLProp $cs 'Manufacturer' '') -match 'Microsoft Corporation' -and $model -match 'Virtual Machine') { $isVM = $true }

    $isDomain = [bool](Get-FLProp $cs 'PartOfDomain' $false)
    $isManaged = $isDomain
    if (-not $isManaged) {
        try {
            $enroll = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction SilentlyContinue
            foreach ($e in $enroll) {
                $p = Get-ItemProperty -LiteralPath $e.PSPath -ErrorAction SilentlyContinue
                if ([int](Get-FLProp $p 'EnrollmentState' 0) -ne 1) { continue }
                $provider = [string](Get-FLProp $p 'ProviderID' '')
                if ($provider -match 'Intune|MS DM Server|Microsoft Corporation|VMware Workspace ONE|AirWatch|MobileIron|ManageEngine|Jamf|Hexnode') {
                    $isManaged = $true
                    break
                }
            }
        } catch { }
    }

    $acOnline = $null
    if ($battery) {
        $status = [int](Get-FLProp $battery 'BatteryStatus' 0)
        if ($status -eq 2) { $acOnline = $true }
        elseif ($status -eq 1) { $acOnline = $false }
    }

    return [pscustomobject]@{
        Manufacturer = $manufacturer
        Model        = $model
        Chassis      = $chassis
        IsLaptop     = $isLaptop
        HasBattery   = $hasBattery
        BatteryPct   = if ($battery) { [int](Get-FLProp $battery 'EstimatedChargeRemaining' -1) } else { $null }
        AcOnline     = $acOnline
        IsVM         = $isVM
        IsDomain     = $isDomain
        IsManaged    = $isManaged
        BIOSVendor   = [string](Get-FLProp $bios 'Manufacturer' '')
        BIOSVersion  = [string](Get-FLProp $bios 'SMBIOSBIOSVersion' '')
    }
}

# ---------------------------------------------------------------------------
# CPU
# ---------------------------------------------------------------------------
function Get-FLCPUInfo {
    $cpus = @(Get-FLCim -Class 'Win32_Processor')
    if ($cpus.Count -eq 0) {
        return [pscustomobject]@{
            Name = 'CPU non rilevata'; Vendor = 'Unknown'; Cores = 0; Threads = 0
            MaxClockMHz = 0; Socket = ''; IsAMD = $false; IsIntel = $false
            IsHybrid = $false; IsX3D = $false; IsDualCCDX3D = $false; Generation = ''
        }
    }
    $first = $cpus[0]
    $name = [string](Get-FLProp $first 'Name' 'CPU')
    $vendorRaw = [string](Get-FLProp $first 'Manufacturer' '')
    $vendor = 'Other'
    if ($vendorRaw -match 'AuthenticAMD' -or $name -match 'AMD|Ryzen|Threadripper|EPYC') { $vendor = 'AMD' }
    elseif ($vendorRaw -match 'GenuineIntel' -or $name -match 'Intel|Core|Xeon') { $vendor = 'Intel' }
    $cores = 0
    $threads = 0
    $clock = 0
    foreach ($c in $cpus) {
        $cores += [int](Get-FLProp $c 'NumberOfCores' 0)
        $threads += [int](Get-FLProp $c 'NumberOfLogicalProcessors' 0)
        $clock = [Math]::Max($clock, [int](Get-FLProp $c 'MaxClockSpeed' 0))
    }
    $socket = [string](Get-FLProp $first 'SocketDesignation' '')

    $isHybrid = $false
    if ($vendor -eq 'Intel' -and $name -match '12th Gen|13th Gen|14th Gen|Core Ultra|Series 2|Series 3') { $isHybrid = $true }
    if ($vendor -eq 'Intel' -and $name -match 'i[3579]-1[2-9][0-9]{3}') { $isHybrid = $true }

    $isX3D = ($vendor -eq 'AMD' -and $name -match 'X3D')
    $isDualCCDX3D = $false
    if ($isX3D -and $name -match '(79|99)[0-9]{2}X3D') { $isDualCCDX3D = $true }

    $generation = ''
    if ($vendor -eq 'Intel') {
        if ($name -match 'Core Ultra') { $generation = 'Core Ultra' }
        elseif ($name -match 'i[3579]-([0-9]{2})[0-9]{3}') { $generation = $matches[1] + 'a gen' }
        elseif ($name -match 'i[3579]-([0-9]{1,2})[0-9]{3}') { $generation = $matches[1] + 'a gen' }
    } elseif ($vendor -eq 'AMD') {
        if ($name -match 'Ryzen [3579] ([0-9]{4})') {
            $gen = [int]$matches[1]
            if ($gen -ge 9000) { $generation = 'Zen 5' }
            elseif ($gen -ge 7000) { $generation = 'Zen 4' }
            elseif ($gen -ge 5000) { $generation = 'Zen 3' }
            elseif ($gen -ge 3000) { $generation = 'Zen 2' }
            else { $generation = 'Zen / Zen+' }
        } elseif ($name -match 'Ryzen [3579] (1|2|3|4|5)[0-9]{3}') {
            $generation = 'Zen ' + $matches[1]
        }
    }

    return [pscustomobject]@{
        Name        = $name.Trim()
        Vendor      = $vendor
        Cores       = $cores
        Threads     = $threads
        MaxClockMHz = $clock
        Socket      = $socket
        IsAMD       = ($vendor -eq 'AMD')
        IsIntel     = ($vendor -eq 'Intel')
        IsHybrid    = $isHybrid
        IsX3D       = $isX3D
        IsDualCCDX3D= $isDualCCDX3D
        Generation  = $generation
        Count       = $cpus.Count
    }
}

# ---------------------------------------------------------------------------
# GPU / VRAM
# ---------------------------------------------------------------------------
function Get-FLGPUVendor {
    param([string]$Name)
    if ($Name -match 'NVIDIA|GeForce|RTX|GTX|Quadro|TITAN') { return 'NVIDIA' }
    if ($Name -match 'AMD|Radeon|ATI|FirePro') { return 'AMD' }
    if ($Name -match 'Intel|Arc|Iris|UHD') { return 'Intel' }
    if ($Name -match 'Microsoft Basic') { return 'Microsoft' }
    return 'Other'
}

function Get-FLGPUVRAM {
    param([string]$PnpId, [string]$Name, $Fallback)
    $bytes = 0
    try {
        $base = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
        $keys = Get-ChildItem $base -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' }
        foreach ($k in $keys) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            $desc = [string](Get-FLProp $p 'DriverDesc' '')
            $match = [string](Get-FLProp $p 'MatchingDeviceId' '')
            $isMatch = $false
            if ($PnpId -and $match -and $PnpId.ToUpperInvariant().StartsWith($match.ToUpperInvariant())) { $isMatch = $true }
            if (-not $isMatch -and $desc -and $Name -and $desc.Equals($Name, [StringComparison]::OrdinalIgnoreCase)) { $isMatch = $true }
            if (-not $isMatch) { continue }
            $qw = Get-FLProp $p 'HardwareInformation.qwMemorySize' $null
            if ($null -ne $qw) { $bytes = [double]$qw }
            if ($bytes -le 0) {
                $mem = Get-FLProp $p 'HardwareInformation.MemorySize' $null
                if ($null -ne $mem) {
                    try { $bytes = [double][uint32]$mem } catch { $bytes = [double]$mem }
                }
            }
            if ($bytes -gt 0) { break }
        }
    } catch { }
    if ($bytes -le 0 -and $Fallback) {
        try { $bytes = [double]$Fallback } catch { $bytes = 0 }
    }
    return $bytes
}

function Test-FLHagsSupport {
    param($Gpu)
    if ($null -eq $Gpu) { return $false }
    if ($Gpu.IsVirtual) { return $false }
    $build = Get-FLWindowsBuild
    if ($build -lt 19041) { return $false }
    $reg = Get-FLRegValueSafe -Path 'HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'HwSchMode'
    if ($reg.Exists) { return $true }
    $name = [string]$Gpu.Name
    switch ([string]$Gpu.Vendor) {
        'NVIDIA' { return ($name -match 'RTX|GTX 10|GTX 16|TITAN|Quadro') }
        'AMD'    { return ($name -match 'RX 5|RX 6|RX 7|RX 9|Radeon VII|Radeon Pro') }
        'Intel'  { return ($name -match 'Arc|Iris Xe') }
        default  { return $false }
    }
}

function Get-FLGPUInfo {
    $raw = @(Get-FLCim -Class 'Win32_VideoController')
    $list = @()
    foreach ($g in $raw) {
        $name = [string](Get-FLProp $g 'Name' 'GPU')
        $vendor = Get-FLGPUVendor -Name $name
        $isVirtual = ($name -match 'Parsec|Virtual|VMware|VirtualBox|Microsoft Basic|Remote|Citrix|Hyper-V|DameWare|Oculus Virtual|Meta Virtual|Sunshine|RDP') -or ($vendor -eq 'Microsoft')
        $vram = Get-FLGPUVRAM -PnpId ([string](Get-FLProp $g 'PNPDeviceID' '')) -Name $name -Fallback (Get-FLProp $g 'AdapterRAM' 0)
        $driverDate = $null
        try { $driverDate = ConvertTo-FLDateSafe (Get-FLProp $g 'DriverDate' $null) } catch { }
        $resW = [int](Get-FLProp $g 'CurrentHorizontalResolution' 0)
        $resH = [int](Get-FLProp $g 'CurrentVerticalResolution' 0)
        $refresh = [int](Get-FLProp $g 'CurrentRefreshRate' 0)
        $maxRefresh = [int](Get-FLProp $g 'MaxRefreshRate' 0)
        $list += [pscustomobject]@{
            Name            = $name.Trim()
            Vendor          = $vendor
            VRAMBytes       = $vram
            VRAMGB          = if ($vram -gt 0) { [math]::Round($vram / 1GB, 1) } else { 0 }
            VRAMApprox      = ($vram -gt 0 -and $vram -le 4GB)
            DriverVersion   = [string](Get-FLProp $g 'DriverVersion' '')
            DriverDate      = $driverDate
            PnpId           = [string](Get-FLProp $g 'PNPDeviceID' '')
            IsVirtual       = $isVirtual
            CurrentWidth    = $resW
            CurrentHeight   = $resH
            CurrentRefresh  = $refresh
            MaxRefresh      = $maxRefresh
            VideoProcessor  = [string](Get-FLProp $g 'VideoProcessor' '')
            Status          = [string](Get-FLProp $g 'Status' '')
        }
    }

    $real = @($list | Where-Object { -not $_.IsVirtual })
    if ($real.Count -eq 0) { $real = @($list) }
    $primary = $null
    if ($real.Count -gt 0) {
        $withDisplay = @($real | Where-Object { $_.CurrentWidth -gt 0 })
        $pool = if ($withDisplay.Count -gt 0) { $withDisplay } else { $real }
        $primary = $pool | Sort-Object -Property @{ Expression = { $_.VRAMBytes }; Descending = $true }, @{ Expression = { $_.CurrentWidth }; Descending = $true } | Select-Object -First 1
    }
    if ($primary) { $primary = $primary | Add-Member -NotePropertyName SupportsHAGS -NotePropertyValue (Test-FLHagsSupport -Gpu $primary) -Force -PassThru }

    $hybrid = ($real.Count -gt 1)
    return [pscustomobject]@{
        All           = $list
        Real          = $real
        Primary       = $primary
        Vendor        = if ($primary) { $primary.Vendor } else { 'Unknown' }
        Name          = if ($primary) { $primary.Name } else { 'GPU non rilevata' }
        VRAMGB        = if ($primary) { $primary.VRAMGB } else { 0 }
        DriverVersion = if ($primary) { $primary.DriverVersion } else { '' }
        DriverDate    = if ($primary) { $primary.DriverDate } else { $null }
        SupportsHAGS  = if ($primary) { [bool]$primary.SupportsHAGS } else { $false }
        IsHybrid      = $hybrid
        IsVirtualOnly = ($real.Count -eq 0 -or @($real | Where-Object { -not $_.IsVirtual }).Count -eq 0)
    }
}

# ---------------------------------------------------------------------------
# RAM
# ---------------------------------------------------------------------------
function Get-FLRAMInfo {
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $mods = @(Get-FLCim -Class 'Win32_PhysicalMemory')
    $total = [double](Get-FLProp $cs 'TotalPhysicalMemory' 0)
    if ($total -le 0) {
        foreach ($m in $mods) { $total += [double](Get-FLProp $m 'Capacity' 0) }
    }
    $speed = 0
    $rated = 0
    foreach ($m in $mods) {
        $s = [int](Get-FLProp $m 'ConfiguredClockSpeed' 0)
        $r = [int](Get-FLProp $m 'Speed' 0)
        if ($s -gt $speed) { $speed = $s }
        if ($r -gt $rated) { $rated = $r }
    }
    if ($speed -le 0) { $speed = $rated }
    if ($rated -le 0) { $rated = $speed }
    $xmp = $true
    if ($rated -gt 0 -and $speed -gt 0 -and $speed -lt $rated) { $xmp = $false }
    $typeCode = 0
    foreach ($m in $mods) {
        $t = [int](Get-FLProp $m 'SMBIOSMemoryType' 0)
        if ($t -gt 0) { $typeCode = $t; break }
    }
    $typeMap = @{
        20 = 'DDR'; 21 = 'DDR2'; 22 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4';
        27 = 'LPDDR'; 28 = 'LPDDR2'; 29 = 'LPDDR3'; 30 = 'LPDDR4';
        34 = 'DDR5'; 35 = 'LPDDR5'
    }
    $type = if ($typeMap.ContainsKey($typeCode)) { $typeMap[$typeCode] } else { 'n/d' }
    $channels = 1
    if ($mods.Count -ge 4) { $channels = 4 }
    elseif ($mods.Count -ge 2) { $channels = 2 }
    $pagefiles = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)
    $autoPage = [bool](Get-FLProp $cs 'AutomaticManagedPagefile' $false)
    $pageGB = 0
    foreach ($pf in $pagefiles) { $pageGB += ([double](Get-FLProp $pf 'AllocatedBaseSize' 0) / 1024) }
    $partNumbers = @()
    foreach ($m in $mods) {
        $pn = [string](Get-FLProp $m 'PartNumber' '')
        if ($pn.Trim()) { $partNumbers += $pn.Trim() }
    }
    return [pscustomobject]@{
        TotalBytes   = $total
        TotalGB      = if ($total -gt 0) { [math]::Round($total / 1GB, 1) } else { 0 }
        Modules      = $mods.Count
        Channels     = $channels
        IsDualChannel= ($channels -ge 2)
        SpeedMTs     = $speed
        RatedSpeedMTs= $rated
        ConfiguredSpeedMTs = $speed
        XMPEnabled   = $xmp
        Type         = $type
        Manufacturer = if ($mods.Count -gt 0) { [string](Get-FLProp $mods[0] 'Manufacturer' '') } else { '' }
        PartNumbers  = $partNumbers
        IsHighRAM    = ($total -ge 32GB)
        IsLowRAM     = ($total -gt 0 -and $total -lt 16GB)
        PageFileCount= $pagefiles.Count
        PageFileGB   = [math]::Round($pageGB, 1)
        AutoPageFile = $autoPage
        HasPageFile  = ($pagefiles.Count -gt 0 -or $autoPage)
    }
}

# ---------------------------------------------------------------------------
# Storage
# ---------------------------------------------------------------------------
function Get-FLStorageInfo {
    $drive = $env:SystemDrive
    if (-not $drive) { $drive = 'C:' }
    $letter = $drive.TrimEnd(':')
    $disk = $null
    $physical = $null
    try {
        $part = Get-Partition -DriveLetter $letter -ErrorAction Stop | Select-Object -First 1
        if ($part) {
            $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
            $physical = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { [string]$_.DeviceId -eq [string]$part.DiskNumber } | Select-Object -First 1
        }
    } catch { }
    $media = 'Unknown'
    $bus = 'Unknown'
    $name = 'Disco di sistema'
    $size = 0
    if ($physical) {
        $media = [string](Get-FLProp $physical 'MediaType' 'Unspecified')
        $bus = [string](Get-FLProp $physical 'BusType' 'Unspecified')
        $name = [string](Get-FLProp $physical 'FriendlyName' $name)
        $size = [double](Get-FLProp $physical 'Size' 0)
    } elseif ($disk) {
        $media = [string](Get-FLProp $disk 'MediaType' 'Unspecified')
        $bus = [string](Get-FLProp $disk 'BusType' 'Unspecified')
        $name = [string](Get-FLProp $disk 'FriendlyName' $name)
        $size = [double](Get-FLProp $disk 'Size' 0)
    }
    $isSSD = ($media -match 'SSD' -or $bus -match 'NVMe')
    $isHDD = ($media -match 'HDD' -or $media -match 'Hard')
    $isNVMe = ($bus -match 'NVMe')
    $free = Get-FLFreeSpace -Drive $drive
    $freePct = 0
    if ($free.Total -gt 0) { $freePct = [math]::Round(($free.Free / $free.Total) * 100, 1) }
    return [pscustomobject]@{
        Drive       = $drive
        Name        = $name
        MediaType   = $media
        BusType     = $bus
        SizeBytes   = $size
        SizeGB      = if ($size -gt 0) { [math]::Round($size / 1GB, 0) } else { 0 }
        FreeBytes   = $free.Free
        TotalBytes  = $free.Total
        FreePct     = $freePct
        IsSSD       = $isSSD
        IsNVMe      = $isNVMe
        IsHDD       = $isHDD
        Health      = if ($physical) { [string](Get-FLProp $physical 'HealthStatus' '') } else { '' }
    }
}

# ---------------------------------------------------------------------------
# Display
# ---------------------------------------------------------------------------
function Get-FLMonitorName {
    try {
        $ids = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction SilentlyContinue)
        $active = $ids | Where-Object { $_.Active } | Select-Object -First 1
        if (-not $active) { $active = $ids | Select-Object -First 1 }
        if (-not $active) { return '' }
        $chars = @()
        foreach ($n in @($active.UserFriendlyName)) { if ($n -gt 0) { $chars += [char]$n } }
        $name = (-join $chars).Trim()
        if ($name) { return $name }
        $chars = @()
        foreach ($n in @($active.ManufacturerName)) { if ($n -gt 0) { $chars += [char]$n } }
        return (-join $chars).Trim()
    } catch { return '' }
}

function Get-FLDisplayInfo {
    $gpu = Get-FLGPUInfo
    $current = 0
    $max = 0
    $w = 0
    $h = 0
    if ($gpu.Primary) {
        $current = [int]$gpu.Primary.CurrentRefresh
        $max = [int]$gpu.Primary.MaxRefresh
        $w = [int]$gpu.Primary.CurrentWidth
        $h = [int]$gpu.Primary.CurrentHeight
    }
    # Some drivers report MaxRefreshRate = 0. Fall back to the EDID mode list.
    $wmiMax = 0
    try {
        $modes = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorListedSupportedSourceModes -ErrorAction SilentlyContinue)
        foreach ($m in $modes) {
            foreach ($mode in @($m.MonitorSourceModes)) {
                $num = [double](Get-FLProp $mode 'VerticalRefreshRateNumerator' 0)
                $den = [double](Get-FLProp $mode 'VerticalRefreshRateDenominator' 0)
                if ($den -gt 0) {
                    $hz = [math]::Round($num / $den, 0)
                    if ($hz -gt $wmiMax -and $hz -le 500) { $wmiMax = $hz }
                }
            }
        }
    } catch { }
    if ($max -le 0) { $max = $wmiMax }
    if ($max -le 0) { $max = $current }
    if ($current -le 0 -and $max -gt 0) { $current = $max }
    $isAtMax = ($current -gt 0 -and $max -gt 0 -and $current -ge ($max - 1))
    return [pscustomobject]@{
        Width        = $w
        Height       = $h
        Resolution   = if ($w -gt 0) { "${w}x${h}" } else { 'n/d' }
        CurrentHz    = $current
        MaxHz        = $max
        IsAtMax      = $isAtMax
        MonitorName  = Get-FLMonitorName
        VRRCapable   = $null
    }
}

# ---------------------------------------------------------------------------
# Power
# ---------------------------------------------------------------------------
function Get-FLPowerInfo {
    $guid = ''
    try {
        $p = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -ErrorAction SilentlyContinue
        $guid = [string](Get-FLProp $p 'ActivePowerScheme' '')
    } catch { }
    $name = ''
    if ($guid) {
        try {
            $key = "HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\$guid"
            $p = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
            $friendly = [string](Get-FLProp $p 'FriendlyName' '')
            if ($friendly) {
                if ($friendly.StartsWith('@')) {
                    $idx = $friendly.LastIndexOf(',')
                    if ($idx -ge 0) { $friendly = $friendly.Substring($idx + 1).Trim() }
                }
                $name = $friendly
            }
        } catch { }
    }
    if (-not $name) {
        # Slow fallback only when the registry layout is unusual.
        try {
            $r = Invoke-FLNative -FilePath 'powercfg.exe' -Arguments @('/getactivescheme')
            if ($r.Output -match '([0-9a-fA-F-]{36})\s+\((.*)\)') {
                if (-not $guid) { $guid = $matches[1] }
                $name = $matches[2].Trim()
            }
        } catch { }
    }
    if (-not $name -and $guid) { $name = $guid }
    # Localize the common built-in plans for the Italian UI.
    if ($name -match '^High performance$') { $name = 'Prestazioni elevate' }
    elseif ($name -match '^Balanced$') { $name = 'Bilanciato' }
    elseif ($name -match '^Power saver$') { $name = 'Risparmio energia' }
    elseif ($name -match '^Ultimate Performance$') { $name = 'Prestazioni eccellenti' }
    $overlay = ''
    try {
        $o = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -ErrorAction SilentlyContinue
        $overlay = [string](Get-FLProp $o 'ActiveOverlayAcPowerScheme' '')
    } catch { }
    $isFrameLab = ($name -match 'FrameLab')
    $isHigh = ($name -match 'High performance|Prestazioni elevate|Ultimate|Prestazioni eccellenti')
    $isBalanced = ($name -match 'Balanced|Bilanciato')
    $isSaver = ($name -match 'Power saver|Risparmio')
    return [pscustomobject]@{
        ActiveGuid   = $guid
        ActiveName   = $name
        IsFrameLab   = $isFrameLab
        IsHighPerf   = $isHigh
        IsBalanced   = $isBalanced
        IsPowerSaver = $isSaver
        IsPerformance= ($isFrameLab -or $isHigh)
        OverlayGuid  = $overlay
    }
}

# ---------------------------------------------------------------------------
# Security / Defender / VBS
# ---------------------------------------------------------------------------
function Get-FLSecurityInfo {
    $vbsStatus = -1
    $hvci = $false
    $credGuard = $false
    try {
        $dg = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction Stop
        $vbsStatus = [int](Get-FLProp $dg 'VirtualizationBasedSecurityStatus' -1)
        $running = @(Get-FLProp $dg 'SecurityServicesRunning' @())
        $hvci = ($running -contains 2)
        $credGuard = ($running -contains 1)
    } catch { }

    $secureBoot = $null
    try {
        $sb = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction SilentlyContinue
        $v = Get-FLProp $sb 'UEFISecureBootEnabled' $null
        if ($null -ne $v) { $secureBoot = ([int]$v -eq 1) }
    } catch { }
    if ($null -eq $secureBoot) {
        try { $secureBoot = [bool](Confirm-SecureBootUEFI -ErrorAction Stop) } catch { }
    }

    $tpm = $null
    # TPM is intentionally lazy: Win32_Tpm can take 5+ seconds on some
    # firmware. Get-FLTPMInfo is called only when the user opens the
    # compatibility panel, so startup stays fast.

    $defender = $null
    $avName = ''
    try {
        $av = @(Get-CimInstance -Namespace root\SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction SilentlyContinue)
        if ($av.Count -gt 0) {
            $avName = [string](Get-FLProp $av[0] 'displayName' '')
            $state = [int](Get-FLProp $av[0] 'productState' 0)
            $defender = [pscustomobject]@{
                RealTime  = (($state -band 0x1000) -ne 0)
                Antivirus = (($state -band 0x1000) -ne 0)
                Tamper    = $false
                Signature = ''
            }
        }
    } catch { }
    # Registry fallback/confirmation for Defender. Get-MpComputerStatus is
    # accurate but costs 5+ seconds on many systems, so it is never used on
    # the startup path.
    try {
        $rt = Get-FLRegValueSafe -Path 'HKLM\SOFTWARE\Microsoft\Windows Defender\Real-Time Protection' -Name 'DisableRealtimeMonitoring'
        $rtPol = Get-FLRegValueSafe -Path 'HKLM\SOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' -Name 'DisableRealtimeMonitoring'
        $sig = Get-FLRegValueSafe -Path 'HKLM\SOFTWARE\Microsoft\Windows Defender\Signature Updates' -Name 'AVSignatureVersion'
        $tamper = Get-FLRegValueSafe -Path 'HKLM\SOFTWARE\Microsoft\Windows Defender\Features' -Name 'TamperProtection'
        if ($null -eq $defender) {
            $defender = [pscustomobject]@{
                RealTime  = -not (($rt.Exists -and [int]$rt.Value -eq 1) -or ($rtPol.Exists -and [int]$rtPol.Value -eq 1))
                Antivirus = $true
                Tamper    = ($tamper.Exists -and [int]$tamper.Value -eq 5)
                Signature = if ($sig.Exists) { [string]$sig.Value } else { '' }
            }
        } else {
            if ($sig.Exists) { $defender.Signature = [string]$sig.Value }
            if ($tamper.Exists) { $defender.Tamper = ([int]$tamper.Value -eq 5) }
            if ($avName -match 'Defender') {
                $defender.RealTime = -not (($rt.Exists -and [int]$rt.Value -eq 1) -or ($rtPol.Exists -and [int]$rtPol.Value -eq 1))
            }
        }
        if (-not $avName -and ($rt.Exists -or $sig.Exists -or $tamper.Exists)) { $avName = 'Windows Defender' }
    } catch { }

    $pending = $false
    try { $pending = Get-FLPendingReboot } catch { }

    return [pscustomobject]@{
        VBSStatus      = $vbsStatus
        VBSRunning     = ($vbsStatus -eq 2)
        HVCI           = $hvci
        CredentialGuard= $credGuard
        SecureBoot     = $secureBoot
        TPM            = $tpm
        Defender       = $defender
        AVName         = $avName
        PendingReboot  = $pending
    }
}

function Get-FLTPMInfo {
    try {
        $t = Get-CimInstance -Namespace root\cimv2\security\microsofttpm -ClassName Win32_Tpm -ErrorAction Stop
        if (-not $t) { return [pscustomobject]@{ Present = $false; Enabled = $false; SpecVersion = '' } }
        return [pscustomobject]@{
            Present     = $true
            Enabled     = [bool](Get-FLProp $t 'IsEnabled_InitialValue' $false)
            Activated   = [bool](Get-FLProp $t 'IsActivated_InitialValue' $false)
            SpecVersion = [string](Get-FLProp $t 'SpecVersion' '')
        }
    } catch {
        return [pscustomobject]@{ Present = $null; Enabled = $null; Activated = $null; SpecVersion = '' }
    }
}

# ---------------------------------------------------------------------------
# Timer resolution
# ---------------------------------------------------------------------------
function Get-FLTimerResolution {
    try {
        if (-not ('FrameLab.NativeTimer' -as [type])) {
            $cacheDir = (Get-FLPaths).Cache
            $dll = Join-Path $cacheDir 'FrameLab.NativeTimer.dll'
            $source = @'
using System;
using System.Runtime.InteropServices;
namespace FrameLab {
    public static class NativeTimer {
        [DllImport("ntdll.dll", SetLastError = true)]
        public static extern int NtQueryTimerResolution(out uint min, out uint max, out uint current);
    }
}
'@
            $loaded = $false
            if (Test-Path -LiteralPath $dll) {
                try { Add-Type -Path $dll -ErrorAction Stop; $loaded = $true } catch { }
            }
            if (-not $loaded) {
                try {
                    Add-Type -TypeDefinition $source -OutputAssembly $dll -ErrorAction Stop
                    Add-Type -Path $dll -ErrorAction Stop
                } catch {
                    Add-Type -TypeDefinition $source -ErrorAction Stop
                }
            }
        }
        [uint32]$coarse = 0; [uint32]$fine = 0; [uint32]$cur = 0
        $hr = [FrameLab.NativeTimer]::NtQueryTimerResolution([ref]$coarse, [ref]$fine, [ref]$cur)
        if ($hr -ne 0) { return $null }
        # NtQueryTimerResolution names its out params counter-intuitively:
        # the first value is the coarsest resolution (15.625 ms), the second
        # is the finest (0.5 ms).
        return [pscustomobject]@{
            CurrentMs  = [math]::Round($cur / 10000.0, 3)
            CoarsestMs = [math]::Round($coarse / 10000.0, 3)
            FinestMs   = [math]::Round($fine / 10000.0, 3)
        }
    } catch { return $null }
}

# ---------------------------------------------------------------------------
# Games
# ---------------------------------------------------------------------------
function Get-FLSteamLibraries {
    $roots = @()
    try {
        $steam = [string](Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
        if ($steam) { $roots += ($steam -replace '/', '\') }
    } catch { }
    try {
        $steam = [string](Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction SilentlyContinue).InstallPath
        if ($steam) { $roots += ($steam -replace '/', '\') }
    } catch { }
    $libraries = @()
    foreach ($root in ($roots | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $root) { $libraries += $root }
        $vdf = Join-Path $root 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            try {
                $text = [IO.File]::ReadAllText($vdf)
                foreach ($m in [regex]::Matches($text, '"path"\s+"([^"]+)"')) {
                    $p = $m.Groups[1].Value -replace '\\\\', '\'
                    if (Test-Path -LiteralPath $p) { $libraries += $p }
                }
            } catch { }
        }
    }
    return ($libraries | Select-Object -Unique)
}

function Get-FLEpicGames {
    $games = @()
    $manifestDir = Join-Path $env:ProgramData 'Epic\EpicGamesLauncher\Data\Manifests'
    if (-not (Test-Path -LiteralPath $manifestDir)) { return $games }
    foreach ($f in (Get-ChildItem -LiteralPath $manifestDir -Filter '*.item' -ErrorAction SilentlyContinue)) {
        try {
            $j = Read-FLJson -Path $f.FullName
            $app = [string](Get-FLProp $j 'AppName' '')
            $display = [string](Get-FLProp $j 'DisplayName' $app)
            $loc = [string](Get-FLProp $j 'InstallLocation' '')
            if (-not $loc -or -not (Test-Path -LiteralPath $loc)) { continue }
            $exe = ''
            if ($app -match 'Fortnite') {
                $cand = Join-Path $loc 'FortniteGame\Binaries\Win64\FortniteClient-Win64-Shipping.exe'
                if (Test-Path -LiteralPath $cand) { $exe = $cand }
            }
            if (-not $exe) {
                $cand = Get-ChildItem -LiteralPath $loc -Recurse -Filter '*-Win64-Shipping.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($cand) { $exe = $cand.FullName }
            }
            if ($exe) {
                $games += [pscustomobject]@{
                    Name = $display; Exe = $exe; Root = $loc; Launcher = 'Epic Games'
                    Competitive = ($app -match 'Fortnite|Rocket|Valorant|Apex')
                }
            }
        } catch { }
    }
    return $games
}

function Get-FLDetectedGames {
    if ($script:GameCache) { return $script:GameCache }
    $games = @()
    $seen = @{}
    $steamMap = @(
        @{ Name = 'Counter-Strike 2'; Folder = 'Counter-Strike Global Offensive'; Exe = 'game\bin\win64\cs2.exe'; Competitive = $true },
        @{ Name = 'Apex Legends'; Folder = 'Apex Legends'; Exe = 'r5apex.exe'; Competitive = $true },
        @{ Name = 'Rainbow Six Siege'; Folder = "Tom Clancy's Rainbow Six Siege"; Exe = 'RainbowSix.exe'; Competitive = $true },
        @{ Name = 'Rocket League'; Folder = 'rocketleague'; Exe = 'Binaries\Win64\RocketLeague.exe'; Competitive = $true },
        @{ Name = 'Dota 2'; Folder = 'dota 2 beta'; Exe = 'game\bin\win64\dota2.exe'; Competitive = $true },
        @{ Name = 'PUBG: Battlegrounds'; Folder = 'PUBG'; Exe = 'TslGame\Binaries\Win64\TslGame.exe'; Competitive = $true },
        @{ Name = 'Rust'; Folder = 'Rust'; Exe = 'RustClient.exe'; Competitive = $true },
        @{ Name = 'Destiny 2'; Folder = 'Destiny 2'; Exe = 'destiny2.exe'; Competitive = $true },
        @{ Name = 'Team Fortress 2'; Folder = 'Team Fortress 2'; Exe = 'tf_win64.exe'; Competitive = $true },
        @{ Name = 'The Finals'; Folder = 'The Finals'; Exe = 'Discovery\Binaries\Win64\Discovery.exe'; Competitive = $true },
        @{ Name = 'Marvel Rivals'; Folder = 'MarvelRivals'; Exe = 'MarvelRivals_Launcher.exe'; Competitive = $true },
        @{ Name = 'Elden Ring'; Folder = 'ELDEN RING'; Exe = 'Game\eldenring.exe'; Competitive = $false },
        @{ Name = 'Black Ops III'; Folder = 'Call of Duty Black Ops III'; Exe = 'BlackOps3.exe'; Competitive = $false }
    )
    foreach ($lib in (Get-FLSteamLibraries)) {
        $common = Join-Path $lib 'steamapps\common'
        if (-not (Test-Path -LiteralPath $common)) { continue }
        foreach ($m in $steamMap) {
            $exe = Join-Path (Join-Path $common $m.Folder) $m.Exe
            if (Test-Path -LiteralPath $exe) {
                $key = $exe.ToLowerInvariant()
                if (-not $seen.ContainsKey($key)) {
                    $seen[$key] = $true
                    $games += [pscustomobject]@{ Name = $m.Name; Exe = $exe; Root = (Join-Path $common $m.Folder); Launcher = 'Steam'; Competitive = [bool]$m.Competitive }
                }
            }
        }
    }
    foreach ($g in (Get-FLEpicGames)) {
        $key = ([string]$g.Exe).ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $games += $g }
    }
    $riot = @(
        @{ Name = 'VALORANT'; Path = 'C:\Riot Games\VALORANT\live\ShooterGame\Binaries\Win64\VALORANT-Win64-Shipping.exe'; Competitive = $true },
        @{ Name = 'League of Legends'; Path = 'C:\Riot Games\League of Legends\Game\League of Legends.exe'; Competitive = $true }
    )
    foreach ($r in $riot) {
        if (Test-Path -LiteralPath $r.Path) {
            $key = $r.Path.ToLowerInvariant()
            if (-not $seen.ContainsKey($key)) {
                $seen[$key] = $true
                $root = Split-Path -Parent $r.Path
                if ($r.Path -match '^(.*\\(?:VALORANT|League of Legends))\\') { $root = $matches[1] }
                $games += [pscustomobject]@{ Name = $r.Name; Exe = $r.Path; Root = $root; Launcher = 'Riot Client'; Competitive = [bool]$r.Competitive }
            }
        }
    }
    $bnet = @(
        @{ Name = 'Overwatch 2'; Paths = @('C:\Program Files (x86)\Overwatch\_retail_\Overwatch.exe', 'D:\Overwatch\_retail_\Overwatch.exe'); Competitive = $true },
        @{ Name = 'Call of Duty'; Paths = @('C:\Program Files (x86)\Call of Duty\_retail_\cod.exe', 'D:\Call of Duty\_retail_\cod.exe'); Competitive = $true }
    )
    foreach ($b in $bnet) {
        foreach ($p in $b.Paths) {
            if (Test-Path -LiteralPath $p) {
                $key = $p.ToLowerInvariant()
                if (-not $seen.ContainsKey($key)) {
                    $seen[$key] = $true
                    $root = Split-Path -Parent $p
                    if ($p -match '^(.*\\_retail_)\\') { $root = $matches[1] }
                    $games += [pscustomobject]@{ Name = $b.Name; Exe = $p; Root = $root; Launcher = 'Battle.net'; Competitive = [bool]$b.Competitive }
                }
                break
            }
        }
    }
    $games = @($games | Sort-Object -Property @{ Expression = { if ($_.Competitive) { 0 } else { 1 } } }, Name | Select-Object -First 14)
    $script:GameCache = $games
    return $games
}

# ---------------------------------------------------------------------------
# Anti-cheat / running games
# ---------------------------------------------------------------------------
function Get-FLAntiCheatInfo {
    $known = @('vgk','vgc','EasyAntiCheat','EasyAntiCheat_EOS','BEService','BEService_x64','FACEIT','ESEA','ESEADriver2','PnkBstrA','PnkBstrB','Ricochet')
    $installed = @()
    foreach ($n in $known) {
        try {
            $s = Get-Service -Name $n -ErrorAction Stop
            if ($s) { $installed += $n }
        } catch { }
    }
    $gameProcs = @('VALORANT-Win64-Shipping','FortniteClient-Win64-Shipping','cs2','r5apex','RainbowSix','Overwatch','cod','RocketLeague','League of Legends','dota2','TslGame','RustClient','destiny2','Discovery')
    $running = @()
    foreach ($p in $gameProcs) {
        try {
            $proc = Get-Process -Name $p -ErrorAction Stop
            if ($proc) { $running += $p }
        } catch { }
    }
    return [pscustomobject]@{
        Installed   = $installed
        Running     = $running
        HasAntiCheat= ($installed.Count -gt 0)
        GameRunning = ($running.Count -gt 0)
    }
}

# ---------------------------------------------------------------------------
# Startup
# ---------------------------------------------------------------------------
function Get-FLStartupApps {
    $items = @()
    try {
        $raw = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue)
        foreach ($r in $raw) {
            $items += [pscustomobject]@{
                Name     = [string](Get-FLProp $r 'Name' '')
                Command  = [string](Get-FLProp $r 'Command' '')
                Location = [string](Get-FLProp $r 'Location' '')
                User     = [string](Get-FLProp $r 'User' '')
            }
        }
    } catch { }
    return $items
}

# ---------------------------------------------------------------------------
# Health score
# ---------------------------------------------------------------------------
function Get-FLHealthReport {
    param($SystemProfile)
    $sys = $SystemProfile
    $checks = @()
    $add = {
        param($id, $title, $detail, $weight, $passed, $severity, $fixPage, $fixTweak)
        $script:HealthChecks += [pscustomobject]@{
            Id       = $id
            Title    = $title
            Detail   = $detail
            Weight   = [int]$weight
            Passed   = [bool]$passed
            Severity = $severity
            FixPage  = $fixPage
            FixTweak = $fixTweak
        }
    }
    $script:HealthChecks = @()

    & $add 'power' 'Piano energetico' ("Piano attivo: {0}" -f $sys.Power.ActiveName) 10 ([bool]$sys.Power.IsPerformance) 'high' 'optimize' 'PWR01'
    if ($sys.GPU.SupportsHAGS) {
        $hags = Get-FLRegValueSafe -Path 'HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'HwSchMode'
        $on = ($hags.Exists -and [int]$hags.Value -eq 2)
        & $add 'hags' 'GPU Scheduling (HAGS)' $(if ($on) { 'Attiva' } else { 'Disattivata: puo migliorare la latenza GPU' }) 8 $on 'medium' 'tweaks' 'GPU01'
    }
    $gm = Get-FLRegValueSafe -Path 'HKCU\Software\Microsoft\GameBar' -Name 'AllowAutoGameMode'
    $gm2 = Get-FLRegValueSafe -Path 'HKCU\Software\Microsoft\GameBar' -Name 'AutoGameModeEnabled'
    $gmOn = ($gm.Exists -and [int]$gm.Value -eq 1) -or ($gm2.Exists -and [int]$gm2.Value -eq 1)
    & $add 'gamemode' 'Game Mode' $(if ($gmOn) { 'Attivo' } else { 'Disattivato: Windows non prioritizza il gioco' }) 4 $gmOn 'medium' 'tweaks' 'GAME01'

    $dvr = Get-FLRegValueSafe -Path 'HKCU\System\GameConfigStore' -Name 'GameDVR_Enabled'
    $dvrOff = ($dvr.Exists -and [int]$dvr.Value -eq 0)
    & $add 'gamedvr' 'Registrazione Game DVR' $(if ($dvrOff) { 'Disattivata' } else { 'Attiva: consuma CPU/GPU in background' }) 6 $dvrOff 'medium' 'tweaks' 'GAME02'

    if ($sys.OS.Build -ge 22621) {
        $t = Get-FLRegValueSafe -Path 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\kernel' -Name 'GlobalTimerResolutionRequests'
        $tOn = ($t.Exists -and [int]$t.Value -eq 1)
        & $add 'timer' 'Timer globale' $(if ($tOn) { 'Richieste timer globali abilitate' } else { 'Non abilitate: utile per timer da 0.5 ms' }) 4 $tOn 'low' 'tweaks' 'CPU05'
    }

    if ($sys.Display.MaxHz -gt 0) {
        $refreshOk = [bool]$sys.Display.IsAtMax
        $detail = if ($refreshOk) { ('{0} Hz su {1} Hz' -f $sys.Display.CurrentHz, $sys.Display.MaxHz) } else { ('{0} Hz su {1} Hz: stai perdendo fluidita' -f $sys.Display.CurrentHz, $sys.Display.MaxHz) }
        & $add 'refresh' 'Frequenza monitor' $detail 10 $refreshOk 'high' 'dashboard' $null
    }

    & $add 'ramchannel' 'Canali RAM' $(if ($sys.RAM.IsDualChannel) { ('{0} moduli, {1} canali' -f $sys.RAM.Modules, $sys.RAM.Channels) } else { '1 modulo: la banda di memoria e dimezzata' }) 8 ([bool]$sys.RAM.IsDualChannel) 'high' 'dashboard' $null
    & $add 'ramsize' 'Quantita RAM' ('{0} GB' -f $sys.RAM.TotalGB) 6 ([bool](-not $sys.RAM.IsLowRAM)) 'medium' 'dashboard' $null
    if (-not $sys.Computer.IsLaptop) {
        $xmpOk = [bool]$sys.RAM.XMPEnabled
        $xmpDetail = if ($xmpOk) {
            ('{0} MT/s, profilo XMP/EXPO attivo' -f $sys.RAM.SpeedMTs)
        } else {
            ('Moduli {0} MT/s in esecuzione a {1}: attiva XMP/EXPO nel BIOS' -f $sys.RAM.RatedSpeedMTs, $sys.RAM.ConfiguredSpeedMTs)
        }
        & $add 'xmp' 'Profilo XMP/EXPO' $xmpDetail 6 $xmpOk 'medium' 'dashboard' $null
    }

    if ($sys.Storage.MediaType -ne 'Unknown') {
        & $add 'storage' 'Disco di sistema' ("{0} ({1})" -f $sys.Storage.MediaType, $sys.Storage.BusType) 10 ([bool]$sys.Storage.IsSSD) 'high' 'dashboard' $null
    }
    if ($sys.Storage.TotalBytes -gt 0) {
        $spaceOk = ($sys.Storage.FreePct -ge 15)
        & $add 'freespace' 'Spazio libero' ('{0}% libero' -f $sys.Storage.FreePct) 5 $spaceOk 'medium' 'cleanup' $null
    }

    if ($sys.GPU.DriverDate) {
        $ageDays = ((Get-Date) - [datetime]$sys.GPU.DriverDate).TotalDays
        $driverOk = ($ageDays -le 550)
        $detail = if ($sys.GPU.DriverDate) { ('Driver del {0:MM/yyyy}' -f [datetime]$sys.GPU.DriverDate) } else { 'Data non disponibile' }
        & $add 'gpudriver' 'Driver GPU' $detail 6 $driverOk 'medium' 'dashboard' $null
    }

    $startupCount = @($sys.StartupApps).Count
    & $add 'startup' 'App all avvio' ('{0} voci' -f $startupCount) 4 ($startupCount -le 12) 'low' 'cleanup' $null

    & $add 'pagefile' 'File di paging' $(if ($sys.RAM.HasPageFile) { 'Presente' } else { 'Assente: alcuni giochi possono chiudersi' }) 4 ([bool]$sys.RAM.HasPageFile) 'medium' 'dashboard' $null
    & $add 'pendingreboot' 'Riavvio' $(if ($sys.Security.PendingReboot) { 'Riavvio in sospeso' } else { 'Nessun riavvio in sospeso' }) 3 (-not [bool]$sys.Security.PendingReboot) 'low' 'dashboard' $null
    & $add 'build' 'Build Windows' ("{0} ({1})" -f $sys.OS.DisplayVersion, $sys.OS.BuildFull) 3 ([bool]($sys.OS.SupportLevel -ne 'unsupported')) 'medium' 'dashboard' $null
    & $add 'gpu' 'Scheda video' $sys.GPU.Name 4 ([bool]($sys.GPU.Vendor -ne 'Microsoft' -and $sys.GPU.Vendor -ne 'Unknown')) 'high' 'dashboard' $null
    & $add 'mdm' 'Gestione dispositivo' $(if ($sys.Computer.IsManaged) { 'PC gestito: alcune policy possono prevalere' } else { 'Nessuna gestione MDM/dominio' }) 3 (-not [bool]$sys.Computer.IsManaged) 'low' 'dashboard' $null

    $checks = $script:HealthChecks
    $max = 0
    $earned = 0
    foreach ($c in $checks) {
        $max += $c.Weight
        if ($c.Passed) { $earned += $c.Weight }
    }
    $score = 0
    if ($max -gt 0) { $score = [math]::Round(($earned / $max) * 100, 0) }
    $grade = 'Critico'
    $gradeColor = '#F87171'
    if ($score -ge 90) { $grade = 'Ottimizzato'; $gradeColor = '#34D399' }
    elseif ($score -ge 75) { $grade = 'Buono'; $gradeColor = '#22D3EE' }
    elseif ($score -ge 55) { $grade = 'Da ottimizzare'; $gradeColor = '#FBBF24' }
    $opportunities = @($checks | Where-Object { -not $_.Passed } | Sort-Object -Property @{ Expression = { $_.Weight }; Descending = $true })
    return [pscustomobject]@{
        Score         = [int]$score
        Grade         = $grade
        GradeColor    = $gradeColor
        MaxScore      = $max
        Earned        = $earned
        Checks        = $checks
        Opportunities = $opportunities
        Passed        = @($checks | Where-Object { $_.Passed }).Count
        Failed        = @($checks | Where-Object { -not $_.Passed }).Count
    }
}

# ---------------------------------------------------------------------------
# Main profile
# ---------------------------------------------------------------------------
function Get-FLSystemProfile {
    param([switch]$Refresh)
    if ($Refresh) { $script:CimCache = @{}; $script:GameCache = $null }
    $os = Get-FLOSInfo
    $computer = Get-FLComputerInfo
    $cpu = Get-FLCPUInfo
    $gpu = Get-FLGPUInfo
    $ram = Get-FLRAMInfo
    $storage = Get-FLStorageInfo
    $display = Get-FLDisplayInfo
    $power = Get-FLPowerInfo
    $security = Get-FLSecurityInfo
    $timer = Get-FLTimerResolution
    $games = @(Get-FLDetectedGames)
    $anti = Get-FLAntiCheatInfo
    $startup = @(Get-FLStartupApps)
    $profile = [pscustomobject]@{
        OS          = $os
        Computer    = $computer
        CPU         = $cpu
        GPU         = $gpu
        RAM         = $ram
        Storage     = $storage
        Display     = $display
        Power       = $power
        Security    = $security
        Timer       = $timer
        Games       = $games
        AntiCheat   = $anti
        StartupApps = $startup
        DetectedAt  = (Get-Date).ToString('o')
        IsAdmin     = (Test-FLAdmin)
    }
    $profile | Add-Member -NotePropertyName Health -NotePropertyValue (Get-FLHealthReport -SystemProfile $profile) -Force
    return $profile
}

Export-ModuleMember -Function @(
    'Get-FLProp','Get-FLCim','Get-FLOSInfo','Get-FLComputerInfo','Get-FLCPUInfo',
    'Get-FLGPUVendor','Get-FLGPUInfo','Get-FLRAMInfo','Get-FLStorageInfo',
    'Get-FLDisplayInfo','Get-FLPowerInfo','Get-FLSecurityInfo','Get-FLTimerResolution',
    'Get-FLTPMInfo','Get-FLDetectedGames','Get-FLAntiCheatInfo','Get-FLStartupApps','Get-FLHealthReport',
    'Get-FLSystemProfile','Test-FLHagsSupport','Get-FLMonitorName'
)

#requires -Version 5.1
<#
    FrameLab UI
    -----------
    WPF presentation layer. Every long operation (hardware scan, catalog state
    detection, apply, cleanup, report) runs in a persistent background
    runspace; a DispatcherTimer pumps results back to the UI thread. The UI
    never blocks on WMI, powercfg, fsutil or registry work.
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:AppRoot = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$script:UiRoot  = Join-Path $script:AppRoot 'ui'

$script:App = $null
$script:Window = $null
$script:Brand = $null
$script:Preview = $true
$script:IsAdmin = $false
$script:SystemProfile = $null
$script:Profiles = @()
$script:AllTweaks = @()
$script:FilteredTweaks = @()
$script:SelectedProfileId = ''
$script:CategoryFilter = 'ALL'
$script:StatusFilter = 'all'
$script:SearchText = ''
$script:CleanupItems = @()
$script:AppxItems = @()
$script:Sessions = @()
$script:CleanupLoaded = $false
$script:CurrentPage = 'dashboard'
$script:ModalCallback = $null
$script:SuppressSelectAll = $false
$script:Screenshot = $false
$script:ScreenshotPath = ''
$script:ScreenshotPage = 'dashboard'
$script:CaptureScheduled = $false
$script:CapturePending = $false
$script:WorkerPS = $null
$script:WorkerRunspace = $null
$script:TaskQueue = $null
$script:CurrentTask = $null
$script:TaskHandle = $null
$script:TaskTimer = $null
$script:ToastTimer = $null
$script:ClockTimer = $null
$script:CaptureTimer = $null
$script:ScreenshotTimeout = $null

# ---------------------------------------------------------------------------
# Task scripts (executed in the persistent worker runspace)
# ---------------------------------------------------------------------------
$script:TaskScan = @'
param($PayloadJson)
$sys = Get-FLSystemProfile -Refresh
@{ system = $sys } | ConvertTo-Json -Depth 12 -Compress
'@

$script:TaskViews = @'
param($PayloadJson)
$p = $PayloadJson | ConvertFrom-Json
$views = @(Get-FLTweakViews -SystemProfile $p.system -Refresh)
@{ views = $views } | ConvertTo-Json -Depth 14 -Compress
'@

$script:TaskApplyProfile = @'
param($PayloadJson)
$p = $PayloadJson | ConvertFrom-Json
$skip = -not [bool]$p.restorePoint
$r = Invoke-FLProfile -ProfileId ([string]$p.profileId) -SystemProfile $p.system -SkipRestorePoint:$skip -Preview:$global:FLPreview
@{ result = $r } | ConvertTo-Json -Depth 8 -Compress
'@

$script:TaskApplyTweaks = @'
param($PayloadJson)
$p = $PayloadJson | ConvertFrom-Json
$session = $null
if (-not $global:FLPreview) {
    $session = New-FLSession -Name 'Tweak selezionati' -SystemProfile $p.system
}
$results = @()
foreach ($id in @($p.ids)) {
    try {
        $r = Invoke-FLTweakById -Id ([string]$id) -SystemProfile $p.system -Session $session
        $results += [pscustomobject]@{ id = [string]$id; name = [string]$r.name; status = [string]$r.status; error = [string]$r.error }
    } catch {
        $results += [pscustomobject]@{ id = [string]$id; name = [string]$id; status = 'failed'; error = $_.Exception.Message }
    }
}
if ($session) {
    if (@($session.items).Count -eq 0) {
        try { if (Test-Path -LiteralPath $session.Dir) { Remove-Item -LiteralPath $session.Dir -Recurse -Force } } catch { }
    } else {
        $session.status = 'applied'
        Save-FLSession -Session $session
    }
}
@{ results = $results } | ConvertTo-Json -Depth 6 -Compress
'@

$script:TaskRestoreTweaks = @'
param($PayloadJson)
$p = $PayloadJson | ConvertFrom-Json
$results = @()
foreach ($id in @($p.ids)) {
    try {
        $r = Restore-FLTweak -TweakId ([string]$id) -Preview:$global:FLPreview
        $results += [pscustomobject]@{ id = [string]$id; restored = [int]$r.Restored; failed = [int]$r.Failed; errors = @($r.Errors) }
    } catch {
        $results += [pscustomobject]@{ id = [string]$id; restored = 0; failed = 1; errors = @($_.Exception.Message) }
    }
}
@{ results = $results } | ConvertTo-Json -Depth 6 -Compress
'@

$script:TaskCleanupScan = @'
param($PayloadJson)
$c = Invoke-FLCleanup -Preview
$a = @(Get-FLAppxState -Refresh)
@{ cleanup = $c; appx = $a } | ConvertTo-Json -Depth 7 -Compress
'@

$script:TaskCleanupApply = @'
param($PayloadJson)
$p = $PayloadJson | ConvertFrom-Json
$r = Invoke-FLCleanup -Ids @($p.ids) -Preview:$global:FLPreview
@{ result = $r } | ConvertTo-Json -Depth 7 -Compress
'@

$script:TaskRemoveAppx = @'
param($PayloadJson)
$p = $PayloadJson | ConvertFrom-Json
$r = @(Remove-FLAppx -Ids @($p.ids) -Preview:$global:FLPreview)
@{ results = $r } | ConvertTo-Json -Depth 5 -Compress
'@

$script:TaskSessions = @'
param($PayloadJson)
$s = @(Get-FLSessions -Refresh)
@{ sessions = $s } | ConvertTo-Json -Depth 7 -Compress
'@

$script:TaskRestoreSession = @'
param($PayloadJson)
$p = $PayloadJson | ConvertFrom-Json
$r = Restore-FLSessionById -Id ([string]$p.id) -Preview:$global:FLPreview
@{ result = $r } | ConvertTo-Json -Depth 6 -Compress
'@

$script:TaskRestoreAll = @'
param($PayloadJson)
$r = Restore-FLAll -Preview:$global:FLPreview
@{ result = $r } | ConvertTo-Json -Depth 6 -Compress
'@

$script:TaskRestorePoint = @'
param($PayloadJson)
$r = New-FLRestorePoint -Description 'FrameLab'
@{ result = $r } | ConvertTo-Json -Depth 4 -Compress
'@

$script:TaskReport = @'
param($PayloadJson)
$p = $PayloadJson | ConvertFrom-Json
$path = Export-FLReport -SystemProfile $p.system
@{ path = $path } | ConvertTo-Json -Compress
'@

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
function Get-FLUiProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    if ($null -eq $p.Value) { return $Default }
    return $p.Value
}

function Set-FLUiText {
    param([string]$Name, [string]$Text)
    if ($null -eq $script:Window) { return }
    $el = $script:Window.FindName($Name)
    if ($null -ne $el) { $el.Text = $Text }
}

function Get-FLUiBrush {
    param([string]$Hex)
    $conv = New-Object System.Windows.Media.BrushConverter
    return $conv.ConvertFromString($Hex)
}

function Get-FLShortCpuName {
    param([string]$Name)
    if (-not $Name) { return 'CPU' }
    $n = $Name -replace '\(R\)', '' -replace '\(TM\)', ''
    $n = $n -replace 'Intel Core ', 'Intel ' -replace 'AMD Ryzen ', 'Ryzen '
    $n = $n -replace '\s+', ' '
    return $n.Trim()
}

function Get-FLShortGpuName {
    param([string]$Name)
    if (-not $Name) { return 'GPU' }
    $n = $Name -replace 'NVIDIA GeForce ', '' -replace 'AMD Radeon ', '' -replace 'Intel\(R\) ', ''
    $n = $n -replace '\s+', ' '
    return $n.Trim()
}

function Get-FLStatusLabel {
    param([string]$Status)
    switch ($Status) {
        'applied'     { return 'ATTIVO' }
        'notapplied'  { return 'DA APPLICARE' }
        'partial'     { return 'PARZIALE' }
        'unknown'     { return 'DA VERIFICARE' }
        'unavailable' { return 'NON DISP.' }
        default       { return 'SCONOSCIUTO' }
    }
}

function Get-FLRiskLabel {
    param([string]$Risk)
    switch ($Risk) {
        'low'    { return 'BASSO' }
        'medium' { return 'MEDIO' }
        'high'   { return 'ALTO' }
        default  { return 'MEDIO' }
    }
}

# ---------------------------------------------------------------------------
# Toast / loading / modal
# ---------------------------------------------------------------------------
function Show-FLLoading {
    param([string]$Text = 'Analisi in corso')
    if ($null -eq $script:Window) { return }
    Write-FLLog -Level 'STEP' -Message 'UI: loading start'
    Set-FLUiText -Name 'LoadingText' -Text $Text
    Write-FLLog -Level 'STEP' -Message 'UI: loading text set'
    $script:Window.FindName('LoadingOverlay').Visibility = 'Visible'
    Write-FLLog -Level 'STEP' -Message 'UI: loading visible'
}

function Hide-FLLoading {
    if ($null -eq $script:Window) { return }
    $script:Window.FindName('LoadingOverlay').Visibility = 'Collapsed'
}

function Show-FLToast {
    param([string]$Text, [ValidateSet('success','warning','error')][string]$Kind = 'success')
    if ($null -eq $script:Window) { return }
    $panel = $script:Window.FindName('ToastPanel')
    $icon = $script:Window.FindName('ToastIcon')
    $label = $script:Window.FindName('ToastText')
    $label.Text = $Text
    switch ($Kind) {
        'success' {
            $icon.Text = [string][char]0xE73E
            $icon.Foreground = Get-FLUiBrush '#34D399'
        }
        'warning' {
            $icon.Text = [string][char]0xE7BA
            $icon.Foreground = Get-FLUiBrush '#FBBF24'
        }
        'error' {
            $icon.Text = [string][char]0xEA39
            $icon.Foreground = Get-FLUiBrush '#F87171'
        }
    }
    $panel.Visibility = 'Visible'
    if ($script:ToastTimer) {
        $script:ToastTimer.Stop()
        $script:ToastTimer.Start()
    }
}

function Hide-FLModal {
    if ($null -eq $script:Window) { return }
    $script:Window.FindName('ModalOverlay').Visibility = 'Collapsed'
    $script:ModalCallback = $null
}

function Show-FLModal {
    param(
        [string]$Title,
        [string]$Body,
        [string[]]$List = @(),
        [string]$PrimaryText = 'Conferma',
        [string]$SecondaryText = 'Annulla',
        [scriptblock]$OnConfirm = $null
    )
    if ($null -eq $script:Window) { return }
    $script:Window.FindName('ModalTitle').Text = $Title
    $script:Window.FindName('ModalBody').Text = $Body
    $script:Window.FindName('ModalList').ItemsSource = @($List)
    $script:Window.FindName('BtnModalPrimary').Content = $PrimaryText
    $secondary = $script:Window.FindName('BtnModalSecondary')
    $secondary.Content = $SecondaryText
    if ($SecondaryText) { $secondary.Visibility = 'Visible' } else { $secondary.Visibility = 'Collapsed' }
    $script:ModalCallback = $OnConfirm
    $script:Window.FindName('ModalOverlay').Visibility = 'Visible'
}

function Show-FLDemoGuard {
    Show-FLModal -Title 'Modalita DEMO' `
        -Body 'FrameLab sta lavorando in sola lettura. Per applicare tweak, profili, pulizia e ripristino serve l''esecuzione come amministratore.' `
        -List @('I dati hardware e lo stato dei tweak restano disponibili.', 'Nessuna modifica viene scritta senza conferma.') `
        -PrimaryText 'Riavvia come admin' `
        -SecondaryText 'Annulla' `
        -OnConfirm { Request-FLElevation }
}

function Request-FLElevation {
    if ($script:IsAdmin) {
        Show-FLToast -Text 'FrameLab e gia in esecuzione come amministratore.' -Kind warning
        return
    }
    $ok = $false
    try { $ok = Start-FLElevated } catch { $ok = $false }
    if ($ok) {
        $script:Window.Close()
    } else {
        Show-FLToast -Text 'Elevazione annullata o non riuscita.' -Kind error
    }
}

# ---------------------------------------------------------------------------
# Worker runspace
# ---------------------------------------------------------------------------
function Start-FLWorker {
    if ($script:WorkerPS) { return }
    Write-FLLog -Level 'STEP' -Message 'UI: worker create runspace'
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    Write-FLLog -Level 'STEP' -Message 'UI: worker runspace open'
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    $init = {
        param($Root, $Preview)
        $ErrorActionPreference = 'Stop'
        Import-Module (Join-Path $Root 'modules\FrameLab.Core.psm1') -Force
        Import-Module (Join-Path $Root 'modules\FrameLab.Hardware.psm1') -Force
        Import-Module (Join-Path $Root 'modules\FrameLab.Engine.psm1') -Force
        Initialize-FLEnvironment -Preview:$Preview -Force | Out-Null
        Initialize-FLLog -Name 'worker' -Preview:$Preview
        $global:FLPreview = [bool]$Preview
        $global:FLRoot = $Root
    }
    try {
        $ps.AddScript($init.ToString()).AddArgument($script:AppRoot).AddArgument([bool]$script:Preview) | Out-Null
        Write-FLLog -Level 'STEP' -Message 'UI: worker invoke'
        $ps.Invoke() | Out-Null
        Write-FLLog -Level 'STEP' -Message 'UI: worker invoke done'
        if ($ps.Streams.Error.Count -gt 0) {
            throw (($ps.Streams.Error | ForEach-Object { $_.Exception.Message }) -join ' | ')
        }
    } catch {
        try { $ps.Dispose() } catch { }
        try { $rs.Close(); $rs.Dispose() } catch { }
        throw ('Impossibile avviare il motore: {0}' -f $_.Exception.Message)
    }
    $script:WorkerPS = $ps
    $script:WorkerRunspace = $rs
    $script:TaskQueue = New-Object System.Collections.ArrayList
    $script:CurrentTask = $null
    $script:TaskHandle = $null
    $script:TaskTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:TaskTimer.Interval = [TimeSpan]::FromMilliseconds(120)
    $script:TaskTimer.Add_Tick({ Update-FLTaskPump })
    $script:TaskTimer.Start()
    Write-FLLog -Level 'STEP' -Message 'UI: worker ready'
}

function Stop-FLWorker {
    if ($script:TaskTimer) {
        try { $script:TaskTimer.Stop() } catch { }
        $script:TaskTimer = $null
    }
    if ($script:WorkerPS) {
        try { $script:WorkerPS.Stop() } catch { }
        try { $script:WorkerPS.Dispose() } catch { }
        $script:WorkerPS = $null
    }
    if ($script:WorkerRunspace) {
        try { $script:WorkerRunspace.Close() } catch { }
        try { $script:WorkerRunspace.Dispose() } catch { }
        $script:WorkerRunspace = $null
    }
    $script:CurrentTask = $null
    $script:TaskHandle = $null
    $script:TaskQueue = $null
}

function Start-FLTask {
    param(
        [string]$Name,
        [string]$Script,
        $Payload = $null,
        [scriptblock]$OnComplete = $null,
        [scriptblock]$OnError = $null,
        [bool]$Loading = $false,
        [string]$LoadingText = 'Analisi in corso'
    )
    if (-not $script:WorkerPS) { Start-FLWorker }
    $payloadJson = '{}'
    if ($null -ne $Payload) {
        $payloadJson = ConvertTo-Json -InputObject $Payload -Depth 14 -Compress
    }
    $task = [pscustomobject]@{
        Id          = [guid]::NewGuid().ToString('n')
        Name        = $Name
        Script      = $Script
        PayloadJson = $payloadJson
        OnComplete  = $OnComplete
        OnError     = $OnError
        Loading     = $Loading
        LoadingText = $LoadingText
    }
    [void]$script:TaskQueue.Add($task)
    if ($null -eq $script:CurrentTask) { Start-NextFLTask }
}

function Start-NextFLTask {
    if ($null -ne $script:CurrentTask) { return }
    if ($null -eq $script:TaskQueue -or $script:TaskQueue.Count -eq 0) { return }
    $task = $script:TaskQueue[0]
    $script:TaskQueue.RemoveAt(0)
    $script:CurrentTask = $task
    Write-FLLog -Level 'STEP' -Message ("UI: task start {0} (loading={1})" -f $task.Name, $task.Loading)
    if ($task.Loading) { Show-FLLoading -Text $task.LoadingText }
    try {
        $ps = $script:WorkerPS
        $ps.Commands.Clear()
        $ps.Streams.Error.Clear()
        try { $ps.Streams.Warning.Clear(); $ps.Streams.Verbose.Clear(); $ps.Streams.Debug.Clear() } catch { }
        $ps.AddScript([string]$task.Script).AddArgument([string]$task.PayloadJson) | Out-Null
        $script:TaskHandle = $ps.BeginInvoke()
    } catch {
        $script:CurrentTask = $null
        $script:TaskHandle = $null
        if ($task.Loading) { Hide-FLLoading }
        Write-FLLog -Level 'ERR' -Message ("Avvio task {0}: {1}" -f $task.Name, $_.Exception.Message)
        Show-FLToast -Text ("Errore avvio operazione: {0}" -f $_.Exception.Message) -Kind error
        Start-NextFLTask
    }
}

function Update-FLTaskPump {
    if ($null -eq $script:CurrentTask) { Start-NextFLTask; return }
    if ($null -eq $script:TaskHandle) { return }
    if (-not $script:TaskHandle.IsCompleted) { return }
    Complete-FLTask
    Start-NextFLTask
}

function Complete-FLTask {
    $task = $script:CurrentTask
    if ($null -eq $task) { return }
    $data = $null
    $errorText = ''
    try {
        $out = $script:WorkerPS.EndInvoke($script:TaskHandle)
        $text = (@($out) | ForEach-Object { [string]$_ }) -join "`n"
        $text = $text.Trim()
        if (-not $text) { throw 'Il task non ha restituito dati.' }
        $data = $text | ConvertFrom-Json
    } catch {
        $errorText = $_.Exception.Message
        $errs = @($script:WorkerPS.Streams.Error)
        if ($errs.Count -gt 0) {
            $errorText = (($errs | ForEach-Object { $_.Exception.Message }) -join ' | ')
        }
    }
    if ($task.Loading) { Hide-FLLoading }
    Write-FLLog -Level 'STEP' -Message ("UI: task done {0} (error={1})" -f $task.Name, [bool]$errorText)
    $script:CurrentTask = $null
    $script:TaskHandle = $null
    try { $script:WorkerPS.Commands.Clear() } catch { }
    if ($errorText) {
        Write-FLLog -Level 'ERR' -Message ("Task {0}: {1}" -f $task.Name, $errorText)
        if ($task.OnError) {
            try { & $task.OnError $errorText } catch { Write-FLLog -Level 'ERR' -Message $_.Exception.Message }
        } else {
            Show-FLToast -Text ("Errore: {0}" -f $errorText) -Kind error
        }
        return
    }
    if ($task.OnComplete) {
        try {
            & $task.OnComplete $data
        } catch {
            Write-FLLog -Level 'ERR' -Message ("Completamento {0}: {1}" -f $task.Name, $_.Exception.Message)
            Show-FLToast -Text ("Errore: {0}" -f $_.Exception.Message) -Kind error
        }
    }
}

# ---------------------------------------------------------------------------
# Page navigation
# ---------------------------------------------------------------------------
function Show-FLPage {
    param([string]$Id)
    if ($Id -notin @('dashboard','optimize','tweaks','cleanup','restore','info')) { $Id = 'dashboard' }
    $script:CurrentPage = $Id
    $pages = @{
        dashboard = 'PageDashboard'
        optimize  = 'PageOptimize'
        tweaks    = 'PageTweaks'
        cleanup   = 'PageCleanup'
        restore   = 'PageRestore'
        info      = 'PageInfo'
    }
    foreach ($key in $pages.Keys) {
        $el = $script:Window.FindName($pages[$key])
        if ($null -ne $el) {
            if ($key -eq $Id) { $el.Visibility = 'Visible' } else { $el.Visibility = 'Collapsed' }
        }
    }
    $meta = @{
        dashboard = @('Dashboard', 'Panoramica del sistema e opportunita di ottimizzazione.')
        optimize  = @('Ottimizza', 'Profili hardware-aware con backup completo.')
        tweaks    = @('Tweak', 'Catalogo completo, ogni modifica reversibile.')
        cleanup   = @('Pulizia', 'Spazio, cache e app preinstallate.')
        restore   = @('Ripristino', 'Sessioni, backup e rollback.')
        info      = @('Info', 'Prodotto, compatibilita e sicurezza.')
    }
    Set-FLUiText -Name 'PageTitle' -Text $meta[$Id][0]
    Set-FLUiText -Name 'PageSubtitle' -Text $meta[$Id][1]
    $navMap = @{
        dashboard = 'NavDashboard'
        optimize  = 'NavOptimize'
        tweaks    = 'NavTweaks'
        cleanup   = 'NavCleanup'
        restore   = 'NavRestore'
        info      = 'NavInfo'
    }
    foreach ($key in $navMap.Keys) {
        $nav = $script:Window.FindName($navMap[$key])
        if ($null -ne $nav) { $nav.IsChecked = ($key -eq $Id) }
    }
    if ($Id -eq 'dashboard') { Update-FLDashboard }
    if ($Id -eq 'optimize') { Update-FLProfilePage }
    if ($Id -eq 'tweaks') { Update-FLTweakList }
    if ($Id -eq 'cleanup' -and -not $script:CleanupLoaded) { Start-FLCleanupScan }
    if ($Id -eq 'restore') { Start-FLSessionsScan }
}

# ---------------------------------------------------------------------------
# Dashboard
# ---------------------------------------------------------------------------
function Update-FLDashboard {
    if ($null -eq $script:Window) { return }
    $sys = $script:SystemProfile
    if ($null -eq $sys) { return }
    $health = Get-FLUiProp $sys 'Health' $null
    $score = [double](Get-FLUiProp $health 'Score' 0)
    if ($score -lt 0) { $score = 0 }
    if ($score -gt 100) { $score = 100 }
    $arc = $script:Window.FindName('HealthArc')
    $units = ([Math]::PI * (152 - 11)) / 11
    $dash = New-Object System.Windows.Media.DoubleCollection
    $dash.Add([double]($units * $score / 100))
    $dash.Add([double]1000)
    $arc.StrokeDashArray = $dash
    $arc.StrokeDashOffset = 0
    $ringColor = '#34D399'
    if ($score -lt 80) { $ringColor = '#FBBF24' }
    if ($score -lt 60) { $ringColor = '#F87171' }
    $arc.Stroke = Get-FLUiBrush $ringColor

    Set-FLUiText -Name 'HealthScore' -Text ([string][int][Math]::Round($score))
    Set-FLUiText -Name 'HealthGrade' -Text ([string](Get-FLUiProp $health 'Grade' 'Analisi completata'))
    $passed = [int](Get-FLUiProp $health 'Passed' 0)
    $failed = [int](Get-FLUiProp $health 'Failed' 0)
    $opps = @(Get-FLUiProp $health 'Opportunities' @())
    $summary = "$passed controlli superati, $failed da migliorare."
    if ($opps.Count -gt 0) { $summary = $summary + " Priorita: $([string]$opps[0].Title)." }
    Set-FLUiText -Name 'HealthSummary' -Text $summary

    $cpu = Get-FLUiProp $sys 'CPU' $null
    $gpu = Get-FLUiProp $sys 'GPU' $null
    $ram = Get-FLUiProp $sys 'RAM' $null
    $storage = Get-FLUiProp $sys 'Storage' $null
    $display = Get-FLUiProp $sys 'Display' $null
    $power = Get-FLUiProp $sys 'Power' $null
    $security = Get-FLUiProp $sys 'Security' $null
    $timer = Get-FLUiProp $sys 'Timer' $null
    $os = Get-FLUiProp $sys 'OS' $null
    $computer = Get-FLUiProp $sys 'Computer' $null

    $cpuShort = Get-FLShortCpuName ([string](Get-FLUiProp $cpu 'Name' ''))
    $gpuShort = Get-FLShortGpuName ([string](Get-FLUiProp $gpu 'Name' ''))
    $vram = [int](Get-FLUiProp $gpu 'VRAMGB' 0)
    $ramGB = [int][Math]::Round([double](Get-FLUiProp $ram 'TotalGB' 0))
    $ramType = [string](Get-FLUiProp $ram 'Type' '')
    $res = [string](Get-FLUiProp $display 'Resolution' '')
    $hz = [int](Get-FLUiProp $display 'CurrentHz' 0)
    $specs = "$cpuShort | $gpuShort"
    if ($vram -gt 0) { $specs = $specs + " $vram GB" }
    $specs = $specs + " | $ramGB GB $ramType"
    if ($res) { $specs = $specs + " | $res $hz Hz" }
    Set-FLUiText -Name 'HeroSpecs' -Text $specs

    $hero = @()
    foreach ($o in @($opps | Select-Object -First 3)) {
        $hero += [pscustomobject]@{ Title = [string]$o.Title; Detail = [string]$o.Detail }
    }
    $script:Window.FindName('HeroOpportunities').ItemsSource = $hero
    $script:Window.FindName('HeroPriorityEmpty').Visibility = if ($hero.Count -eq 0) { 'Visible' } else { 'Collapsed' }

    Set-FLUiText -Name 'StatCPU' -Text $cpuShort
    Set-FLUiText -Name 'StatCPUSub' -Text ("{0} core / {1} thread - {2}" -f (Get-FLUiProp $cpu 'Cores' 0), (Get-FLUiProp $cpu 'Threads' 0), (Get-FLUiProp $cpu 'Generation' ''))
    Set-FLUiText -Name 'StatGPU' -Text $gpuShort
    $hags = 'HAGS n/d'
    if ([bool](Get-FLUiProp $gpu 'SupportsHAGS' $false)) { $hags = 'HAGS supportato' }
    Set-FLUiText -Name 'StatGPUSub' -Text ("{0} GB VRAM - {1}" -f $vram, $hags)
    Set-FLUiText -Name 'StatRAM' -Text ("{0} GB {1}" -f $ramGB, $ramType)
    $speed = [int](Get-FLUiProp $ram 'ConfiguredSpeedMTs' 0)
    $channels = [int](Get-FLUiProp $ram 'Channels' 0)
    Set-FLUiText -Name 'StatRAMSub' -Text ("{0} MT/s - {1} canali" -f $speed, $channels)
    Set-FLUiText -Name 'StatStorage' -Text ("{0} GB {1}" -f [int](Get-FLUiProp $storage 'SizeGB' 0), [string](Get-FLUiProp $storage 'BusType' ''))
    Set-FLUiText -Name 'StatStorageSub' -Text ("{0:N1}% libero - {1}" -f [double](Get-FLUiProp $storage 'FreePct' 0), [string](Get-FLUiProp $storage 'MediaType' ''))

    $osName = 'Windows'
    if ([bool](Get-FLUiProp $os 'IsWindows11' $false)) { $osName = 'Windows 11' }
    elseif ([bool](Get-FLUiProp $os 'IsWindows10' $false)) { $osName = 'Windows 10' }
    $edition = [string](Get-FLUiProp $os 'Edition' '')
    $ver = [string](Get-FLUiProp $os 'DisplayVersion' '')
    $build = [string](Get-FLUiProp $os 'BuildFull' '')
    Set-FLUiText -Name 'SysOS' -Text ("{0} {1} - {2} ({3})" -f $osName, $edition, $ver, $build)
    Set-FLUiText -Name 'SysDisplay' -Text ("{0} @ {1} Hz" -f $res, $hz)
    Set-FLUiText -Name 'SysPower' -Text ([string](Get-FLUiProp $power 'ActiveName' 'n/d'))
    Set-FLUiText -Name 'SysTimer' -Text ("{0} ms (min {1} ms)" -f (Get-FLUiProp $timer 'CurrentMs' 'n/d'), (Get-FLUiProp $timer 'FinestMs' 'n/d'))
    $games = @(Get-FLUiProp $sys 'Games' @())
    Set-FLUiText -Name 'SysGames' -Text $(if ($games.Count -gt 0) { "$($games.Count) rilevato" } else { 'Nessuno' })

    $note = 'Nessuna telemetria. VBS/HVCI e Defender restano attivi.'
    if ([bool](Get-FLUiProp $security 'PendingReboot' $false)) { $note = 'Riavvio in sospeso: alcune modifiche saranno attive dopo il riavvio.' }
    elseif (-not [bool](Get-FLUiProp $ram 'XMPEnabled' $true)) { $note = 'XMP/EXPO non attivo: la RAM gira sotto la velocita nominale. Attivalo nel BIOS.' }
    Set-FLUiText -Name 'SysNote' -Text $note

    $avName = [string](Get-FLUiProp $security 'AVName' 'Antivirus')
    $defender = Get-FLUiProp $security 'Defender' $null
    $rt = [bool](Get-FLUiProp $defender 'RealTime' $false)
    Set-FLUiText -Name 'SecAV' -Text $(if ($rt) { "$avName attivo" } else { "$avName non attivo" })
    $vbs = [bool](Get-FLUiProp $security 'VBSRunning' $false)
    $hvci = [bool](Get-FLUiProp $security 'HVCI' $false)
    $vbsText = if ($vbs) { 'Attivo' } else { 'Disattivato' }
    if ($hvci) { $vbsText = $vbsText + ' + HVCI' }
    Set-FLUiText -Name 'SecVBS' -Text $vbsText
    Set-FLUiText -Name 'SecSB' -Text $(if ([bool](Get-FLUiProp $security 'SecureBoot' $false)) { 'Attivo' } else { 'Disattivato' })
    $xmp = [bool](Get-FLUiProp $ram 'XMPEnabled' $false)
    $rated = [int](Get-FLUiProp $ram 'RatedSpeedMTs' 0)
    if ($xmp) {
        Set-FLUiText -Name 'SecXMP' -Text 'Attivo'
    } else {
        Set-FLUiText -Name 'SecXMP' -Text ("OFF ({0}/{1} MT/s)" -f $speed, $rated)
    }
    Set-FLUiText -Name 'SecNote' -Text 'FrameLab non disattiva VBS, HVCI, Defender o Secure Boot. Le esclusioni Defender sono limitate alle cartelle di gioco.'

    $gameItems = @()
    foreach ($g in $games) {
        $badge = 'RILEVATO'
        if ([bool](Get-FLUiProp $g 'Competitive' $false)) { $badge = 'COMPETITIVO' }
        $gameItems += [pscustomobject]@{
            Name     = [string](Get-FLUiProp $g 'Name' 'Gioco')
            Launcher = [string](Get-FLUiProp $g 'Launcher' '')
            Badge    = $badge
        }
    }
    $script:Window.FindName('GamesList').ItemsSource = $gameItems
    Set-FLUiText -Name 'GamesCount' -Text $(if ($gameItems.Count -gt 0) { "$($gameItems.Count) rilevati" } else { 'Nessuno' })
    $script:Window.FindName('GamesEmpty').Visibility = if ($gameItems.Count -eq 0) { 'Visible' } else { 'Collapsed' }

    Update-FLRecommendations
    Set-FLUiText -Name 'SidebarHealth' -Text ([string][int][Math]::Round($score))
    $script:Window.FindName('SidebarHealthBar').Value = $score
    Set-FLUiText -Name 'SidebarHealthText' -Text $(if ($failed -gt 0) { "$failed aree da migliorare" } else { 'Sistema in forma' })
}

function Update-FLRecommendations {
    if ($null -eq $script:Window) { return }
    $actions = @()
    $sys = $script:SystemProfile
    if ($null -ne $sys) {
        $health = Get-FLUiProp $sys 'Health' $null
        foreach ($o in @(Get-FLUiProp $health 'Opportunities' @())) {
            $actions += [pscustomobject]@{
                Title   = [string](Get-FLUiProp $o 'Title' '')
                Detail  = [string](Get-FLUiProp $o 'Detail' '')
                Page    = [string](Get-FLUiProp $o 'FixPage' 'dashboard')
                TweakId = [string](Get-FLUiProp $o 'FixTweak' '')
                Weight  = [int](Get-FLUiProp $o 'Weight' 1)
            }
        }
    }
    foreach ($v in @($script:AllTweaks | Where-Object { $_.Recommended -and $_.Available -and $_.Status -ne 'applied' })) {
        $actions += [pscustomobject]@{
            Title   = $v.Name
            Detail  = $v.Desc
            Page    = 'tweaks'
            TweakId = $v.Id
            Weight  = 3
        }
    }
    $actions = @($actions | Sort-Object -Property @{ Expression = { $_.Weight }; Descending = $true } | Select-Object -First 6)
    $script:Window.FindName('RecList').ItemsSource = $actions
    $script:Window.FindName('RecEmpty').Visibility = if ($actions.Count -eq 0) { 'Visible' } else { 'Collapsed' }
    Set-FLUiText -Name 'OpportunityCount' -Text $(if ($actions.Count -gt 0) { "$($actions.Count) azioni" } else { 'Tutto a posto' })
}

function Open-FLRecommendation {
    param($Action)
    if ($null -eq $Action) { return }
    $page = [string](Get-FLUiProp $Action 'Page' 'dashboard')
    $tweak = [string](Get-FLUiProp $Action 'TweakId' '')
    if ($page -eq 'tweaks' -and $tweak) {
        Show-FLPage 'tweaks'
        $script:SearchText = $tweak
        $script:Window.FindName('TweakSearch').Text = $tweak
        $script:Window.FindName('TweakSearchHint').Visibility = 'Collapsed'
        Update-FLTweakList
        $found = @($script:AllTweaks | Where-Object { $_.Id -eq $tweak } | Select-Object -First 1)
        if ($found.Count -gt 0) { Show-FLWhy -View $found[0] }
        return
    }
    if ($page -eq 'cleanup') { Show-FLPage 'cleanup'; return }
    if ($page -eq 'optimize') { Show-FLPage 'optimize'; return }
    $title = [string](Get-FLUiProp $Action 'Title' 'Suggerimento')
    $detail = [string](Get-FLUiProp $Action 'Detail' '')
    Show-FLModal -Title $title -Body $detail `
        -List @('Questa ottimizzazione si applica dal BIOS o da Windows e non richiede FrameLab.') `
        -PrimaryText 'Ho capito' -SecondaryText '' -OnConfirm $null
}

# ---------------------------------------------------------------------------
# Tweaks page
# ---------------------------------------------------------------------------
function Set-FLViews {
    param($Views)
    $previous = @{}
    foreach ($v in @($script:AllTweaks)) {
        $previous[[string]$v.Id] = [bool](Get-FLUiProp $v 'Selected' $false)
    }
    $list = @()
    foreach ($v in @($Views)) {
        $status = [string](Get-FLUiProp $v 'Status' 'unknown')
        $impact = @(Get-FLUiProp $v 'Impact' @())
        $impactText = (@($impact) -join ' / ')
        if (-not $impactText) { $impactText = 'Generale' }
        $v | Add-Member -NotePropertyName StatusLabel -NotePropertyValue (Get-FLStatusLabel -Status $status) -Force
        $v | Add-Member -NotePropertyName RiskLabel -NotePropertyValue (Get-FLRiskLabel -Risk ([string](Get-FLUiProp $v 'Risk' 'medium'))) -Force
        $v | Add-Member -NotePropertyName ImpactText -NotePropertyValue $impactText -Force
        $v | Add-Member -NotePropertyName RebootText -NotePropertyValue $(if ([bool](Get-FLUiProp $v 'Reboot' $false)) { 'Riavvio consigliato' } else { 'Nessun riavvio' }) -Force
        $selected = $false
        if ($previous.ContainsKey([string]$v.Id)) { $selected = $previous[[string]$v.Id] }
        $v | Add-Member -NotePropertyName Selected -NotePropertyValue $selected -Force
        $list += $v
    }
    $script:AllTweaks = $list
    Update-FLTweakList
    Update-FLProfilePage
    Update-FLDashboard
}

function Update-FLTweakList {
    if ($null -eq $script:Window) { return }
    $list = @($script:AllTweaks)
    if ($script:CategoryFilter -ne 'ALL') {
        $list = @($list | Where-Object { $_.Category -eq $script:CategoryFilter })
    }
    switch ($script:StatusFilter) {
        'recommended' { $list = @($list | Where-Object { $_.Recommended -and $_.Available -and $_.Status -ne 'applied' }) }
        'todo'        { $list = @($list | Where-Object { $_.Available -and $_.Status -ne 'applied' }) }
        'applied'     { $list = @($list | Where-Object { $_.Status -eq 'applied' }) }
        'unavailable' { $list = @($list | Where-Object { (-not $_.Available) -or $_.Status -eq 'unavailable' }) }
    }
    $q = $script:SearchText
    if ($q) {
        $pattern = [regex]::Escape($q)
        $list = @($list | Where-Object {
            $_.Name -match $pattern -or
            $_.Id -match $pattern -or
            $_.Desc -match $pattern -or
            $_.CategoryName -match $pattern -or
            ((@($_.Tags) -join ' ') -match $pattern)
        })
    }
    $script:FilteredTweaks = @($list)
    $script:Window.FindName('TweakList').ItemsSource = @($list)
    $applied = @($list | Where-Object { $_.Status -eq 'applied' }).Count
    $recommended = @($list | Where-Object { $_.Recommended -and $_.Status -ne 'applied' -and $_.Available }).Count
    Set-FLUiText -Name 'TweakCount' -Text ("{0} tweak - {1} attivi - {2} consigliati" -f $list.Count, $applied, $recommended)
    Update-FLSelectAllState
}

function Update-FLSelectAllState {
    if ($null -eq $script:Window) { return }
    $chk = $script:Window.FindName('ChkSelectAll')
    $all = ($script:FilteredTweaks.Count -gt 0 -and @($script:FilteredTweaks | Where-Object { -not $_.Selected }).Count -eq 0)
    $script:SuppressSelectAll = $true
    $chk.IsChecked = $all
    $script:SuppressSelectAll = $false
}

function Show-FLWhy {
    param($View)
    if ($null -eq $View) { return }
    $why = [string](Get-FLUiProp $View 'Why' '')
    $desc = [string](Get-FLUiProp $View 'Desc' '')
    $body = if ($why) { $why } else { $desc }
    $list = @(
        ("Categoria: {0}" -f [string](Get-FLUiProp $View 'CategoryName' '')),
        ("Rischio: {0}" -f [string](Get-FLUiProp $View 'RiskLabel' '')),
        ("Impatto: {0}" -f [string](Get-FLUiProp $View 'ImpactText' '')),
        ("Stato: {0}" -f [string](Get-FLUiProp $View 'StatusLabel' '')),
        ("Dettaglio: {0}" -f [string](Get-FLUiProp $View 'Detail' ''))
    )
    Show-FLModal -Title ([string](Get-FLUiProp $View 'Name' 'Tweak')) -Body $body -List $list -PrimaryText 'Chiudi' -SecondaryText '' -OnConfirm $null
}

function Show-FLTweakConfirm {
    param($View, [switch]$Restore)
    if ($null -eq $View) { return }
    $name = [string](Get-FLUiProp $View 'Name' 'Tweak')
    if ($Restore) {
        $id = [string](Get-FLUiProp $View 'Id' '')
        $list = @(
            ("Stato attuale: {0}" -f [string](Get-FLUiProp $View 'StatusLabel' '')),
            'Verranno ripristinati i valori salvati nella sessione di applicazione.'
        )
        $cb = { Start-FLRestoreTweaks -Ids @($id) }.GetNewClosure()
        Show-FLModal -Title ("Ripristina: {0}" -f $name) -Body 'Questa operazione annulla la modifica e riporta il sistema allo stato precedente.' -List $list -PrimaryText 'Ripristina' -SecondaryText 'Annulla' -OnConfirm $cb
        return
    }
    if (-not [bool](Get-FLUiProp $View 'Available' $false)) {
        Show-FLModal -Title $name -Body ([string](Get-FLUiProp $View 'Reason' 'Non disponibile su questo sistema.')) -List @() -PrimaryText 'Chiudi' -SecondaryText '' -OnConfirm $null
        return
    }
    if ($script:Preview) { Show-FLDemoGuard; return }
    $body = [string](Get-FLUiProp $View 'Desc' '')
    $why = [string](Get-FLUiProp $View 'Why' '')
    if ($why) { $body = $body + "`n`n" + $why }
    $list = @(
        ("Categoria: {0}" -f [string](Get-FLUiProp $View 'CategoryName' '')),
        ("Rischio: {0}" -f [string](Get-FLUiProp $View 'RiskLabel' '')),
        ("Impatto: {0}" -f [string](Get-FLUiProp $View 'ImpactText' '')),
        ("Riavvio: {0}" -f [string](Get-FLUiProp $View 'RebootText' ''))
    )
    $id = [string](Get-FLUiProp $View 'Id' '')
    $cb = { Start-FLApplyTweaks -Ids @($id) }.GetNewClosure()
    Show-FLModal -Title $name -Body $body -List $list -PrimaryText 'Applica' -SecondaryText 'Annulla' -OnConfirm $cb
}

# ---------------------------------------------------------------------------
# Profiles
# ---------------------------------------------------------------------------
function Initialize-FLProfiles {
    $cat = Get-FLCatalog
    $list = @()
    foreach ($p in @($cat.profiles)) {
        $risk = 'Rischio medio'
        if ([string]$p.risk -eq 'low') { $risk = 'Rischio basso' }
        if ([string]$p.risk -eq 'high') { $risk = 'Rischio alto' }
        $count = @($cat.tweaks | Where-Object { @($p.categories) -contains [string]$_.category -and @($p.exclude) -notcontains [string]$_.id }).Count
        $p | Add-Member -NotePropertyName RecommendedVisibility -NotePropertyValue $(if ([bool]$p.recommended) { 'Visible' } else { 'Collapsed' }) -Force
        $p | Add-Member -NotePropertyName RiskText -NotePropertyValue $risk -Force
        $p | Add-Member -NotePropertyName Selected -NotePropertyValue $false -Force
        $p | Add-Member -NotePropertyName CountText -NotePropertyValue ("{0} tweak nel profilo" -f $count) -Force
        $list += $p
    }
    $script:Profiles = $list
    $recommended = @($list | Where-Object { [bool]$_.recommended } | Select-Object -First 1)
    if ($recommended.Count -gt 0) { $script:SelectedProfileId = [string]$recommended[0].id }
    elseif ($list.Count -gt 0) { $script:SelectedProfileId = [string]$list[0].id }
    $script:Window.FindName('ProfileList').ItemsSource = @($script:Profiles)
}

function Get-FLProfileViews {
    param($Profile)
    if ($null -eq $Profile) { return @() }
    $cats = @(Get-FLUiProp $Profile 'categories' @())
    $excl = @(Get-FLUiProp $Profile 'exclude' @())
    return @($script:AllTweaks | Where-Object {
        $cats -contains [string]$_.Category -and
        $excl -notcontains [string]$_.Id -and
        $excl -notcontains [string]$_.StaticId
    })
}

function Update-FLProfilePage {
    if ($null -eq $script:Window) { return }
    if ($script:AllTweaks.Count -gt 0) {
        foreach ($p in @($script:Profiles)) {
            $views = @(Get-FLProfileViews -Profile $p)
            $p.CountText = ("{0} tweak nel profilo" -f $views.Count)
        }
    }
    foreach ($p in @($script:Profiles)) {
        $p.Selected = ([string]$p.id -eq [string]$script:SelectedProfileId)
    }
    $script:Window.FindName('ProfileList').ItemsSource = @($script:Profiles)
    $found = @($script:Profiles | Where-Object { [string]$_.id -eq $script:SelectedProfileId } | Select-Object -First 1)
    if ($found.Count -eq 0) { return }
    $profile = $found[0]
    $views = @(Get-FLProfileViews -Profile $profile)
    $toApply = @($views | Where-Object { $_.Available -and $_.Status -ne 'applied' })
    $already = @($views | Where-Object { $_.Status -eq 'applied' })
    $unavailable = @($views | Where-Object { -not $_.Available })
    Set-FLUiText -Name 'ProfileSelectedName' -Text ([string]$profile.name)
    Set-FLUiText -Name 'ProfileSelectedDesc' -Text ([string]$profile.description)
    Set-FLUiText -Name 'ProfileSelectedCount' -Text ("{0} tweak - {1} da applicare, {2} gia attivi, {3} non disponibili" -f $views.Count, $toApply.Count, $already.Count, $unavailable.Count)
    Set-FLUiText -Name 'ProfileDetailCount' -Text ("{0} da applicare" -f $toApply.Count)
    $detail = @()
    foreach ($v in $toApply) {
        $detail += [pscustomobject]@{ Name = [string]$v.Name; CategoryName = [string]$v.CategoryName }
    }
    $script:Window.FindName('ProfileDetailList').ItemsSource = $detail
    $btn = $script:Window.FindName('BtnApplyProfile')
    $btn.Content = if ($toApply.Count -eq 0) { 'Nessuna modifica' } else { 'Applica profilo' }
    $btn.IsEnabled = ($toApply.Count -gt 0)
}

function Confirm-FLApplyProfile {
    if ($script:Preview) { Show-FLDemoGuard; return }
    $found = @($script:Profiles | Where-Object { [string]$_.id -eq $script:SelectedProfileId } | Select-Object -First 1)
    if ($found.Count -eq 0) { Show-FLToast -Text 'Seleziona un profilo.' -Kind warning; return }
    $profile = $found[0]
    $views = @(Get-FLProfileViews -Profile $profile)
    $toApply = @($views | Where-Object { $_.Available -and $_.Status -ne 'applied' })
    if ($toApply.Count -eq 0) { Show-FLToast -Text 'Questo profilo e gia applicato.' -Kind success; return }
    $list = @()
    foreach ($v in @($toApply | Select-Object -First 8)) { $list += ("- {0}" -f $v.Name) }
    if ($toApply.Count -gt 8) { $list += ("... e altri {0} tweak" -f ($toApply.Count - 8)) }
    $list += 'Backup del registro e sessione di ripristino inclusi.'
    $rp = [bool]$script:Window.FindName('ChkRestorePoint').IsChecked
    $profileId = [string]$profile.id
    $cb = { Start-FLApplyProfile -ProfileId $profileId -RestorePoint $rp }.GetNewClosure()
    Show-FLModal -Title ("Applica profilo: {0}" -f $profile.name) -Body ([string]$profile.description) -List $list -PrimaryText 'Applica profilo' -SecondaryText 'Annulla' -OnConfirm $cb
}

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------
function Set-FLCleanupData {
    param($Cleanup, $Appx)
    $items = @()
    foreach ($i in @(Get-FLUiProp $Cleanup 'Items' @())) {
        $i | Add-Member -NotePropertyName Selected -NotePropertyValue ([double](Get-FLUiProp $i 'Bytes' 0) -gt 0) -Force
        $items += $i
    }
    $script:CleanupItems = $items
    $script:Window.FindName('CleanupList').ItemsSource = @($items)
    Set-FLUiText -Name 'CleanupTotal' -Text ([string](Get-FLUiProp $Cleanup 'Total' '0 B'))
    $hint = 'Nessun file da pulire'
    if ($items.Count -gt 0) { $hint = 'Seleziona cosa eliminare' }
    Set-FLUiText -Name 'CleanupHint' -Text $hint
    $apps = @()
    foreach ($a in @($Appx)) {
        if (-not [bool](Get-FLUiProp $a 'Installed' $false)) { continue }
        $a | Add-Member -NotePropertyName Selected -NotePropertyValue $false -Force
        $apps += $a
    }
    $script:AppxItems = $apps
    $script:Window.FindName('AppxList').ItemsSource = @($apps)
    Set-FLUiText -Name 'AppxCount' -Text $(if ($apps.Count -gt 0) { "$($apps.Count) installate" } else { 'Nessuna app preinstallata' })
    $script:CleanupLoaded = $true
    Update-FLCleanupButtons
    Register-FLScreenshotDataReady -Page 'cleanup'
}

function Update-FLCleanupButtons {
    if ($null -eq $script:Window) { return }
    $sel = @($script:CleanupItems | Where-Object { $_.Selected -and [double]$_.Bytes -gt 0 })
    $script:Window.FindName('BtnCleanup').IsEnabled = ($sel.Count -gt 0)
    $selApps = @($script:AppxItems | Where-Object { $_.Selected })
    $script:Window.FindName('BtnRemoveAppx').IsEnabled = ($selApps.Count -gt 0)
}

function Confirm-FLCleanup {
    if ($script:Preview) { Show-FLDemoGuard; return }
    $sel = @($script:CleanupItems | Where-Object { $_.Selected -and [double]$_.Bytes -gt 0 })
    if ($sel.Count -eq 0) { Show-FLToast -Text 'Seleziona almeno un elemento da pulire.' -Kind warning; return }
    $ids = @($sel | ForEach-Object { [string]$_.Id })
    $names = @($sel | ForEach-Object { ("{0} ({1})" -f $_.Name, $_.Size) })
    $cb = { Start-FLCleanupApply -Ids $ids }.GetNewClosure()
    Show-FLModal -Title 'Pulisci file' -Body ("Verranno eliminati {0} elementi selezionati. Nessun file personale." -f $sel.Count) -List $names -PrimaryText 'Pulisci' -SecondaryText 'Annulla' -OnConfirm $cb
}

function Confirm-FLRemoveAppx {
    if ($script:Preview) { Show-FLDemoGuard; return }
    $sel = @($script:AppxItems | Where-Object { $_.Selected })
    if ($sel.Count -eq 0) { Show-FLToast -Text 'Seleziona almeno un''app da rimuovere.' -Kind warning; return }
    $ids = @($sel | ForEach-Object { [string]$_.Id })
    $names = @($sel | ForEach-Object { [string]$_.Name })
    $cb = { Start-FLRemoveAppx -Ids $ids }.GetNewClosure()
    Show-FLModal -Title 'Rimuovi app' -Body 'Le app verranno rimosse per l''utente corrente. Potrai reinstallarle dallo Store.' -List $names -PrimaryText 'Rimuovi' -SecondaryText 'Annulla' -OnConfirm $cb
}

# ---------------------------------------------------------------------------
# Restore / sessions
# ---------------------------------------------------------------------------
function Set-FLSessions {
    param($Sessions)
    $list = @()
    foreach ($s in @($Sessions)) {
        $status = [string](Get-FLUiProp $s 'status' 'open')
        $label = 'APERTA'
        if ($status -eq 'applied') { $label = 'APPLICATA' }
        if ($status -eq 'partial') { $label = 'PARZIALE' }
        if ($status -eq 'restored') { $label = 'RIPRISTINATA' }
        $dateText = [string](Get-FLUiProp $s 'id' '')
        $started = [string](Get-FLUiProp $s 'started' '')
        if ($started) {
            try { $dateText = ([datetime]::Parse($started)).ToString('dd/MM/yyyy HH:mm') } catch { }
        }
        $s | Add-Member -NotePropertyName statusLabel -NotePropertyValue $label -Force
        $s | Add-Member -NotePropertyName dateText -NotePropertyValue $dateText -Force
        $s | Add-Member -NotePropertyName countText -NotePropertyValue ("{0} modifiche - {1} attive" -f [int](Get-FLUiProp $s 'ItemCount' 0), [int](Get-FLUiProp $s 'AppliedCount' 0)) -Force
        $list += $s
    }
    $script:Sessions = $list
    $script:Window.FindName('SessionList').ItemsSource = @($list)
    $script:Window.FindName('RestoreEmpty').Visibility = if ($list.Count -eq 0) { 'Visible' } else { 'Collapsed' }
    $active = @($list | Where-Object { [int](Get-FLUiProp $_ 'AppliedCount' 0) -gt 0 })
    Set-FLUiText -Name 'RestoreSubtitle' -Text ("{0} sessioni - {1} con modifiche attive" -f $list.Count, $active.Count)
    $script:Window.FindName('BtnRestoreAll').IsEnabled = ($active.Count -gt 0)
    Register-FLScreenshotDataReady -Page 'restore'
}

function Confirm-FLRestoreSession {
    param($Session)
    if ($null -eq $Session) { return }
    if ($script:Preview) { Show-FLDemoGuard; return }
    $id = [string](Get-FLUiProp $Session 'id' '')
    $name = [string](Get-FLUiProp $Session 'name' 'Sessione')
    $list = @(
        ("Data: {0}" -f [string](Get-FLUiProp $Session 'dateText' '')),
        ("Modifiche attive: {0}" -f [int](Get-FLUiProp $Session 'AppliedCount' 0))
    )
    $cb = { Start-FLRestoreSession -Id $id }.GetNewClosure()
    Show-FLModal -Title 'Ripristina sessione' -Body ("Verranno annullate le modifiche della sessione '{0}'." -f $name) -List $list -PrimaryText 'Ripristina' -SecondaryText 'Annulla' -OnConfirm $cb
}

function Confirm-FLRestoreAll {
    if ($script:Preview) { Show-FLDemoGuard; return }
    $active = @($script:Sessions | Where-Object { [int](Get-FLUiProp $_ 'AppliedCount' 0) -gt 0 })
    if ($active.Count -eq 0) { Show-FLToast -Text 'Nessuna modifica attiva da ripristinare.' -Kind warning; return }
    $list = @($active | ForEach-Object { ("- {0} ({1} attive)" -f [string](Get-FLUiProp $_ 'name' 'Sessione'), [int](Get-FLUiProp $_ 'AppliedCount' 0)) })
    Show-FLModal -Title 'Ripristina tutto' -Body 'Verranno annullate tutte le modifiche FrameLab ancora attive. Il piano energetico personalizzato verra rimosso.' -List $list -PrimaryText 'Ripristina tutto' -SecondaryText 'Annulla' -OnConfirm { Start-FLRestoreAll }
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
function Start-FLScan {
    if (-not $script:WorkerPS) { Start-FLWorker }
    Start-FLTask -Name 'scan' -Script $script:TaskScan -Loading $true -LoadingText 'Analisi hardware in corso...' `
        -OnComplete {
            param($data)
            $sys = Get-FLUiProp $data 'system' $null
            if ($null -eq $sys) {
                Show-FLToast -Text 'Analisi hardware senza risultati.' -Kind error
                return
            }
            $script:SystemProfile = $sys
            Update-FLDashboard
            Update-FLCleanupStorage
            Start-FLViews
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Analisi non riuscita: {0}" -f $msg) -Kind error
        }
}

function Update-FLCleanupStorage {
    if ($null -eq $script:SystemProfile -or $null -eq $script:Window) { return }
    $st = Get-FLUiProp $script:SystemProfile 'Storage' $null
    if ($null -eq $st) { return }
    Set-FLUiText -Name 'StorageFree' -Text (Format-FLBytes -Bytes ([double](Get-FLUiProp $st 'FreeBytes' 0)))
    Set-FLUiText -Name 'StorageDetail' -Text ("{0:N1}% libero su {1:N0} GB" -f [double](Get-FLUiProp $st 'FreePct' 0), [double](Get-FLUiProp $st 'SizeGB' 0))
    $script:Window.FindName('StorageBar').Value = [double](Get-FLUiProp $st 'FreePct' 0)
    Set-FLUiText -Name 'StoragePath' -Text ("Unita {0} - {1}" -f [string](Get-FLUiProp $st 'Drive' ''), [string](Get-FLUiProp $st 'Name' ''))
}

function Start-FLViews {
    Start-FLTask -Name 'views' -Script $script:TaskViews -Payload @{ system = $script:SystemProfile } `
        -OnComplete {
            param($data)
            $views = @(Get-FLUiProp $data 'views' @())
            Set-FLViews -Views $views
            if ($script:Screenshot) { Schedule-FLScreenshot }
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Lettura tweak non riuscita: {0}" -f $msg) -Kind error
        }
}

function Start-FLApplyProfile {
    param([string]$ProfileId, [bool]$RestorePoint)
    if ($script:Preview) { Show-FLDemoGuard; return }
    try { Set-FLSetting -Name 'AutoRestorePoint' -Value $RestorePoint } catch { }
    $payload = @{ profileId = $ProfileId; restorePoint = $RestorePoint; system = $script:SystemProfile }
    Start-FLTask -Name 'apply-profile' -Script $script:TaskApplyProfile -Payload $payload -Loading $true -LoadingText 'Applicando il profilo...' `
        -OnComplete {
            param($data)
            $r = Get-FLUiProp $data 'result' $null
            if ($null -eq $r) { Show-FLToast -Text 'Profilo senza risultati.' -Kind error; return }
            $applied = [int](Get-FLUiProp $r 'Applied' 0)
            $failed = [int](Get-FLUiProp $r 'Failed' 0)
            $partial = [int](Get-FLUiProp $r 'Partial' 0)
            $already = [int](Get-FLUiProp $r 'Already' 0)
            $msg = "Profilo applicato: $applied tweak, $already gia attivi"
            if ($failed -gt 0 -or $partial -gt 0) { $msg = $msg + ", $($failed + $partial) con errori" }
            Show-FLToast -Text $msg -Kind $(if ($failed -gt 0) { 'warning' } else { 'success' })
            $errs = @(Get-FLUiProp $r 'Results' @() | Where-Object { [string]$_.status -in @('failed','partial') } | ForEach-Object { ("{0}: {1}" -f $_.tweakId, $_.error) })
            if ($errs.Count -gt 0) {
                Show-FLModal -Title 'Alcune modifiche non sono state applicate' -Body 'Il resto del profilo e stato applicato. Controlla i dettagli e riprova i singoli tweak.' -List $errs -PrimaryText 'Chiudi' -SecondaryText '' -OnConfirm $null
            }
            Start-FLScan
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Profilo non applicato: {0}" -f $msg) -Kind error
        }
}

function Start-FLApplyTweaks {
    param([string[]]$Ids)
    if ($script:Preview) { Show-FLDemoGuard; return }
    $ids = @($Ids | Where-Object { $_ })
    if ($ids.Count -eq 0) { return }
    $payload = @{ ids = $ids; system = $script:SystemProfile }
    Start-FLTask -Name 'apply-tweaks' -Script $script:TaskApplyTweaks -Payload $payload -Loading $true -LoadingText ("Applicando {0} tweak..." -f $ids.Count) `
        -OnComplete {
            param($data)
            $results = @(Get-FLUiProp $data 'results' @())
            $applied = @($results | Where-Object { [string]$_.status -eq 'applied' }).Count
            $failed = @($results | Where-Object { [string]$_.status -eq 'failed' }).Count
            $partial = @($results | Where-Object { [string]$_.status -eq 'partial' }).Count
            $already = @($results | Where-Object { [string]$_.status -eq 'already' }).Count
            $msg = "Applicati: $applied"
            if ($already -gt 0) { $msg = $msg + ", $already gia attivi" }
            if ($failed -gt 0 -or $partial -gt 0) { $msg = $msg + ", $($failed + $partial) con errori" }
            Show-FLToast -Text $msg -Kind $(if ($failed -gt 0) { 'warning' } else { 'success' })
            $errs = @($results | Where-Object { [string]$_.status -in @('failed','partial') } | ForEach-Object { ("{0}: {1}" -f $_.id, $_.error) })
            if ($errs.Count -gt 0) {
                Show-FLModal -Title 'Alcuni tweak non sono stati applicati' -Body 'Le altre modifiche sono state registrate e restano reversibili.' -List $errs -PrimaryText 'Chiudi' -SecondaryText '' -OnConfirm $null
            }
            Start-FLScan
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Applicazione non riuscita: {0}" -f $msg) -Kind error
        }
}

function Start-FLRestoreTweaks {
    param([string[]]$Ids)
    if ($script:Preview) { Show-FLDemoGuard; return }
    $ids = @($Ids | Where-Object { $_ })
    if ($ids.Count -eq 0) { return }
    $payload = @{ ids = $ids }
    Start-FLTask -Name 'restore-tweaks' -Script $script:TaskRestoreTweaks -Payload $payload -Loading $true -LoadingText 'Ripristino in corso...' `
        -OnComplete {
            param($data)
            $results = @(Get-FLUiProp $data 'results' @())
            $restored = 0
            $failed = 0
            foreach ($r in $results) { $restored += [int](Get-FLUiProp $r 'restored' 0); $failed += [int](Get-FLUiProp $r 'failed' 0) }
            $msg = "Ripristinati: $restored"
            if ($failed -gt 0) { $msg = $msg + ", $failed errori" }
            Show-FLToast -Text $msg -Kind $(if ($failed -gt 0) { 'warning' } else { 'success' })
            Start-FLScan
            if ($script:CurrentPage -eq 'restore') { Start-FLSessionsScan }
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Ripristino non riuscito: {0}" -f $msg) -Kind error
        }
}

function Start-FLCleanupScan {
    Start-FLTask -Name 'cleanup-scan' -Script $script:TaskCleanupScan -Payload @{} -Loading $true -LoadingText 'Analisi file temporanei...' `
        -OnComplete {
            param($data)
            $cleanup = Get-FLUiProp $data 'cleanup' $null
            $appx = @(Get-FLUiProp $data 'appx' @())
            if ($null -ne $cleanup) { Set-FLCleanupData -Cleanup $cleanup -Appx $appx }
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Analisi pulizia non riuscita: {0}" -f $msg) -Kind error
        }
}

function Start-FLCleanupApply {
    param([string[]]$Ids)
    if ($script:Preview) { Show-FLDemoGuard; return }
    $ids = @($Ids | Where-Object { $_ })
    if ($ids.Count -eq 0) { return }
    Start-FLTask -Name 'cleanup-apply' -Script $script:TaskCleanupApply -Payload @{ ids = $ids } -Loading $true -LoadingText 'Pulizia in corso...' `
        -OnComplete {
            param($data)
            $r = Get-FLUiProp $data 'result' $null
            $total = '0 B'
            if ($null -ne $r) { $total = [string](Get-FLUiProp $r 'Total' '0 B') }
            Show-FLToast -Text ("Pulizia completata: {0} liberati" -f $total) -Kind success
            Update-FLCleanupStorageAfter
            Start-FLCleanupScan
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Pulizia non riuscita: {0}" -f $msg) -Kind error
        }
}

function Update-FLCleanupStorageAfter {
    try {
        if ($null -eq $script:SystemProfile) { return }
        $drive = [string](Get-FLUiProp (Get-FLUiProp $script:SystemProfile 'Storage' $null) 'Drive' 'C:')
        $name = $drive.TrimEnd(':')
        $d = Get-PSDrive -Name $name -ErrorAction Stop
        $free = [double]$d.Free
        $used = [double]$d.Used
        $total = $free + $used
        if ($total -le 0) { return }
        Set-FLUiText -Name 'StorageFree' -Text (Format-FLBytes -Bytes $free)
        Set-FLUiText -Name 'StorageDetail' -Text ("{0:N1}% libero su {1:N0} GB" -f (100 * $free / $total), ($total / 1GB))
        $script:Window.FindName('StorageBar').Value = (100 * $free / $total)
    } catch { }
}

function Start-FLRemoveAppx {
    param([string[]]$Ids)
    if ($script:Preview) { Show-FLDemoGuard; return }
    $ids = @($Ids | Where-Object { $_ })
    if ($ids.Count -eq 0) { return }
    Start-FLTask -Name 'appx-remove' -Script $script:TaskRemoveAppx -Payload @{ ids = $ids } -Loading $true -LoadingText 'Rimozione app...' `
        -OnComplete {
            param($data)
            $results = @(Get-FLUiProp $data 'results' @())
            $removed = @($results | Where-Object { [string]$_.Status -eq 'removed' }).Count
            $failed = @($results | Where-Object { [string]$_.Status -eq 'failed' }).Count
            Show-FLToast -Text ("App rimosse: $removed" + $(if ($failed -gt 0) { ", $failed errori" } else { '' })) -Kind $(if ($failed -gt 0) { 'warning' } else { 'success' })
            Start-FLCleanupScan
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Rimozione non riuscita: {0}" -f $msg) -Kind error
        }
}

function Start-FLSessionsScan {
    Start-FLTask -Name 'sessions' -Script $script:TaskSessions -Payload @{} `
        -OnComplete {
            param($data)
            Set-FLSessions -Sessions @(Get-FLUiProp $data 'sessions' @())
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Lettura sessioni non riuscita: {0}" -f $msg) -Kind error
        }
}

function Start-FLRestoreSession {
    param([string]$Id)
    if ($script:Preview) { Show-FLDemoGuard; return }
    Start-FLTask -Name 'restore-session' -Script $script:TaskRestoreSession -Payload @{ id = $Id } -Loading $true -LoadingText 'Ripristino sessione...' `
        -OnComplete {
            param($data)
            $r = Get-FLUiProp $data 'result' $null
            $restored = 0
            $failed = 0
            if ($null -ne $r) { $restored = [int](Get-FLUiProp $r 'Restored' 0); $failed = [int](Get-FLUiProp $r 'Failed' 0) }
            Show-FLToast -Text ("Ripristinati: $restored" + $(if ($failed -gt 0) { ", $failed errori" } else { '' })) -Kind $(if ($failed -gt 0) { 'warning' } else { 'success' })
            Start-FLScan
            Start-FLSessionsScan
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Ripristino non riuscito: {0}" -f $msg) -Kind error
        }
}

function Start-FLRestoreAll {
    if ($script:Preview) { Show-FLDemoGuard; return }
    Start-FLTask -Name 'restore-all' -Script $script:TaskRestoreAll -Payload @{} -Loading $true -LoadingText 'Ripristino completo...' `
        -OnComplete {
            param($data)
            $r = Get-FLUiProp $data 'result' $null
            $restored = 0
            $failed = 0
            if ($null -ne $r) { $restored = [int](Get-FLUiProp $r 'Restored' 0); $failed = [int](Get-FLUiProp $r 'Failed' 0) }
            Show-FLToast -Text ("Ripristino completato: $restored valori" + $(if ($failed -gt 0) { ", $failed errori" } else { '' })) -Kind $(if ($failed -gt 0) { 'warning' } else { 'success' })
            Start-FLScan
            Start-FLSessionsScan
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Ripristino non riuscito: {0}" -f $msg) -Kind error
        }
}

function Start-FLRestorePoint {
    Start-FLTask -Name 'restore-point' -Script $script:TaskRestorePoint -Payload @{} -Loading $true -LoadingText 'Creazione punto di ripristino...' `
        -OnComplete {
            param($data)
            $r = Get-FLUiProp $data 'result' $null
            $msg = 'Punto di ripristino creato.'
            $kind = 'success'
            if ($null -ne $r) {
                $msg = [string](Get-FLUiProp $r 'Message' $msg)
                if (-not [bool](Get-FLUiProp $r 'Created' $false)) { $kind = 'warning' }
            }
            Show-FLToast -Text $msg -Kind $kind
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Punto di ripristino non creato: {0}" -f $msg) -Kind error
        }
}

function Export-FLReportAction {
    if ($null -eq $script:SystemProfile) { Show-FLToast -Text 'Attendi la fine dell''analisi.' -Kind warning; return }
    Start-FLTask -Name 'report' -Script $script:TaskReport -Payload @{ system = $script:SystemProfile } -Loading $true -LoadingText 'Generazione report...' `
        -OnComplete {
            param($data)
            $path = [string](Get-FLUiProp $data 'path' '')
            if (-not $path) { Show-FLToast -Text 'Report non generato.' -Kind error; return }
            Show-FLToast -Text ("Report salvato: {0}" -f $path) -Kind success
            if (-not $script:Screenshot) {
                try { Start-Process -FilePath $path | Out-Null } catch { }
            }
        } `
        -OnError {
            param($msg)
            Show-FLToast -Text ("Report non riuscito: {0}" -f $msg) -Kind error
        }
}

# ---------------------------------------------------------------------------
# Screenshot
# ---------------------------------------------------------------------------
function Schedule-FLScreenshot {
    if (-not $script:Screenshot) { return }
    if ($script:CaptureScheduled) { return }
    $script:CaptureScheduled = $true
    if ($script:ScreenshotPage -in @('cleanup','restore')) {
        # Navigate first: these pages load their data asynchronously. The
        # capture fires from Set-FLCleanupData / Set-FLSessions when ready.
        $script:CapturePending = $true
        try {
            if ($script:ScreenshotPage -ne $script:CurrentPage) { Show-FLPage $script:ScreenshotPage }
        } catch { }
        $timer = New-Object System.Windows.Threading.DispatcherTimer
        $timer.Interval = [TimeSpan]::FromSeconds(20)
        $timer.Add_Tick({
            try { $script:CaptureTimer.Stop() } catch { }
            $script:CapturePending = $false
            Complete-FLScreenshot
        })
        $script:CaptureTimer = $timer
        $timer.Start()
        return
    }
    $delay = 1200
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds($delay)
    $timer.Add_Tick({
        try { $script:CaptureTimer.Stop() } catch { }
        try {
            if ($script:ScreenshotPage -ne $script:CurrentPage) { Show-FLPage $script:ScreenshotPage }
        } catch { }
        Complete-FLScreenshot
    })
    $script:CaptureTimer = $timer
    $timer.Start()
}

function Complete-FLScreenshot {
    Capture-FLScreenshot
    try { $script:Window.Close() } catch { }
}

function Register-FLScreenshotDataReady {
    param([string]$Page)
    if (-not $script:Screenshot) { return }
    if (-not $script:CapturePending) { return }
    if ($script:ScreenshotPage -ne $Page) { return }
    Write-FLLog -Level 'STEP' -Message ("UI: screenshot data ready ({0})" -f $Page)
    $script:CapturePending = $false
    try { $script:CaptureTimer.Stop() } catch { }
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(700)
    $timer.Add_Tick({
        try { $script:CaptureTimer.Stop() } catch { }
        Complete-FLScreenshot
    })
    $script:CaptureTimer = $timer
    $timer.Start()
}

function Capture-FLScreenshot {
    if ($null -eq $script:Window) { return }
    if (-not $script:ScreenshotPath) {
        $dir = Join-Path $script:AppRoot 'screenshots'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $script:ScreenshotPath = Join-Path $dir ("framelab-{0}.png" -f $script:ScreenshotPage)
    }
    $parent = Split-Path -Parent $script:ScreenshotPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    try {
        $script:Window.UpdateLayout()
        $width = [int][Math]::Ceiling($script:Window.ActualWidth)
        $height = [int][Math]::Ceiling($script:Window.ActualHeight)
        if ($width -le 0 -or $height -le 0) { return }
        $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($width, $height, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
        $rtb.Render($script:Window)
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
        $fs = [IO.File]::Create($script:ScreenshotPath)
        try { $enc.Save($fs) } finally { $fs.Close() }
        Write-FLLog -Level 'OK' -Message ("Screenshot salvato: {0}" -f $script:ScreenshotPath)
    } catch {
        Write-FLLog -Level 'ERR' -Message ("Screenshot fallito: {0}" -f $_.Exception.Message)
    }
}

# ---------------------------------------------------------------------------
# Mode / info
# ---------------------------------------------------------------------------
function Update-FLMode {
    if ($null -eq $script:Window) { return }
    $mode = 'ADMIN'
    $color = '#34D399'
    $badge = '#12261F'
    if ($script:Preview) { $mode = 'DEMO'; $color = '#FBBF24'; $badge = '#2A2012' }
    foreach ($name in @('SidebarModeText', 'HeaderModeText')) {
        $el = $script:Window.FindName($name)
        if ($null -ne $el) { $el.Text = $mode; $el.Foreground = Get-FLUiBrush $color }
    }
    foreach ($name in @('SidebarModeBadge', 'HeaderModeBadge')) {
        $el = $script:Window.FindName($name)
        if ($null -ne $el) { $el.Background = Get-FLUiBrush $badge }
    }
    $banner = $script:Window.FindName('DemoBanner')
    $banner.Visibility = if ($script:Preview) { 'Visible' } else { 'Collapsed' }
    $btn = $script:Window.FindName('BtnElevate')
    $btn.Visibility = if ($script:Preview -and -not $script:IsAdmin) { 'Visible' } else { 'Collapsed' }
    $title = $script:Window.FindName('DemoTitle')
    $text = $script:Window.FindName('DemoText')
    if ($script:IsAdmin) {
        $title.Text = 'Modalita DEMO attiva'
        $text.Text = 'Stai esplorando FrameLab senza applicare modifiche. Riavvia senza -Preview per la modalita reale.'
    } else {
        $title.Text = 'Modalita DEMO: sola lettura'
        $text.Text = 'Riavvia come amministratore per applicare i tweak. Nessuna modifica viene scritta senza conferma.'
    }
}

function Update-FLInfo {
    if ($null -eq $script:Window) { return }
    $brand = $script:Brand
    Set-FLUiText -Name 'InfoProduct' -Text ([string](Get-FLUiProp $brand 'product' 'FrameLab Pro'))
    Set-FLUiText -Name 'InfoTagline' -Text ([string](Get-FLUiProp $brand 'tagline' 'Precision tuning for competitive gaming'))
    $mode = 'DEMO'
    if (-not $script:Preview) { $mode = 'ADMIN' }
    Set-FLUiText -Name 'InfoVersion' -Text ("Versione {0} - {1}" -f [string](Get-FLUiProp $brand 'version' '2.0.0'), $mode)
    Set-FLUiText -Name 'SidebarVersion' -Text ("{0} {1}" -f [string](Get-FLUiProp $brand 'name' 'FrameLab'), [string](Get-FLUiProp $brand 'version' '2.0.0'))
    $paths = Get-FLPaths
    Set-FLUiText -Name 'InfoPaths' -Text ("Dati: {0}`nLog: {1}`nBackup: {2}" -f $paths.Base, $paths.Logs, $paths.Backups)
}

function Update-FLClock {
    if ($null -eq $script:Window) { return }
    Set-FLUiText -Name 'HeaderClock' -Text ((Get-Date).ToString('HH:mm'))
}

# ---------------------------------------------------------------------------
# Event wiring
# ---------------------------------------------------------------------------
function Initialize-FLEvents {
    $w = $script:Window
    $w.FindName('BtnClose').Add_Click({ $script:Window.Close() })
    $w.FindName('BtnMin').Add_Click({ $script:Window.WindowState = 'Minimized' })
    $w.FindName('BtnMax').Add_Click({
        if ($script:Window.WindowState -eq 'Maximized') { $script:Window.WindowState = 'Normal' }
        else { $script:Window.WindowState = 'Maximized' }
    })
    $w.FindName('TitleDrag').Add_MouseLeftButtonDown({ try { $script:Window.DragMove() } catch { } })
    $w.Add_StateChanged({
        $btn = $script:Window.FindName('BtnMax')
        if ($script:Window.WindowState -eq 'Maximized') { $btn.Content = [string][char]0xE923 }
        else { $btn.Content = [string][char]0xE922 }
    })
    $w.Add_Closing({
        try { Stop-FLWorker } catch { }
        try { Close-FLSingleInstance } catch { }
    })

    $navs = @{
        NavDashboard = 'dashboard'
        NavOptimize  = 'optimize'
        NavTweaks    = 'tweaks'
        NavCleanup   = 'cleanup'
        NavRestore   = 'restore'
        NavInfo      = 'info'
    }
    foreach ($name in $navs.Keys) {
        $id = $navs[$name]
        $nav = $w.FindName($name)
        $nav.Add_Click({ Show-FLPage $id }.GetNewClosure())
    }

    $w.FindName('BtnScan').Add_Click({ Start-FLScan })
    $w.FindName('BtnReport').Add_Click({ Export-FLReportAction })
    $w.FindName('BtnReportHero').Add_Click({ Export-FLReportAction })
    $w.FindName('BtnSidebarReport').Add_Click({ Export-FLReportAction })
    $w.FindName('BtnInfoReport').Add_Click({ Export-FLReportAction })
    $w.FindName('BtnOptimizeHero').Add_Click({ Show-FLPage 'optimize' })
    $w.FindName('BtnElevate').Add_Click({ Request-FLElevation })
    $w.FindName('BtnApplyProfile').Add_Click({ Confirm-FLApplyProfile })
    $w.FindName('BtnApplySelected').Add_Click({ Confirm-FLApplySelected })
    $w.FindName('BtnRestoreSelected').Add_Click({ Confirm-FLRestoreSelected })
    $w.FindName('BtnCleanup').Add_Click({ Confirm-FLCleanup })
    $w.FindName('BtnRemoveAppx').Add_Click({ Confirm-FLRemoveAppx })
    $w.FindName('BtnRefreshCleanup').Add_Click({ Start-FLCleanupScan })
    $w.FindName('BtnRestorePoint').Add_Click({ Start-FLRestorePoint })
    $w.FindName('BtnRestoreAll').Add_Click({ Confirm-FLRestoreAll })
    $w.FindName('BtnOpenData').Add_Click({
        try { Start-Process -FilePath (Get-FLPaths).Base | Out-Null } catch { }
    })
    $w.FindName('BtnWebsite').Add_Click({
        $url = [string](Get-FLUiProp $script:Brand 'website' 'https://framelab.pro')
        try { Start-Process -FilePath $url | Out-Null } catch { }
    })

    $chkRp = $w.FindName('ChkRestorePoint')
    $chkRp.IsChecked = [bool](Get-FLSetting 'AutoRestorePoint')
    $chkRp.Add_Checked({ try { Set-FLSetting -Name 'AutoRestorePoint' -Value $true } catch { } })
    $chkRp.Add_Unchecked({ try { Set-FLSetting -Name 'AutoRestorePoint' -Value $false } catch { } })
    if ($script:Preview) { $chkRp.IsEnabled = $false }

    $search = $w.FindName('TweakSearch')
    $search.Add_TextChanged({
        $script:SearchText = [string]$script:Window.FindName('TweakSearch').Text
        $hint = $script:Window.FindName('TweakSearchHint')
        if ($script:SearchText.Length -gt 0) { $hint.Visibility = 'Collapsed' } else { $hint.Visibility = 'Visible' }
        if ($script:CurrentPage -eq 'tweaks') { Update-FLTweakList }
    })

    $chkAll = $w.FindName('ChkSelectAll')
    $chkAll.Add_Checked({
        if ($script:SuppressSelectAll) { return }
        foreach ($v in @($script:FilteredTweaks)) { $v.Selected = $true }
        Update-FLTweakList
    })
    $chkAll.Add_Unchecked({
        if ($script:SuppressSelectAll) { return }
        foreach ($v in @($script:FilteredTweaks)) { $v.Selected = $false }
        Update-FLTweakList
    })

    $tweakList = $w.FindName('TweakList')
    $tweakList.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $cb = $e.Source
        if (-not ($cb -is [System.Windows.Controls.CheckBox])) { return }
        $v = $cb.Tag
        if ($null -ne $v) { $v.Selected = $true }
        Update-FLSelectAllState
    })
    $tweakList.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $cb = $e.Source
        if (-not ($cb -is [System.Windows.Controls.CheckBox])) { return }
        $v = $cb.Tag
        if ($null -ne $v) { $v.Selected = $false }
        Update-FLSelectAllState
    })
    $tweakList.AddHandler([System.Windows.Controls.Button]::ClickEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $btn = $e.Source
        if (-not ($btn -is [System.Windows.Controls.Button])) { return }
        $v = $btn.Tag
        if ($null -eq $v) { return }
        switch ([string]$btn.Content) {
            'Applica'   { Show-FLTweakConfirm -View $v }
            'Ripristina' { Show-FLTweakConfirm -View $v -Restore }
            'Perche'    { Show-FLWhy -View $v }
        }
    })

    $profileList = $w.FindName('ProfileList')
    $profileList.AddHandler([System.Windows.Controls.Button]::ClickEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $btn = $e.Source
        if (-not ($btn -is [System.Windows.Controls.Button])) { return }
        if ([string]$btn.Content -ne 'Seleziona') { return }
        $p = $btn.Tag
        if ($null -ne $p) {
            $script:SelectedProfileId = [string]$p.id
            Update-FLProfilePage
        }
    })

    $recList = $w.FindName('RecList')
    $recList.AddHandler([System.Windows.Controls.Button]::ClickEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $btn = $e.Source
        if (-not ($btn -is [System.Windows.Controls.Button])) { return }
        if ([string]$btn.Content -ne 'Vai') { return }
        Open-FLRecommendation -Action $btn.Tag
    })

    $cleanupList = $w.FindName('CleanupList')
    $cleanupList.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $cb = $e.Source
        if (-not ($cb -is [System.Windows.Controls.CheckBox])) { return }
        if ($null -ne $cb.Tag) { $cb.Tag.Selected = $true }
        Update-FLCleanupButtons
    })
    $cleanupList.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $cb = $e.Source
        if (-not ($cb -is [System.Windows.Controls.CheckBox])) { return }
        if ($null -ne $cb.Tag) { $cb.Tag.Selected = $false }
        Update-FLCleanupButtons
    })

    $appxList = $w.FindName('AppxList')
    $appxList.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $cb = $e.Source
        if (-not ($cb -is [System.Windows.Controls.CheckBox])) { return }
        if ($null -ne $cb.Tag) { $cb.Tag.Selected = $true }
        Update-FLCleanupButtons
    })
    $appxList.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $cb = $e.Source
        if (-not ($cb -is [System.Windows.Controls.CheckBox])) { return }
        if ($null -ne $cb.Tag) { $cb.Tag.Selected = $false }
        Update-FLCleanupButtons
    })

    $sessionList = $w.FindName('SessionList')
    $sessionList.AddHandler([System.Windows.Controls.Button]::ClickEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $btn = $e.Source
        if (-not ($btn -is [System.Windows.Controls.Button])) { return }
        $s = $btn.Tag
        if ($null -eq $s) { return }
        switch ([string]$btn.Content) {
            'Ripristina' { Confirm-FLRestoreSession -Session $s }
            'Cartella' {
                $dir = [string](Get-FLUiProp $s 'Dir' '')
                if ($dir) { try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $dir) | Out-Null } catch { } }
            }
        }
    })

    $w.FindName('BtnModalPrimary').Add_Click({
        $cb = $script:ModalCallback
        Hide-FLModal
        if ($cb) { & $cb }
    })
    $w.FindName('BtnModalSecondary').Add_Click({ Hide-FLModal })

    $script:ToastTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ToastTimer.Interval = [TimeSpan]::FromSeconds(4)
    $script:ToastTimer.Add_Tick({
        $script:ToastTimer.Stop()
        $script:Window.FindName('ToastPanel').Visibility = 'Collapsed'
    })

    $script:ClockTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ClockTimer.Interval = [TimeSpan]::FromSeconds(1)
    $script:ClockTimer.Add_Tick({ Update-FLClock })
    $script:ClockTimer.Start()
}

function Confirm-FLApplySelected {
    if ($script:Preview) { Show-FLDemoGuard; return }
    $sel = @($script:FilteredTweaks | Where-Object { $_.Selected -and $_.Available -and $_.Status -ne 'applied' })
    if ($sel.Count -eq 0) { Show-FLToast -Text 'Nessun tweak selezionato da applicare.' -Kind warning; return }
    $ids = @($sel | ForEach-Object { [string]$_.Id })
    $names = @($sel | Select-Object -First 8 | ForEach-Object { ("- {0}" -f $_.Name) })
    if ($sel.Count -gt 8) { $names += ("... e altri {0}" -f ($sel.Count - 8)) }
    $cb = { Start-FLApplyTweaks -Ids $ids }.GetNewClosure()
    Show-FLModal -Title 'Applica tweak selezionati' -Body ("Verranno applicati {0} tweak. Ogni modifica avra backup e sara reversibile." -f $sel.Count) -List $names -PrimaryText 'Applica' -SecondaryText 'Annulla' -OnConfirm $cb
}

function Confirm-FLRestoreSelected {
    if ($script:Preview) { Show-FLDemoGuard; return }
    $sel = @($script:FilteredTweaks | Where-Object { $_.Selected -and $_.Status -in @('applied','partial') })
    if ($sel.Count -eq 0) { Show-FLToast -Text 'Nessun tweak selezionato da ripristinare.' -Kind warning; return }
    $ids = @($sel | ForEach-Object { [string]$_.Id })
    $names = @($sel | Select-Object -First 8 | ForEach-Object { ("- {0}" -f $_.Name) })
    if ($sel.Count -gt 8) { $names += ("... e altri {0}" -f ($sel.Count - 8)) }
    $cb = { Start-FLRestoreTweaks -Ids $ids }.GetNewClosure()
    Show-FLModal -Title 'Ripristina tweak selezionati' -Body ("Verranno ripristinati {0} tweak." -f $sel.Count) -List $names -PrimaryText 'Ripristina' -SecondaryText 'Annulla' -OnConfirm $cb
}

function Initialize-FLChips {
    $cat = Get-FLCatalog
    $catPanel = $script:Window.FindName('CategoryChips')
    $catPanel.Children.Clear()
    $all = New-Object System.Windows.Controls.RadioButton
    $all.Content = 'Tutte'
    $all.Tag = 'ALL'
    $all.GroupName = 'Cat'
    $all.Style = $script:Window.FindResource('FL.Chip')
    $all.IsChecked = $true
    $all.Add_Checked({ $script:CategoryFilter = 'ALL'; Update-FLTweakList })
    [void]$catPanel.Children.Add($all)
    foreach ($c in @($cat.categories)) {
        $rb = New-Object System.Windows.Controls.RadioButton
        $rb.Content = [string]$c.name
        $rb.Tag = [string]$c.id
        $rb.GroupName = 'Cat'
        $rb.Style = $script:Window.FindResource('FL.Chip')
        $tag = [string]$c.id
        $rb.Add_Checked({ $script:CategoryFilter = $tag; Update-FLTweakList }.GetNewClosure())
        [void]$catPanel.Children.Add($rb)
    }
    $statusPanel = $script:Window.FindName('StatusChips')
    $statusPanel.Children.Clear()
    $statuses = @(
        @('Tutti', 'all'),
        @('Consigliati', 'recommended'),
        @('Da applicare', 'todo'),
        @('Attivi', 'applied'),
        @('Non disponibili', 'unavailable')
    )
    $first = $true
    foreach ($s in $statuses) {
        $rb = New-Object System.Windows.Controls.RadioButton
        $rb.Content = [string]$s[0]
        $rb.Tag = [string]$s[1]
        $rb.GroupName = 'Status'
        $rb.Style = $script:Window.FindResource('FL.Chip')
        if ($first) { $rb.IsChecked = $true; $first = $false }
        $key = [string]$s[1]
        $rb.Add_Checked({ $script:StatusFilter = $key; Update-FLTweakList }.GetNewClosure())
        [void]$statusPanel.Children.Add($rb)
    }
}

# ---------------------------------------------------------------------------
# Entry
# ---------------------------------------------------------------------------
function Start-FLApp {
    param(
        [bool]$Preview = $true,
        [switch]$Screenshot,
        [string]$Page = 'dashboard',
        [string]$ScreenshotPath = ''
    )
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    Write-FLLog -Level 'STEP' -Message 'UI: avvio Start-FLApp'
    $script:Preview = [bool]$Preview
    $script:Screenshot = [bool]$Screenshot
    $script:ScreenshotPath = $ScreenshotPath
    $script:ScreenshotPage = $Page
    $script:IsAdmin = Test-FLAdmin
    $script:Brand = Get-FLBrand
    $script:App = [System.Windows.Application]::Current
    if ($null -eq $script:App) { $script:App = New-Object System.Windows.Application }
    $script:App.ShutdownMode = 'OnMainWindowClose'
    $themePath = Join-Path $script:UiRoot 'Theme.xaml'
    $windowPath = Join-Path $script:UiRoot 'MainWindow.xaml'
    Write-FLLog -Level 'STEP' -Message 'UI: caricamento tema'
    $theme = [System.Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText($themePath, [Text.Encoding]::UTF8))
    $script:App.Resources.MergedDictionaries.Add($theme)
    Write-FLLog -Level 'STEP' -Message 'UI: caricamento finestra'
    $window = [System.Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText($windowPath, [Text.Encoding]::UTF8))
    # Keep the window fully usable on 1366x768 laptops and scaled displays.
    $work = [System.Windows.SystemParameters]::WorkArea
    $maxW = [Math]::Max(1024, $work.Width - 32)
    $maxH = [Math]::Max(640, $work.Height - 32)
    if ($window.Width -gt $maxW) { $window.Width = $maxW }
    if ($window.Height -gt $maxH) { $window.Height = $maxH }
    $script:Window = $window
    $script:App.MainWindow = $window
    $iconPath = Join-Path $script:AppRoot 'assets\FrameLab.ico'
    if (Test-Path -LiteralPath $iconPath) {
        try { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]$iconPath) } catch { }
    }
    Write-FLLog -Level 'STEP' -Message 'UI: profili'
    Initialize-FLProfiles
    Write-FLLog -Level 'STEP' -Message 'UI: eventi'
    Initialize-FLEvents
    Write-FLLog -Level 'STEP' -Message 'UI: chip'
    Initialize-FLChips
    Update-FLMode
    Update-FLInfo
    Update-FLClock
    Write-FLLog -Level 'STEP' -Message 'UI: pagina iniziale'
    Show-FLPage 'dashboard'
    $window.Add_Loaded({
        try {
            Write-FLLog -Level 'STEP' -Message 'UI: window loaded'
            Show-FLLoading -Text 'Preparazione del motore...'
            Start-FLWorker
            Write-FLLog -Level 'STEP' -Message 'UI: worker avviato'
            Start-FLScan
            Write-FLLog -Level 'STEP' -Message 'UI: scansione avviata'
        } catch {
            try { Write-FLLog -Level 'ERR' -Message ("Avvio: {0}" -f $_.Exception.Message) } catch { }
            Hide-FLLoading
            Show-FLToast -Text ("Avvio non riuscito: {0}" -f $_.Exception.Message) -Kind error
        }
    })
    if ($script:Screenshot) {
        $t = New-Object System.Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromSeconds(20)
        $t.Add_Tick({
            try { $script:ScreenshotTimeout.Stop() } catch { }
            Write-FLLog -Level 'STEP' -Message 'UI: screenshot timeout'
            Capture-FLScreenshot
            try { $script:Window.Close() } catch { }
        })
        $script:ScreenshotTimeout = $t
        $t.Start()
    }
    Write-FLLog -Level 'STEP' -Message 'UI: ingresso nel loop WPF'
    $script:App.Run($window) | Out-Null
    Write-FLLog -Level 'STEP' -Message 'UI: loop terminato'
    Stop-FLWorker
}

Export-ModuleMember -Function @(
    'Start-FLApp', 'Show-FLPage', 'Update-FLDashboard', 'Update-FLTweakList',
    'Show-FLToast', 'Show-FLLoading', 'Hide-FLLoading'
)

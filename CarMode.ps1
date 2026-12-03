<#
  Car Mode
  ---------
  One toggle that cuts this laptop's power draw - but only while it is charging.

  ON  makes a "Car Mode" copy of your current power plan and caps only the
  plugged-in side of it:
    * maximum processor state  40%   (about 60% less clock than full speed)
    * performance boost        off   (no 4+ GHz spikes)
    * minimum processor state   5%
    * PCIe link power saving   maximum
    * Wi-Fi power saving       maximum
    * screen brightness        capped at 40% (never raised)

  The battery side of the plan is copied unchanged, so on battery the machine
  behaves exactly like your normal plan - Windows swaps the cap in and out by
  itself when you plug or unplug. A small hidden watcher dims the screen when
  the charger goes in and puts it back when it comes out.

  OFF switches back to your original plan, deletes the copy, restores the
  screen and stops the watcher.

  Never survives a reboot: a Startup shortcut runs "-Mode Off" at every logon,
  so each boot starts in normal mode. Your real power plan is never modified.

  Stale state is self-healing: if a run is interrupted, or the Car Mode plan is
  deleted by hand, the next toggle/Off cleans up instead of stacking plans.

  Usage:
    powershell -File CarMode.ps1                 # toggle on/off
    powershell -File CarMode.ps1 -Mode On | Off | Status
    powershell -File CarMode.ps1 -Mode Install    # (re)create the shortcuts
    ... -Percent 30 -Brightness 20                # stronger cap
#>
[CmdletBinding()]
param(
    [ValidateSet('Toggle', 'On', 'Off', 'Status', 'Install', 'Watch')]
    [string]$Mode = 'Toggle',

    # Maximum processor state while charging (40 = 40% of base clock).
    [ValidateRange(10, 100)]
    [int]$Percent = 40,

    # Screen brightness cap while charging.
    [ValidateRange(0, 100)]
    [int]$Brightness = 40,

    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

$PowerCfg  = Join-Path $env:SystemRoot 'System32\powercfg.exe'
$PsExe     = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$StateFile = Join-Path $PSScriptRoot 'state.json'
$AppName   = 'Car Mode'

# Processor power management
$SUB_PROC   = '54533251-82be-4824-96c1-47b60b740d00'
$PROC_MAX   = 'bc5038f7-23e0-4960-96da-33abaf5935ec'
$PROC_MIN   = '893dee8e-2bef-41e0-89c6-b55d0929964c'
$PERF_BOOST = 'be337238-0d82-4146-a960-4f3749d470c7'

# PCI Express link state power management
$SUB_PCIE   = '501a4d13-42af-4429-9fd1-a8218c268e20'
$PCIE_ASPM  = 'ee12f906-d277-404b-b6da-e5fa1a576df5'

# Wireless adapter power saving mode
$SUB_WIFI   = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'
$WIFI_PS    = '12bbebe6-58d6-4636-95bb-3217ef867c1a'

# The built-in Balanced plan, used only as a last-resort landing spot.
$BALANCED   = '381b4222-f694-41f0-9685-ff5bb260df2e'

function Invoke-PowerCfg {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $output = & $PowerCfg @Arguments 2>&1
    [pscustomobject]@{
        Output   = ($output | Out-String)
        ExitCode = $LASTEXITCODE
    }
}

function Get-PowerIndex {
    <# @{ AC = n; DC = n } for a setting on a scheme, or $null if unsupported. #>
    param([string]$Scheme, [string]$SubGroup, [string]$Setting)

    $r = Invoke-PowerCfg '/query' $Scheme $SubGroup $Setting
    if ($r.ExitCode -ne 0) { return $null }

    $ac = [regex]::Match($r.Output, 'Current AC Power Setting Index:\s*0x([0-9A-Fa-f]+)')
    $dc = [regex]::Match($r.Output, 'Current DC Power Setting Index:\s*0x([0-9A-Fa-f]+)')
    if (-not $ac.Success -or -not $dc.Success) { return $null }

    @{
        AC = [Convert]::ToInt32($ac.Groups[1].Value, 16)
        DC = [Convert]::ToInt32($dc.Groups[1].Value, 16)
    }
}

function Set-PowerAcIndex {
    <# Caps the plugged-in side only, then verifies it stuck. Battery side untouched. #>
    param(
        [string]$Scheme, [string]$SubGroup, [string]$Setting,
        [int]$Value, [string]$Label, [System.Collections.ArrayList]$Applied
    )

    $null = Invoke-PowerCfg '/setacvalueindex' $Scheme $SubGroup $Setting "$Value"

    $now = Get-PowerIndex $Scheme $SubGroup $Setting
    if ($now -and $now.AC -eq $Value) {
        if ($null -ne $Applied) { $null = $Applied.Add($Label) }
        return $true
    }
    return $false
}

function Get-Schemes {
    <# Every power plan as { Guid, Name, Active }. #>
    $r = Invoke-PowerCfg '/L'
    foreach ($line in ($r.Output -split "`r?`n")) {
        $m = [regex]::Match($line, '([0-9a-fA-F-]{36})\s+\((.*?)\)\s*(\*)?\s*$')
        if ($m.Success) {
            [pscustomobject]@{
                Guid   = $m.Groups[1].Value
                Name   = $m.Groups[2].Value
                Active = [bool]$m.Groups[3].Value
            }
        }
    }
}

function Get-ActiveScheme {
    Get-Schemes | Where-Object { $_.Active } | Select-Object -First 1
}

function Test-OnAcPower {
    try {
        if (-not $script:powerStatusReady) {
            Add-Type -AssemblyName System.Windows.Forms
            $script:powerStatusReady = $true
        }
        return ([System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -eq 'Online')
    } catch {
        return $null
    }
}

function Get-Brightness {
    try {
        $m = Get-WmiObject -Namespace 'root/wmi' -Class WmiMonitorBrightness -ErrorAction Stop |
             Select-Object -First 1
        if ($m) { return [int]$m.CurrentBrightness }
    } catch { }
    return $null
}

function Set-Brightness {
    param([int]$Value)
    try {
        $methods = Get-WmiObject -Namespace 'root/wmi' -Class WmiMonitorBrightnessMethods -ErrorAction Stop
        $ok = $false
        foreach ($m in @($methods)) {
            $m.WmiSetBrightness([uint32]1, [byte]$Value) | Out-Null
            $ok = $true
        }
        return $ok
    } catch {
        return $false
    }
}

function Show-Toast {
    param([string]$Title, [string]$Text)
    if ($Quiet) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $n = New-Object System.Windows.Forms.NotifyIcon
        $n.Icon = [System.Drawing.SystemIcons]::Information
        $n.Visible = $true
        $n.ShowBalloonTip(5000, $Title, $Text, [System.Windows.Forms.ToolTipIcon]::Info)
        Start-Sleep -Milliseconds 1500
        $n.Visible = $false
        $n.Dispose()
    } catch { }
}

function Get-WatcherPid {
    if (-not (Test-Path $StateFile)) { return $null }
    try {
        $state = Get-Content $StateFile -Raw | ConvertFrom-Json
        if ($state.watcherPid) { return [int]$state.watcherPid }
    } catch { }
    return $null
}

function Test-IsOurWatcher {
    <# Guards against killing an unrelated process that reused the PID. #>
    param([int]$ProcessId)
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction SilentlyContinue
    return [bool]($p -and $p.CommandLine -like '*CarMode.ps1*' -and $p.CommandLine -like '*-Mode Watch*')
}

function Start-Watcher {
    $existing = Get-WatcherPid
    if ($existing -and (Test-IsOurWatcher $existing)) { return }

    $proc = Start-Process -FilePath $PsExe -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', "`"$PSCommandPath`"", '-Mode', 'Watch', '-Brightness', "$Brightness"
    )

    $state = Get-Content $StateFile -Raw | ConvertFrom-Json
    $state | Add-Member -NotePropertyName watcherPid -NotePropertyValue $proc.Id -Force
    $state | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
}

function Stop-Watcher {
    $existing = Get-WatcherPid
    if ($existing -and (Test-IsOurWatcher $existing)) {
        Stop-Process -Id $existing -Force -ErrorAction SilentlyContinue
    }
}

function Enable-CarMode {
    # Self-heal first: an interrupted run can leave a state file without a plan,
    # or a plan without a state file. Either way, clean it before starting.
    if (Test-Path $StateFile) {
        $state = Get-Content $StateFile -Raw | ConvertFrom-Json
        if (Get-Schemes | Where-Object { $_.Guid -eq $state.carGuid }) {
            Write-Host "$AppName is already on. Use -Mode Off to restore." -ForegroundColor DarkGray
            return
        }
        Write-Host 'Cleaning up stale state from a previous run...' -ForegroundColor DarkGray
        Disable-CarMode
    } elseif ((Get-ActiveScheme).Name -eq $AppName) {
        Write-Host 'Cleaning up a leftover Car Mode plan...' -ForegroundColor DarkGray
        Disable-CarMode
    }

    $base = Get-ActiveScheme
    if (-not $base) { throw 'Could not read the active power plan.' }

    $carGuid = [guid]::NewGuid().ToString()
    $dup = Invoke-PowerCfg '/duplicatescheme' $base.Guid $carGuid
    if ($dup.ExitCode -ne 0) { throw "Could not create the $AppName power plan: $($dup.Output.Trim())" }

    $applied = New-Object System.Collections.ArrayList
    try {
        # The copy already holds the battery-side values; only AC is capped.
        $null = Invoke-PowerCfg '/changename' $carGuid $AppName 'Capped CPU and display while charging'
        $null = Set-PowerAcIndex $carGuid $SUB_PROC $PROC_MAX $Percent "CPU capped at $Percent%" $applied
        $null = Set-PowerAcIndex $carGuid $SUB_PROC $PROC_MIN 5 'CPU idles at 5%' $applied

        # Boost mode does not exist on every machine; only touch it if present.
        if (Get-PowerIndex $carGuid $SUB_PROC $PERF_BOOST) {
            $null = Set-PowerAcIndex $carGuid $SUB_PROC $PERF_BOOST 0 'CPU boost off' $applied
        }

        $null = Set-PowerAcIndex $carGuid $SUB_PCIE $PCIE_ASPM 2 'PCIe power saving' $applied
        $null = Set-PowerAcIndex $carGuid $SUB_WIFI $WIFI_PS 3 'Wi-Fi power saving' $applied

        $null = Invoke-PowerCfg '/setactive' $carGuid
        if ((Get-ActiveScheme).Guid -ne $carGuid) { throw 'Windows did not switch to the Car Mode plan.' }
    } catch {
        # Never leave a half-built plan behind.
        $null = Invoke-PowerCfg '/delete' $carGuid
        throw
    }

    $onAc = Test-OnAcPower
    $was  = Get-Brightness
    if ($onAc -and $null -ne $was -and $was -gt $Brightness) {
        if (Set-Brightness $Brightness) { $null = $applied.Add("screen at $Brightness%") }
    }

    [ordered]@{
        enabledAt  = (Get-Date).ToString('s')
        baseGuid   = $base.Guid
        baseName   = $base.Name
        carGuid    = $carGuid
        brightness = $was
    } | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8

    Start-Watcher

    $summary = if ($applied.Count) { $applied -join ', ' } else { 'plan switched' }
    Write-Host "$AppName ON  ->  $summary" -ForegroundColor Green
    if ($onAc) {
        Write-Host 'Active now (charging). Unplug and it steps aside automatically.' -ForegroundColor DarkGray
    } else {
        Write-Host 'Waiting for the charger - the cap starts the moment you plug in.' -ForegroundColor DarkGray
    }
    Show-Toast "$AppName ON" $(if ($onAc) { $summary } else { 'Plugged in? Cap starts when charging.' })
}

function Disable-CarMode {
    $state = if (Test-Path $StateFile) { Get-Content $StateFile -Raw | ConvertFrom-Json } else { $null }
    $schemes  = @(Get-Schemes)
    $carPlans = @($schemes | Where-Object { $_.Name -eq $AppName })

    if (-not $state -and $carPlans.Count -eq 0) {
        Write-Host "$AppName is already off." -ForegroundColor DarkGray
        return
    }

    # Stop the watcher before touching the screen, so it cannot re-dim it later.
    Stop-Watcher

    # Land on the plan we came from, else Balanced, else anything that isn't ours.
    $target = $null
    if ($state -and ($schemes | Where-Object { $_.Guid -eq $state.baseGuid })) {
        $target = $state.baseGuid
    } elseif ($schemes | Where-Object { $_.Guid -eq $BALANCED }) {
        $target = $BALANCED
    } else {
        $other = $schemes | Where-Object { $_.Name -ne $AppName } | Select-Object -First 1
        if ($other) { $target = $other.Guid }
    }

    if (-not $target -or (Invoke-PowerCfg '/setactive' $target).ExitCode -ne 0) {
        Write-Host 'Could not switch back to a normal power plan - leaving the Car Mode plan in place.' -ForegroundColor Red
        Show-Toast $AppName 'Could not switch back - check Power settings.'
        return
    }

    if ($state -and $null -ne $state.brightness) { $null = Set-Brightness ([int]$state.brightness) }

    # Only now that we are safely off the capped plan is it safe to remove it.
    foreach ($plan in $carPlans) { $null = Invoke-PowerCfg '/delete' $plan.Guid }
    if (Test-Path $StateFile) { Remove-Item $StateFile -Force }

    $where = if ($state -and $state.baseName) { $state.baseName } else {
        ($schemes | Where-Object { $_.Guid -eq $target } | Select-Object -First 1).Name
    }
    Write-Host "$AppName OFF  ->  back on '$where', screen restored" -ForegroundColor Yellow
    Show-Toast "$AppName OFF" "Back on $where"
}

function Show-Status {
    $on       = Test-Path $StateFile
    $state    = if ($on) { Get-Content $StateFile -Raw | ConvertFrom-Json } else { $null }
    $schemes  = @(Get-Schemes)
    $active   = $schemes | Where-Object { $_.Active } | Select-Object -First 1
    $carPlans = @($schemes | Where-Object { $_.Name -eq $AppName })
    $stale    = $on -and -not ($schemes | Where-Object { $_.Guid -eq $state.carGuid })
    $maxIdx   = Get-PowerIndex 'SCHEME_CURRENT' $SUB_PROC $PROC_MAX
    $minIdx   = Get-PowerIndex 'SCHEME_CURRENT' $SUB_PROC $PROC_MIN
    $bright   = Get-Brightness
    $onAc     = Test-OnAcPower
    $watcherPid = Get-WatcherPid
    $alive    = [bool]($watcherPid -and (Test-IsOurWatcher $watcherPid))

    Write-Host ''
    Write-Host ("  {0}      : {1}" -f $AppName, $(if ($on) { 'ON' } else { 'OFF' })) `
        -ForegroundColor $(if ($on) { 'Green' } else { 'DarkGray' })
    if ($active) { Write-Host ("  Power plan    : {0}" -f $active.Name) }
    if ($maxIdx) { Write-Host ("  CPU max state : AC {0}% / battery {1}%" -f $maxIdx.AC, $maxIdx.DC) }
    if ($minIdx) { Write-Host ("  CPU idle floor: AC {0}% / battery {1}%" -f $minIdx.AC, $minIdx.DC) }
    if ($null -ne $bright) { Write-Host ("  Screen        : {0}%" -f $bright) }
    try {
        $p = [System.Windows.Forms.SystemInformation]::PowerStatus
        $src = if ($p.PowerLineStatus -eq 'Online') { 'charging / plugged in' } else { 'on battery' }
        Write-Host ("  Power source  : {0}, {1}% charge" -f $src, [math]::Round($p.BatteryLifePercent * 100))
    } catch { }
    if ($on) {
        Write-Host ("  Cap active    : {0}" -f $(if ($onAc) { 'yes (charging)' } else { 'no (on battery - normal power)' }))
        Write-Host ("  Background    : {0}" -f $(if ($alive) { 'watching power source' } else { 'watcher not running' }))
        Write-Host ("  Since         : {0}" -f $state.enabledAt)
    }
    if ($stale) {
        Write-Host '  Note          : state file found but its plan is gone - next toggle cleans up.' -ForegroundColor Yellow
    } elseif (-not $on -and $carPlans.Count -gt 0) {
        Write-Host '  Note          : a leftover Car Mode plan exists - next toggle cleans up.' -ForegroundColor Yellow
    }
    Write-Host ''
}

function Install-Shortcuts {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $startup = [Environment]::GetFolderPath('Startup')
    $icon    = "$PowerCfg,0"

    $shell = New-Object -ComObject WScript.Shell

    $linkPath = Join-Path $desktop "$AppName.lnk"
    $link = $shell.CreateShortcut($linkPath)
    $link.TargetPath       = $PsExe
    $link.Arguments        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Mode Toggle"
    $link.WorkingDirectory = $PSScriptRoot
    $link.Description      = 'Car Mode - cap CPU and screen while charging'
    $link.WindowStyle      = 7
    $link.IconLocation     = $icon
    $link.Save()

    # Runs at logon so every boot starts in normal mode.
    $resetPath = Join-Path $startup "$AppName - reset on boot.lnk"
    $reset = $shell.CreateShortcut($resetPath)
    $reset.TargetPath       = $PsExe
    $reset.Arguments        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Mode Off -Quiet"
    $reset.WorkingDirectory = $PSScriptRoot
    $reset.Description      = 'Turns Car Mode off at every logon'
    $reset.WindowStyle      = 7
    $reset.IconLocation     = $icon
    $reset.Save()

    Write-Host "Shortcut created : $linkPath" -ForegroundColor Green
    Write-Host "Boot reset       : $resetPath" -ForegroundColor Green
    Write-Host 'Double-click the desktop shortcut to switch Car Mode on or off.' -ForegroundColor DarkGray
}

function Invoke-Watch {
    # Runs hidden while car mode is on: dims on plug-in, restores on unplug.
    # Exits as soon as car mode is switched off (state file removed).
    $lastOnAc = $null
    while (Test-Path $StateFile) {
        $onAc = Test-OnAcPower
        if ($null -ne $onAc -and $onAc -ne $lastOnAc) {
            $state = Get-Content $StateFile -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
            if ($state) {
                $now = Get-Brightness
                if ($onAc) {
                    if ($null -ne $now -and $now -gt $Brightness) { $null = Set-Brightness $Brightness }
                } elseif ($null -ne $state.brightness -and $null -ne $now -and $now -ne [int]$state.brightness) {
                    $null = Set-Brightness ([int]$state.brightness)
                }
            }
            $lastOnAc = $onAc
        }
        Start-Sleep -Seconds 5
    }
}

switch ($Mode) {
    'On'      { Enable-CarMode }
    'Off'     { Disable-CarMode }
    'Status'  { Show-Status }
    'Install' { Install-Shortcuts }
    'Watch'   { Invoke-Watch }
    'Toggle'  { if (Test-Path $StateFile) { Disable-CarMode } else { Enable-CarMode } }
}

# Car Mode

A PowerShell toggle that cuts a Windows laptop's power draw while it is plugged in.

## What it does

`On` makes a "Car Mode" copy of your current power plan and caps only the plugged-in side of it:

- maximum processor state 40% (about 60% less clock than full speed)
- performance boost off, so there are no 4+ GHz spikes
- minimum processor state 5%
- PCIe link power saving at maximum
- Wi-Fi power saving at maximum
- screen brightness capped at 40%, and never raised

The battery side of the plan is copied unchanged, so on battery the machine behaves like the normal plan. Windows swaps the cap in and out as you plug and unplug. A small hidden watcher dims the screen when the charger goes in and restores it when it comes out.

`Off` switches back to the original plan, deletes the copy, restores the screen and stops the watcher.

Nothing survives a reboot: a Startup shortcut runs `-Mode Off` at every logon. Your real power plan is never modified.

Stale state heals itself. If a run is interrupted or the Car Mode plan is deleted by hand, the next toggle or `Off` cleans up instead of stacking plans.

## Usage

```
powershell -File CarMode.ps1                  # toggle on/off
powershell -File CarMode.ps1 -Mode On
powershell -File CarMode.ps1 -Mode Off
powershell -File CarMode.ps1 -Mode Status
powershell -File CarMode.ps1 -Mode Install    # (re)create the shortcuts
powershell -File CarMode.ps1 -Percent 30 -Brightness 20
```

## Files

| File | Role |
|---|---|
| `CarMode.ps1` | The whole thing: power-plan copy, watcher, shortcuts, status |

## Requirements

Windows with PowerShell 5.1 or newer. No dependencies.

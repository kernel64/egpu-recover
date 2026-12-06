# eGPU-Recover

Brings an external GPU back to life on Windows after it lost power, without rebooting the PC.

## The problem

An eGPU wired to an M.2/NVMe slot (M.2-to-PCIe or OCuLink adapter, with its own power supply) sits
behind a PCIe root port that has no hot-plug support. During a mains outage the laptop keeps running
on battery, but the card loses power. When the power returns:

- Windows never noticed the card leave: Device Manager still shows it as working;
- the hardware came back with an empty PCI configuration, so the driver talks to nothing:
  the monitor stays black and `nvidia-smi` says `GPU is lost. Reboot the system to recover this GPU`.

Rebooting works, but is not needed: Windows only has to be told to re-initialise the device.

## Requirements

- Windows 10 / 11, Windows PowerShell 5.1 (built in).
- An administrator account (the install and every recovery need elevation).
- NVIDIA card: `nvidia-smi` (installed with the driver) is used to detect a lost card.
  Other vendors are handled with the Windows device status only, which does not detect a lost card.

## Quick start

```
egpu install      :: detects the eGPU, installs the automatic recovery (one UAC prompt)
egpu status       :: configuration, card state, tasks, last log lines
```

`egpu.cmd` is a launcher for `Recover-eGPU.ps1`; the equivalent PowerShell call is
`powershell -ExecutionPolicy Bypass -File Recover-eGPU.ps1 install`.

After `install`, nothing else is needed: the card is recovered automatically when the power
returns, and a popup tells you so.

## Commands

| Command | What it does |
| --- | --- |
| `egpu install` | Install or update. Options: `-GpuInstanceId <id>`, `-WatchdogMinutes <n>` (0 = off, default 5), `-SettleSeconds <n>` (default 10), `-NoNotify`. |
| `egpu uninstall` | Remove the scheduled tasks and the program folder. Logs are kept. |
| `egpu status` | Show the configuration, the card and its health, the tasks and the last log lines. Run it elevated to see the tasks. |
| `egpu detect` | List the eGPU candidates. |
| `egpu` or `egpu recover` | Recover now if the card is lost. `-Force` acts even when it looks healthy; `-Stage restart\|rescan\|rootport` runs one stage only. |
| `egpu recover -Force -DryRun` | Print every command of every stage without changing anything (no elevation). |

## How it works

### Detecting a lost card

The card is **lost** when Windows shows the device as working but `nvidia-smi` reports it lost.
Other states are never acted on automatically:

| State | Meaning | Automatic action |
| --- | --- | --- |
| Healthy | Listed by `nvidia-smi` on its PCI bus | none |
| Lost / Error | Driver reports the hardware gone, or Windows reports a problem code | recovery |
| Absent | No device node (eGPU not connected) | none, unless a previous recovery removed the node |
| Disabled | Disabled by the user in Device Manager | none, even with `-Force` |
| Unknown | The probe failed for another reason (driver update in progress...) | none |

### Recovery stages

Each stage runs only if the previous one did not bring the card back.

1. **restart** - restart the GPU device node (`pnputil /restart-device`), then restart its sibling
   functions (HDMI audio...), which lost power too.
2. **rescan** - remove the device nodes, then rescan the PCI bus.
3. **rootport** - disable and re-enable the parent root port. Refused if that port hosts anything
   that is not a function of the card.

The HDMI audio function is usually held open by `audiodg.exe`, which vetoes its restart. A vetoed
restart latches the node in "restart pending" and Windows then refuses every further restart, so
the script removes the node and rescans instead, with the Windows Audio service stopped around the
removal. All sound drops for about 15 seconds when that happens.

### Triggers

`install` registers two scheduled tasks, running as SYSTEM, in the Task Scheduler folder
`\eGPU-Recover\`:

- **Power** - fired by Kernel-Power event 105 (mains/battery switch). On battery it does nothing.
  On mains it waits `SettleSeconds` for the eGPU power supply, then recovers the card if it is lost.
  This relies on the laptop charger and the eGPU power supply sharing the same mains.
- **Watchdog** - every `WatchdogMinutes` and on resume from sleep, for power drops that produce no
  such event. It does not start on battery, logs nothing while the card is healthy, and confirms a
  lost reading with a second probe before acting.

After a failed recovery the watchdog waits 5, 15, 45 then 60 minutes between attempts and gives up
after 5 failures; a power event, a manual run, or one day resets that. A power event always retries.

## Files

| Path | Content |
| --- | --- |
| `C:\Program Files\eGPU-Recover\` | `Recover-eGPU.ps1`, `egpu.cmd`, `config.json`. Writable by administrators only, because the tasks run as SYSTEM. |
| `C:\ProgramData\eGPU-Recover\egpu-recover.log` | Log, rotated at 512 KB (one previous file kept). |
| `C:\ProgramData\eGPU-Recover\state.json` | Card topology, last check, failure counter. |

`config.json`:

| Key | Default | Meaning |
| --- | --- | --- |
| `GpuInstanceId` | detected | Device instance ID of the eGPU. |
| `SettleSeconds` | 10 | Wait after the power returns before touching the card. |
| `VerifySeconds` | 45 | How long each stage is given to bring the card back. |
| `WatchdogMinutes` | 5 | Watchdog period (applied by `install`). |
| `Notify` | true | Desktop popup after a recovery or a failure. |
| `MaxLogKB` | 512 | Log size that triggers rotation. |

Edit it as administrator, or run `egpu install` again with the matching option.

## Notifications

- Desktop popup (`msg.exe`) after a recovery, and after the first failure of an incident.
- Windows Event Log, log *Application*, source *eGPU-Recover*: event 1000 (recovered),
  event 1001 (recovery failed).

## Troubleshooting

- **Nothing happened after an outage** - run `egpu status` elevated and read the log. If the laptop
  charger did not lose power, no power event was fired: the watchdog catches it within
  `WatchdogMinutes`, or run `egpu` by hand.
- **The card came back but the monitor has no sound** - run `egpu`: a pending audio function is
  repaired on its own.
- **`egpu install` cannot pick the eGPU** - several candidates: run `egpu detect`, then
  `egpu install -GpuInstanceId "<id>"`.
- **Recovery failed** - the log shows each `pnputil` command with its exit code. A reboot always
  recovers the card.

## Tested / not tested

Tested on a Dell G15 5511 (Windows 11) with a GeForce RTX 5070 on an M.2 adapter:

- stage 1 recovered a lost card in about 10 seconds, without reboot;
- the remove-and-rescan fallback restored the HDMI audio function.

Not yet verified on hardware: stages 2 and 3 applied to the GPU itself, and the automatic trigger
after a real outage.

## Development

```
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
```

runs the syntax check, PSScriptAnalyzer and the unit tests (Pester 5 or later). The tests replace
the device cmdlets, `pnputil`, `nvidia-smi`, the audio service and the power state with fakes:
they touch no real device and need no elevation.

Keep `Recover-eGPU.ps1` pure ASCII: Windows PowerShell 5.1 reads a BOM-less file as ANSI.

# eGPU-Recover

My desktop graphics card is plugged into my laptop's M.2 slot through an adapter and has its own
power supply. Every time the power goes out, the laptop carries on on battery but the card dies,
and when the power comes back the external monitor stays black. Until now the only fix was to
reboot the whole machine.

It turns out a reboot isn't needed. This script brings the card back in about ten seconds, and it
can do it on its own as soon as the power returns.

It is a single PowerShell script. Nothing to compile, no driver, no third-party tool.

## Why the card doesn't come back

An M.2 slot is wired to a PCIe root port with no hot-plug support. When the card loses power,
Windows has no idea anything happened:

- Device Manager still says "This device is working properly";
- but the card restarted with a blank PCI configuration, so the driver is talking to nothing.
  `nvidia-smi` reports `GPU is lost. Reboot the system to recover this GPU`.

All it takes is asking Windows to restart that device (`pnputil /restart-device`): the PCI driver
reprograms the card and the NVIDIA driver initialises it again, just like at boot.

There is one trap: the HDMI audio function of the card. `audiodg.exe` keeps it open and refuses
the restart. After that refusal Windows marks the device "restart pending" and turns down every
later attempt until you reboot. The way out is to stop the Windows Audio service, remove the audio
function, and let a rescan bring it back. The script does that for you. The sound cuts out for
about fifteen seconds.

## Requirements

- Windows 10 or 11, with the Windows PowerShell 5.1 that ships with it.
- An administrator account: installing and every recovery need elevation.
- Any NVIDIA card, whatever the model: `nvidia-smi`, installed with the driver, is what tells a
  lost card apart.
- AMD and Intel Arc cards go through a DirectX check instead (see below). **That check has never
  been tried on a card that actually lost power**, as I don't own one. Reports are welcome.

## Installation

Download or clone the repo, then from that folder:

```
egpu install
```

Accept the UAC prompt. The script finds the eGPU on its own (it ignores the integrated GPU and the
laptop's internal GPU), copies itself to `C:\Program Files\eGPU-Recover` and creates two scheduled
tasks. You can then delete the downloaded folder.

To check that everything is in place:

```
egpu status
```

Run it from an administrator prompt if you also want to see the scheduled tasks.

`egpu.cmd` is a small launcher. Without it, the equivalent is:

```
powershell -ExecutionPolicy Bypass -File Recover-eGPU.ps1 install
```

## Commands

| Command | What it does |
| --- | --- |
| `egpu install` | Installs or updates. Options: `-GpuInstanceId <id>` if several cards are found, `-WatchdogMinutes <n>` (0 disables it, 5 by default), `-SettleSeconds <n>` (10 by default), `-NoNotify`. |
| `egpu uninstall` | Removes the tasks and the program folder. Logs are kept. |
| `egpu status` | Card, its health, settings, tasks, last lines of the log. |
| `egpu detect` | Lists the cards that look like an eGPU. |
| `egpu probe` | Runs the DirectX check on the card and prints the verdict. Works with any brand, no admin rights needed. |
| `egpu` | Recovers the card now if it is lost. `-Force` acts even when it looks fine. |
| `egpu -Force -DryRun` | Shows the commands that would run, without changing anything. Needs no elevation. |
| `egpu -Stage rootport` | Last resort, by hand: disables and re-enables the PCIe port of the card. |

## How it works

### When the card counts as lost

The script only acts when it is sure. It checks what Device Manager says first. If Windows says
the card is fine, it asks the card itself:

- **NVIDIA**: `nvidia-smi` must list the card on its PCI bus.
- **Other brands**: the script opens the card through Direct3D 11, the way a game would, sends it
  an empty piece of work and waits up to five seconds for the GPU to report it done. A card that
  lost power can't answer. This runs in a separate process with a time limit, so a crash or a
  hang in the driver just gives "Unknown". `egpu probe` runs it by hand.

| State | Meaning | Automatic action |
| --- | --- | --- |
| Healthy | The card answered | none |
| Lost | Windows says OK, but the card doesn't answer | recovery |
| Error | Windows reports a problem code (Code 43...) | recovery |
| Absent | The card isn't connected | none |
| Disabled | You disabled it in Device Manager | none, even with `-Force` |
| Unknown | The check failed for another reason (driver update in progress, probe crashed...) | none |

### The recovery

1. Restart the GPU (`pnputil /restart-device`).
2. Restart the card's other functions, mostly HDMI audio, which lost power too. If Windows refuses,
   the audio function is removed and brought back by a rescan, as explained above.
3. Wait up to 45 seconds for the card to answer again.

That's all it does automatically. Disabling and re-enabling the root port is still available with
`-Stage rootport`, but only by hand. The script refuses it if that port hosts anything other than
the card.

### What the script never does

It never removes the GPU itself from Windows. I learned that one the hard way. Removing the node
makes Windows reinstall the driver, which wipes the card's registry settings, and on my setup the
card then wouldn't start again (see the next section).

### Code 43 and the RM1774520 value

On many laptops, the NVIDIA driver won't start an eGPU and shows error 43 in Device Manager. The
well-known fix, found on eGPU forums, is a value added to the card's driver key:

```
HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\<NNNN>
    RM1774520    REG_DWORD    1
```

That value vanishes whenever Windows reinstalls the card's driver. If `egpu install` finds it,
it remembers it, and puts it back before restarting the card if it has gone missing in the
meantime. On a machine that never had it, the script writes nothing to the registry.

`egpu status` shows whether the value is there and whether it is being watched.

### Triggers

`install` creates two tasks running as SYSTEM, in the `\eGPU-Recover\` folder of the Task
Scheduler.

- **Power**: fires when the laptop switches between mains and battery (Kernel-Power event 105).
  On battery it does nothing. When mains comes back, it waits 10 seconds for the eGPU power supply
  to settle, then recovers the card if needed. This only works if the laptop charger and the eGPU
  power supply are on the same circuit.
- **Watchdog**: runs every 5 minutes and when the PC wakes from sleep. It covers the case where
  only the eGPU lost power: the laptop didn't notice anything, so no power event fired. It doesn't
  run on battery, writes nothing to the log while all is well, and probes twice before acting.

After a failed attempt the watchdog backs off (5, 15, 45, then 60 minutes) and gives up after five
failures. A power event or a manual run always retries, and the counter resets after a day.

## Files and settings

| Where | What |
| --- | --- |
| `C:\Program Files\eGPU-Recover\` | The script, the launcher and `config.json`. Writable by administrators only, since the tasks run as SYSTEM. |
| `C:\ProgramData\eGPU-Recover\egpu-recover.log` | The log. Rotated at 512 KB, one old file kept. |
| `C:\ProgramData\eGPU-Recover\state.json` | What the script knows about the card between runs. |

Settings in `config.json`:

| Key | Default | Role |
| --- | --- | --- |
| `GpuInstanceId` | detected | Windows identifier of the eGPU. |
| `SettleSeconds` | 10 | Wait after the power returns, before touching the card. |
| `VerifySeconds` | 45 | How long the card gets to come back after a restart. |
| `WatchdogMinutes` | 5 | Watchdog period (applied at install). |
| `Notify` | true | Popup on the desktop after a recovery or a failure. |
| `MaxLogKB` | 512 | Log size before rotation. |
| `Error43Fix` | detected | `true` if the card relies on RM1774520. Set by `install`. |

To change a setting, edit the file as administrator or run `egpu install` again with the matching
option.

## Notifications

- A popup on the desktop after a recovery, and after the first failure of an incident.
- An entry in the Windows Event Log, *Application* log, source *eGPU-Recover*: event 1000 for a
  recovery, 1001 for a failure.

## When things go wrong

- **Nothing happened after an outage.** If the laptop charger didn't lose power, no power event
  fired. The watchdog catches it within five minutes, or run `egpu` yourself. The log tells you
  what was tried.
- **Picture's back but no sound on the monitor.** Run `egpu`: a stuck audio function is repaired
  even when the GPU is fine.
- **The card shows Code 43.** Check with `egpu status` that RM1774520 is present. If it's missing
  and isn't being watched, add it by hand (see above), run `egpu install` again, then `egpu`.
- **`egpu install` can't pick the card.** Several candidates: `egpu detect`, then
  `egpu install -GpuInstanceId "<id>"`.
- **Recovery fails.** The log lists every `pnputil` command with its exit code. A reboot always
  brings the card back.

## What has been tested

On a Dell G15 laptop (Windows 11) with a GeForce RTX 5070 on an M.2 adapter:

- a card lost after a real power cut came back with the restart, without a reboot;
- the HDMI audio came back after the audio service was stopped and the function removed and
  rescanned;
- a card stuck in Code 43 came back once RM1774520 was restored and the device restarted.

The automatic tasks run fine (as SYSTEM, every 5 minutes), but I haven't yet had a real outage
since the last version.

The DirectX check gives the right answer on a healthy RTX 5070 and on the laptop's Intel UHD
Graphics, both from a normal session and as SYSTEM in session 0, which is how the scheduled tasks
run it. It says "Unknown" for a disabled card. Whether it really sees an AMD or Intel Arc card as
lost after a power cut is untested, because I have no such card. If you try it, the output of
`egpu probe` and the log would help a lot. Feedback from other setups (Thunderbolt, OCuLink) is
welcome too.

## Development

```
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
```

runs a syntax check, PSScriptAnalyzer and the Pester tests (Pester 5 or later). The tests fake
everything that touches the system (devices, `pnputil`, `nvidia-smi`, the DirectX check, the
registry, the audio service, the power state), so they need neither an eGPU nor admin rights.

Keep `Recover-eGPU.ps1` in plain ASCII: Windows PowerShell 5.1 reads a file without a BOM as ANSI.

## License

MIT, see [LICENSE](LICENSE).

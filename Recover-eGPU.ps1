<#
.SYNOPSIS
    Brings an eGPU back to life after it lost power while Windows kept running.

.DESCRIPTION
    An eGPU wired to an M.2/NVMe slot sits behind a PCIe root port without
    hot-plug support. When the external PSU loses power, Windows never sees the
    card leave: the device node stays "OK" while the hardware came back with an
    empty PCI configuration, and nvidia-smi reports "GPU is lost".

    This script forces Windows to re-initialise the card:
        restart  : restart the GPU device node, then its sibling functions.
                   This is the only thing done automatically.
        rootport : disable/enable the parent root port. Manual only
                   (-Stage rootport), refused when the port hosts anything
                   that is not a function of the same card.

    The GPU device node is never removed: Windows would reinstall the driver,
    which rebuilds the driver registry key and loses what was stored there.
    Many eGPU setups only start thanks to a value in that key (RM1774520, the
    "error 43 fix"); when "install" saw it, the script puts it back before a
    restart if it has gone missing.

    Triggers (set by the scheduled tasks created by "install"):
        Manual   : run by hand; always acts when the card is lost.
        Power    : mains/battery switch (Kernel-Power 105). Does nothing on
                   battery; on mains, waits for the PSU to settle, then recovers.
        Watchdog : periodic check and resume from sleep. Silent when healthy,
                   backs off after failures.

.PARAMETER Action
    recover (default) : recover the card if it is lost
    status            : show configuration, card state, tasks and the last log lines
    detect            : list the eGPU candidates
    probe             : run the DirectX check on the card and print its verdict
                        (diagnostic; the check used for non-NVIDIA cards)
    install           : install or update the automatic recovery (scheduled tasks)
    uninstall         : remove it

.PARAMETER Force
    recover: run the recovery even when the GPU looks healthy.

.PARAMETER DryRun
    recover: log what would be done without changing anything (no elevation needed).

.PARAMETER Stage
    recover: auto (default, same as restart), restart or rootport.

.PARAMETER WatchdogMinutes
    install: period of the watchdog task; 0 disables it. Default 5.

.PARAMETER NoNotify
    install: no popup on the desktop after a recovery (the Event Log entry stays).

.EXAMPLE
    .\Recover-eGPU.ps1 install
    .\Recover-eGPU.ps1 status
    .\Recover-eGPU.ps1                      # recover now if the GPU is lost
    .\Recover-eGPU.ps1 -Force -DryRun       # show the commands without running them
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('Recover', 'Status', 'Detect', 'Probe', 'Install', 'Uninstall')]
    [string]$Action = 'Recover',
    [ValidateSet('Manual', 'Power', 'Watchdog')]
    [string]$Trigger = 'Manual',
    [switch]$Force,
    [switch]$DryRun,
    [ValidateSet('auto', 'restart', 'rootport')]
    [string]$Stage = 'auto',
    # Overrides the configured / auto-detected eGPU.
    [string]$GpuInstanceId = '',
    # -1 = keep the configured value (or the default).
    [int]$SettleSeconds = -1,
    [int]$VerifySeconds = -1,
    [int]$WatchdogMinutes = -1,
    [switch]$NoNotify,
    # Default: config.json next to this script.
    [string]$ConfigPath = '',
    [string]$DataDir = (Join-Path $env:ProgramData 'eGPU-Recover')
)

$ErrorActionPreference = 'Stop'
# $PSScriptRoot is not usable in a parameter default under Windows PowerShell 5.1.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }

$ScriptVersion = '1.4.0'
$EventSource = 'eGPU-Recover'
$Error43Value = 'RM1774520'   # driver-key value known as the eGPU "error 43 fix"
$TaskPath = '\eGPU-Recover\'
$InstallDir = Join-Path $env:ProgramFiles 'eGPU-Recover'
$LogFile = Join-Path $DataDir 'egpu-recover.log'
$StateFile = Join-Path $DataDir 'state.json'
$MaxAutoFailures = 5          # the watchdog gives up after that many failed recoveries
$Run = @{ ExitCode = 0; LastProbe = '' }

# ------------------------------------------------------------ plumbing ------

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log {
    param([string]$Message)
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    # A dry run only talks to the console.
    if (-not $DryRun) { try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { } }
    Write-Host $line
}

function Get-Stamp { return (Get-Date).ToString('yyyyMMddHHmmss') }

function ConvertFrom-Stamp {
    param([string]$Stamp)
    try { return [datetime]::ParseExact($Stamp, 'yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture) }
    catch { return $null }
}

function Read-ConfigFile {
    # Defaults overlaid with the values found in a config.json.
    param([string]$Path)
    $c = [ordered]@{
        GpuInstanceId = ''; SettleSeconds = 10; VerifySeconds = 45
        Notify = $true; MaxLogKB = 512; WatchdogMinutes = 5; Error43Fix = $false
    }
    if ($Path -and (Test-Path $Path)) {
        try {
            $file = Get-Content $Path -Raw | ConvertFrom-Json
            foreach ($k in @($c.Keys)) { if ($null -ne $file.$k) { $c[$k] = $file.$k } }
        }
        catch { Write-Log "WARNING: unreadable config file $Path ($($_.Exception.Message))" }
    }
    return $c
}

function Get-Config {
    $c = Read-ConfigFile $ConfigPath
    if ($GpuInstanceId) { $c.GpuInstanceId = $GpuInstanceId }
    if ($SettleSeconds -ge 0) { $c.SettleSeconds = $SettleSeconds }
    if ($VerifySeconds -ge 0) { $c.VerifySeconds = $VerifySeconds }
    return $c
}

function Initialize-DataDir {
    if ($DryRun) { return }
    if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Force -Path $DataDir | Out-Null }
    # Log rotation: keep one previous file.
    $log = Get-Item $LogFile -ErrorAction SilentlyContinue
    if ($log -and $log.Length -gt ([int]$cfg.MaxLogKB * 1KB)) {
        Move-Item -Path $LogFile -Destination "$LogFile.1" -Force -ErrorAction SilentlyContinue
    }
}

function Get-State {
    $s = [ordered]@{
        Gpu = ''; RootPort = ''; Siblings = @(); BusNumber = -1
        PendingRescan = $false; FailCount = 0; LastAttempt = ''; RootPortToReenable = ''
        LastCheck = ''; LastHealth = ''; LastTrigger = ''
    }
    if (Test-Path $StateFile) {
        try {
            $file = Get-Content $StateFile -Raw | ConvertFrom-Json
            foreach ($k in @($s.Keys)) { if ($null -ne $file.$k) { $s[$k] = $file.$k } }
        }
        catch { }
    }
    $s.Siblings = @($s.Siblings | Where-Object { $_ })
    # Failure bookkeeping older than a day says nothing about the present.
    $last = ConvertFrom-Stamp $s.LastAttempt
    if ($last -and ((Get-Date) - $last).TotalHours -gt 24) { $s.PendingRescan = $false; $s.FailCount = 0 }
    return $s
}

function Save-State {
    param($State)
    if ($DryRun) { return }
    try { $State | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8 -ErrorAction Stop } catch { }
}

function Assert-SafeId {
    # Instance IDs end up on a command line: accept device-ID characters only.
    param([string]$Id)
    if ($Id -notmatch '^[A-Za-z0-9&_\\.{}#-]+$') { throw "Refusing suspicious device instance ID: $Id" }
}

function Invoke-Tool {
    # Runs a console tool with a timeout so a hung driver cannot block the script.
    param([string]$Exe, [string]$Arguments, [int]$TimeoutSec = 60)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    # Console tools answer in the OEM code page (accents in localized messages).
    $oem = [System.Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
    $psi.StandardOutputEncoding = $oem
    $psi.StandardErrorEncoding = $oem
    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        try { $proc.Kill() } catch { }
        return [pscustomobject]@{ ExitCode = -999; Output = "TIMEOUT after ${TimeoutSec}s" }
    }
    $proc.WaitForExit()
    $text = (($outTask.Result + "`n" + $errTask.Result) -replace '\s+', ' ').Trim()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = $text }
}

function Invoke-PnpUtil {
    # Every pnputil call made here changes device state, so all are skipped in a dry run.
    param([string]$Arguments, [int]$TimeoutSec = 90)
    if ($DryRun) {
        Write-Log "  [dry-run] pnputil $Arguments"
        return [pscustomobject]@{ ExitCode = 0; Output = 'dry-run' }
    }
    $r = Invoke-Tool -Exe (Join-Path $env:SystemRoot 'System32\pnputil.exe') -Arguments $Arguments -TimeoutSec $TimeoutSec
    $text = [string]$r.Output
    if ($text.Length -gt 220) { $text = $text.Substring(0, 220) + '...' }
    Write-Log ("  pnputil {0} -> exit {1}: {2}" -f $Arguments, $r.ExitCode, $text)
    return $r
}

function Test-OnAC {
    Add-Type -AssemblyName System.Windows.Forms
    return ([System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -eq 'Online')
}

function Send-Notice {
    # Windows Event Log entry (Application / eGPU-Recover) plus a popup on the user's desktop.
    param([string]$Text, [string]$Level = 'Information', [int]$EventId = 1000)
    if ($DryRun) { return }
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists($EventSource)) {
            [System.Diagnostics.EventLog]::CreateEventSource($EventSource, 'Application')
        }
        [System.Diagnostics.EventLog]::WriteEntry($EventSource, $Text,
            [System.Diagnostics.EventLogEntryType]$Level, $EventId)
    }
    catch { }
    if ($cfg.Notify) {
        # msg.exe reaches the interactive session even from a SYSTEM task in session 0.
        $msg = Join-Path $env:SystemRoot 'System32\msg.exe'
        if (Test-Path $msg) {
            try { Start-Process -FilePath $msg -ArgumentList @('*', '/TIME:20', ('"eGPU: {0}"' -f $Text)) -WindowStyle Hidden } catch { }
        }
    }
}

# ------------------------------------------------------- device lookup ------

function Get-Children {
    param([string]$Id)
    return @((Get-PnpDeviceProperty -InstanceId $Id -KeyName DEVPKEY_Device_Children -ErrorAction SilentlyContinue).Data |
            Where-Object { $_ })
}

function Find-EgpuCandidates {
    # Enabled PCI display adapters sitting behind a PCI bridge (the integrated GPU
    # hangs directly off the root bus). When several remain, laptop GPUs are dropped.
    $list = @()
    foreach ($d in (Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue)) {
        if ($d.InstanceId -notlike 'PCI\*') { continue }
        if ("$($d.Problem)" -eq 'CM_PROB_DISABLED') { continue }
        $parent = (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName DEVPKEY_Device_Parent -ErrorAction SilentlyContinue).Data
        if ($parent -notlike 'PCI\*') { continue }
        $list += [pscustomobject]@{ InstanceId = $d.InstanceId; Name = $d.FriendlyName; RootPort = $parent }
    }
    if ($list.Count -gt 1) {
        $desktop = @($list | Where-Object { $_.Name -notmatch 'Laptop|Mobile|Max-Q|Notebook' })
        if ($desktop.Count -ge 1) { $list = $desktop }
    }
    return $list
}

function Resolve-GpuId {
    # Configured ID first, then live detection, then the ID remembered from a
    # previous run (the device node may be gone for now).
    param($State)
    if ($cfg.GpuInstanceId) { return [string]$cfg.GpuInstanceId }
    $found = @(Find-EgpuCandidates)
    if ($found.Count -eq 1) { return [string]$found[0].InstanceId }
    if ($State.Gpu) { return [string]$State.Gpu }
    return ''
}

function Update-Topology {
    # Refreshes root port, sibling functions and bus number while the GPU is present.
    param($State)
    $dev = Get-PnpDevice -InstanceId $State.Gpu -ErrorAction SilentlyContinue
    if (-not $dev -or -not $dev.Present) { return }
    $parent = (Get-PnpDeviceProperty -InstanceId $State.Gpu -KeyName DEVPKEY_Device_Parent -ErrorAction SilentlyContinue).Data
    if (-not $parent) { return }
    $siblings = @(Get-Children $parent | Where-Object { $_ -ne $State.Gpu })
    if ($State.RootPort -eq $parent) {
        # A sibling being re-enumerated right now must not be forgotten.
        $siblings = @(@($State.Siblings) + $siblings | Sort-Object -Unique)
    }
    $State.RootPort = $parent
    $State.Siblings = $siblings
    $bus = (Get-PnpDeviceProperty -InstanceId $State.Gpu -KeyName DEVPKEY_Device_BusNumber -ErrorAction SilentlyContinue).Data
    if ($null -ne $bus) { $State.BusNumber = [int]$bus }
}

function Get-NvidiaSmiPath {
    # nvidia-smi ships with the NVIDIA driver; '' when it is not installed.
    $smi = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'
    if (Test-Path $smi) { return $smi }
    return ''
}

# ------------------------------------------------------ DirectX probe ------
# For cards without nvidia-smi (AMD, Intel Arc...). Opens the card through
# Direct3D 11 like a game would, submits an empty piece of work and waits for
# the GPU to signal it. A card that lost power cannot signal anything.
# NOT TESTED on a lost card: only the healthy case was checked (NVIDIA and
# Intel). It runs in a child process with a timeout, so a crash or a hang in
# the driver gives "Unknown", which is never acted on automatically.

$DxProbeSource = @'
using System;
using System.Runtime.InteropServices;

public static class EgpuDxProbe
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct AdapterDesc1
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
        public uint LuidLow; public int LuidHigh; public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct QueryDesc { public uint Query; public uint MiscFlags; }

    [DllImport("dxgi.dll")] static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr factory);
    [DllImport("d3d11.dll")] static extern int D3D11CreateDevice(IntPtr adapter, int driverType, IntPtr software,
        uint flags, IntPtr levels, uint levelCount, uint sdkVersion, out IntPtr device, out int level, out IntPtr context);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate uint ReleaseFn(IntPtr self);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int EnumAdapters1Fn(IntPtr self, uint index, out IntPtr adapter);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetDesc1Fn(IntPtr self, out AdapterDesc1 desc);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int CreateQueryFn(IntPtr self, ref QueryDesc desc, out IntPtr query);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int RemovedReasonFn(IntPtr self);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate void EndFn(IntPtr self, IntPtr async);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetDataFn(IntPtr self, IntPtr async, IntPtr data, uint size, uint flags);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate void FlushFn(IntPtr self);

    // COM vtable slots (dxgi.h / d3d11.h).
    const int SlotRelease = 2, SlotEnumAdapters1 = 12, SlotGetDesc1 = 10;
    const int SlotCreateQuery = 24, SlotDeviceRemovedReason = 39;
    const int SlotEnd = 28, SlotGetData = 29, SlotFlush = 111;

    static Delegate Fn(IntPtr obj, int slot, Type t)
    {
        IntPtr vtable = Marshal.ReadIntPtr(obj);
        return Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(vtable, slot * IntPtr.Size), t);
    }

    static void Release(IntPtr obj)
    {
        if (obj != IntPtr.Zero) ((ReleaseFn)Fn(obj, SlotRelease, typeof(ReleaseFn)))(obj);
    }

    static bool IsRemoved(int hr)
    {
        // DXGI_ERROR_DEVICE_REMOVED, _HUNG, _RESET, DRIVER_INTERNAL_ERROR
        uint u = unchecked((uint)hr);
        return u == 0x887A0005 || u == 0x887A0006 || u == 0x887A0007 || u == 0x887A0020;
    }

    // Returns "Healthy <detail>", "Lost <detail>" or "Unknown <detail>".
    public static string Check(uint vendor, uint device, uint subsys, int timeoutMs)
    {
        Guid iidFactory1 = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
        IntPtr factory, match = IntPtr.Zero;
        int hr = CreateDXGIFactory1(ref iidFactory1, out factory);
        if (hr < 0) return string.Format("Unknown CreateDXGIFactory1 failed 0x{0:X8}", hr);
        int found = 0;
        string name = "";
        try
        {
            EnumAdapters1Fn enumAdapters = (EnumAdapters1Fn)Fn(factory, SlotEnumAdapters1, typeof(EnumAdapters1Fn));
            for (uint i = 0; i < 16; i++)
            {
                IntPtr adapter;
                if (enumAdapters(factory, i, out adapter) < 0) break;
                AdapterDesc1 desc;
                ((GetDesc1Fn)Fn(adapter, SlotGetDesc1, typeof(GetDesc1Fn)))(adapter, out desc);
                bool same = desc.VendorId == vendor && desc.DeviceId == device && (subsys == 0 || desc.SubSysId == subsys);
                if (same) { found++; if (match == IntPtr.Zero) { match = adapter; name = desc.Description; continue; } }
                Release(adapter);
            }
        }
        finally { Release(factory); }

        if (found == 0) return "Unknown adapter not listed by DXGI";
        if (found > 1) { Release(match); return "Unknown several identical adapters"; }

        IntPtr dev = IntPtr.Zero, ctx = IntPtr.Zero, query = IntPtr.Zero;
        try
        {
            int level;
            hr = D3D11CreateDevice(match, 0, IntPtr.Zero, 0, IntPtr.Zero, 0, 7, out dev, out level, out ctx);
            if (IsRemoved(hr)) return string.Format("Lost D3D11CreateDevice 0x{0:X8} on {1}", hr, name);
            if (hr < 0) return string.Format("Unknown D3D11CreateDevice 0x{0:X8} on {1}", hr, name);

            QueryDesc qd = new QueryDesc();          // D3D11_QUERY_EVENT
            hr = ((CreateQueryFn)Fn(dev, SlotCreateQuery, typeof(CreateQueryFn)))(dev, ref qd, out query);
            if (hr < 0) return string.Format("Unknown CreateQuery 0x{0:X8}", hr);
            ((EndFn)Fn(ctx, SlotEnd, typeof(EndFn)))(ctx, query);
            ((FlushFn)Fn(ctx, SlotFlush, typeof(FlushFn)))(ctx);

            GetDataFn getData = (GetDataFn)Fn(ctx, SlotGetData, typeof(GetDataFn));
            RemovedReasonFn removed = (RemovedReasonFn)Fn(dev, SlotDeviceRemovedReason, typeof(RemovedReasonFn));
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (true)
            {
                hr = getData(ctx, query, IntPtr.Zero, 0, 0);
                if (hr == 0) break;                       // S_OK: the GPU signalled
                if (IsRemoved(hr)) return string.Format("Lost GetData 0x{0:X8} on {1}", hr, name);
                int reason = removed(dev);
                if (IsRemoved(reason)) return string.Format("Lost device removed 0x{0:X8} on {1}", reason, name);
                if (DateTime.UtcNow > deadline) return string.Format("Lost no answer from the GPU within {0} ms on {1}", timeoutMs, name);
                System.Threading.Thread.Sleep(20);
            }
            int last = removed(dev);
            if (IsRemoved(last)) return string.Format("Lost device removed 0x{0:X8} on {1}", last, name);
            return "Healthy " + name;
        }
        finally { Release(query); Release(ctx); Release(dev); Release(match); }
    }
}
'@

function Invoke-DxProbe {
    # Runs in the child process started by Get-DxHealth (or by "probe").
    param([string]$Id)
    if ($Id -notmatch 'VEN_([0-9A-Fa-f]{4})&DEV_([0-9A-Fa-f]{4})(?:&SUBSYS_([0-9A-Fa-f]{8}))?') {
        return 'PROBE Unknown not a PCI instance ID'
    }
    $vendor = [Convert]::ToUInt32($Matches[1], 16)
    $device = [Convert]::ToUInt32($Matches[2], 16)
    $subsys = [uint32]0
    if ($Matches[3]) { $subsys = [Convert]::ToUInt32($Matches[3], 16) }
    try {
        if (-not ('EgpuDxProbe' -as [type])) { Add-Type -TypeDefinition $DxProbeSource -Language CSharp }
        return 'PROBE ' + [EgpuDxProbe]::Check($vendor, $device, $subsys, 5000)
    }
    catch { return "PROBE Unknown $($_.Exception.Message)" }
}

function Get-DxHealth {
    # Healthy | Lost | Unknown, from the DirectX probe run in a child process.
    param([string]$Id)
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Probe -GpuInstanceId "{1}"' -f $PSCommandPath, $Id
    $r = Invoke-Tool -Exe $ps -Arguments $arguments -TimeoutSec 40
    $Run.LastProbe = "DirectX probe exit $($r.ExitCode): $($r.Output)"
    if ($r.Output -match 'PROBE (Healthy|Lost)\b') { return $Matches[1] }
    return 'Unknown'
}

function Get-Health {
    # Healthy | Lost | Absent | Disabled | Error | Unknown
    #   Lost    : present for Windows, but the driver reports the hardware gone.
    #   Unknown : the probe failed for another reason (driver update...): never acted on automatically.
    param($State)
    $dev = $null
    if ($State.Gpu) { $dev = Get-PnpDevice -InstanceId $State.Gpu -ErrorAction SilentlyContinue }
    if (-not $dev -or -not $dev.Present) { return 'Absent' }
    if ("$($dev.Problem)" -eq 'CM_PROB_DISABLED') { return 'Disabled' }
    if ($dev.Status -ne 'OK') { return 'Error' }
    if ($State.Gpu -notlike 'PCI\VEN_10DE*') { return (Get-DxHealth $State.Gpu) }
    $smi = Get-NvidiaSmiPath
    if (-not $smi) { return 'Healthy' }
    $r = Invoke-Tool -Exe $smi -Arguments '--query-gpu=pci.bus_id,name --format=csv,noheader' -TimeoutSec 20
    $Run.LastProbe = "nvidia-smi exit $($r.ExitCode): $($r.Output)"
    if ($r.Output -match 'GPU is lost|Unable to determine the device handle|No devices were found') { return 'Lost' }
    if ($r.ExitCode -eq 0) {
        if ([int]$State.BusNumber -lt 0) { return 'Healthy' }
        $tag = ':{0:X2}:00.0' -f [int]$State.BusNumber
        if ($r.Output -like "*$tag*") { return 'Healthy' }
    }
    return 'Unknown'
}

function Wait-Healthy {
    # Probes at least once, then every 3 s until VerifySeconds have passed.
    param($State)
    $deadline = (Get-Date).AddSeconds([int]$cfg.VerifySeconds)
    while ($true) {
        if ((Get-Health $State) -eq 'Healthy') { return $true }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Seconds 3
    }
}

function Test-NodePending {
    # True when a device node is missing, in error, or waits for a restart (DN_NEED_RESTART).
    param([string]$Id)
    $dev = Get-PnpDevice -InstanceId $Id -ErrorAction SilentlyContinue
    if (-not $dev -or -not $dev.Present) { return $true }
    $status = (Get-PnpDeviceProperty -InstanceId $Id -KeyName DEVPKEY_Device_DevNodeStatus -ErrorAction SilentlyContinue).Data
    return ($dev.Status -ne 'OK' -or [bool]($status -band 0x100))
}

# ------------------------------------------------------- error 43 fix ------
# On many laptops the NVIDIA driver refuses to start an eGPU (Code 43) unless the
# driver key of the card holds RM1774520 = 1. Windows rebuilds that key whenever
# the device is reinstalled, and the value goes with it.

function Get-DriverKeyPath {
    # Registry path of the driver key of a device, '' when it cannot be told.
    param([string]$Id)
    $sub = [string](Get-PnpDeviceProperty -InstanceId $Id -KeyName DEVPKEY_Device_Driver -ErrorAction SilentlyContinue).Data
    if ($sub -notmatch '^\{[0-9A-Fa-f-]{36}\}\\\d{4}$') { return '' }
    return "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$sub"
}

function Get-DriverKeyValue {
    param([string]$Path, [string]$Name)
    return (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
}

function Set-DriverKeyValue {
    param([string]$Path, [string]$Name, [int]$Value)
    New-ItemProperty -Path $Path -Name $Name -PropertyType DWord -Value $Value -Force | Out-Null
}

function Test-Error43Fix {
    param([string]$Id)
    $key = Get-DriverKeyPath $Id
    if (-not $key) { return $false }
    return ([int](Get-DriverKeyValue $key $Error43Value) -eq 1)
}

function Restore-Error43Fix {
    # Puts the value back when "install" recorded it and it has gone missing.
    # Does nothing on a machine that never had it.
    param([string]$Id)
    if (-not $cfg.Error43Fix -or $Id -notlike 'PCI\VEN_10DE*') { return }
    $key = Get-DriverKeyPath $Id
    if (-not $key) { Write-Log '  WARNING: driver key not found, the error 43 fix cannot be checked'; return }
    if ([int](Get-DriverKeyValue $key $Error43Value) -eq 1) { return }
    if ($DryRun) { Write-Log "  [dry-run] restore $Error43Value = 1 in $key"; return }
    Write-Log "  the error 43 fix ($Error43Value) is missing from the driver key: restoring it"
    try { Set-DriverKeyValue $key $Error43Value 1 }
    catch { Write-Log "  WARNING: could not write $Error43Value ($($_.Exception.Message))" }
}

# ------------------------------------------------------ device actions ------

function Test-HasAudio {
    # True when an HD Audio function device sits below this node (down to $Depth levels).
    param([string]$Id, [int]$Depth = 2)
    foreach ($child in (Get-Children $Id)) {
        if ($child -like 'HDAUDIO\*') { return $true }
        if ($Depth -gt 1 -and (Test-HasAudio -Id $child -Depth ($Depth - 1))) { return $true }
    }
    return $false
}

function Invoke-AudioReleased {
    # audiodg.exe keeps the HDMI audio function of the card open and vetoes its
    # removal: the Windows Audio service is stopped around the operation
    # (all sound drops for a few seconds).
    param([bool]$Needed, [scriptblock]$Body)
    if (-not $Needed) { return (& $Body) }
    if ($DryRun) { Write-Log '  [dry-run] stop / start the Windows Audio service around:'; return (& $Body) }
    try {
        Write-Log '  stopping the Windows Audio service to release the device'
        Stop-Service -Name Audiosrv -Force -ErrorAction SilentlyContinue
        Get-Process -Name audiodg -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
        return (& $Body)
    }
    finally {
        Start-Service -Name Audiosrv -ErrorAction SilentlyContinue
    }
}

function Remove-Node {
    # For the sibling functions only. A display adapter is refused: removing its
    # node makes Windows reinstall the driver, and the card may not start again
    # afterwards (see the error 43 fix above).
    param([string]$Id)
    Assert-SafeId $Id
    $dev = Get-PnpDevice -InstanceId $Id -ErrorAction SilentlyContinue
    if ($dev -and $dev.Class -eq 'Display') {
        Write-Log "  refused: the node of a display adapter is never removed ($Id)"
        return [pscustomobject]@{ ExitCode = -1; Output = 'refused' }
    }
    $needAudio = Test-HasAudio -Id $Id
    return (Invoke-AudioReleased -Needed $needAudio -Body { Invoke-PnpUtil ('/remove-device "{0}" /subtree' -f $Id) })
}

function Reset-Node {
    # Removes one device node and lets a bus rescan re-create it. Unlike a
    # restart, this also works on a node latched in "restart pending".
    param([string]$Id)
    if ((Remove-Node $Id).ExitCode -eq -1) { return $false }
    if ($DryRun) { [void](Invoke-PnpUtil '/scan-devices'); return $true }
    Start-Sleep -Seconds 2
    [void](Invoke-PnpUtil '/scan-devices')
    foreach ($i in 1..10) {
        if (-not (Test-NodePending $Id)) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Restart-Node {
    # A vetoed restart (pnputil exit 3010) latches the node in "restart pending"
    # and every later restart is refused (exit 50): no retry, remove + rescan instead.
    param([string]$Id)
    Assert-SafeId $Id
    if ((Invoke-PnpUtil ('/restart-device "{0}"' -f $Id)).ExitCode -eq 0) { return $true }
    Write-Log '  restart refused or vetoed: removing the node and rescanning instead'
    return (Reset-Node $Id)
}

function Repair-Siblings {
    # Restarts the sibling functions of the card (HDMI audio, USB-C...). With
    # -Always every sibling is restarted: after a power loss they are as stale as
    # the GPU even when Windows shows them fine. Returns $true when all are fine.
    param($State, [switch]$Always)
    $allOk = $true
    foreach ($id in @($State.Siblings)) {
        if (-not $Always -and -not (Test-NodePending $id)) { continue }
        Write-Log "Restarting sibling function $id"
        [void](Restart-Node $id)
        if ($DryRun) { continue }
        if (Test-NodePending $id) {
            Write-Log "  WARNING: still pending (HDMI audio may stay silent until reboot): $id"
            $allOk = $false
        }
    }
    return $allOk
}

function Invoke-StageRestart {
    param($State)
    Write-Log 'Restarting the GPU device node'
    Assert-SafeId $State.Gpu
    Restore-Error43Fix $State.Gpu
    [void](Invoke-PnpUtil ('/restart-device "{0}"' -f $State.Gpu))
}

function Invoke-StageRootPort {
    # Manual only. The child nodes are taken down with the port but not
    # uninstalled, so their driver keys survive.
    param($State)
    $port = [string]$State.RootPort
    Write-Log "Disabling and re-enabling the root port $port"
    if ($port -notlike 'PCI\*') { Write-Log '  refused: the parent is not a PCI bridge'; return }
    Assert-SafeId $port
    $known = @($State.Gpu) + @($State.Siblings)
    $foreign = @(Get-Children $port | Where-Object { $known -notcontains $_ })
    if ($foreign.Count -gt 0) {
        Write-Log ("  refused: the root port also hosts other devices: {0}" -f ($foreign -join ', '))
        return
    }
    # Remember the port so an interrupted run cannot leave it disabled.
    $State.RootPortToReenable = $port
    $State.PendingRescan = $true
    Save-State $State
    $needAudio = Test-HasAudio -Id $port -Depth 3
    [void](Invoke-AudioReleased -Needed $needAudio -Body { Invoke-PnpUtil ('/disable-device "{0}"' -f $port) })
    if (-not $DryRun) { Start-Sleep -Seconds 3 }
    [void](Invoke-PnpUtil ('/enable-device "{0}"' -f $port))
    $State.RootPortToReenable = ''
    Save-State $State
    if (-not $DryRun) { Start-Sleep -Seconds 2 }
    [void](Invoke-PnpUtil '/scan-devices')
}

# ------------------------------------------------------------ recovery ------

function Test-Backoff {
    # After failed recoveries the watchdog waits 5, 15, 45, 60 minutes, then gives
    # up until a power event, a manual run, or a day has passed.
    param($State)
    if ([int]$State.FailCount -le 0) { return $false }
    if ([int]$State.FailCount -ge $MaxAutoFailures) { return $true }
    $last = ConvertFrom-Stamp $State.LastAttempt
    if (-not $last) { return $false }
    $minutes = [Math]::Min(60, 5 * [Math]::Pow(3, [int]$State.FailCount - 1))
    return ((Get-Date) -lt $last.AddMinutes($minutes))
}

function Complete-Success {
    param($State, [string]$How)
    $State.FailCount = 0
    $State.PendingRescan = $false
    $State.LastAttempt = Get-Stamp
    $State.LastHealth = 'Healthy'
    Save-State $State
    Write-Log "RECOVERED by $How."
    Send-Notice -Text "graphics card recovered ($How)." -Level Information -EventId 1000
}

function Complete-Failure {
    param($State, [string]$Why)
    $State.FailCount = [int]$State.FailCount + 1
    $State.LastAttempt = Get-Stamp
    Save-State $State
    Write-Log "FAILED: $Why (failure #$($State.FailCount))."
    if ([int]$State.FailCount -eq 1) {
        Send-Notice -Text "could not recover the graphics card ($Why). See $LogFile" -Level Error -EventId 1001
    }
    $Run.ExitCode = 1
}

function Invoke-Recovery {
    $state = Get-State
    $quiet = ($Trigger -eq 'Watchdog')

    # Safety net: a root port left disabled by an interrupted root port cycle.
    if ($state.RootPortToReenable -and -not $DryRun) {
        Write-Log "Re-enabling the root port left disabled by an interrupted run: $($state.RootPortToReenable)"
        Assert-SafeId $state.RootPortToReenable
        [void](Invoke-PnpUtil ('/enable-device "{0}"' -f $state.RootPortToReenable))
        [void](Invoke-PnpUtil '/scan-devices')
        $state.RootPortToReenable = ''
        Save-State $state
    }

    if ($Trigger -ne 'Manual') {
        if (-not (Test-OnAC)) {
            if (-not $quiet) { Write-Log "[$Trigger] on battery: the eGPU PSU has no power, nothing to do." }
            return
        }
        if ($Trigger -eq 'Power') {
            Start-Sleep -Seconds ([int]$cfg.SettleSeconds)     # let the eGPU PSU settle
            if (-not (Test-OnAC)) { Write-Log '[Power] mains dropped again, waiting for the next event.'; return }
        }
    }

    $state.Gpu = Resolve-GpuId $state
    if (-not $state.Gpu) {
        if (-not $quiet) { Write-Log "[$Trigger] no eGPU identified (none or several candidates): set GpuInstanceId in $ConfigPath" }
        if ($Trigger -eq 'Manual') { $Run.ExitCode = 3 }
        return
    }
    Assert-SafeId $state.Gpu
    Update-Topology $state
    $health = Get-Health $state
    $state.LastCheck = Get-Stamp
    $state.LastHealth = $health
    $state.LastTrigger = $Trigger
    Save-State $state

    if ($Force -and ($health -eq 'Healthy' -or $health -eq 'Unknown')) {
        Write-Log "[$Trigger] eGPU is $health, recovery forced."
        $health = 'Lost'
    }

    switch ($health) {
        'Disabled' {
            if (-not $quiet) { Write-Log "[$Trigger] eGPU is disabled in Device Manager: left alone." }
            return
        }
        'Unknown' {
            Write-Log "[$Trigger] eGPU state unknown, nothing done ($($Run.LastProbe))"
            return
        }
        'Absent' {
            if (-not ($state.PendingRescan -or $Force -or $Trigger -eq 'Manual')) {
                if (-not $quiet) { Write-Log "[$Trigger] eGPU not connected, nothing to do." }
                return
            }
            Write-Log "[$Trigger] eGPU device node absent: rescanning devices"
            [void](Invoke-PnpUtil '/scan-devices')
            if ($DryRun) { return }
            if (Wait-Healthy $state) {
                Update-Topology $state
                [void](Repair-Siblings $state)
                Complete-Success $state 'a device rescan'
            }
            else {
                Write-Log "[$Trigger] eGPU still absent after the rescan."
                if ($Trigger -eq 'Manual') { $Run.ExitCode = 1 }
            }
            return
        }
        'Healthy' {
            $pending = @($state.Siblings | Where-Object { Test-NodePending $_ })
            if ($pending.Count -eq 0) {
                if (-not $quiet) { Write-Log "[$Trigger] eGPU is healthy, nothing to do." }
                if ([int]$state.FailCount -gt 0 -or $state.PendingRescan) {
                    $state.FailCount = 0; $state.PendingRescan = $false; Save-State $state
                }
                return
            }
            if ($Trigger -ne 'Manual' -and (Test-Backoff $state)) { return }
            Write-Log "[$Trigger] eGPU is healthy but a sibling function is pending."
            if (Repair-Siblings $state) { Complete-Success $state 'restarting its sibling functions' }
            elseif (-not $DryRun) { Complete-Failure $state 'a sibling function is still pending' }
            return
        }
    }

    # ---- Lost or Error ----
    if ($Trigger -eq 'Watchdog') {
        if (Test-Backoff $state) { return }
        Write-Log "[Watchdog] eGPU is $health ($($Run.LastProbe)); checking again in $($cfg.SettleSeconds)s"
        Start-Sleep -Seconds ([int]$cfg.SettleSeconds)
        if (-not (Test-OnAC)) { return }
        $health = Get-Health $state
        if ($health -ne 'Lost' -and $health -ne 'Error') { Write-Log "[Watchdog] transient: eGPU is now $health."; return }
    }

    Write-Log ("[{0}] eGPU is {1}: starting recovery (v{2}, stage={3}, dry-run={4})" -f $Trigger, $health, $ScriptVersion, $Stage, [bool]$DryRun)
    Write-Log ("  GPU={0} | root port={1} | siblings={2}" -f $state.Gpu, $state.RootPort, ($state.Siblings -join ', '))

    # Automatic recovery restarts the device node and nothing more. The root
    # port cycle has to be asked for by hand.
    $s = 'restart'
    if ($Stage -eq 'rootport') { $s = 'rootport' }
    if ($s -eq 'restart') { Invoke-StageRestart $state } else { Invoke-StageRootPort $state }
    if ($DryRun) {
        if ($s -eq 'restart') { [void](Repair-Siblings $state -Always) }
        Write-Log 'Dry run complete: nothing was changed.'
        return
    }
    if (Wait-Healthy $state) {
        Update-Topology $state
        # The restart only touched the GPU: its siblings lost power too.
        if ($s -eq 'restart') { [void](Repair-Siblings $state -Always) }
        else { [void](Repair-Siblings $state) }
        Complete-Success $state "stage '$s'"
        return
    }
    Complete-Failure $state "stage '$s' did not bring the card back (state: $(Get-Health $state))"
}

# -------------------------------------------------------------- status ------

function Show-Status {
    $state = Get-State
    $state.Gpu = Resolve-GpuId $state
    if ($state.Gpu) { Update-Topology $state }
    $name = ''
    if ($state.Gpu) { $name = (Get-PnpDevice -InstanceId $state.Gpu -ErrorAction SilentlyContinue).FriendlyName }
    $power = 'battery'; if (Test-OnAC) { $power = 'mains' }
    $cfgState = 'not found, defaults used'; if (Test-Path $ConfigPath) { $cfgState = 'loaded' }
    "eGPU-Recover $ScriptVersion"
    "  Script     : $PSCommandPath"
    "  Config     : $ConfigPath ($cfgState)"
    "               settle=$($cfg.SettleSeconds)s verify=$($cfg.VerifySeconds)s watchdog=$($cfg.WatchdogMinutes)min notify=$($cfg.Notify) maxLog=$($cfg.MaxLogKB)KB"
    if (-not $state.Gpu) { '  GPU        : not identified (none or several candidates)' }
    else {
        "  GPU        : $name"
        "               $($state.Gpu)"
        "  Health     : $(Get-Health $state)"
        if ($state.Gpu -like 'PCI\VEN_10DE*') {
            $present = 'missing'; if (Test-Error43Fix $state.Gpu) { $present = 'present' }
            $kept = 'not watched'; if ($cfg.Error43Fix) { $kept = 'restored before a restart if missing' }
            "  Error 43   : $Error43Value $present in the driver key ($kept)"
        }
        "  Root port  : $($state.RootPort) (PCI bus $($state.BusNumber))"
        foreach ($id in @($state.Siblings)) {
            $flag = 'ok'; if (Test-NodePending $id) { $flag = 'PENDING' }
            "  Sibling    : $id [$flag]"
        }
    }
    "  Power      : $power"
    "  Last check : $($state.LastCheck) trigger=$($state.LastTrigger) health=$($state.LastHealth)"
    "  Failures   : $($state.FailCount) (pending rescan: $($state.PendingRescan))"
    $tasks = @(Get-ScheduledTask -TaskPath $TaskPath -ErrorAction SilentlyContinue)
    if ($tasks.Count -eq 0) { '  Tasks      : not visible (not installed, or run this elevated to see them)' }
    foreach ($t in $tasks) {
        $info = $t | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
        "  Task       : $($t.TaskName) [$($t.State)] last run $($info.LastRunTime) result $($info.LastTaskResult)"
    }
    "  Log        : $LogFile"
    Get-Content $LogFile -Tail 8 -ErrorAction SilentlyContinue | ForEach-Object {
        $line = $_; if ($line.Length -gt 170) { $line = $line.Substring(0, 170) + '...' }
        "    $line"
    }
}

# ------------------------------------------------- install / uninstall ------

function Remove-RecoveryTasks {
    Get-ScheduledTask -TaskPath $TaskPath -ErrorAction SilentlyContinue |
        Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
    # Task of the first version, registered at the root.
    Unregister-ScheduledTask -TaskName 'eGPU-Recover' -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue
}

function New-EventTrigger {
    param([string]$Provider, [int]$EventId)
    $class = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskEventTrigger'
    $trigger = New-CimInstance -CimClass $class -ClientOnly
    $trigger.Enabled = $true
    $trigger.Subscription = "<QueryList><Query Id=`"0`" Path=`"System`"><Select Path=`"System`">*[System[Provider[@Name='$Provider'] and EventID=$EventId]]</Select></Query></QueryList>"
    return $trigger
}

function Install-Recovery {
    # Copies this script to Program Files (not writable by standard users, since
    # the tasks run as SYSTEM), writes its config.json, locks down the data
    # folder and registers the scheduled tasks. Safe to run again to update.
    $target = Join-Path $InstallDir 'Recover-eGPU.ps1'
    $targetConfig = Join-Path $InstallDir 'config.json'
    Write-Log "Installing eGPU-Recover $ScriptVersion"

    # 1. Which card? Explicit ID, else the single candidate, else the installed one.
    $new = Read-ConfigFile $targetConfig          # keeps the settings of a previous install
    $gpu = $GpuInstanceId
    if (-not $gpu) {
        $found = @(Find-EgpuCandidates)
        if ($found.Count -eq 1) { $gpu = [string]$found[0].InstanceId }
        elseif ($new.GpuInstanceId) { $gpu = [string]$new.GpuInstanceId }
        else {
            Write-Log "Cannot pick the eGPU automatically: $($found.Count) candidate(s)."
            foreach ($c in $found) { Write-Log "  $($c.Name) : $($c.InstanceId)" }
            Write-Log 'Run again with -GpuInstanceId "<instance id>".'
            $Run.ExitCode = 1
            return
        }
    }
    Assert-SafeId $gpu
    $device = Get-PnpDevice -InstanceId $gpu -ErrorAction SilentlyContinue
    if (-not $device -or $device.Class -ne 'Display') {
        Write-Log "Not a display adapter known to Windows: $gpu"
        $Run.ExitCode = 1
        return
    }
    Write-Log "  eGPU        : $($device.FriendlyName)"
    Write-Log "                $gpu"

    # 2. Program files + configuration.
    $new.GpuInstanceId = $gpu
    if ($SettleSeconds -ge 0) { $new.SettleSeconds = $SettleSeconds }
    if ($VerifySeconds -ge 0) { $new.VerifySeconds = $VerifySeconds }
    if ($WatchdogMinutes -ge 0) { $new.WatchdogMinutes = $WatchdogMinutes }
    if ($NoNotify) { $new.Notify = $false }
    # Remember that this card runs with the error 43 fix. A previous "yes" is
    # kept: the value may be missing right now, which is when it matters.
    if (Test-Error43Fix $gpu) { $new.Error43Fix = $true }
    if ($new.Error43Fix) { Write-Log "  error 43 fix: $Error43Value will be restored before a restart if it goes missing" }
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    if ($PSCommandPath -ne $target) {
        Copy-Item -Path $PSCommandPath -Destination $target -Force
        $launcher = Join-Path $PSScriptRoot 'egpu.cmd'
        if (Test-Path $launcher) { Copy-Item -Path $launcher -Destination (Join-Path $InstallDir 'egpu.cmd') -Force }
    }
    $new | ConvertTo-Json | Set-Content -Path $targetConfig -Encoding UTF8
    Write-Log "  program     : $InstallDir"

    # 3. Data folder: SYSTEM and Administrators full control, Users read only.
    & icacls.exe $DataDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    Remove-Item (Join-Path $DataDir 'egpu-state.json') -Force -ErrorAction SilentlyContinue   # state file of the first version
    Write-Log "  data folder : $DataDir (users: read only)"

    # 4. Event Log source.
    if (-not [System.Diagnostics.EventLog]::SourceExists($EventSource)) {
        [System.Diagnostics.EventLog]::CreateEventSource($EventSource, 'Application')
    }

    # 5. Scheduled tasks.
    Remove-RecoveryTasks
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $base = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Recover -Trigger {1}'

    # Parallel instances: the "battery" and "mains back" events can arrive close
    # together; the script serialises them with a mutex.
    $powerSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances Parallel -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask -TaskPath $TaskPath -TaskName 'Power' `
        -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ($base -f $target, 'Power')) `
        -Trigger (New-EventTrigger -Provider 'Microsoft-Windows-Kernel-Power' -EventId 105) `
        -Principal $principal -Settings $powerSettings -Force `
        -Description 'Re-initialises the eGPU when mains power comes back after an outage.' | Out-Null
    Write-Log "  task        : ${TaskPath}Power (mains <-> battery switch)"

    if ([int]$new.WatchdogMinutes -gt 0) {
        $periodic = New-ScheduledTaskTrigger -Once -At (Get-Date).Date `
            -RepetitionInterval (New-TimeSpan -Minutes ([int]$new.WatchdogMinutes))
        $resume = New-EventTrigger -Provider 'Microsoft-Windows-Power-Troubleshooter' -EventId 1
        # Not started on battery: the eGPU PSU has no power then anyway.
        $watchSettings = New-ScheduledTaskSettingsSet -DontStopIfGoingOnBatteries `
            -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
        Register-ScheduledTask -TaskPath $TaskPath -TaskName 'Watchdog' `
            -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ($base -f $target, 'Watchdog')) `
            -Trigger @($periodic, $resume) -Principal $principal -Settings $watchSettings -Force `
            -Description 'Checks the eGPU periodically and on resume; recovers it when it is lost.' | Out-Null
        Write-Log "  task        : ${TaskPath}Watchdog (every $($new.WatchdogMinutes) min + resume from sleep)"
    }
    else { Write-Log '  task        : watchdog disabled' }
    Write-Log 'Install done.'
}

function Uninstall-Recovery {
    Remove-RecoveryTasks
    try {
        $svc = New-Object -ComObject Schedule.Service
        $svc.Connect()
        $svc.GetFolder('\').DeleteFolder('eGPU-Recover', 0)
    }
    catch { }
    try { if (Test-Path $InstallDir) { Remove-Item -Recurse -Force $InstallDir } }
    catch { Write-Log "WARNING: could not delete $InstallDir ($($_.Exception.Message))" }
    Write-Log "eGPU-Recover removed (scheduled tasks and program folder). Logs were kept in $DataDir"
}

# ---------------------------------------------------------------- main ------

# Dot-sourced (tests): only the functions above are wanted.
if ($MyInvocation.InvocationName -eq '.') { return }

$cfg = Get-Config

if ($Action -eq 'Detect') { Find-EgpuCandidates; return }
if ($Action -eq 'Probe') {
    $id = Resolve-GpuId (Get-State)
    if (-not $id) { Write-Host 'PROBE Unknown no eGPU identified'; exit 3 }
    Assert-SafeId $id
    Write-Host (Invoke-DxProbe $id)
    exit 0
}
if ($Action -eq 'Status') { Show-Status; return }

if ($DryRun) {
    if ($Action -ne 'Recover') { Write-Host '-DryRun only applies to "recover".'; exit 2 }
    # Changes nothing, so it needs neither elevation, the data folder nor the lock.
    try { Invoke-Recovery }
    catch { Write-Host ("ERROR: {0} (line {1})" -f $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber); exit 1 }
    exit $Run.ExitCode
}

# Everything below changes the system: relaunch elevated when started by hand.
if (-not (Test-Admin)) {
    if ($Trigger -ne 'Manual') { Write-Host "Trigger '$Trigger' must run elevated (scheduled task as SYSTEM)."; exit 2 }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        if ($kv.Value -is [switch]) { if ($kv.Value) { $argList += "-$($kv.Key)" } }
        else { $argList += "-$($kv.Key)"; $argList += "`"$($kv.Value)`"" }
    }
    $before = @(Get-Content $LogFile -ErrorAction SilentlyContinue).Count
    try { $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait -PassThru }
    catch { Write-Host "Elevation was refused or cancelled: nothing was done."; exit 2 }
    # The elevated window is gone: show what it logged.
    Get-Content $LogFile -ErrorAction SilentlyContinue | Select-Object -Skip $before
    exit $p.ExitCode
}

Initialize-DataDir

$mutex = New-Object System.Threading.Mutex($false, 'Global\eGPU-Recover')
$owned = $false
try {
    try { $owned = $mutex.WaitOne([TimeSpan]::FromSeconds(180)) }
    catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Write-Log "[$Trigger] another run is still in progress, giving up."; $Run.ExitCode = 1 }
    else {
        switch ($Action) {
            'Install'   { Install-Recovery }
            'Uninstall' { Uninstall-Recovery }
            default     { Invoke-Recovery }
        }
    }
}
catch {
    Write-Log ("ERROR: {0} (line {1})" -f $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)
    $Run.ExitCode = 1
}
finally {
    if ($owned) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $Run.ExitCode

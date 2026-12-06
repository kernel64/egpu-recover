# Tests for the decision logic of Recover-eGPU.ps1.
# Nothing here touches real devices: Get-PnpDevice, Get-PnpDeviceProperty, pnputil,
# nvidia-smi, the audio service, the power state and the clock waits are all faked.
# Requires Pester 5 or later. Run with tests\Run-Tests.ps1.

Describe 'Recover-eGPU' {

    BeforeAll {
        $dataDir = Join-Path $TestDrive 'data'
        New-Item -ItemType Directory -Force -Path $dataDir | Out-Null

        # Dot-sourcing loads the functions without running the script.
        . (Join-Path $PSScriptRoot '..\Recover-eGPU.ps1') -DataDir $dataDir -ConfigPath (Join-Path $TestDrive 'config.json')

        $GPU = 'PCI\VEN_10DE&DEV_2F04&SUBSYS_53221462&REV_A1\SERIAL01'
        $AUD = 'PCI\VEN_10DE&DEV_2F80&SUBSYS_000010DE&REV_A1\4&1&0&01E8'
        $HDA = 'HDAUDIO\FUNC_01&VEN_10DE&DEV_00AF\5&1&0&0001'
        $PORT = 'PCI\VEN_8086&DEV_43B0&SUBSYS_0A701028&REV_11\3&1&0&E8'
        $IGPU = 'PCI\VEN_8086&DEV_9A60&SUBSYS_0A701028&REV_01\3&1&0&10'
        $DGPU = 'PCI\VEN_10DE&DEV_2560&SUBSYS_0A701028&REV_A1\4&2&0&0008'
        $ROOT = 'ACPI\PNP0A08\0'
        $GPUKEY = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0002'

        $SmiHealthy = @{ ExitCode = 0; Output = '00000000:2D:00.0, NVIDIA GeForce RTX 5070' }
        $SmiLost = @{ ExitCode = 15; Output = 'Unable to determine the device handle for gpu 0000:2D:00.0: GPU is lost. Reboot the system to recover this GPU' }
        $SmiMismatch = @{ ExitCode = 18; Output = 'Failed to initialize NVML: Driver/library version mismatch' }

        function New-Device {
            param($Id, $Name, $Class, $Parent, $Bus = 0)
            return @{
                InstanceId = $Id; FriendlyName = $Name; Class = $Class; Parent = $Parent; Bus = $Bus
                Present = $true; Status = 'OK'; Problem = 'CM_PROB_NONE'; DevNodeStatus = 0x180200A
                Driver = ''
            }
        }

        # The fake machine: a laptop with an integrated GPU, a disabled internal
        # NVIDIA GPU, and the eGPU (GPU + HDMI audio function) alone on a root port.
        function Reset-World {
            $devices = @{}
            foreach ($d in @(
                    (New-Device $IGPU 'Intel(R) UHD Graphics' 'Display' $ROOT),
                    (New-Device $DGPU 'NVIDIA GeForce RTX 3060 Laptop GPU' 'Display' 'PCI\VEN_8086&DEV_4C01\3&1&0&08' 1),
                    (New-Device $PORT 'PCI Express Root Port #9' 'System' $ROOT),
                    (New-Device $GPU 'NVIDIA GeForce RTX 5070' 'Display' $PORT 45),
                    (New-Device $AUD 'High Definition Audio Controller' 'System' $PORT 45),
                    (New-Device $HDA 'NVIDIA High Definition Audio' 'MEDIA' $AUD))) {
                $devices[$d.InstanceId] = $d
            }
            $devices[$DGPU].Status = 'Error'
            $devices[$DGPU].Problem = 'CM_PROB_DISABLED'
            $devices[$GPU].Driver = '{4d36e968-e325-11ce-bfc1-08002be10318}\0002'
            $global:W = @{
                Devices     = $devices
                Reg         = @{}                                          # "<key path>|<value name>" -> data
                Smi         = $SmiHealthy
                SmiQueue    = New-Object System.Collections.ArrayList      # answers served before Smi
                SmiCalls    = 0
                Dx          = @{ ExitCode = 0; Output = 'PROBE Healthy AMD Radeon RX 9070' }
                DxCalls     = 0
                Calls       = New-Object System.Collections.ArrayList      # pnputil command lines
                OnPnp       = { param($a) [pscustomobject]@{ ExitCode = 0; Output = 'ok' } }
                Log         = New-Object System.Collections.ArrayList
                Notices     = New-Object System.Collections.ArrayList
                OnAC        = $true
                AudioStops  = 0
                AudioStarts = 0
            }
        }

        function Get-Calls { param([string]$Like = '*') return @($global:W.Calls | Where-Object { $_ -like $Like }) }

        Mock Get-PnpDevice {
            if ($InstanceId) {
                $d = $global:W.Devices[[string]$InstanceId]
                if ($d) { return [pscustomobject]$d }
                return $null
            }
            foreach ($d in $global:W.Devices.Values) {
                if ($Class -and $d.Class -ne [string]$Class) { continue }
                if ($PresentOnly -and -not $d.Present) { continue }
                [pscustomobject]$d
            }
        }
        Mock Get-PnpDeviceProperty {
            $d = $global:W.Devices[[string]$InstanceId]
            if (-not $d) { return $null }
            $value = $null
            switch ([string]$KeyName) {
                'DEVPKEY_Device_Parent' { $value = $d.Parent }
                'DEVPKEY_Device_BusNumber' { $value = $d.Bus }
                'DEVPKEY_Device_DevNodeStatus' { $value = $d.DevNodeStatus }
                'DEVPKEY_Device_Driver' { $value = $d.Driver }
                'DEVPKEY_Device_Children' {
                    $value = @($global:W.Devices.Values |
                            Where-Object { $_.Parent -eq $d.InstanceId -and $_.Present } |
                            ForEach-Object { $_.InstanceId })
                }
            }
            return [pscustomobject]@{ Data = $value }
        }
        Mock Invoke-Tool {
            if ($Exe -like '*nvidia-smi.exe') {
                $global:W.SmiCalls++
                if ($global:W.SmiQueue.Count -gt 0) {
                    $next = $global:W.SmiQueue[0]
                    $global:W.SmiQueue.RemoveAt(0)
                    return [pscustomobject]$next
                }
                return [pscustomobject]$global:W.Smi
            }
            if ($Exe -like '*powershell.exe') {
                $global:W.DxCalls++
                return [pscustomobject]$global:W.Dx
            }
            [void]$global:W.Calls.Add($Arguments)
            return (& $global:W.OnPnp $Arguments)
        }
        Mock Get-NvidiaSmiPath { 'C:\fake\nvidia-smi.exe' }
        Mock Get-DriverKeyValue { $global:W.Reg["$Path|$Name"] }
        Mock Set-DriverKeyValue { $global:W.Reg["$Path|$Name"] = $Value }
        Mock Write-Log { [void]$global:W.Log.Add($Message) }
        Mock Send-Notice { [void]$global:W.Notices.Add("$Level|$Text") }
        Mock Test-OnAC { $global:W.OnAC }
        Mock Start-Sleep { }
        Mock Stop-Service { $global:W.AudioStops++ }
        Mock Start-Service { $global:W.AudioStarts++ }
        Mock Get-Process { $null }
        Mock Stop-Process { }
    }

    BeforeEach {
        Reset-World
        Remove-Item $StateFile -Force -ErrorAction SilentlyContinue
        $Run.ExitCode = 0
        $Run.LastProbe = ''
        $cfg = Read-ConfigFile ''
        $cfg.VerifySeconds = 0          # Wait-Healthy probes exactly once
        $Trigger = 'Manual'; $Stage = 'auto'; $Force = $false; $DryRun = $false
    }

    AfterAll { Remove-Variable -Name W -Scope Global -ErrorAction SilentlyContinue }

    Context 'Assert-SafeId' {
        It 'accepts a real device instance ID' {
            { Assert-SafeId $GPU } | Should -Not -Throw
            { Assert-SafeId 'ACPI\PNP0A08\0' } | Should -Not -Throw
        }
        It 'rejects an ID that could break out of the command line' {
            { Assert-SafeId 'PCI\VEN_10DE" /reboot' } | Should -Throw
            { Assert-SafeId 'PCI\VEN_10DE DEV' } | Should -Throw
            { Assert-SafeId '' } | Should -Throw
        }
    }

    Context 'Find-EgpuCandidates' {
        It 'keeps only the eGPU: integrated GPU and disabled internal GPU are ignored' {
            $found = @(Find-EgpuCandidates)
            $found.Count | Should -Be 1
            $found[0].InstanceId | Should -Be $GPU
            $found[0].RootPort | Should -Be $PORT
        }
        It 'drops the laptop GPU when the internal GPU is enabled too' {
            $global:W.Devices[$DGPU].Status = 'OK'
            $global:W.Devices[$DGPU].Problem = 'CM_PROB_NONE'
            $found = @(Find-EgpuCandidates)
            $found.Count | Should -Be 1
            $found[0].InstanceId | Should -Be $GPU
        }
        It 'reports several candidates when two desktop cards are present' {
            $global:W.Devices[$DGPU].Status = 'OK'
            $global:W.Devices[$DGPU].Problem = 'CM_PROB_NONE'
            $global:W.Devices[$DGPU].FriendlyName = 'NVIDIA GeForce RTX 4080'
            @(Find-EgpuCandidates).Count | Should -Be 2
        }
        It 'finds nothing when the eGPU is not connected' {
            $global:W.Devices[$GPU].Present = $false
            @(Find-EgpuCandidates).Count | Should -Be 0
        }
    }

    Context 'Get-Health' {
        BeforeEach { $state = Get-State; $state.Gpu = $GPU; $state.BusNumber = 45 }

        It 'is Healthy when nvidia-smi lists the card on its bus' {
            Get-Health $state | Should -Be 'Healthy'
        }
        It 'is Lost when nvidia-smi says the GPU is lost' {
            $global:W.Smi = $SmiLost
            Get-Health $state | Should -Be 'Lost'
        }
        It 'is Unknown when the probe fails for another reason (driver update)' {
            $global:W.Smi = $SmiMismatch
            Get-Health $state | Should -Be 'Unknown'
        }
        It 'is Unknown when nvidia-smi succeeds but does not list the card' {
            $global:W.Smi = @{ ExitCode = 0; Output = '00000000:01:00.0, NVIDIA GeForce RTX 3060 Laptop GPU' }
            Get-Health $state | Should -Be 'Unknown'
        }
        It 'is Absent when the device node is gone, without probing' {
            $global:W.Devices[$GPU].Present = $false
            Get-Health $state | Should -Be 'Absent'
            $global:W.SmiCalls | Should -Be 0
        }
        It 'is Disabled when the user disabled the card' {
            $global:W.Devices[$GPU].Status = 'Error'
            $global:W.Devices[$GPU].Problem = 'CM_PROB_DISABLED'
            Get-Health $state | Should -Be 'Disabled'
        }
        It 'is Error when Windows reports a problem code' {
            $global:W.Devices[$GPU].Status = 'Error'
            $global:W.Devices[$GPU].Problem = 'CM_PROB_FAILED_POST_START'
            Get-Health $state | Should -Be 'Error'
        }
        It 'uses nvidia-smi, not the DirectX probe, for an NVIDIA card' {
            Get-Health $state | Should -Be 'Healthy'
            $global:W.DxCalls | Should -Be 0
        }
    }

    Context 'Get-Health for a non-NVIDIA card (DirectX probe)' {
        BeforeEach {
            $amd = 'PCI\VEN_1002&DEV_7550&SUBSYS_00000000&REV_C0\SERIAL02'
            $global:W.Devices[$amd] = New-Device $amd 'AMD Radeon RX 9070' 'Display' $PORT 45
            $state = Get-State; $state.Gpu = $amd; $state.BusNumber = 45
        }

        It 'is Healthy when the probe says so, without calling nvidia-smi' {
            Get-Health $state | Should -Be 'Healthy'
            $global:W.DxCalls | Should -Be 1
            $global:W.SmiCalls | Should -Be 0
        }
        It 'is Lost when the GPU does not answer the probe' {
            $global:W.Dx = @{ ExitCode = 0; Output = 'PROBE Lost no answer from the GPU within 5000 ms on AMD Radeon RX 9070' }
            Get-Health $state | Should -Be 'Lost'
        }
        It 'is Unknown when the probe cannot tell' {
            $global:W.Dx = @{ ExitCode = 0; Output = 'PROBE Unknown adapter not listed by DXGI' }
            Get-Health $state | Should -Be 'Unknown'
        }
        It 'is Unknown when the probe crashes or hangs' {
            $global:W.Dx = @{ ExitCode = -999; Output = 'TIMEOUT after 40s' }
            Get-Health $state | Should -Be 'Unknown'
            $global:W.Dx = @{ ExitCode = -1073741819; Output = '' }
            Get-Health $state | Should -Be 'Unknown'
        }
        It 'is not probed when Windows already reports a problem' {
            $global:W.Devices[$amd].Status = 'Error'
            $global:W.Devices[$amd].Problem = 'CM_PROB_FAILED_POST_START'
            Get-Health $state | Should -Be 'Error'
            $global:W.DxCalls | Should -Be 0
        }
        It 'recovers a lost card with a restart, then sees it healthy again' {
            $cfg.GpuInstanceId = $amd
            $global:W.Dx = @{ ExitCode = 0; Output = 'PROBE Lost device removed 0x887A0005 on AMD Radeon RX 9070' }
            $global:W.OnPnp = {
                param($a)
                if ($a -like '/restart-device*DEV_7550*') { $global:W.Dx = @{ ExitCode = 0; Output = 'PROBE Healthy AMD Radeon RX 9070' } }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Invoke-Recovery
            $global:W.Calls[0] | Should -BeLike '/restart-device*DEV_7550*'
            (Get-Calls '/remove-device*DEV_7550*').Count | Should -Be 0
            $global:W.Reg.Count | Should -Be 0
            $Run.ExitCode | Should -Be 0
        }
    }

    Context 'Invoke-DxProbe' {
        It 'answers Unknown for an ID it cannot parse, without loading DirectX' {
            Invoke-DxProbe 'ACPI\PNP0A08\0' | Should -Be 'PROBE Unknown not a PCI instance ID'
        }
    }

    Context 'Test-Backoff' {
        It 'does not hold back when nothing failed' {
            Test-Backoff @{ FailCount = 0; LastAttempt = '' } | Should -BeFalse
        }
        It 'waits 5 minutes after the first failure' {
            Test-Backoff @{ FailCount = 1; LastAttempt = (Get-Date).AddMinutes(-2).ToString('yyyyMMddHHmmss') } | Should -BeTrue
            Test-Backoff @{ FailCount = 1; LastAttempt = (Get-Date).AddMinutes(-6).ToString('yyyyMMddHHmmss') } | Should -BeFalse
        }
        It 'waits 15 minutes after the second failure' {
            Test-Backoff @{ FailCount = 2; LastAttempt = (Get-Date).AddMinutes(-10).ToString('yyyyMMddHHmmss') } | Should -BeTrue
            Test-Backoff @{ FailCount = 2; LastAttempt = (Get-Date).AddMinutes(-16).ToString('yyyyMMddHHmmss') } | Should -BeFalse
        }
        It 'gives up after 5 failures' {
            Test-Backoff @{ FailCount = 5; LastAttempt = (Get-Date).AddHours(-3).ToString('yyyyMMddHHmmss') } | Should -BeTrue
        }
    }

    Context 'State file' {
        It 'round-trips, keeping a single sibling as a list' {
            $state = Get-State
            $state.Gpu = $GPU; $state.Siblings = @($AUD); $state.FailCount = 2; $state.LastAttempt = Get-Stamp
            Save-State $state
            $back = Get-State
            $back.Gpu | Should -Be $GPU
            @($back.Siblings).Count | Should -Be 1
            $back.Siblings[0] | Should -Be $AUD
            $back.FailCount | Should -Be 2
        }
        It 'forgets failures older than a day' {
            $state = Get-State
            $state.FailCount = 5; $state.PendingRescan = $true
            $state.LastAttempt = (Get-Date).AddHours(-30).ToString('yyyyMMddHHmmss')
            Save-State $state
            $back = Get-State
            $back.FailCount | Should -Be 0
            $back.PendingRescan | Should -BeFalse
        }
        It 'is not written during a dry run' {
            $DryRun = $true
            Save-State (Get-State)
            Test-Path $StateFile | Should -BeFalse
        }
    }

    Context 'Restart-Node' {
        It 'only restarts when the restart succeeds' {
            Restart-Node $AUD | Should -BeTrue
            $global:W.Calls.Count | Should -Be 1
            $global:W.Calls[0] | Should -BeLike '/restart-device*'
            $global:W.AudioStops | Should -Be 0
        }
        It 'falls back to remove + rescan when the restart is vetoed, with the audio service stopped around it' {
            $global:W.OnPnp = {
                param($a)
                $aud = $global:W.Devices['PCI\VEN_10DE&DEV_2F80&SUBSYS_000010DE&REV_A1\4&1&0&01E8']
                if ($a -like '/restart-device*') { $aud.DevNodeStatus = 0x180210A; return [pscustomobject]@{ ExitCode = 3010; Output = 'reboot required' } }
                if ($a -like '/remove-device*') { $aud.Present = $false }
                if ($a -like '/scan-devices*') { $aud.Present = $true; $aud.DevNodeStatus = 0x180200A }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Restart-Node $AUD | Should -BeTrue
            $global:W.Calls[0] | Should -BeLike '/restart-device*'
            $global:W.Calls[1] | Should -BeLike '/remove-device*/subtree'
            $global:W.Calls[2] | Should -Be '/scan-devices'
            $global:W.AudioStops | Should -Be 1
            $global:W.AudioStarts | Should -Be 1
        }
        It 'restarts the audio service even when the removal throws' {
            $global:W.OnPnp = {
                param($a)
                if ($a -like '/restart-device*') { return [pscustomobject]@{ ExitCode = 50; Output = 'pending reboot' } }
                throw 'pnputil crashed'
            }
            { Restart-Node $AUD } | Should -Throw
            $global:W.AudioStarts | Should -Be 1
        }
        It 'does not touch the audio service for a node without audio below it' {
            $usb = 'PCI\VEN_10DE&DEV_2F81&SUBSYS_000010DE&REV_A1\4&1&0&02E8'
            $global:W.Devices[$usb] = New-Device $usb 'USB xHCI Host Controller' 'USB' $PORT 45
            $global:W.OnPnp = {
                param($a)
                if ($a -like '/restart-device*') { return [pscustomobject]@{ ExitCode = 3010; Output = 'reboot required' } }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            [void](Restart-Node $usb)
            (Get-Calls '/remove-device*').Count | Should -Be 1
            $global:W.AudioStops | Should -Be 0
        }
        It 'never removes the node of a display adapter, even when its restart is vetoed' {
            $global:W.OnPnp = {
                param($a)
                if ($a -like '/restart-device*') { return [pscustomobject]@{ ExitCode = 3010; Output = 'reboot required' } }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Restart-Node $GPU | Should -BeFalse
            (Get-Calls '/remove-device*').Count | Should -Be 0
            (Get-Calls '/scan-devices').Count | Should -Be 0
            ($global:W.Log -join "`n") | Should -Match 'never removed'
        }
    }

    Context 'Error 43 fix' {
        It 'reads the value from the driver key of the card' {
            Test-Error43Fix $GPU | Should -BeFalse
            $global:W.Reg["$GPUKEY|RM1774520"] = 1
            Test-Error43Fix $GPU | Should -BeTrue
        }
        It 'is not found on a device without a driver key' {
            Test-Error43Fix $AUD | Should -BeFalse
        }
        It 'puts the value back when install recorded it and it is missing' {
            $cfg.Error43Fix = $true
            Restore-Error43Fix $GPU
            $global:W.Reg["$GPUKEY|RM1774520"] | Should -Be 1
        }
        It 'writes nothing on a machine that never had the value' {
            Restore-Error43Fix $GPU
            $global:W.Reg.Count | Should -Be 0
        }
        It 'leaves a value that is already there alone' {
            $cfg.Error43Fix = $true
            $global:W.Reg["$GPUKEY|RM1774520"] = 1
            Restore-Error43Fix $GPU
            Should -Invoke Set-DriverKeyValue -Times 0 -Exactly
        }
        It 'writes nothing in a dry run' {
            $cfg.Error43Fix = $true; $DryRun = $true
            Restore-Error43Fix $GPU
            $global:W.Reg.Count | Should -Be 0
            ($global:W.Log -join "`n") | Should -Match '\[dry-run\] restore RM1774520'
        }
        It 'is only meant for NVIDIA cards' {
            $cfg.Error43Fix = $true
            $amd = 'PCI\VEN_1002&DEV_7550&SUBSYS_00000000&REV_C0\SERIAL02'
            $global:W.Devices[$amd] = New-Device $amd 'AMD Radeon RX 9070' 'Display' $PORT 45
            $global:W.Devices[$amd].Driver = '{4d36e968-e325-11ce-bfc1-08002be10318}\0005'
            Restore-Error43Fix $amd
            $global:W.Reg.Count | Should -Be 0
        }
    }

    Context 'Invoke-StageRootPort' {
        BeforeEach { $state = Get-State; $state.Gpu = $GPU; $state.RootPort = $PORT; $state.Siblings = @($AUD) }

        It 'refuses when the root port hosts a foreign device' {
            $ssd = 'PCI\VEN_144D&DEV_A80A&SUBSYS_00000000&REV_00\SSD01'
            $global:W.Devices[$ssd] = New-Device $ssd 'NVMe SSD' 'SCSIAdapter' $PORT 45
            Invoke-StageRootPort $state
            $global:W.Calls.Count | Should -Be 0
            ($global:W.Log -join "`n") | Should -Match 'refused'
        }
        It 'refuses when the parent is not a PCI bridge' {
            $state.RootPort = $ROOT
            Invoke-StageRootPort $state
            $global:W.Calls.Count | Should -Be 0
        }
        It 'disables, enables and rescans, and leaves no re-enable marker behind' {
            Invoke-StageRootPort $state
            $global:W.Calls[0] | Should -BeLike "/disable-device*"
            $global:W.Calls[1] | Should -BeLike "/enable-device*"
            $global:W.Calls[2] | Should -Be '/scan-devices'
            (Get-State).RootPortToReenable | Should -Be ''
            $global:W.AudioStops | Should -Be 1
            $global:W.AudioStarts | Should -Be 1
        }
        It 'keeps the re-enable marker on disk if the run dies between disable and enable' {
            $global:W.OnPnp = {
                param($a)
                if ($a -like '/enable-device*') { throw 'killed' }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            { Invoke-StageRootPort $state } | Should -Throw
            (Get-State).RootPortToReenable | Should -Be $PORT
        }
    }

    Context 'Invoke-Recovery: cases where nothing must be touched' {
        It 'does nothing on battery (Power trigger)' {
            $Trigger = 'Power'; $global:W.OnAC = $false; $global:W.Smi = $SmiLost
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 0
            $global:W.SmiCalls | Should -Be 0
        }
        It 'does nothing and logs nothing when the watchdog finds the card healthy' {
            $Trigger = 'Watchdog'
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 0
            $global:W.Log.Count | Should -Be 0
            (Get-State).LastHealth | Should -Be 'Healthy'
        }
        It 'leaves a card disabled by the user alone, even with -Force' {
            $Force = $true; $cfg.GpuInstanceId = $GPU      # configured, as after "install"
            $global:W.Devices[$GPU].Status = 'Error'
            $global:W.Devices[$GPU].Problem = 'CM_PROB_DISABLED'
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 0
            ($global:W.Log -join "`n") | Should -Match 'disabled in Device Manager'
        }
        It 'does nothing when the probe result is unknown' {
            $Trigger = 'Watchdog'; $global:W.Smi = $SmiMismatch
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 0
            ($global:W.Log -join "`n") | Should -Match 'unknown'
        }
        It 'does nothing when the eGPU is simply not connected' {
            $Trigger = 'Power'; $cfg.GpuInstanceId = $GPU
            $global:W.Devices[$GPU].Present = $false
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 0
        }
        It 'treats a lost reading that clears on the second probe as transient (watchdog)' {
            $Trigger = 'Watchdog'
            [void]$global:W.SmiQueue.Add($SmiLost)
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 0
            ($global:W.Log -join "`n") | Should -Match 'transient'
        }
        It 'changes nothing in a dry run, even forced' {
            $DryRun = $true; $Force = $true
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 0
            $global:W.AudioStops | Should -Be 0
            ($global:W.Log -join "`n") | Should -Match '\[dry-run\] pnputil /restart-device'
            ($global:W.Log -join "`n") | Should -Not -Match 'remove-device|disable-device'
            Test-Path $StateFile | Should -BeFalse
        }
        It 'reports an error when no eGPU can be identified (manual run)' {
            $global:W.Devices[$GPU].Present = $false
            Invoke-Recovery
            $Run.ExitCode | Should -Be 3
            $global:W.Calls.Count | Should -Be 0
        }
    }

    Context 'Invoke-Recovery: recovering a lost card' {
        BeforeEach { $global:W.Smi = $SmiLost }

        It 'recovers with stage 1, then restarts the sibling audio function' {
            $global:W.OnPnp = {
                param($a)
                if ($a -like '/restart-device*DEV_2F04*') { $global:W.Smi = @{ ExitCode = 0; Output = '00000000:2D:00.0, NVIDIA GeForce RTX 5070' } }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 2
            $global:W.Calls[0] | Should -BeLike '/restart-device*DEV_2F04*'
            $global:W.Calls[1] | Should -BeLike '/restart-device*DEV_2F80*'
            $Run.ExitCode | Should -Be 0
            $global:W.Notices.Count | Should -Be 1
            $global:W.Notices[0] | Should -BeLike 'Information|*'
            (Get-State).FailCount | Should -Be 0
        }
        It 'waits for the PSU to settle before acting on a power event' {
            $Trigger = 'Power'; $cfg.SettleSeconds = 10
            $global:W.OnPnp = {
                param($a)
                $global:W.Smi = @{ ExitCode = 0; Output = '00000000:2D:00.0, NVIDIA GeForce RTX 5070' }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Invoke-Recovery
            Should -Invoke Start-Sleep -ParameterFilter { $Seconds -eq 10 } -Times 1 -Exactly
            (Get-Calls '/restart-device*').Count | Should -BeGreaterThan 0
        }
        It 'only restarts the card when that does not help: no removal, no root port cycle' {
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 1
            $global:W.Calls[0] | Should -BeLike '/restart-device*DEV_2F04*'
            $global:W.AudioStops | Should -Be 0
            $Run.ExitCode | Should -Be 1
            (Get-State).FailCount | Should -Be 1
            $global:W.Notices.Count | Should -Be 1
            $global:W.Notices[0] | Should -BeLike 'Error|*'
        }
        It 'restores the error 43 fix before restarting a card stuck in Code 43' {
            $cfg.Error43Fix = $true; $cfg.GpuInstanceId = $GPU
            $global:W.Smi = @{ ExitCode = 0; Output = '00000000:2D:00.0, NVIDIA GeForce RTX 5070' }
            $global:W.Devices[$GPU].Status = 'Error'
            $global:W.Devices[$GPU].Problem = 'CM_PROB_FAILED_POST_START'
            $global:W.OnPnp = {
                param($a)
                # The driver only starts the card when the value is already in the key.
                $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0002|RM1774520'
                if ($a -like '/restart-device*DEV_2F04*' -and $global:W.Reg[$key] -eq 1) {
                    $gpu = $global:W.Devices['PCI\VEN_10DE&DEV_2F04&SUBSYS_53221462&REV_A1\SERIAL01']
                    $gpu.Status = 'OK'; $gpu.Problem = 'CM_PROB_NONE'
                }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Invoke-Recovery
            $global:W.Reg["$GPUKEY|RM1774520"] | Should -Be 1
            $Run.ExitCode | Should -Be 0
            (Get-Calls '/remove-device*DEV_2F04*').Count | Should -Be 0
            $global:W.Notices[0] | Should -BeLike 'Information|*'
        }
        It 'does not write the error 43 fix when install never saw it' {
            $cfg.GpuInstanceId = $GPU
            $global:W.Devices[$GPU].Status = 'Error'
            $global:W.Devices[$GPU].Problem = 'CM_PROB_FAILED_POST_START'
            Invoke-Recovery
            $global:W.Reg.Count | Should -Be 0
            $Run.ExitCode | Should -Be 1
        }
        It 'holds the watchdog back after a failure, but not a power event' {
            Invoke-Recovery                                  # fails: FailCount = 1
            $global:W.Calls.Clear()

            $Trigger = 'Watchdog'
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 0             # backoff

            $Trigger = 'Power'
            Invoke-Recovery
            $global:W.Calls.Count | Should -BeGreaterThan 0  # a power event always retries
            (Get-State).FailCount | Should -Be 2
            $global:W.Notices.Count | Should -Be 1           # no second popup for the same incident
        }
        It 'cycles the root port only when asked with -Stage rootport' {
            $Stage = 'rootport'
            Invoke-Recovery
            (Get-Calls '/restart-device*DEV_2F04*').Count | Should -Be 0
            (Get-Calls '/remove-device*').Count | Should -Be 0
            (Get-Calls '/disable-device*DEV_43B0*').Count | Should -Be 1
            (Get-Calls '/enable-device*DEV_43B0*').Count | Should -Be 1
            $Run.ExitCode | Should -Be 1
        }
        It 'keeps rescanning cheaply while the nodes are gone, and recovers when the card answers again' {
            # A root port cycle failed earlier: the card is absent, a rescan is pending.
            $state = Get-State
            $state.Gpu = $GPU; $state.RootPort = $PORT; $state.Siblings = @($AUD); $state.BusNumber = 45
            $state.PendingRescan = $true; $state.FailCount = 1; $state.LastAttempt = Get-Stamp
            Save-State $state
            $cfg.GpuInstanceId = $GPU
            $global:W.Devices[$GPU].Present = $false
            $global:W.Devices[$AUD].Present = $false
            $global:W.OnPnp = {
                param($a)
                if ($a -eq '/scan-devices') {
                    foreach ($d in $global:W.Devices.Values) { $d.Present = $true }
                    $global:W.Smi = @{ ExitCode = 0; Output = '00000000:2D:00.0, NVIDIA GeForce RTX 5070' }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            $Trigger = 'Watchdog'
            Invoke-Recovery
            $global:W.Calls.Count | Should -Be 1
            $global:W.Calls[0] | Should -Be '/scan-devices'
            $global:W.AudioStops | Should -Be 0
            (Get-State).PendingRescan | Should -BeFalse
            (Get-State).FailCount | Should -Be 0
        }
    }

    Context 'Invoke-Recovery: other repairs' {
        It 're-enables a root port left disabled by an interrupted run before anything else' {
            $state = Get-State
            $state.RootPortToReenable = $PORT
            Save-State $state
            Invoke-Recovery
            $global:W.Calls[0] | Should -BeLike '/enable-device*DEV_43B0*'
            (Get-State).RootPortToReenable | Should -Be ''
        }
        It 'repairs a sibling stuck in "restart pending" while the GPU is healthy' {
            $global:W.Devices[$AUD].DevNodeStatus = 0x180210A
            $global:W.OnPnp = {
                param($a)
                $aud = $global:W.Devices['PCI\VEN_10DE&DEV_2F80&SUBSYS_000010DE&REV_A1\4&1&0&01E8']
                if ($a -like '/restart-device*') { return [pscustomobject]@{ ExitCode = 50; Output = 'pending reboot' } }
                if ($a -like '/remove-device*') { $aud.Present = $false }
                if ($a -like '/scan-devices*') { $aud.Present = $true; $aud.DevNodeStatus = 0x180200A }
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Invoke-Recovery
            (Get-Calls '/restart-device*DEV_2F04*').Count | Should -Be 0     # the healthy GPU is not touched
            (Get-Calls '/remove-device*DEV_2F80*').Count | Should -Be 1
            $Run.ExitCode | Should -Be 0
            $global:W.Notices[0] | Should -BeLike 'Information|*'
        }
        It 'never passes an unsafe instance ID to pnputil' {
            $cfg.GpuInstanceId = 'PCI\VEN_10DE&DEV_2F04" /reboot'
            { Invoke-Recovery } | Should -Throw
            $global:W.Calls.Count | Should -Be 0
        }
    }
}

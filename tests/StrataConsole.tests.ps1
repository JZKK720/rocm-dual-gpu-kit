# tests/StrataConsole.tests.ps1
# Hardware-free, mutation-free tests for strata-console.ps1, its pure core
# (scripts/strata-console-core.ps1) and the dsv41 load-headroom gate
# (bench/dsv41/preflight-dsv41.ps1). No server, no GPU, no DXGI call.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    . (Join-Path $RepoRoot 'scripts\strata-console-core.ps1')

    # The gate defines only functions at the top plus a main body; extract the
    # pure verdict function (Get-Dsv41GateVerdict) by dot-sourcing the file's
    # function block only (same technique as OpsScripts.tests.ps1).
    $gatePath = Join-Path $RepoRoot 'bench\dsv41\preflight-dsv41.ps1'
    $gateText = Get-Content $gatePath -Raw
    $m = [regex]::Match($gateText, '(?s)function\s+Get-Dsv41GateVerdict\s*\{')
    $depth = 0
    for ($i = $m.Index + $m.Length - 1; $i -lt $gateText.Length; $i++) {
        if ($gateText[$i] -eq '{') { $depth++ }
        elseif ($gateText[$i] -eq '}') { $depth--; if ($depth -eq 0) { break } }
    }
    . ([scriptblock]::Create($gateText.Substring($m.Index, $i - $m.Index + 1)))
}

Describe 'strata-console-core: the three roles' {
    It 'the role table carries qwen4-balanced (primary), qwen4-ultra (split) and dsv41, in that order' {
        $t = Get-StrataRoleTable
        @($t.Keys) | Should -Be @('qwen4-balanced', 'qwen4-ultra', 'dsv41')
        $t['qwen4-balanced'].Family | Should -Be 'qwen4-35b-a3b'
        $t['qwen4-balanced'].Model | Should -Be 'balanced'
        $t['qwen4-balanced'].Gpu | Should -Be '1'
        $t['qwen4-balanced'].Context | Should -Be '256k'
        $t['qwen4-balanced'].Primary | Should -BeTrue
        $t['qwen4-ultra'].Family | Should -Be 'qwen4-35b-a3b'
        $t['qwen4-ultra'].Model | Should -Be 'ultra'
        $t['qwen4-ultra'].Gpu | Should -Be '0,1'
        $t['qwen4-ultra'].Context | Should -Be '1m'
        $t['dsv41'].Family | Should -Be 'deepseek41'
        $t['dsv41'].Gpu | Should -Be '0,1'
        $t['dsv41'].Model | Should -Be 'GSQ-RCO-IQ1_S'
        $t['dsv41'].NeedsDsv41Gate | Should -BeTrue
    }

    It 'exactly one role is the primary' {
        $t = Get-StrataRoleTable
        @($t.Keys | Where-Object { $t[$_].Primary }) | Should -Be @('qwen4-balanced')
    }

    It 'Test-StrataDiscreteGpu finds the discrete card and never the 8060S aperture' {
        $two = @([pscustomobject]@{ Index = 0; Name = '8060S'; GiB = 107.6 }, [pscustomobject]@{ Index = 1; Name = '7900 XTX'; GiB = 24 })
        $one = @([pscustomobject]@{ Index = 0; Name = '8060S'; GiB = 107.6 })
        Test-StrataDiscreteGpu -Devices $two | Should -BeTrue
        Test-StrataDiscreteGpu -Devices $one | Should -BeFalse
        Test-StrataDiscreteGpu -Devices @() | Should -BeFalse
    }

    It 'Get-StrataRolePlan keeps Ultra split with the XTX and falls back to the 8060S alone without it' {
        $t = Get-StrataRoleTable
        $with = Get-StrataRolePlan -Role $t['qwen4-ultra'] -HasDiscreteGpu $true
        $with.Gpu | Should -Be '0,1'
        $with.Mode | Should -Be 'as-is'
        $without = Get-StrataRolePlan -Role $t['qwen4-ultra'] -HasDiscreteGpu $false
        $without.Gpu | Should -Be '0'
        $without.Mode | Should -Be 'igpu-fallback'
        $without.Message | Should -Match '8060S'
    }

    It 'Get-StrataRolePlan refuses balanced and dsv41 without the XTX instead of running them on the 8060S' {
        $t = Get-StrataRoleTable
        (Get-StrataRolePlan -Role $t['qwen4-balanced'] -HasDiscreteGpu $false).Mode | Should -Be 'unavailable'
        (Get-StrataRolePlan -Role $t['qwen4-balanced'] -HasDiscreteGpu $false).Message | Should -Match 'pinned to the RX 7900 XTX'
        (Get-StrataRolePlan -Role $t['dsv41'] -HasDiscreteGpu $false).Mode | Should -Be 'unavailable'
        (Get-StrataRolePlan -Role $t['qwen4-balanced'] -HasDiscreteGpu $true).Mode | Should -Be 'as-is'
        (Get-StrataRolePlan -Role $t['dsv41'] -HasDiscreteGpu $true).Mode | Should -Be 'as-is'
    }

    It 'New-StrataLaunchArgs -Gpu overrides the role card list for a fallback launch' {
        $t = Get-StrataRoleTable
        $a = (New-StrataLaunchArgs -ProfileDef $t['qwen4-ultra'] -StrataRoot 'C:\Strata\repo' -Gpu '0' -Plan) -join ' '
        $a | Should -Match '--gpu 0 --context 1m'
        $a | Should -Not -Match '--gpu 0,1'
        $d = (New-StrataLaunchArgs -ProfileDef $t['qwen4-ultra'] -StrataRoot 'C:\Strata\repo' -Plan) -join ' '
        $d | Should -Match '--gpu 0,1'
    }

    It 'the dsv41 role plans for both cards at 128K inside the gate' {
        $t = Get-StrataRoleTable
        $a = (New-StrataLaunchArgs -ProfileDef $t['dsv41'] -StrataRoot 'C:\Strata\repo' -Plan) -join ' '
        $a | Should -Match '--family deepseek41 --model GSQ-RCO-IQ1_S --gpu 0,1 --context 128k'
        $a | Should -Match '--plan'
        $a | Should -Not -Match '--yes'
    }

    It 'the qwen4-balanced role plans for the 7900 XTX at 256K and qwen4-ultra splits both cards at 1M' {
        $t = Get-StrataRoleTable
        $xtx = (New-StrataLaunchArgs -ProfileDef $t['qwen4-balanced'] -StrataRoot 'C:\Strata\repo' -Plan) -join ' '
        $xtx | Should -Match '--family qwen4-35b-a3b --model balanced --gpu 1 --context 256k'
        $ult = (New-StrataLaunchArgs -ProfileDef $t['qwen4-ultra'] -StrataRoot 'C:\Strata\repo' -Plan) -join ' '
        $ult | Should -Match '--model ultra --gpu 0,1 --context 1m'
    }

    It 'a start adds --yes --no-tui, --restart and the port, and never --plan' {
        $t = Get-StrataRoleTable
        $a = (New-StrataLaunchArgs -ProfileDef $t['qwen4-ultra'] -StrataRoot 'C:\Strata\repo' -Yes -Restart) -join ' '
        $a | Should -Match '--yes --no-tui'
        $a | Should -Match '--restart'
        $a | Should -Match '--port 8095'
        $a | Should -Not -Match '--plan'
        $a | Should -Not -Match '--gpus'
    }

    It 'Test-StrataRoleServing matches the served model against the role' {
        $t = Get-StrataRoleTable
        $dsv = [pscustomobject]@{ model = 'deepseek-v4.1-flash-gsq-rco-iq1_s'; loaded = $true }
        $bal = [pscustomobject]@{ model = 'qwen4-35b-a3b-balanced'; loaded = $true }
        $ult = [pscustomobject]@{ model = 'qwen4-35b-a3b-ultra'; loaded = $true }
        Test-StrataRoleServing -Health $dsv -Role $t['dsv41'] | Should -BeTrue
        Test-StrataRoleServing -Health $bal -Role $t['qwen4-balanced'] | Should -BeTrue
        Test-StrataRoleServing -Health $ult -Role $t['qwen4-ultra'] | Should -BeTrue
        Test-StrataRoleServing -Health $dsv -Role $t['qwen4-balanced'] | Should -BeFalse
        Test-StrataRoleServing -Health $bal -Role $t['dsv41'] | Should -BeFalse
        Test-StrataRoleServing -Health ([pscustomobject]@{ model = '' }) -Role $t['dsv41'] | Should -BeFalse
    }

    It 'the legacy profile keys resolve onto the three roles' {
        Resolve-StrataRoleKey -Text 'qwen4-xtx' | Should -Be 'qwen4-balanced'
        Resolve-StrataRoleKey -Text 'qwen-balanced-xtx' | Should -Be 'qwen4-balanced'
        Resolve-StrataRoleKey -Text 'qwen4-igpu' | Should -Be 'qwen4-ultra'
        Resolve-StrataRoleKey -Text 'qwen-ultra-8060s' | Should -Be 'qwen4-ultra'
        Resolve-StrataRoleKey -Text 'dsv41-split' | Should -Be 'dsv41'
        Resolve-StrataRoleKey -Text 'balanced' | Should -Be 'qwen4-balanced'
        Resolve-StrataRoleKey -Text 'ultra' | Should -Be 'qwen4-ultra'
        Resolve-StrataRoleKey -Text 'nonsense-role' | Should -BeNullOrEmpty
    }

    It 'a bare digit is not a role key (it used to match the qwen4-35b-a3b family)' {
        Resolve-StrataRoleKey -Text '3' | Should -BeNullOrEmpty
        Resolve-StrataRoleKey -Text '1' | Should -BeNullOrEmpty
    }
}

Describe 'strata-console-core: startup default' {
    It 'defaults to qwen4-balanced (the primary) when no file exists; a stored value wins' {
        $old = $env:STRATA_DEFAULT_PROFILE
        try {
            $tmp = Join-Path $env:TEMP ("strata-default-{0}" -f ([guid]::NewGuid()))
            $env:STRATA_DEFAULT_PROFILE = $tmp
            Get-StrataDefaultProfile -StrataRoot 'C:\Strata\repo' | Should -Be 'qwen4-balanced'
            Set-StrataDefaultProfile -Key 'dsv41' -StrataRoot 'C:\Strata\repo' | Should -Be 'dsv41'
            Get-StrataDefaultProfile -StrataRoot 'C:\Strata\repo' | Should -Be 'dsv41'
            Remove-Item $tmp -Force
        } finally {
            $env:STRATA_DEFAULT_PROFILE = $old
        }
    }

    It 'Set-StrataDefaultProfile refuses an unknown role' {
        { Set-StrataDefaultProfile -Key 'nonsense' -StrataRoot 'C:\Strata\repo' } | Should -Throw
    }
}

Describe 'strata-console-core: parsers and formatters' {
    It 'ConvertFrom-StrataDeviceText parses strata-device.exe --list-devices output' {
        $lines = @(
            'device 0: AMD Radeon(TM) 8060S Graphics',
            '  arch gfx1151, 107.6 GiB, wave32',
            'device 1: AMD Radeon RX 7900 XTX',
            '  arch gfx1100, 24.0 GiB, wave32'
        )
        $d = @(ConvertFrom-StrataDeviceText -Lines $lines)
        $d.Count | Should -Be 2
        $d[0].Index | Should -Be 0
        $d[0].Arch | Should -Be 'gfx1151'
        $d[0].GiB | Should -Be 107.6
        $d[1].Name | Should -Be 'AMD Radeon RX 7900 XTX'
        $d[1].Arch | Should -Be 'gfx1100'
    }

    It 'Format-StrataHealthLine says nothing serving when health is null' {
        (Format-StrataHealthLine -Health $null -Port 8095) | Should -Match 'nothing serving'
    }

    It 'Format-StrataHealthLine names the model and loaded state' {
        $h = [pscustomobject]@{ model = 'qwen4-35b-a3b-balanced'; loaded = $true; max_context = 262144 }
        (Format-StrataHealthLine -Health $h -Port 8095) | Should -Match 'qwen4-35b-a3b-balanced \(loaded, max_context 262144\)'
    }

    It 'Format-StrataConsoleSnapshot includes RAM, commit, GPUs, budgets, and the --gpu order line' {
        $snap = [pscustomobject]@{
            Port = 8095
            Health = [pscustomobject]@{ model = 'qwen4-35b-a3b-balanced'; loaded = $true; max_context = 262144 }
            Memory = [pscustomobject]@{ RamAvailableGB = 5.5; RamTotalGB = 63.65; CommitAvailableGB = 89.7; CommitLimitGB = 159.65 }
            Devices = @([pscustomobject]@{ Index = 0; Name = '8060S'; Arch = 'gfx1151'; GiB = 107.6 }, [pscustomobject]@{ Index = 1; Name = '7900 XTX'; Arch = 'gfx1100'; GiB = 24 })
            Adapters = @([pscustomobject]@{ name = 'RX 7900 XTX'; dedicated_gib = 23.94; budget_gib = 4.69 })
            OwnerPid = $null
        }
        $text = (Format-StrataConsoleSnapshot -Snapshot $snap) -join "`n"
        $text | Should -Match 'RAM 5\.5 GiB available of 63\.65 GiB'
        $text | Should -Match 'commit 89\.7 GiB available of 159\.65 GiB'
        $text | Should -Match 'GPU 1\s+7900 XTX\s+gfx1100\s+24 GiB'
        $text | Should -Match 'budget 4\.69 GiB'
        $text | Should -Match 'card order for --gpu: 0 = 8060S; 1 = 7900 XTX'
    }
}

Describe 'dsv41 load-headroom gate (Get-Dsv41GateVerdict)' {
    It 'passes when the XTX budget is whole, commit and RAM have room, and nothing is serving' {
        $v = Get-Dsv41GateVerdict -Adapters @([pscustomobject]@{ name = 'AMD Radeon RX 7900 XTX'; dedicated_gib = 23.94; budget_gib = 23.9 }) -RamGB 36 -CommitGB 116 -Health $null
        $v.Pass | Should -BeTrue
    }

    It 'fails when the Qwen4 server holds the card (budget 4.69 GiB)' {
        $h = [pscustomobject]@{ model = 'qwen4-35b-a3b-balanced'; loaded = $true }
        $v = Get-Dsv41GateVerdict -Adapters @([pscustomobject]@{ name = 'AMD Radeon RX 7900 XTX'; dedicated_gib = 23.94; budget_gib = 4.69 }) -RamGB 5.5 -CommitGB 89.7 -Health $h
        $v.Pass | Should -BeFalse
        ($v.Checks | Where-Object { $_.Name -eq 'discrete card budget' }).Pass | Should -BeFalse
        ($v.Checks | Where-Object { $_.Name -eq 'one model at a time' }).Pass | Should -BeFalse
    }

    It 'fails when commit is tight even if the card is whole' {
        $v = Get-Dsv41GateVerdict -Adapters @([pscustomobject]@{ name = 'RX 7900 XTX'; dedicated_gib = 23.94; budget_gib = 23.9 }) -RamGB 36 -CommitGB 88 -Health $null
        $v.Pass | Should -BeFalse
        ($v.Checks | Where-Object { $_.Name -eq 'commit available' }).Pass | Should -BeFalse
    }

    It 'fails when a model is serving, because one model at a time forbids a second start' {
        $h = [pscustomobject]@{ model = 'deepseek-v4.1-flash'; loaded = $true }
        $v = Get-Dsv41GateVerdict -Adapters @([pscustomobject]@{ name = 'RX 7900 XTX'; dedicated_gib = 23.94; budget_gib = 23.9 }) -RamGB 36 -CommitGB 116 -Health $h
        ($v.Checks | Where-Object { $_.Name -eq 'one model at a time' }).Pass | Should -BeFalse
    }

    It 'passes the one-model check when some other non-Strata program answers on the port (no model name)' {
        $h = [pscustomobject]@{ status = 'ok' }
        $v = Get-Dsv41GateVerdict -Adapters @([pscustomobject]@{ name = 'RX 7900 XTX'; dedicated_gib = 23.94; budget_gib = 23.9 }) -RamGB 36 -CommitGB 116 -Health $h
        ($v.Checks | Where-Object { $_.Name -eq 'one model at a time' }).Pass | Should -BeTrue
    }

    It 'fails when the probe found no discrete card' {
        $v = Get-Dsv41GateVerdict -Adapters @() -RamGB 36 -CommitGB 116 -Health $null
        ($v.Checks | Where-Object { $_.Name -eq 'discrete card' }).Pass | Should -BeFalse
    }
}

Describe 'strata-console.ps1 static contract' {
    BeforeAll {
        $consolePath = Join-Path $RepoRoot 'strata-console.ps1'
        $consoleText = Get-Content $consolePath -Raw
        $coreText = Get-Content (Join-Path $RepoRoot 'scripts\strata-console-core.ps1') -Raw
    }

    It 'exists and dot-sources the pure core' {
        Test-Path $consolePath | Should -BeTrue
        $consoleText | Should -Match 'scripts\\strata-console-core\.ps1'
    }

    It 'offers the onboarding actions in one terminal' {
        foreach ($a in @("'status'", "'devices'", "'gate'", "'roles'", "'start'", "'stop'", "'restart'", "'default'", "'plan'", "'startdefault'")) {
            $consoleText | Should -Match ([regex]::Escape($a))
        }
    }

    It 'both the menu default start and -Action startdefault go through the card-aware fallback' {
        $consoleText | Should -Match 'function Start-DefaultRole'
        $consoleText | Should -Match "Invoke-RoleAction -Key 'qwen4-ultra' -Mode 'start'"
        $consoleText | Should -Match "'1' \{ \`$null = Start-DefaultRole \}"
        $consoleText | Should -Match "'startdefault' \{"
        $consoleText | Should -Match 'if \(Start-DefaultRole\)'
    }

    It 'the role action probes the cards and applies the plan before launching' {
        $consoleText | Should -Match 'Test-StrataDiscreteGpu'
        $consoleText | Should -Match 'Get-StrataRolePlan'
        $consoleText | Should -Match '-Gpu \$plan\.Gpu'
    }

    It 'the three roles are the console surface: qwen4-balanced (primary), qwen4-ultra (split), dsv41' {
        $consoleText | Should -Match 'Get-StrataRoleTable'
        $consoleText | Should -Match 'Resolve-StrataRoleKey'
        $coreText | Should -Match "'qwen4-balanced'"
        $coreText | Should -Match "'qwen4-ultra'"
        $coreText | Should -Match "'dsv41'"
        $coreText | Should -Match 'Primary\s+=\s+\$true'
    }

    It 'a start stops the other model first and calls the dsv41 gate before launching' {
        $consoleText | Should -Match 'Stop-StrataServer'
        $consoleText | Should -Match 'NeedsDsv41Gate'
        $consoleText | Should -Match 'Test-StrataDsv41Gate'
        $coreText | Should -Match 'preflight-dsv41\.ps1'
        $consoleText | Should -Match 'must PASS first'
    }

    It 'passes --yes --no-tui and --restart for a start' {
        $consoleText | Should -Match 'New-StrataLaunchArgs'
        $consoleText | Should -Match '-Yes'
        $coreText | Should -Match '--yes'
        $coreText | Should -Match '--no-tui'
        $coreText | Should -Match '--restart'
    }

    It 'the startup default is persisted and used by the default action' {
        $consoleText | Should -Match 'Set-StrataDefaultProfile'
        $consoleText | Should -Match 'Get-StrataDefaultProfile'
        $coreText | Should -Match 'strata-default-profile'
    }

    It 'stops what serves the port even when it was started outside strata launch' {
        $consoleText | Should -Match 'Stop-Process'
        $consoleText | Should -Match 'Get-StrataPortOwnerPid'
    }

    It 'the gate script is read-only for the card, and the console reads budgets only through the probe' {
        $gateText = Get-Content (Join-Path $RepoRoot 'bench\dsv41\preflight-dsv41.ps1') -Raw
        $gateText | Should -Not -Match 'Stop-Process|Start-Process|Set-CimInstance'
        $gateText | Should -Match 'dxgi-budget\.py'
        $gateText | Should -Match 'Get-Dsv41GateVerdict'
    }
}

Describe 'startup default wiring in the autoboot wrapper' {
    It 'the autoboot wrapper hands the start to the console startdefault action' {
        $text = Get-Content (Join-Path $RepoRoot 'start-strata-autoboot.ps1') -Raw
        $text | Should -Match 'strata-console\.ps1'
        $text | Should -Match '-Action startdefault'
        $text | Should -Not -Match 'start-strata\.ps1'
    }
}

Describe 'kit.json entry point' {
    It 'registers strata_console and the file resolves' {
        $kit = Get-Content (Join-Path $RepoRoot 'kit.json') -Raw | ConvertFrom-Json
        $kit.entry_points.strata_console | Should -Not -BeNullOrEmpty
        Test-Path (Join-Path $RepoRoot $kit.entry_points.strata_console) | Should -BeTrue
    }
}


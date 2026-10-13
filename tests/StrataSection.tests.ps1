# tests/StrataSection.tests.ps1
# bench/README.md is the Strata serving-engine section: verified config,
# negative results, phase boundary, hipBLASLt pointer, Copilot/BYOK note.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $readmePath = Join-Path $RepoRoot 'bench\README.md'
}

Describe 'bench/README.md Strata serving section' {
    It 'bench/README.md exists' {
        Test-Path $readmePath | Should -BeTrue
    }

    It 'documents the verified config (port 8095, safe MTP flags, vram reserve)' {
        $text = Get-Content $readmePath -Raw
        $text | Should -Match '8095'
        $text | Should -Match '--mtp\s+--mtp-window\s+8192\s+--lookup-chain\s+3'
        $text | Should -Match '--vram-reserve-mib\s+1212'
    }

    It 'warns that --mtp-q4 is forbidden (0xC0000409 crash)' {
        $text = Get-Content $readmePath -Raw
        $text | Should -Match '--mtp-q4'
        $text | Should -Match '0xC0000409'
    }

    It 'records the negative result: STRATA_PF_FUSED=1 is 12% slower prefill on gfx1100' {
        $text = Get-Content $readmePath -Raw
        $text | Should -Match 'STRATA_PF_FUSED'
        $text | Should -Match '-12%|−12%'
        $text | Should -Match 'gfx1100'
    }

    It 'notes Phase 4 (iGPU split) is Linux-only / future work' {
        $text = Get-Content $readmePath -Raw
        $text | Should -Match 'Phase 4'
        $text | Should -Match 'Linux'
    }

    It 'points at hipBLASLt calibration tables with the fallbacks=0 check' {
        $text = Get-Content $readmePath -Raw
        $text | Should -Match 'hipBLASLt'
        $text | Should -Match 'fallbacks=0'
    }

    It 'includes the Copilot/BYOK consumer subsection (24/24 smoke, reasoning-effort gotcha)' {
        $text = Get-Content $readmePath -Raw
        $text | Should -Match 'Copilot|BYOK'
        $text | Should -Match '24/24'
        $text | Should -Match 'reasoning[-_ ]effort'
    }

    It 'references the measured speedup (7.5x decode vs Ollama q4_K_M)' {
        $text = Get-Content $readmePath -Raw
        $text | Should -Match '7\.5x'
    }
}
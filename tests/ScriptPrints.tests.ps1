# tests/ScriptPrints.tests.ps1
# Static string checks over the three copyright-headed core scripts.
# Per the plan's pre-flight ruling: assert substrings '64.00 GiB' and 'UMA' in VRAM
# print lines, not the exact full sentence.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $Scripts = @(
        'configure-ollama-dual-gpu.ps1',
        'start-dual-gpu-ollama.ps1',
        'start-split-model.ps1'
    )
}

Describe 'Core-script VRAM print strings' {
    It 'the three core scripts carry no stale 87.9 GB / 88 GB / bare 87 GB print strings' {
        foreach ($s in $Scripts) {
            $hits = Select-String -Path (Join-Path $RepoRoot $s) -Pattern '87\.9 GB|88 GB|87 GB(?!\.)'
            $hits | Should -BeNullOrEmpty -Because "$s must not print stale VRAM figures"
        }
    }

    It 'each core script prints the measured 64.00 GiB UMA line' {
        foreach ($s in $Scripts) {
            $hit = Select-String -Path (Join-Path $RepoRoot $s) -Pattern '64\.00 GiB'
            $hit | Should -Not -BeNullOrEmpty -Because "$s must print the measured aperture"
            $hit.Line | Should -Match 'UMA'
        }
    }

    It 'configure-ollama-dual-gpu.ps1 emits an OLLAMA_VULKAN warning line' {
        $hit = Select-String -Path (Join-Path $RepoRoot 'configure-ollama-dual-gpu.ps1') -Pattern 'OLLAMA_VULKAN'
        $hit | Should -Not -BeNullOrEmpty
        $hit.Line | Should -Match 'HIP_VISIBLE_DEVICES'
    }
}
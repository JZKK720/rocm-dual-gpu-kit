function Get-BenchmarkSummary {
    param([Parameter(Mandatory)][object[]]$Runs)
    $values = @($Runs | ForEach-Object { [double]$_.TokensPerSec } | Sort-Object)
    if ($values.Count -eq 0) { throw 'Benchmark has no successful runs' }
    $mid = [int][math]::Floor($values.Count / 2)
    $median = if ($values.Count % 2) {
        $values[$mid]
    } else {
        ($values[$mid - 1] + $values[$mid]) / 2
    }
    return [pscustomobject]@{
        Median = [math]::Round($median, 2)
        Mean = [math]::Round(($values | Measure-Object -Average).Average, 2)
        Min = $values[0]
        Max = $values[-1]
        Runs = $values.Count
    }
}

function Compare-BenchmarkArms {
    param(
        [Parameter(Mandatory)][decimal]$ControlMedian,
        [Parameter(Mandatory)][decimal]$CandidateMedian,
        [decimal]$MinimumRatio = 0.95
    )
    [decimal]$ratio = if ($ControlMedian -gt 0) { $CandidateMedian / $ControlMedian } else { 0 }
    return [pscustomobject]@{
        Pass = $ratio -ge $MinimumRatio
        Ratio = [double][math]::Round($ratio, 4)
        DeltaPercent = [double][math]::Round(($ratio - 1) * 100, 2)
        MinimumRatio = [double]$MinimumRatio
    }
}

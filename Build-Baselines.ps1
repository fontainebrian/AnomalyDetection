# =============================================================================
# Build-Baselines.ps1
# =============================================================================
# Runs CENTRALLY on an admin/server machine once per day (recommended: 2 AM).
# Reads the last $BaselineWindowDays days of metric CSVs for every machine,
# calculates per-metric mean and standard deviation using Welford's online
# algorithm, and writes a JSON baseline file per machine.
#
# Task Scheduler settings (admin machine):
#   Action  : PowerShell.exe -NonInteractive -ExecutionPolicy Bypass
#             -File "C:\Intel\Projects\AnomalyDetection\Build-Baselines.ps1"
#   Trigger : Daily at 2:00 AM
#   Run As  : A service account with read access to $MetricsPath
#             and write access to $BaselinesPath
# =============================================================================

#Requires -Version 5.1

. "$PSScriptRoot\Config.ps1"

# Numeric metrics to baseline (must match CSV column names)
$MetricColumns = @("CPU_Pct", "RAM_Pct", "PageFile_Pct", "DiskQueue_C")

# ---------------------------------------------------------------------------
# Welford's online algorithm - numerically stable mean + variance in one pass
# Returns hashtable: @{ n; mean; M2 } - call Get-StdDev to finalise
# ---------------------------------------------------------------------------
function Update-Welford {
    param(
        [hashtable]$State,
        [double]$Value
    )
    $State.n    += 1
    $delta       = $Value - $State.mean
    $State.mean += $delta / $State.n
    $delta2      = $Value - $State.mean
    $State.M2   += $delta * $delta2
    return $State
}

function Get-WelfordStdDev {
    param([hashtable]$State)
    if ($State.n -lt 2) { return 0.0 }
    return [math]::Sqrt($State.M2 / ($State.n - 1))
}

# ---------------------------------------------------------------------------
# Discover all unique machine names from CSV filenames in $MetricsPath
# File naming convention: MACHINENAME_YYYY-MM-DD.csv
# ---------------------------------------------------------------------------
$cutoffDate = (Get-Date).ToUniversalTime().AddDays(-$BaselineWindowDays).Date

$csvFiles = Get-ChildItem -Path $MetricsPath -Filter "*.csv" -File |
    Where-Object {
        if ($_.Name -match "^(.+)_(\d{4}-\d{2}-\d{2})\.csv$") {
            $fileDate = [datetime]::ParseExact($Matches[2], "yyyy-MM-dd", $null)
            return $fileDate -ge $cutoffDate
        }
        return $false
    }

# Group files by machine name
$machineGroups = $csvFiles | Group-Object -Property {
    if ($_.Name -match "^(.+)_\d{4}-\d{2}-\d{2}\.csv$") { $Matches[1] }
}

$totalMachines  = $machineGroups.Count
$processed      = 0
$skipped        = 0
$timestamp      = (Get-Date).ToUniversalTime().ToString("o")

Write-Host "[$timestamp] Build-Baselines starting - $totalMachines machine(s) found in metrics folder."

foreach ($group in $machineGroups) {
    $machineName = $group.Name
    $files       = $group.Group | Sort-Object Name

    # Count distinct days available for this machine
    $distinctDays = ($files | ForEach-Object {
        if ($_.Name -match "_(\d{4}-\d{2}-\d{2})\.csv$") { $Matches[1] }
    } | Sort-Object -Unique).Count

    if ($distinctDays -lt $BaselineMinDays) {
        Write-Host "  SKIP  $machineName - only $distinctDays day(s) of data (minimum: $BaselineMinDays)"
        $skipped++
        continue
    }

    # Initialise Welford state per metric
    $states = @{}
    foreach ($col in $MetricColumns) {
        $states[$col] = @{ n = 0; mean = 0.0; M2 = 0.0 }
    }

    # Process each CSV file - streaming row by row to keep memory low
    foreach ($file in $files) {
        try {
            $rows = Import-Csv -Path $file.FullName -Encoding UTF8 -ErrorAction Stop
        } catch {
            Write-Warning "  Could not read '$($file.FullName)': $_"
            continue
        }

        foreach ($row in $rows) {
            foreach ($col in $MetricColumns) {
                $raw = $row.$col
                if ($null -ne $raw -and $raw -ne "") {
                    $parsed = $null
                    if ([double]::TryParse($raw, [ref]$parsed)) {
                        $states[$col] = Update-Welford -State $states[$col] -Value $parsed
                    }
                }
            }
        }
    }

    # Build output object
    $baseline = [ordered]@{
        MachineName   = $machineName
        GeneratedUtc  = $timestamp
        DaysOfData    = $distinctDays
        WindowDays    = $BaselineWindowDays
        Metrics       = [ordered]@{}
    }

    foreach ($col in $MetricColumns) {
        $s = $states[$col]
        $baseline.Metrics[$col] = [ordered]@{
            Samples = $s.n
            Mean    = [math]::Round($s.mean, 4)
            StdDev  = [math]::Round((Get-WelfordStdDev -State $s), 4)
        }
    }

    # Write JSON baseline file
    $outputPath = Join-Path $BaselinesPath "${machineName}.json"
    try {
        $baseline | ConvertTo-Json -Depth 5 | Set-Content -Path $outputPath -Encoding UTF8 -Force
        Write-Host "  OK    $machineName - $distinctDays days, $($states['CPU_Pct'].n) CPU samples"
    } catch {
        Write-Warning "  ERROR writing baseline for $machineName : $_"
    }

    $processed++
}

Write-Host ""
Write-Host "Build-Baselines complete - Processed: $processed  Skipped (insufficient data): $skipped"

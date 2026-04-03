# =============================================================================
# Analyze-Anomalies.ps1  --  PROTOTYPE / REPORT MODE
# =============================================================================
# Reads today's metric CSVs, compares each machine against its baseline,
# and writes an anomaly report CSV that opens directly in Excel.
#
# Usage (run manually):
#   .\Analyze-Anomalies.ps1
#
# Output:
#   C:\Intel\AnomalyResults\reports\AnomalyReport_YYYY-MM-DD_HHMM.csv
# =============================================================================

#Requires -Version 5.1

. "$PSScriptRoot\Config.ps1"

# Metric column names → friendly display labels
$MetricLabels = @{
    CPU_Pct      = "CPU Usage %"
    RAM_Pct      = "RAM Usage %"
    PageFile_Pct = "Page File Usage %"
    DiskQueue_C  = "Disk Queue Length (C:)"
}

# ---------------------------------------------------------------------------
# Helper: determine priority label
# ---------------------------------------------------------------------------
function Get-Priority {
    param([double]$StdDevs, [bool]$IsAbsolute = $false, [bool]$IsDiskHealth = $false)
    if ($IsDiskHealth)                { return "P1 - Critical" }
    if ($IsAbsolute)                  { return "P2 - High" }
    if ($StdDevs -ge $StdDevCritical) { return "P1 - Critical" }
    if ($StdDevs -ge $StdDevHigh)     { return "P2 - High" }
    return "P3 - Medium"
}

# ---------------------------------------------------------------------------
# Helper: build a compact top-process summary string from a CSV row
# ---------------------------------------------------------------------------
function Get-TopProcessSummary ([PSCustomObject]$Row) {
    $parts = @()
    for ($i = 1; $i -le 5; $i++) {
        $name = $Row."Top${i}_Process"
        $cpu  = $Row."Top${i}_CPU_Pct"
        if ($name -and $name -ne "") { $parts += "$name ($cpu%)" }
    }
    return $parts -join " | "
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
$today      = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd")
$runStamp   = (Get-Date).ToString("yyyy-MM-dd_HHmm")
$reportFile = Join-Path $ReportsPath "AnomalyReport_${runStamp}.csv"
$logFile    = Join-Path $LogsPath    "analyze_${today}.log"

$todaysFiles = Get-ChildItem -Path $MetricsPath -Filter "*_${today}.csv" -File | Sort-Object Name

if ($todaysFiles.Count -eq 0) {
    Write-Host "No metric files found for today ($today) in '$MetricsPath'."
    Write-Host "Run Collect-EndpointMetrics.ps1 on at least one machine first."
    exit 0
}

Write-Host ""
Write-Host "Analyzing $($todaysFiles.Count) machine(s) for $today ..."
Write-Host ""

$anomalies    = [System.Collections.Generic.List[PSCustomObject]]::new()
$machineCount = 0
$healthyCount = 0

foreach ($csvFile in $todaysFiles) {
    $machineName = if ($csvFile.Name -match "^(.+)_\d{4}-\d{2}-\d{2}\.csv$") { $Matches[1] } else { $csvFile.BaseName }
    $machineCount++

    # Read the most recent row for this machine
    $rows = $null
    try {
        $rows = Import-Csv -Path $csvFile.FullName -Encoding UTF8 -ErrorAction Stop
    } catch {
        Write-Warning "  Could not read '$($csvFile.FullName)': $_"
        continue
    }
    if (-not $rows -or $rows.Count -eq 0) { continue }

    $latest   = $rows | Select-Object -Last 1
    $topProcs = Get-TopProcessSummary -Row $latest

    # Try loading this machine's baseline JSON
    $baseline    = $null
    $hasBaseline = $false
    $baselinePath = Join-Path $BaselinesPath "${machineName}.json"
    if (Test-Path $baselinePath) {
        try {
            $baseline    = Get-Content $baselinePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            $hasBaseline = $true
        } catch {
            Write-Warning "  Could not parse baseline for $machineName - using absolute thresholds only."
        }
    }

    $foundIssue = $false

    # ------------------------------------------------------------------
    # Check each numeric metric
    # ------------------------------------------------------------------
    foreach ($metric in @("CPU_Pct", "RAM_Pct", "PageFile_Pct", "DiskQueue_C")) {
        $rawValue = $latest.$metric
        if ($null -eq $rawValue -or $rawValue -eq "") { continue }

        $currentVal = $null
        if (-not [double]::TryParse($rawValue, [ref]$currentVal)) { continue }

        $anomalyDetected = $false
        $isAbsolute      = $false
        $stdDevCount     = $null
        $baselineMean    = $null
        $baselineStdDev  = $null
        $detectionMethod = ""

        # Statistical detection
        if ($hasBaseline -and $baseline.Metrics.$metric) {
            $bMean   = [double]$baseline.Metrics.$metric.Mean
            $bStdDev = [double]$baseline.Metrics.$metric.StdDev
            if ($bStdDev -gt 0) {
                $zScore = [math]::Round(($currentVal - $bMean) / $bStdDev, 2)
                if ($zScore -ge $StdDevThreshold) {
                    $anomalyDetected = $true
                    $stdDevCount     = $zScore
                    $baselineMean    = [math]::Round($bMean, 2)
                    $baselineStdDev  = [math]::Round($bStdDev, 2)
                    $detectionMethod = "Statistical ($zScore std devs above baseline)"
                }
            }
        }

        # Absolute threshold fallback
        if (-not $anomalyDetected -and $AbsThresholds.ContainsKey($metric)) {
            if ($currentVal -ge $AbsThresholds[$metric]) {
                $anomalyDetected = $true
                $isAbsolute      = $true
                $detectionMethod = "Absolute threshold ($currentVal >= $($AbsThresholds[$metric]))"
            }
        }

        if (-not $anomalyDetected) { continue }

        $foundIssue = $true
        $priority   = Get-Priority -StdDevs (if ($stdDevCount) { $stdDevCount } else { 0 }) -IsAbsolute $isAbsolute

        $anomalies.Add([PSCustomObject]@{
            Priority           = $priority
            MachineName        = $machineName
            Metric             = $MetricLabels[$metric]
            CurrentValue       = $currentVal
            BaselineMean       = if ($baselineMean)    { $baselineMean }    else { "No baseline yet" }
            BaselineStdDev     = if ($baselineStdDev)  { $baselineStdDev }  else { "No baseline yet" }
            StdDeviationsAbove = if ($stdDevCount)     { $stdDevCount }     else { "N/A" }
            DetectionMethod    = $detectionMethod
            DiskType           = $latest.DiskType
            DiskHealth         = $latest.DiskHealthStatus
            TopProcesses       = $topProcs
            RecommendedAction  = $RecommendedActions[$metric]
            DataTimestamp      = $latest.Timestamp
            ReportRunTime      = $runStamp
        })

        Write-Host ("  [{0,-14}]  {1,-20}  {2,-25}  Value: {3}" -f $priority, $machineName, $MetricLabels[$metric], $currentVal)
    }

    # ------------------------------------------------------------------
    # Disk health check — always P1
    # ------------------------------------------------------------------
    $diskHealth = $latest.DiskHealthStatus
    if ($diskHealth -and $diskHealth -in $DiskHealthBad) {
        $foundIssue = $true

        $anomalies.Add([PSCustomObject]@{
            Priority           = "P1 - Critical"
            MachineName        = $machineName
            Metric             = "Disk Health Status"
            CurrentValue       = $diskHealth
            BaselineMean       = "N/A"
            BaselineStdDev     = "N/A"
            StdDeviationsAbove = "N/A"
            DetectionMethod    = "Disk health status: $diskHealth"
            DiskType           = $latest.DiskType
            DiskHealth         = $diskHealth
            TopProcesses       = $topProcs
            RecommendedAction  = $RecommendedActions["DiskHealth"]
            DataTimestamp      = $latest.Timestamp
            ReportRunTime      = $runStamp
        })

        Write-Host ("  [P1 - Critical   ]  {0,-20}  Disk Health: {1}" -f $machineName, $diskHealth)
    }

    if (-not $foundIssue) { $healthyCount++ }
}

# ---------------------------------------------------------------------------
# Write the report CSV
# ---------------------------------------------------------------------------
Write-Host ""

if ($anomalies.Count -eq 0) {
    Write-Host "No anomalies detected across $machineCount machine(s). All clear."
    Add-Content -Path $logFile -Value "[${runStamp}] No anomalies. Machines checked: $machineCount" -Encoding UTF8
    exit 0
}

# Sort P1 → P2 → P3
$sorted = $anomalies | Sort-Object @{
    Expression = {
        switch -Wildcard ($_.Priority) { "P1*" { 1 } "P2*" { 2 } "P3*" { 3 } default { 9 } }
    }
}

$sorted | Export-Csv -Path $reportFile -NoTypeInformation -Encoding UTF8

Write-Host "Report saved to:"
Write-Host "  $reportFile"
Write-Host ""
Write-Host ("Summary -- Machines checked: {0}   Healthy: {1}   Anomalies: {2}   (P1: {3}  P2: {4}  P3: {5})" -f
    $machineCount,
    $healthyCount,
    $anomalies.Count,
    @($anomalies | Where-Object { $_.Priority -like "P1*" }).Count,
    @($anomalies | Where-Object { $_.Priority -like "P2*" }).Count,
    @($anomalies | Where-Object { $_.Priority -like "P3*" }).Count
)

Add-Content -Path $logFile -Value "[${runStamp}] Machines: $machineCount  Anomalies: $($anomalies.Count)  Report: $reportFile" -Encoding UTF8

# Open the report automatically if Excel is available
if (Get-Command "excel.exe" -ErrorAction SilentlyContinue) {
    Start-Process $reportFile
}


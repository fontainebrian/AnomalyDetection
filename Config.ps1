# =============================================================================
# Config.ps1 — Shared Configuration for Endpoint Anomaly Detection System
# =============================================================================
# Edit values in this file before deploying any other scripts.
# All other scripts dot-source this file:  . "$PSScriptRoot\Config.ps1"
# =============================================================================

# -----------------------------------------------------------------------------
# Paths
# -----------------------------------------------------------------------------
# Root folder where all data is stored.
# Dev/Test : C:\Intel\AnomalyResults
# Production: swap to a UNC path, e.g.  \\fileserver\ITMonitoring
$RootPath       = "C:\Intel\AnomalyResults"

$MetricsPath    = Join-Path $RootPath "metrics"      # Raw CSV files from endpoints
$BaselinesPath  = Join-Path $RootPath "baselines"    # Per-machine baseline JSON files
$LogsPath       = Join-Path $RootPath "logs"         # Analysis run logs
$ReportsPath    = Join-Path $RootPath "reports"      # Anomaly report CSV files

# Ensure folders exist (safe to call repeatedly)
foreach ($folder in @($MetricsPath, $BaselinesPath, $LogsPath, $ReportsPath)) {
    if (-not (Test-Path $folder)) {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
    }
}

# -----------------------------------------------------------------------------
# Collection Settings
# -----------------------------------------------------------------------------
$CpuSampleCount     = 3      # Number of CPU samples to average per collection run
$CpuSampleInterval  = 5      # Seconds between each CPU sample

# -----------------------------------------------------------------------------
# Baseline Settings
# -----------------------------------------------------------------------------
$BaselineWindowDays     = 30   # Days of history to include in baseline calculation
$BaselineMinDays        = 2   # Minimum days of data required before baselining a machine

# -----------------------------------------------------------------------------
# Anomaly Detection Thresholds
# -----------------------------------------------------------------------------

# Statistical: flag when a metric is this many standard deviations above its baseline
$StdDevThreshold        = 2.5  # Warn
$StdDevHigh             = 3.0  # High
$StdDevCritical         = 4.0  # Critical / P1

# Absolute thresholds — used when no baseline exists yet, or as a hard safety net
$AbsThresholds = @{
    CPU_Pct         = 85.0   # %
    RAM_Pct         = 90.0   # %
    PageFile_Pct    = 75.0   # %
    DiskQueue_C     = 5.0    # queue depth
}

# Disk health values that always trigger a P1 ticket regardless of baseline
$DiskHealthBad = @("Warning", "Unhealthy")

# -----------------------------------------------------------------------------
# Priority Labels (P1=Critical, P2=High, P3=Medium)
# -----------------------------------------------------------------------------
# P1: >4 std dev above baseline, or disk health failure
# P2: 3–4 std dev, or absolute threshold breach
# P3: 2.5–3 std dev

# -----------------------------------------------------------------------------
# Recommended Actions (appear in the anomaly report)
# -----------------------------------------------------------------------------
$RecommendedActions = @{
    CPU_Pct      = "Check Task Manager for runaway processes. Review Top Processes listed in this ticket. Consider rescheduling antivirus scans and Windows Updates to off-hours."
    RAM_Pct      = "Check for memory leaks (application RAM growing over time). Consider upgrading machine from 8GB to 16GB RAM. Review browser extension policy."
    PageFile_Pct = "System is paging heavily - RAM is exhausted. Immediate RAM upgrade or memory leak investigation required."
    DiskQueue_C  = "Disk I/O is severely backed up. Check for failing disk (run SSD health report). Verify antivirus or backup jobs are not running during business hours."
    DiskHealth   = "SSD or HDD is reporting a Warning or Unhealthy status. Back up user data immediately and schedule hardware replacement."
}

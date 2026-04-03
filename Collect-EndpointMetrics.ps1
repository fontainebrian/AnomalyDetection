# =============================================================================
# Collect-EndpointMetrics.ps1
# =============================================================================
# Runs on EACH endpoint via GPO Scheduled Task (every 15 minutes, as SYSTEM).
# Collects performance metrics and appends one row to a shared CSV file.
#
# GPO Scheduled Task settings:
#   Action   : PowerShell.exe -NonInteractive -ExecutionPolicy Bypass
#              -File "\\server\ITMonitoring\scripts\Collect-EndpointMetrics.ps1"
#   Trigger  : Repeat every 15 minutes, indefinitely
#   Run As   : SYSTEM (or a dedicated service account with write access to $MetricsPath)
#   Condition: Run whether user is logged on or not
# =============================================================================

#Requires -Version 5.1

# ---------------------------------------------------------------------------
# Load shared config — adjust path if scripts folder location changes
# ---------------------------------------------------------------------------
$ConfigPath = Join-Path $PSScriptRoot "Config.ps1"
if (-not (Test-Path $ConfigPath)) {
    Write-Error "Config.ps1 not found at '$ConfigPath'. Exiting."
    exit 1
}
. $ConfigPath

# ---------------------------------------------------------------------------
# Helper: safe WMI query that returns $null instead of throwing
# ---------------------------------------------------------------------------
function Invoke-WmiSafe {
    param([string]$Class, [string]$Namespace = "root\cimv2", [string]$Filter = "")
    try {
        $params = @{ Class = $Class; Namespace = $Namespace; ErrorAction = "Stop" }
        if ($Filter) { $params["Filter"] = $Filter }
        Get-WmiObject @params
    } catch {
        $null
    }
}

# ---------------------------------------------------------------------------
# 1. CPU — average PercentProcessorTime across $CpuSampleCount samples
# ---------------------------------------------------------------------------
$cpuSamples = @()
for ($i = 0; $i -lt $CpuSampleCount; $i++) {
    $proc = Invoke-WmiSafe -Class "Win32_PerfFormattedData_PerfOS_Processor" -Filter "Name='_Total'"
    if ($proc) { $cpuSamples += [double]$proc.PercentProcessorTime }
    if ($i -lt ($CpuSampleCount - 1)) { Start-Sleep -Seconds $CpuSampleInterval }
}
$cpuPct = if ($cpuSamples.Count -gt 0) {
    [math]::Round(($cpuSamples | Measure-Object -Average).Average, 1)
} else { $null }

# ---------------------------------------------------------------------------
# 2. RAM — used % and PageFile %
# ---------------------------------------------------------------------------
$os = Invoke-WmiSafe -Class "Win32_OperatingSystem"
$ramPct   = $null
$pfPct    = $null
if ($os) {
    $totalKb = [double]$os.TotalVisibleMemorySize
    $freeKb  = [double]$os.FreePhysicalMemory
    if ($totalKb -gt 0) {
        $ramPct = [math]::Round((($totalKb - $freeKb) / $totalKb) * 100, 1)
    }
}

$pageFiles = Invoke-WmiSafe -Class "Win32_PageFileUsage"
if ($pageFiles) {
    $pfUsed  = ($pageFiles | Measure-Object -Property CurrentUsage -Sum).Sum
    $pfAlloc = ($pageFiles | Measure-Object -Property AllocatedBaseSize -Sum).Sum
    if ($pfAlloc -gt 0) {
        $pfPct = [math]::Round(($pfUsed / $pfAlloc) * 100, 1)
    }
}

# ---------------------------------------------------------------------------
# 3. Disk Queue Length — C: drive
# ---------------------------------------------------------------------------
$diskPerf = Invoke-WmiSafe -Class "Win32_PerfFormattedData_PerfDisk_LogicalDisk" -Filter "Name='C:'"
$diskQueue = if ($diskPerf) { [math]::Round([double]$diskPerf.CurrentDiskQueueLength, 2) } else { $null }

# ---------------------------------------------------------------------------
# 4. Top 5 Processes by CPU
# ---------------------------------------------------------------------------
$allProcs = Invoke-WmiSafe -Class "Win32_PerfFormattedData_PerfProc_Process"
$top5 = @()
if ($allProcs) {
    $top5 = $allProcs |
        Where-Object { $_.Name -notmatch "^_Total$|^Idle$" } |
        Sort-Object -Property PercentProcessorTime -Descending |
        Select-Object -First 5 -Property Name, PercentProcessorTime
}

# Flatten into named columns for CSV compatibility
$procColumns = @{}
for ($i = 1; $i -le 5; $i++) {
    $entry = if ($i -le $top5.Count) { $top5[$i - 1] } else { $null }
    $procColumns["Top${i}_Process"] = if ($entry) { $entry.Name }                                    else { "" }
    $procColumns["Top${i}_CPU_Pct"] = if ($entry) { [math]::Round([double]$entry.PercentProcessorTime, 1) } else { "" }
}

# ---------------------------------------------------------------------------
# 5. Last Boot Time (UTC ISO 8601)
# ---------------------------------------------------------------------------
$bootTimeUtc = $null
if ($os -and $os.LastBootUpTime) {
    try {
        $bootTimeUtc = [System.Management.ManagementDateTimeConverter]::ToDateTime($os.LastBootUpTime).ToUniversalTime().ToString("o")
    } catch { $bootTimeUtc = $null }
}

# ---------------------------------------------------------------------------
# 6. Disk Type and Health (Storage module — requires Windows 8+ / Server 2012+)
# ---------------------------------------------------------------------------
$diskType   = "Unknown"
$diskHealth = "Unknown"
try {
    $physDisk = Get-PhysicalDisk -ErrorAction Stop | Select-Object -First 1
    if ($physDisk) {
        $diskType = switch ([string]$physDisk.MediaType) {
            "SSD" { "SSD" }
            "HDD" { "HDD" }
            "SCM" { "SCM" }
            default {
                # Fallback: parse model string for common SSD indicators
                if ($physDisk.Model -match "SSD|NVME|NVM|SOLID") { "SSD" } else { "HDD" }
            }
        }
        $diskHealth = $physDisk.HealthStatus
    }
} catch {
    # Storage module not available — attempt WMI fallback
    $wmiDisk = Invoke-WmiSafe -Class "Win32_DiskDrive"
    if ($wmiDisk) {
        $model = ($wmiDisk | Select-Object -First 1).Model
        $diskType = if ($model -match "SSD|NVME|NVM|SOLID") { "SSD" } else { "HDD" }
    }
}

# ---------------------------------------------------------------------------
# 7. Assemble and write the CSV row
# ---------------------------------------------------------------------------
$timestamp   = (Get-Date).ToUniversalTime().ToString("o")
$machineName = $env:COMPUTERNAME

$row = [PSCustomObject]@{
    Timestamp         = $timestamp
    MachineName       = $machineName
    CPU_Pct           = $cpuPct
    RAM_Pct           = $ramPct
    PageFile_Pct      = $pfPct
    DiskQueue_C       = $diskQueue
    Top1_Process      = $procColumns["Top1_Process"]
    Top1_CPU_Pct      = $procColumns["Top1_CPU_Pct"]
    Top2_Process      = $procColumns["Top2_Process"]
    Top2_CPU_Pct      = $procColumns["Top2_CPU_Pct"]
    Top3_Process      = $procColumns["Top3_Process"]
    Top3_CPU_Pct      = $procColumns["Top3_CPU_Pct"]
    Top4_Process      = $procColumns["Top4_Process"]
    Top4_CPU_Pct      = $procColumns["Top4_CPU_Pct"]
    Top5_Process      = $procColumns["Top5_Process"]
    Top5_CPU_Pct      = $procColumns["Top5_CPU_Pct"]
    BootTime_UTC      = $bootTimeUtc
    DiskType          = $diskType
    DiskHealthStatus  = $diskHealth
}

# One CSV file per machine per day — append mode
$dateStamp  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd")
$outputFile = Join-Path $MetricsPath "${machineName}_${dateStamp}.csv"

# Append with retry to handle file contention when many machines write simultaneously
$maxRetries = 5
$attempt    = 0
$written    = $false
while (-not $written -and $attempt -lt $maxRetries) {
    try {
        $attempt++
        $row | Export-Csv -Path $outputFile -Append -NoTypeInformation -Encoding UTF8 -Force
        $written = $true
    } catch {
        if ($attempt -lt $maxRetries) {
            Start-Sleep -Milliseconds (Get-Random -Minimum 500 -Maximum 3000)
        } else {
            Write-Error "Failed to write metrics after $maxRetries attempts: $_"
            exit 1
        }
    }
}

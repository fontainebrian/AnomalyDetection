# Endpoint Anomaly Detection System

Monitors Windows endpoints for performance anomalies using statistical baselines. Metrics are collected every 15 minutes from each machine, daily baselines are built from 30 days of history, and an analyst runs the anomaly report on demand to identify issues ranked by priority.

---

## Scripts

| Script | Runs On | Schedule |
|---|---|---|
| `Collect-EndpointMetrics.ps1` | Each endpoint | Every 15 minutes via GPO Scheduled Task |
| `Build-Baselines.ps1` | Admin/server machine | Daily at 2:00 AM via Task Scheduler |
| `Analyze-Anomalies.ps1` | Admin/analyst machine | On demand (manually) |
| `Config.ps1` | — | Dot-sourced by all scripts — edit before deploying |

---

## How It Works

### 1. Collection — `Collect-EndpointMetrics.ps1`
Runs as SYSTEM on every managed endpoint. Each run appends one row to a shared CSV file named `MACHINENAME_YYYY-MM-DD.csv` in the metrics folder. Collects:

- **CPU %** — averaged across 3 samples, 5 seconds apart
- **RAM %** — used physical memory as a percentage of total
- **Page File %** — current page file usage vs. allocated size
- **Disk Queue Length (C:)** — current I/O queue depth on C:
- **Top 5 processes by CPU** — name and CPU % for each
- **Last boot time** (UTC)
- **Disk type** (SSD / HDD) and **health status**

Uses WMI with a safe fallback that returns `$null` instead of throwing, so a single failed query never aborts the run. Writes with up to 5 retries and a random back-off to handle simultaneous writes from many endpoints.

### 2. Baselining — `Build-Baselines.ps1`
Runs nightly on the admin machine. For each endpoint that has at least **14 days** of metric files within the last **30 days**, it computes a statistical profile using **Welford's online algorithm** (numerically stable, single-pass, low memory). Writes one JSON file per machine to the baselines folder:

```json
{
  "MachineName": "PC01",
  "GeneratedUtc": "2026-04-03T02:00:00Z",
  "DaysOfData": 28,
  "WindowDays": 30,
  "Metrics": {
    "CPU_Pct":      { "Samples": 2880, "Mean": 12.3450, "StdDev": 4.2300 },
    "RAM_Pct":      { "Samples": 2880, "Mean": 61.1200, "StdDev": 3.1100 },
    "PageFile_Pct": { "Samples": 2880, "Mean":  8.4500, "StdDev": 2.0500 },
    "DiskQueue_C":  { "Samples": 2880, "Mean":  0.1200, "StdDev": 0.0800 }
  }
}
```

Machines with fewer than 14 days of data are skipped and logged as `SKIP`.

### 3. Analysis — `Analyze-Anomalies.ps1`
Reads today's metric CSVs and compares the most recent row for each machine against its baseline. Flags anomalies using two methods:

**Statistical detection** (requires a baseline):
Calculates a Z-score: how many standard deviations the current value is above the baseline mean. Triggers at ≥ 2.5 σ.

**Absolute threshold fallback** (used when no baseline exists yet, or as a hard safety net):

| Metric | Absolute Threshold |
|---|---|
| CPU % | ≥ 85% |
| RAM % | ≥ 90% |
| Page File % | ≥ 75% |
| Disk Queue (C:) | ≥ 5.0 |

**Disk health** is always checked regardless of thresholds — a status of `Warning`, `Unhealthy`, or `Unknown` is always a P1.

#### Priority Levels

| Priority | Condition |
|---|---|
| P1 - Critical | ≥ 4.0 σ above baseline, or disk health failure |
| P2 - High | 3.0–3.9 σ above baseline, or absolute threshold breach |
| P3 - Medium | 2.5–2.9 σ above baseline |

Output is a CSV report saved to the reports folder, sorted P1 → P2 → P3, and opened automatically in Excel if available. Each row includes the machine name, metric, current value, baseline mean/StdDev, Z-score, top processes, and a recommended action.

---

## Folder Structure

All data is stored under `$RootPath` (default: `C:\Intel\AnomalyResults`). Change this to a UNC path for production.

```
C:\Intel\AnomalyResults\
  metrics\       ← Raw CSVs written by endpoints  (MACHINENAME_YYYY-MM-DD.csv)
  baselines\     ← Per-machine baseline JSON files (MACHINENAME.json)
  reports\       ← Anomaly report CSVs             (AnomalyReport_YYYY-MM-DD_HHMM.csv)
  logs\          ← Analysis run logs               (analyze_YYYY-MM-DD.log)
```

---

## Configuration — `Config.ps1`

Edit this file before deploying. All other scripts dot-source it.

| Setting | Default | Description |
|---|---|---|
| `$RootPath` | `C:\Intel\AnomalyResults` | Root data folder. Use a UNC path in production. |
| `$CpuSampleCount` | `3` | CPU samples averaged per collection run |
| `$CpuSampleInterval` | `5` | Seconds between CPU samples |
| `$BaselineWindowDays` | `30` | Days of history used to build baselines |
| `$BaselineMinDays` | `14` | Minimum days of data required to baseline a machine |
| `$StdDevThreshold` | `2.5` | Z-score to trigger a P3 warning |
| `$StdDevHigh` | `3.0` | Z-score to trigger a P2 alert |
| `$StdDevCritical` | `4.0` | Z-score to trigger a P1 critical |

---

## Deployment

### Recommended Run Schedule (Where + When)

- **Collect-EndpointMetrics.ps1**
  - **Where:** Every monitored endpoint
  - **When:** Every 15 minutes (continuous)
- **Build-Baselines.ps1**
  - **Where:** One central admin/server machine
  - **When:** Once daily at 2:00 AM
- **Analyze-Anomalies.ps1**
  - **Where:** Central admin/server machine
  - **When:** On demand, or scheduled (recommended: daily in the morning after baseline build)
- **Config.ps1**
  - **Where:** Shared scripts folder
  - **When:** Edit only when tuning paths, windows, thresholds, or actions

### Endpoints — `Collect-EndpointMetrics.ps1`
Deploy via GPO Scheduled Task on all managed machines:
- **Action:** `PowerShell.exe -NonInteractive -ExecutionPolicy Bypass -File "\\server\ITMonitoring\scripts\Collect-EndpointMetrics.ps1"`
- **Trigger:** Repeat every 15 minutes, indefinitely
- **Run As:** SYSTEM (or a service account with write access to `$MetricsPath`)
- **Condition:** Run whether user is logged on or not

### Admin Machine — `Build-Baselines.ps1`
- **Action:** `PowerShell.exe -NonInteractive -ExecutionPolicy Bypass -File "C:\Intel\Projects\AnomalyDetection\Build-Baselines.ps1"`
- **Trigger:** Daily at 2:00 AM
- **Run As:** A service account with read access to `$MetricsPath` and write access to `$BaselinesPath`

### First-Run Timeline
New machines will be skipped by `Build-Baselines.ps1` until they have 14 days of metric files. During this window, `Analyze-Anomalies.ps1` will still flag issues using absolute thresholds.

---

## Requirements

- PowerShell 5.1 or later
- Windows 8 / Server 2012 or later (for `Get-PhysicalDisk`)
- Read/write access to the shared `$RootPath` folder for all relevant accounts

# Data Transfer Tool — System Architecture (`v2.1.14`)

> **NOAA Scientific Product Disclaimer**
>
> *This repository is a scientific product and is not official communication of the National Oceanic and Atmospheric Administration, or the United States Department of Commerce. All NOAA GitHub project code is provided on an 'as is' basis and the user assumes responsibility for its use.*

---

## 1. High-Level Architectural Overview

The **Data Transfer Tool** (`data_transfer_tool.ps1`, compiled to `DataTransferTool_v2.1.14.exe`) is a single-file, event-driven **Windows Forms desktop application** and **headless CLI runner** written in PowerShell with embedded C# (`Add-Type`) runtime primitives. It orchestrates high-volume transfers across **Local Storage**, **Google Cloud Storage (GCS)**, and **Google Drive** using a dual-engine execution layer (**Rclone** and **Google Cloud SDK `gcloud storage`**).

### Core Design Goals
1. **Non-Blocking UI & Preemptible Job Control:** Transfers run in isolated `cmd.exe` -> `rclone.exe` / `gcloud.cmd` child process trees, monitored by a `100ms` WinForms `Timer` (`$Global:JobTimer`), keeping the GUI responsive for queue management, profile editing, and `<5ms` process-tree pause/resume.
2. **Flat-Memory High-Scale Telemetry (`500,000+` files):** Embedded C# `DataTransferTool.TransferEventStore` streams 100% of events directly to disk (`_events.csv`, `.txt`, `_failed.txt`) while bounding in-memory **Live Details** to a `2,500`-row ring buffer and up to `10,000` failure records.
3. **PowerShell 5.1 & `ps2exe` Binary Compatibility:** Pure ASCII source (`0` non-ASCII characters), `.NET` `System.IO.File` / `FileInfo` APIs for `%TEMP%` 8.3 short-path safety, and typed `.Add()` collection loops.

---

## 2. System Component Diagram

```mermaid
flowchart TD
    UI["WinForms Profile Manager UI (STA Thread)"] -->|"100ms Poll"| Timer["$Global:JobTimer (Non-Blocking Runner)"]
    CLI["Headless CLI (-RunProfile)"] --> Runner["Start-ProfileJob / Complete-ProfileJob"]
    UI --> Editor["5-Tab Profile Editor (Non-Blocking)"]
    UI --> Preview["Live Differences Preview (--dry-run, 150ms Timer)"]
    UI --> Queue["Sequential Queue ($Global:TransferQueue)"]
    Queue --> Runner
    Timer -->|"Drain-JobLogStream"| Parser["Parse-JobLogLine (Fast C# JSON + 3s Stats)"]
    Runner --> Plan["Build-ProfileCommandPlan"]
    Plan -->|"Rclone Mode"| Rclone["rclone.exe (--use-json-log, --fast-list)"]
    Plan -->|"gcloud Mode"| GCloud["gcloud storage (rsync / cp)"]
    Runner -->|"NtSuspendProcess / NtResumeProcess"| ProcTree["DataTransferTool.ProcessTreeHelper"]
    Parser --> Store["DataTransferTool.TransferEventStore (2,500 Ring + Disk Streams)"]
    Store -->|"Live Snapshot / Final"| HTML["Write-HtmlAuditReport (All-Objects Paginated JS)"]
    Store --> CSV["_events.csv (Unlimited Disk Stream)"]
    Store --> TXT[".txt Raw Audit Log"]
    Store --> Failed["_failed.txt (Retry Failed Only)"]
```

---

## 3. Runtime Layers & Embedded C# Components

### 3.1 Embedded C# Assemblies (`Add-Type`)
Defined at the top of `data_transfer_tool.ps1` (`L10-L538`):

| Class / Struct | Responsibility | Key Limits & Mechanics |
| :--- | :--- | :--- |
| `DataTransferTool.TransferEvent` | Value struct representing one file/error event | Fields: `Time`, `Status`, `File`, `SizeBytes`, `SizeHuman`, `Speed`, `Reason`. |
| `DataTransferTool.TransferEventStore` | High-scale event ring buffer + disk streamer | `_ring` capacity `2,500` (Live Details), `_failures` cap `10,000`, `_failedPathSet` deduped `HashSet`. Opens `_events.csv`, `.txt`, and `_failed.txt` with `FileShare.ReadWrite` (64 KB buffer) and flushes every `200` writes. Includes `FastExtractJsonString` / `FastExtractJsonLong` / `FastExtractJsonDouble` (zero-allocation JSON field extraction for per-file events) and `BuildHtmlDataPayload` (streams entire CSV into compact JS array for HTML reports). |
| `DataTransferTool.ProcessTreeHelper` | Win32 native process-tree suspend/resume | Uses `CreateToolhelp32Snapshot` to walk parent->child PIDs (`cmd.exe` -> `rclone.exe` / `python.exe`) and calls `ntdll.dll` `NtSuspendProcess` / `NtResumeProcess` (`SetTreeSuspended`) in `<5ms`. |

### 3.2 Profile & Persistence Layer
All persistent state lives in `%APPDATA%\DataTransferTool\`:
* `tasks_v1.json`: Saved profiles (`$Global:Tasks`), auto-migrated on load via `Ensure-ProfileSchema`. Tracks `Id`, `Name`, `Group`, `SyncMode`, `ConflictPolicy`, `MaxDeletePercent`, `EnginePreference`, `ProfileThreads`, `IncludeGlobalFilters`, `CustomFilters`, `Exclusions`, `IncludedItems`, `Src*`/`Dst*` endpoint metadata, cumulative stats (`CumulativeCopied`, `CumulativeBytes`, `ResumeCount`), and artifact paths.
* `settings.json`: Global application settings (`$Global:AppSettings`), including tool paths, `IsDarkMode`, `IsDebugMode`, `TransferThreads` (`1–16`), `CustomFilters` (Global Exclusion Filters), `GcsAuthType`, `GcsServiceAccountKeyPath`, `ForceRcloneGcs`, `DriveClientId`/`Secret`, `AutoResumeOnQuotaOrNet`, and `MinimizeToTray`.
* `rclone_persistent.conf`: Managed Rclone configuration storing `[GWorkspaceAuth]` (Google Drive) and `[GCSBridge]` (GCS OAuth / Service Account / ADC bridge).

### 3.3 Transfer Execution & Concurrency Engine (`Build-ProfileCommandPlan`)
`Build-ProfileCommandPlan` (`L4459+`) selects the execution engine and builds a temporary `.bat` launcher in `%TEMP%`:

1. **Engine Selection (`$useGCloud` vs. Rclone):**
   * Uses `gcloud storage` when `GcsAuthType != "ServiceAccount"`, `ForceRcloneGcs == $false`, `EnginePreference != "ForceRclone"`, `SyncMode` is `Backup` or `Mirror`, and endpoints are `LOCAL <-> GCS` or `GCS <-> GCS` (without `RetryFailedFile`).
   * Uses `rclone.exe` for Google Drive, `Move`, `TwoWaySync` (`bisync`), `ServiceAccount`, `ForceRclone`, or `Retry Failed Only`.
2. **Provider-Aware Concurrency:**
   * **GCS / Local (Rclone):** `--transfers <1-16>`, `--checkers max(8, 2*transfers)`, `--multi-thread-streams 4`, `--buffer-size 32M`, `--gcs-bucket-policy-only`, `--gcs-no-check-bucket`, `--fast-list` (when GCS/Drive involved). **No `--tpslimit`** throttling.
   * **Google Drive (Rclone):** Auto-caps `--transfers` at `4`, sets `--checkers = transfers`, `--tpslimit = transfers`, `--drive-pacer-min-sleep 50ms`, `--drive-chunk-size 64M`.
   * **`gcloud storage`:** Sets `CLOUDSDK_STORAGE_PROCESS_COUNT` (`1–4`) and `CLOUDSDK_STORAGE_THREAD_COUNT` in the `.bat` environment.
3. **Exclusion Filter Pipeline:**
   * Merges Global Exclusion Filters (`$Global:AppSettings.CustomFilters`, if `IncludeGlobalFilters == $true`) + Per-Profile `CustomFilters` + unchecked `Exclusions` folders.
   * `ConvertTo-RcloneExcludePatterns` translates Windows globs (`*\thumbs.db`, `Archive\`) into Rclone globs (`**/thumbs.db`, `**/Archive/**`) written to a temporary `--exclude-from` file with `--ignore-case`.
4. **Dry-Run vs. Production Retries:**
   * `--dry-run` (Simulated Run) uses `--retries 1` for single-pass comparison; real transfers use `--retries 5 --retries-sleep 15s --low-level-retries 10`.

---

## 4. Real-Time Telemetry & Audit Pipeline

```mermaid
sequenceDiagram
    participant Child as "cmd.exe -> rclone.exe"
    participant Log as "%TEMP%\transfer_run_*.log"
    participant Timer as "100ms JobTimer / 150ms DryTimer"
    participant Store as "TransferEventStore"
    participant UI as "Live Details & Raw Console"

    Child->>Log: Write JSON lines (Copied/Error + 3s stats)
    Timer->>Log: Drain-JobLogStream (FileStream ReadWrite Seek)
    Timer->>Store: Parse-JobLogLine (Fast C# per-file / ConvertFrom-Json stats)
    Store->>UI: Update 2,500-row VirtualMode grid + Threads N/M banner
    UI->>Store: Open HTML Report -> FlushStreams() -> BuildHtmlDataPayload()
    Store-->>UI: Self-contained paginated HTML (all CSV rows)
```

* **Progress Calculation (`Get-JobProgressMetrics`):** Uses `BytesTransferred / TotalBytes` (falling back to item counts) and caps running progress at **`99%`** until `Process.HasExited` is true.
* **In-Flight Visibility:** Reads `stats.transferring[]` every 3s to show live `TRANSFERRING` rows (`Time = LIVE`) in the grid and `Threads: N/M active` in the pinned banner without writing incomplete rows to `_events.csv`.

---

## 5. Authentication & Cloud Listing Architecture

| Provider | Auth Mode | Credential Source | Browser Directory Listing |
| :--- | :--- | :--- | :--- |
| **GCS** | `GCS OAuth (gcloud SDK)` | `gcloud` CLI + `%APPDATA%\gcloud\application_default_credentials.json` | Primary: GCS JSON API v1 (`delimiter=/&includeFoldersAsPrefixes=true` via `gcloud auth print-access-token`); Fallback: `gcloud storage ls` -> `objects list` -> `gsutil ls` -> `rclone lsjson`. |
| **GCS** | `GCS OAuth (Rclone)` | `[GCSBridge]` token in `rclone_persistent.conf` | Primary: GCS JSON API v1 (using `[GCSBridge]` bearer token, auto-refreshed if `<2m` to expiry); Fallback: `rclone lsjson --gcs-directory-markers`. |
| **GCS** | `Service Account (.json)` | JSON Key via `GOOGLE_APPLICATION_CREDENTIALS` & `service_account_file` | Primary: GCS JSON API v1; Fallback: `rclone lsjson --gcs-directory-markers`. |
| **Google Drive** | Rclone OAuth | `[GWorkspaceAuth]` in `rclone_persistent.conf` (optional custom Client ID/Secret) | `rclone lsjson --max-depth 1 --no-mimetype` (`My Drive` or `Shared Drive` `drive-team-drive`). |

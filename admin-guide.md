# Data Transfer Tool — System Administrator Guide (`v2.1.13`)

> **NOAA Scientific Product Disclaimer**
>
> *This repository is a scientific product and is not official communication of the National Oceanic and Atmospheric Administration, or the United States Department of Commerce. All NOAA GitHub project code is provided on an 'as is' basis and the user assumes responsibility for its use.*

---

## 1. Deployment & Prerequisites

### 1.1 Supported Environments
* **Operating System:** Windows 10 / Windows 11 / Windows Server (64-bit).
* **Runtime:** Windows PowerShell 5.1 (built-in) or `DataTransferTool_v2.1.13.exe` (standalone compiled STA executable, no console window).
* **External CLI Dependencies:**
  * **`rclone.exe`** (tested with `v1.72.1`): Required for Google Drive, `Move`, `Two-Way Sync`, `Retry Failed Only`, `Service Account`, and `Force Rclone` GCS jobs.
  * **Google Cloud SDK (`gcloud.cmd`)**: Required when using `GCS OAuth (gcloud SDK)` or `gcloud storage` transfers.
  * **Discovery Order:** The tool checks user-configured paths in **Configuration Settings**, then the application folder (`$Global:ScriptDir`), then common install paths (`C:\rclone`, `C:\Program Files\rclone`, `%LOCALAPPDATA%\Google\Cloud SDK\google-cloud-sdk\bin`, `C:\Program Files (x86)\Google\Cloud SDK\google-cloud-sdk\bin`), and finally system `PATH`.

### 1.2 Startup Environment Hygiene
On launch, `data_transfer_tool.ps1` automatically:
1. Removes broken Windows App Execution Alias registry overrides under `HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths\python.exe` and `python3.exe` so `gcloud.cmd` resolves its bundled Python cleanly.
2. Creates `%APPDATA%\DataTransferTool\` and `C:\data_transfer_log\` if absent.
3. Auto-migrates legacy `v1.1.x` task records in `tasks_v1.json` via `Ensure-ProfileSchema`.

---

## 2. File System Locations & Data Governance

| Path | Purpose | Backup / Retention Notes |
| :--- | :--- | :--- |
| `%APPDATA%\DataTransferTool\tasks_v1.json` | Saved transfer profiles, group tags, cumulative stats, and last log paths | Back up before major upgrades or workstation migrations. |
| `%APPDATA%\DataTransferTool\settings.json` | Global settings (tool paths, thread count, Global Exclusion Filters, auth mode, custom Drive OAuth client) | Per-user configuration. |
| `%APPDATA%\DataTransferTool\rclone_persistent.conf` | Encrypted/serialized Rclone OAuth tokens (`[GWorkspaceAuth]`, `[GCSBridge]`) | **Sensitive:** Contains OAuth refresh tokens. Restrict NTFS permissions to the owning user/service account. |
| `C:\data_transfer_log\<Profile>_<Timestamp>.html` | Self-contained paginated HTML audit report | Safe to archive or share internally. |
| `C:\data_transfer_log\<Profile>_<Timestamp>_events.csv` | Full structured CSV event log (all copied, skipped, failed, warning rows) | Unbounded; prune periodically on servers with high transfer volume. |
| `C:\data_transfer_log\<Profile>_<Timestamp>.txt` | Raw console & CLI output audit log | Used for compliance/troubleshooting. |
| `C:\data_transfer_log\<Profile>_<Timestamp>_failed.txt` | Deduplicated list of failed relative paths | Consumed by **Retry Failed Only** (`--files-from-raw --no-traverse`). |
| `%TEMP%\excludes_*.txt`, `run_profile_*.bat`, `transfer_run_*.log` | Ephemeral execution artifacts | Automatically deleted on job completion, cancellation, or app exit. |

---

## 3. Authentication & Security Administration

### 3.1 Choosing the Right GCS Authentication Mode
Configure in **Modify Profile -> 2. Source & Destination** (dropdown) or **Configuration Settings**:

1. **Service Account (`.json`) — Recommended for Unattended / Scheduled / Multi-Hour Jobs:**
   * Does not expire due to organizational Google Workspace OAuth session timeouts.
   * Requires least-privilege IAM roles on the target GCS bucket (e.g., `roles/storage.objectAdmin` or `roles/storage.objectCreator` + `roles/storage.objectViewer`).
   * **Note:** Bucket listing and transfers use `--gcs-bucket-policy-only` and `--gcs-no-check-bucket` so project-level `storage.buckets.create` permissions are not required.
2. **GCS OAuth (Rclone):**
   * Stores an OAuth2 refresh token under `[GCSBridge]` in `rclone_persistent.conf`.
   * Automatically selected when **Force Rclone Engine** is enabled on a profile.
   * Scoped **Sign Out** deletes `[GCSBridge]` immediately without affecting `gcloud`.
3. **GCS OAuth (`gcloud SDK`):**
   * Uses `gcloud auth` + Application Default Credentials (`%APPDATA%\gcloud\application_default_credentials.json`).
   * Subject to Google Workspace ReAuth session limits; if expired mid-transfer, the circuit breaker halts cleanly with status **`Auth Expired`**.

### 3.2 Google Drive Custom OAuth Client
For high-volume Google Drive transfers, administrators should configure a dedicated GCP OAuth Client ID and Client Secret in **Configuration Settings -> Google Drive API - Custom OAuth Client** to avoid shared-client rate-limit contention (`403 userRateLimitExceeded`).

---

## 4. Concurrency, Bandwidth & Resource Tuning

| Setting | Default | Range | Admin Guidance |
| :--- | :--- | :--- | :--- |
| **Transfer Threads** (Global / Per-Profile) | `3` | `1–16` | **Local <-> GCS:** `8–16` recommended on >=1 Gbps links with SSDs; `4–8` for SMB/spinning HDDs to avoid disk thrashing.<br>**Google Drive:** Automatically capped at `4` with `--tpslimit` and `--drive-pacer-min-sleep 50ms` to prevent `403` quota bans. |
| **Checkers** (Auto) | `max(8, 2*T)` (GCS/Local) | Auto | Scaled automatically so directory comparison never bottlenecks uploads. |
| **Chunk & Buffer Memory** (Auto) | `32M` buffer, `64M` Drive chunk | Auto | Peak RAM per active Rclone job scales with `--transfers` and `--buffer-size`. |
| **Auto-Resume on Network/Quota** | `Off` | `1–5` attempts (`120s` backoff) | Enable for overnight WAN transfers prone to transient drops or Drive quota cooldowns. |

---

## 5. Unattended Windows Task Scheduler Automation

Profiles scheduled via **Modify Profile -> 5. Schedule** register native Windows Scheduled Tasks named:
`DataTransferTool_<SanitizedProfileName>`

* **Action Executed:**
  ```powershell
  powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "<ScriptDir>\data_transfer_tool.ps1" -RunProfile "<ProfileName>"
  ```
* **Supported Frequencies:** `Hourly`, `Daily`, `Weekly` (with day selection), `At Logon`, or `Manual`.
* **Headless Exit Codes (`Invoke-HeadlessProfileRun`):**
  * `0`: Completed successfully.
  * `1`: Completed with file failures or CLI error.
  * `2`: Named profile not found in `tasks_v1.json`.
  * `3`: Failed pre-flight checks (missing bucket or missing ADC/credentials).
* **Admin Tip:** Ensure the scheduled task runs under a Windows account that has read access to `%APPDATA%\DataTransferTool\` and write access to `C:\data_transfer_log\`, and use a **Service Account JSON key** for unattended GCS runs.

---

## 6. Operational Troubleshooting for Administrators

* **`can't make bucket without project number`:** Ensure the profile's Destination Bucket is populated (v2.0.8+ validates this pre-flight and passes `--gcs-no-check-bucket`).
* **Preview/Transfer hits `Access is denied` on specific source files:** Use **Simulated Run -> `Errors Only (N)`** to isolate the exact NTFS paths lacking read permissions, or add exclusions under **Global Exclusion Filters**.
* **Corrupted `gcloud` composite upload trackers (`404 Tracker File Not Found`):** Handled automatically by `Clear-GcsStaleTrackers` before every non-resume run (`%APPDATA%\gcloud\storage\tracker-files` and `%USERPROFILE%\.gsutil\tracker-files`).

# Data Transfer Tool (`data_transfer_tool.ps1`) User Guide

> **NOAA Scientific Product Disclaimer**
> 
> *This repository is a scientific product and is not official communication of the National Oceanic and Atmospheric Administration, or the United States Department of Commerce. All NOAA GitHub project code is provided on an ‘as is’ basis and the user assumes responsibility for its use. Any claims against the Department of Commerce or Department of Commerce bureaus stemming from the use of this GitHub project will be governed by all applicable Federal law. Any reference to specific commercial products, processes, or services by service mark, trademark, manufacturer, or otherwise, does not constitute or imply their endorsement, recommendation or favoring by the Department of Commerce. The Department of Commerce seal and logo, or the seal and logo of a DOC bureau, shall not be used in any manner to imply endorsement of any commercial product or activity by DOC or the United States Government.*

---

## Guide Version & Compatibility
* **Target PowerShell Script**: `data_transfer_tool.ps1`
* **Application Version**: `v2.1.15`
* **Last Updated**: December 2026

> **Note on Maintenance**: This document is synchronized directly with `data_transfer_tool.ps1`. Whenever new features, settings, or authentication options are introduced in script version updates, this User Guide is updated accordingly.

---

## Table of Contents
1. [Overview & Interface Layout](#1-overview--interface-layout)
2. [Step-by-Step Transfer Workflows](#2-step-by-step-transfer-workflows)
   - [Workflow A: Transferring Local Files/Folders to Google Drive](#workflow-a-transferring-local-filesfolders-to-google-drive)
     - [Google Drive - Custom OAuth Credentials (Client ID / Secret)](#google-drive---custom-oauth-credentials-client-id--secret)
   - [Workflow B: Transferring Local Files/Folders to Google Cloud Storage (GCS)](#workflow-b-transferring-local-filesfolders-to-google-cloud-storage-gcs)
   - [Workflow C: Transferring Files/Folders from Google Drive to Google Cloud Storage (GCS)](#workflow-c-transferring-filesfolders-from-google-drive-to-google-cloud-storage-gcs)
3. [Configuration & Settings Options Reference](#3-configuration--settings-options-reference)
   - [Configuration Settings Modal](#31-configuration-settings-modal)
   - [Exclusion Filters Modal](#32-exclusion-filters-modal)
   - [Theme & Credentials Controls](#33-theme--credentials-controls)
4. [Task History, Resuming, & Audit Logs](#4-task-history-resuming--audit-logs)
5. [Troubleshooting & FAQ](#5-troubleshooting--faq)
6. [Changelog](#6-changelog)

---

## 1. Overview & Interface Layout

The **Data Transfer Tool** is a PowerShell Windows Forms application designed for high-performance, observable, and multi-threaded data transfers across **Local Storage**, **Google Cloud Storage (GCS)**, and **Google Drive** (Personal My Drive & Enterprise Shared Drives).

![Data Transfer Tool Main Window (v2.1.4)](docs/images/main-window.png)

### Main Screen Components:
* **Menu Bar & Action Toolbar (Top)**: Create or modify profiles, launch transfers, run a **Simulated Run (Differences Preview)**, manage the live queue, pause/resume, stop, retry failed files, open HTML/CSV/TXT reports, toggle Dark/Light mode, or open Global Settings.
* **Profiles & Transfer Queue Grid (Upper Pane)**: Displays all saved profiles (automatically migrating legacy `tasks_v1.json` records on startup) with group filtering, search, live status/speed updates, queue reordering (**Up**, **Down**, **Run Next**, **Dequeue**), and a right-click context menu (including **Assign to Group >**).
* **Tabbed Profile Editor Modal (`New` / `Modify`)**: Opens a 5-category window (**1. General**, **2. Source & Destination**, **3. Sync & Safety Rules**, **4. Exclusion Filters**, **5. Schedule**) that can be opened and saved **while another profile is actively transferring**.

![Profile Editor Modal (5-Category View)](docs/images/profile-editor.png)
  * **4 Sync Modes**: **Backup (Additive Copy)**, **Mirror (Exact Clone)**, **Move (Delete Source)**, and **2-Way Sync (Bidirectional via `rclone bisync`)** with conflict resolution and `--max-delete` safety caps.
  * **Windows Task Scheduler Integration (`5. Schedule`)**: Register Hourly, Daily, Weekly, or At-Logon schedules executing headless `-RunProfile "<Name>"` runs.
* **Live Details & Raw Console (Lower Pane)**: Dynamically displays the active/paused job or saved CSV/log history for whichever profile row is selected, using a fixed-memory ring buffer engineered for 500,000+ files.
* **Windows System Tray**: Optionally minimize to the System Tray with completion/alert balloon notifications.

---

## 2. Step-by-Step Transfer Workflows

---

### Workflow A: Transferring Local Files/Folders to Google Drive

Use this workflow to upload local files or directories from your computer or network share into Google Drive (either your personal **My Drive** or an enterprise **Shared Drive**).

#### Step 1: Set Up Source Storage (Local)
1. In the **Source Storage** panel (top-middle), select **`LOCAL`** from the Storage Provider dropdown.
2. Click **Select Folder** (or type a path) to pick the directory containing the data you want to upload.
3. The directory items will appear in the lower **Include** checklist.
   - By default, all items are checked.
   - Uncheck any subfolders or files you want to exclude from the transfer.
   - Use **Check All** or **Uncheck All** for quick bulk selection.

#### Step 2: Set Up Destination Storage (Google Drive)

##### Google Drive - Custom OAuth Credentials (Client ID / Secret)

By default, the tool authenticates to Google Drive through a built-in shared OAuth application. For most users this works seamlessly. However, if your organization requires transfers under a dedicated Google Cloud project, or if you encounter API quota limits caused by shared credential usage, you can supply your own OAuth Client ID and Secret. To obtain an OAuth Client ID, please submit a [Google Cloud Platform (GCP) Service Request](https://apps-st.fisheries.noaa.gov/jira/servicedesk/customer/portal/14/create/394) request.

When credentials are supplied:

- All Google Drive API calls (transfers, authentication, and token refreshes) are routed through your own OAuth application instead of the shared built-in one.
- Your transfers have a dedicated API quota, separate from other users of this tool.
- The **Login / Auth** button label updates to **`Auth (GDrive - Custom ID)`** to confirm your custom credentials are active, or **`Auth (GDrive - Built-in)`** when no credentials are set.
- Credentials are optional. If the Client ID and Secret fields are left blank, the tool falls back to its standard built-in OAuth application with no change in functionality.
- No manual **Sign Out** step is required when switching credentials. Update the fields, save, and click **Login / Auth**; the tool handles the reset automatically.

Configure the Client ID and Secret in **Settings** before clicking **Login / Auth**. The settings fields are described in [Configuration Settings Modal](#31-configuration-settings-modal).

1. In the **Target Storage** panel (top-right), select **`GDRIVE`** from the Storage Provider dropdown.
2. Observe the authentication badge:
   - **`Auth (GDrive - Built-in)`**: Standard built-in Rclone OAuth credentials.
   - **`Auth (GDrive - Custom ID)`**: Your custom organizational OAuth Client credentials (configured under Settings).
3. If not yet authenticated, click **Login/Auth**. A browser window will open asking for Google authentication and permission. Follow the prompts to authorize access.
4. Select the target Drive Type in the project dropdown:
   - **`My Drive`**: Personal Google Drive storage.
   - **`Shared Drive`**: Displays a secondary dropdown listing all team/shared drives you have access to. Select your target team drive.
5. Double-click folders in the Target directory list to navigate into your desired destination subfolder.
   - To create a new destination folder, click **New Folder**, enter the folder name, and click OK.

#### Step 3: Configure and Start Transfer
1. In the bottom-right panel, enter a descriptive **Task Name** (e.g., `Local_To_GDrive_Hydrology_Docs`).
2. Verify **Transfer Threads** (default is `3`).
   > ⚠️ **Important Rate Limit Note**: For Google Drive transfers, keep threads set between **1 and 3**. Setting threads to 4 or higher can trigger Google Drive HTTP 403 Rate Limit Quota Exceeded errors.
3. Click **START TRANSFER**.
4. The tool automatically runs a pre-flight file scan, builds the transfer batch, and displays live progress, transfer speed, item counters, and color-coded log lines in the bottom console.

---

### Workflow B: Transferring Local Files/Folders to Google Cloud Storage (GCS)

Use this workflow to upload data from local disks or network drives to a Google Cloud Storage bucket using either **User OAuth** or a **Service Account JSON Key**.

#### Step 1: Set Up Source Storage (Local)
1. In the **Source Storage** panel, select **`LOCAL`** from the Storage Provider dropdown.
2. Click **Select Folder** to browse and select the local source folder.
3. Use the **Include** checklist to refine which subfolders or files to include.

#### Step 2: Select GCS Authentication Method & Target Bucket
1. In the **Target Storage** panel, select **`GCS`** from the Storage Provider dropdown.
2. Choose your **Auth Method**:

   ##### Method 1: User Account (OAuth)
   - Select **`User Account (OAuth)`** in the Auth Method dropdown.
   - If not logged in, click **Login/Auth**. The tool executes `gcloud auth login` and `gcloud auth application-default login`. Complete the login in your web browser.
   - Select your GCP Project from the **Project** dropdown.
   - **Automatic Bucket Discovery**: Once a valid project is selected, the tool automatically queries Google Cloud and populates all accessible buckets into the Bucket dropdown (starting with `--- Select Bucket ---`).
   - Select your target bucket from the dropdown to automatically load its directory listing.
   - *Manual Entry & Fallback*: If your account only has bucket-level access (without project-level `storage.buckets.list` permissions) or you selected **`[ No Project ID (Manual) ]`**, the dropdown remains editable (`DropDown` style). Simply type the bucket name into the field and press **Enter** to open it.

   ##### Method 2: Service Account JSON Key (Headless / Automated)
   - Select **`Service Account (.json)`** in the Auth Method dropdown (or configure via Settings).
   - Click **Select Key** and select your Service Account `.json` key file.
   - The application validates the key file, activates the Service Account, and automatically populates/locks the associated Project ID.
   - The tool attempts to auto-populate accessible buckets for that project. If the Service Account only has bucket-level IAM roles (`roles/storage.objectAdmin`), the bucket field gracefully reverts to manual text mode (`Type Bucket & Press Enter...`), allowing you to type the target bucket name directly and press **Enter**.
   - *Advantage*: Service Account transfers run headless via Rclone using bucket-level IAM permissions, bypassing project-wide service usage checks.

3. Navigate to the target subfolder by double-clicking directory rows, or click **New Folder** to create a new folder path in the bucket.

#### Step 3: Configure and Start Transfer
1. Enter a **Task Name** (e.g., `GCS_Upload_Model_Outputs`).
2. Under **Settings** (optional):
   - Check **Force Rclone engine for Local <-> GCS transfers** if uploading massive datasets over several hours. This prevents standard `gcloud` OAuth token expiration.
3. Click **START TRANSFER**.
4. The tool cleans any stale GCS tracker caches, creates `.placeholder` files for empty directories, calculates pre-flight file counts, and begins uploading.

---

### Workflow C: Transferring Files/Folders from Google Drive to Google Cloud Storage (GCS)

Use this workflow to stream files directly from Google Drive into a Google Cloud Storage bucket (Cross-Cloud Migration).

#### Step 1: Set Up Source Storage (Google Drive)
1. In the **Source Storage** panel, select **`GDRIVE`**.
2. Click **Login/Auth** if authentication is required.
3. Select **My Drive** or **Shared Drive** and choose your team drive.
4. Double-click to open the source folder containing the files to migrate.
5. Select or unselect specific items using the **Include** checklist.

#### Step 2: Set Up Target Storage (Google Cloud Storage)
1. In the **Target Storage** panel, select **`GCS`**.
2. Authenticate via **User Account (OAuth)** or **Service Account (.json)**.
3. Select the destination **Project** and **Bucket**.
4. Navigate to the desired destination subfolder inside the bucket.

#### Step 3: Verify Cross-Cloud Application Credentials
- Cross-cloud transfers rely on Rclone's `[GCSBridge]` remote.
- If using **User OAuth**, ensure Application Default Credentials (ADC) exist by letting the tool run `gcloud auth application-default login` when prompted.
- If using a **Service Account**, the tool automatically configures `rclone_persistent.conf` with `service_account_file` and `bucket_policy_only = true`.

#### Step 4: Launch and Monitor Transfer
1. Set **Task Name** (e.g., `GDrive_To_GCS_Archive_2026`).
2. Set **Transfer Threads** to **2** or **3** to respect Google Drive API quotas.
3. Click **START TRANSFER**.
4. Data streams directly between Google Drive and Google Cloud Storage without needing to save full files to local disk first.

---

## 3. Configuration & Settings Options Reference

All settings can be customized through the GUI dialogs or directly via `%APPDATA%\DataTransferTool\settings.json`.

---

### 3.1 Configuration Settings Modal

Click **Settings** on the toolbar (or **Settings -> Global Settings...**) to open the **Configuration Settings** modal dialog (`Show-SettingsDialog`).

![Configuration Settings Modal](docs/images/settings-modal.png)

| Setting UI Element | `settings.json` Key | Default | Detailed Option Explanation |
| :--- | :--- | :--- | :--- |
| **Rclone.exe Path** | `RclonePath` | `""` | **Optional**. Specify the absolute file path to `rclone.exe` (e.g., `C:\Tools\rclone.exe`). If left blank, the tool automatically detects `rclone.exe` in the script directory or system `PATH`. Use the **Browse** button to select the file. |
| **GCloud Bin Dir** | `GCloudPath` | `""` | **Optional**. Specify the folder path containing `gcloud.cmd` (e.g., `C:\Program Files (x86)\Google\Cloud SDK\google-cloud-sdk\bin`). If left blank, auto-detected from standard install locations or system `PATH`. Use the **Browse** button to select the directory. |
| **Enable Verbose Debug Logging** | `IsDebugMode` | `false` | **Checkbox**. When checked, passes `--verbosity=debug` to Google Cloud SDK CLI commands and outputs extra diagnostic information into the live log console during directory scanning and transfers. |
| **Force Rclone engine for Local <-> GCS transfers** | `ForceRcloneGcs` | `false` | **Checkbox**. When checked, forces all Local <-> GCS transfers to use Rclone instead of `gcloud storage`. **Recommended** for multi-hour transfers to prevent `gcloud` OAuth token session expiration or when using Service Accounts with limited project-level permissions. |
| **Rclone Transfer Threads (1-6)** | `TransferThreads` | `3` | **Dropdown (1 to 6)**. Sets parallel worker thread limits (`--transfers`, `--checkers`, `--tpslimit`).<br/>• **1 to 3 (Recommended for Google Drive)**: Prevents HTTP 403 Rate Limit Quota Exceeded errors.<br/>• **4 to 6 (Recommended for Local-to-Local / GCS)**: Maximizes throughput for high-speed local disk or cloud bucket transfers. |
| **GCS Service Account - JSON Key Path** | `GcsServiceAccountKeyPath` | `""` | **Optional**. Absolute path to a Google Cloud Service Account `.json` key file.<br/>• **Browse Button**: Opens a file picker to select a `.json` key. Automatically validates key structure.<br/>• **Clear Button**: Revokes and clears the active Service Account key, reverting to User OAuth. |
| **Google Drive API - Client ID** | `DriveClientId` | `""` | **Optional**. Custom Google OAuth2 Client ID from Google Cloud Console. If left blank, Rclone uses its built-in shared public Client ID. |
| **Google Drive API - Client Secret** | `DriveClientSecret` | `""` | **Optional**. Custom Google OAuth2 Client Secret. Masked with password characters.<br/>• **Show Secret Checkbox**: Toggles visibility of the Client Secret string. |
| **Auto-Resume on Network Drop / 403 Quota Cooldown** | `AutoResumeOnQuotaOrNet` / `AutoResumeMaxAttempts` | `false` / `3` | **Checkbox & Dropdown (1–5)**. When enabled, automatically waits a 120s cooldown on 403 quota or transient network errors, steps down `TransferThreads` on quota hits, and resumes unattended. |
| **Minimize to Windows System Tray** | `MinimizeToTray` | `false` | **Checkbox**. When checked, minimizing the main window hides it to the Windows System Tray and shows balloon alerts on transfer completion or errors. |
| **Disable HTTP/2 for Rclone (`--disable-http2`)** | `DisableHttp2` | `true` | **Optional Checkbox (Default: ON)**. Forces Rclone to use **HTTP/1.1** (one dedicated TLS 1.2/1.3 connection per transfer thread) instead of multiplexing all threads over a single shared HTTP/2 connection.<br/>• **Encryption**: Does **not** weaken security — all traffic remains fully encrypted over HTTPS (TLS 1.2/1.3).<br/>• **When to keep enabled**: Improves GCS bulk upload speeds over VPN/WAN links by avoiding HTTP/2 single-TCP head-of-line congestion.<br/>• **When to uncheck**: For workloads with tens of thousands of tiny files (`<10 KB`), HTTP/2 header compression is slightly faster. |
| **Save & Apply** | N/A | N/A | **Button**. Saves all settings to `settings.json`, updates environment variables (`GOOGLE_APPLICATION_CREDENTIALS`, `CLOUDSDK_PYTHON`, `PATH`), updates `rclone_persistent.conf`, and closes the settings modal. |
| **Help / Guide** | N/A | N/A | **Button**. Opens the official online user documentation in your default web browser. |

---

### 3.2 Exclusion Filters Modal

Click **Custom Filters** on the left control panel to open the **Exclusion Filters** modal (`Show-FilterDialog`).

- **Filter List**: Displays all active glob exclusion patterns used during directory browsing and transfer execution.
- **`+ Add` Button**: Prompts for a new exclusion pattern (e.g., `*.tmp`, `\System Volume Information\`, `*.bak`).
- **Double-Click Entry**: Double-click any item in the list to edit the filter pattern in-place.
- **`- Remove` Button**: Select a pattern and click to remove it from the filter list.
- **`OK` Button**: Saves the custom filters list into `settings.json` and immediately refreshes the active directory view.

---

### 3.3 Theme & Credentials Controls

- **Dark Mode / Light Mode Toggle Button**: Switches the entire GUI palette between high-contrast Dark theme (RGB 30,30,30) and clean Light theme (default). Preference is stored in `IsDarkMode`.
- **Sign Out Button (`Invoke-GlobalSignOut`)**:
  - For **User OAuth**: Executes `gcloud auth revoke --all`, deletes Application Default Credentials (`application_default_credentials.json`), wipes cached SQLite token databases (`credentials.db`), and revokes Rclone tokens.
  - For **Service Account**: Revokes the active Service Account and clears key paths.
- **Open Log in Notepad Button**: Opens the active live transfer run log or the most recent audit summary file (`C:\data_transfer_log\<TaskName>_<Timestamp>.txt`) in Windows Notepad.

---

## 4. Task History, Resuming, & Audit Logs

### 4.1 Task History Table & Sorting
- All tasks are saved persistently in `%APPDATA%\DataTransferTool\tasks_v1.json`.
- Click any header column (**Name**, **Status**, **Started**, **Completed**) in the Transfer History table to sort rows ascending or descending.

### 4.2 Preemptible Pause, Live Queue, Simulated Run, & Smart Resume
- **Preemptible Pause & Instant Resume**: Click **PAUSE** on a running profile to suspend its process tree cleanly in `<5ms`. While paused, you can immediately start another profile or create/queue new profiles, then click **RESUME** on the paused profile anytime to continue from the exact byte/file with zero directory re-scan.
- **Live Queue Reordering**: Add multiple profiles via **+ Queue** and rearrange waiting items on demand with **Up**, **Down**, **Run Next**, or **Dequeue** while a transfer is running.
- **Simulated Run (Differences Preview)**: Click **PREVIEW / Simulated Run** to execute `--dry-run` and inspect every planned Copy, Delete, and Skip action (with estimated transfer size) in a filterable modal before clicking **Proceed & Run Now**.
- **Smart Resume & Retry Failed Files Only**: Select any `Error`, `Aborted`, or `Auth Expired` profile (including legacy `v1.1.x` records auto-migrated from `tasks_v1.json`) and click **RUN / RESUME** for a full fast-list resume, or click **Retry Failed** to retry only previously failed paths via `rclone --files-from-raw --no-traverse`.
- **Headless Scheduled Execution**: Profiles scheduled in **Modify Profile -> 5. Schedule** run unattended via Windows Task Scheduler (`schtasks.exe`) using:
  ```powershell
  powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File .\data_transfer_tool.ps1 -RunProfile "MyProfileName"
  ```

### 4.3 Task Duplication
- Select any past task in the list and click **Duplicate**.
- Creates a copy of the task parameters with a `(Copy)` suffix, allowing quick setup for similar transfer jobs.

### 4.4 High-Scale Audit Logs (HTML, CSV, & Text)
- Designed for **500,000+ file** transfers with flat memory usage (`~1–5 MB` ring buffer) and disk-backed streaming:
  - **Interactive HTML Audit Report (`C:\data_transfer_log\<TaskName>_<Timestamp>.html`)**: Click **Open HTML Report** to view KPI summary cards, all Errors & Warnings, and a searchable/filterable table in your browser.
  - **Full Structured CSV Event Log (`C:\data_transfer_log\<TaskName>_<Timestamp>_events.csv`)**: Click **Open CSV** to inspect every copied, skipped, and failed file (with exact byte sizes, speed, and reason) in Excel or PowerShell.
  - **Raw Text Audit Log (`C:\data_transfer_log\<TaskName>_<Timestamp>.txt`)**: Streamed directly to disk for legacy compliance.

---

## 5. Troubleshooting & FAQ

| Problem / Error Message | Possible Cause | Solution |
| :--- | :--- | :--- |
| **`403 Rate Limit Quota Exceeded` / `userRateLimitExceeded`** | Too many parallel requests hitting Google Drive API. | Open **Settings** and reduce **Transfer Threads** to `2` or `3`. The built-in circuit breaker will automatically stop tasks if rate limits are exceeded. |
| **`403 PERMISSION_DENIED` on Service Account** | Service account lacks project-level `serviceusage.services.use` permission. | Under **Settings**, check **Force Rclone engine for Local <-> GCS transfers** or select **Service Account (.json)** mode. This routes transfers directly through Rclone using bucket-level IAM roles. |
| **`GCS 404 Tracker File Not Found` during resume** | Corrupted tracking files from an interrupted `gcloud` composite upload. | The tool automatically cleans tracker caches before every transfer. If encountered manually, delete `%APPDATA%\gcloud\storage\tracker-files` and `%USERPROFILE%\.gsutil\tracker-files`. |
| **`Python not found` or `gcloud.cmd failed`** | Windows App Execution aliases for `python.exe` pointing to empty Microsoft Store stubs. | The script automatically repairs these registry keys on launch. Ensure Google Cloud SDK is reinstalled with the bundled Python component. |
| **GCS Project Dropdown is empty** | Your Google account lacks `roles/viewer` or `resourcemanager.projects.get` permissions. | Select **`[ No Project ID (Manual) ]`** in the Project dropdown and enter your bucket name directly in the Bucket field. |
| **`rclone.exe is not recognized`** | `rclone.exe` is not present in PATH or application directory. | Place `rclone.exe` in the script directory or configure its absolute path in GUI **Settings**. |
| **Google Drive auth fails or tokens expire** | Stale OAuth tokens stored in `rclone_persistent.conf`. | Click **Sign Out** next to Google Drive, then click **Login/Auth** to run a fresh OAuth authorization flow. |

---

## 6. Changelog

### `v2.1.15` (2026-12-04)
- **Full Support for Retrying Failed Directories & Failed Files (`Retry Failed Files Only`)**:
  - Refactored `TransferEventStore` (`AddEvent` + new `ExportFailedTargets`) to record and extract **both** failed files and failed directories (e.g., previously inaccessible folders after permissions are granted) from `failed_<id>.txt` and `_events.csv`.
  - Updated `Build-ProfileCommandPlan` and `Start-ProfileJob` so failed files retry via `--files-from-raw --no-traverse`, while each failed directory automatically retries via a targeted `rclone copy "<src>/<dir>" "<dst>/<dir>"` command (preserving exclusion filters and propagating the final exit code) without re-scanning the entire share.

### `v2.1.14` (2026-12-03)
- **Fixed Google Drive Authentication, `My Drive` / `Shared Drive` Selection & Directory Population**:
  - Restored `Login/Auth` button visibility when switching from GCS to Google Drive, added live token validation (`Test-TransferAuthValid "GDRIVE"`) so expired tokens (`invalid_grant`) immediately display `Token Expired` and prompt re-authentication instead of silently showing empty directories.
  - Set the `My Drive` / `Shared Drive` selector to `DropDownList` (enabled only after valid auth) and restored Shared Drive picker visibility when editing saved Shared Drive profiles.
- **Persisted Shared Drive IDs & Hardened All 3 Google Drive Transfer Routes**:
  - Persisted `SrcDriveId` / `DstDriveId` on profiles with automatic lazy `rclone backend drives` lookup in `Resolve-ProfileRemotePath` so Shared Drive profiles never fall back to `My Drive` after restarting the app.
  - Fixed `Google Drive <-> GCS` transfers under `GCS OAuth (Rclone)` (`Ensure-ProfileAdcForBridge` now accepts an active Rclone GCS token without requiring `gcloud` ADC) and added `--drive-server-side-across-configs` for fast `Google Drive <-> Google Drive` transfers.

### `v2.1.13` (2026-12-02)
- **Restored `Skipped` Checkbox in Live Details Filter Bar**:
  - Restored the `Skipped` filter checkbox (`$ChkShowSkipped`) next to `Copied` and `Failed / Warn` in the Live Details panel so users with `Log Individual Skipped/Unchanged Files (Verbose)` enabled can toggle `SKIPPED` rows independently.

### `v2.1.12` (2026-12-02)
- **Fixed Root-Level `System Volume Information` (and `*\...`) Global Exclusion Bug**:
  - Updated `ConvertTo-RcloneExcludePatterns` so patterns like `*\System Volume Information\`, `*\desktop.ini`, `*\thumbs.db`, and `*\Temporary Internet Files\` emit both root-level (`/System Volume Information/**`) and nested (`**/System Volume Information/**`) Rclone rules—eliminating root-drive `Access is denied` IO errors and Mirror-mode 5x retry loops (`not deleting files as there were IO errors`).
- **Restored Full Raw Console Transfer Log After Completion**:
  - Added fast `<5ms` `Get-LogFileTailFast` (`FileStream.Seek` from EOF) so clicking a completed/aborted profile displays the last 300 lines of the actual `.txt` transfer log (including `[COPIED]`, `[FAILED]`, `[STATS]`, and the final summary) instead of only the 12-line summary.
- **Unified Resume Event Logs With Timestamped HTML History Snapshots**:
  - Resumed runs now append to the existing `_events.csv` and `.txt` log (so Live Details and the latest HTML report show all copied files across resumes together) while still saving a fresh timestamped `.html` snapshot into the **Report History** dropdown.

### `v2.1.11` (2026-12-01)
- **Fixed Stalled Live Transfer Status & Premature `N of N` Item Count During Large-File Transfers**:
  - Updated `Get-JobProgressMetrics` so `Item(s)` tracks Rclone's `stats.transfers of stats.totalTransfers` and never reports `N of N` while `BytesTransferred < TotalBytes` (preventing directory-open failures from inflating the completed count past remaining in-flight transfers).
  - Preserved peak `StatsChecks` (`Skipped/Unchanged`) across Rclone retry attempts (`--retries 5`) so the unchanged counter never resets to `0` mid-job, and expanded the `ConvertFrom-Json` `catch` fallback to extract `bytes`, `totalBytes`, `transfers`, `totalTransfers`, `eta`, and `checks`.
  - Added an always-visible `LIVE | TRANSFERRING` fallback banner and row in `Refresh-DetailsGrid` whenever a running job has active throughput or remaining bytes even if Rclone's `stats.transferring` array is momentarily empty.

### `v2.1.10` (2026-12-01)
- **Removed `Skipped` Checkbox from Live Details Filter Bar**:
  - Removed the redundant `Skipped` checkbox from the Live Details filter bar (since individual skipped files are not logged by default) and shifted the `Failed / Warn`, `Filter:` box, and stats bar left for extra room.

### `v2.1.9` (2026-12-01)
- **Fixed Live Mid-Run HTML Report Showing `0` Skipped**:
  - Updated `Open-ProfileArtifact` to compute the verified `Skipped/Unchanged` count from Rclone's `stats.checks` (`max(0, StatsChecks - Copied - Failed)`) when generating live mid-run HTML Audit Reports—matching the Live Details stats bar and completed reports.
- **Added Optional `Log Individual Skipped/Unchanged Files (Verbose)` Setting**:
  - Added a new opt-in setting (`LogSkippedFiles`, default: off) in **Configuration Settings** (`Settings -> Configuration Settings`). When enabled, Rclone emits filtered `DEBUG` events so each unchanged/matched file is recorded as a `SKIPPED` row in Live Details, `_events.csv`, and HTML Audit Reports while suppressing noisy HTTP/TLS debug chatter.

### `v2.1.8` (2026-12-01)
- **Fixed `GCS OAuth (Rclone)` File Browser Stuck at `(Loading...)`**:
  - Added `--max-depth 1 --no-mimetype --contimeout 15s --timeout 25s` to `Invoke-RcloneGcsList` so `rclone lsjson` only lists the current folder instead of recursively scanning an entire multi-hundred-thousand-object bucket.
  - Enforced strict auth isolation in `Get-CloudItems` so `GCS OAuth (Rclone)` and `Service Account` never fall through to slow `gcloud` / `gsutil` / `gsutil ls -r` commands on empty folders, and ensured `Update-Directory` always clears `(Loading...)` in `finally`.
- **Faster GCS Project, Bucket & Folder Loading**:
  - Added in-memory session caching for GCS Bearer tokens (`Get-GcsBearerTokenCached`), active GCP projects (`Get-GcsProjectsFast` via Cloud Resource Manager REST API), and project buckets (`Get-GcsBucketsFast` via GCS JSON API `projection=noAcl&fields=nextPageToken,items(name)`).
  - Added `fields=nextPageToken,prefixes,items(name,updated)` projection to `Invoke-GcsJsonApiList` to shrink JSON payloads by ~80% during folder browsing.

### `v2.1.7` (2026-12-01)
- **Instant Profile Switching & Context Menu Responsiveness**:
  - Upgraded `TransferEventStore` with a zero-allocation fast-scan path for large (500k+ row) `_events.csv` files, a pure-C# background loader (`StartAsyncCsvLoad`), and a 10-profile in-memory cache (`$Global:ProfileStoreCache`). Clicking or right-clicking profiles with massive logs now responds instantaneously without freezing the UI thread.
- **Fixed `Retry Failed Files Only` `is a directory not a file` Error**:
  - Automatically excludes directory-open errors (`failed to open directory` / `is a directory not a file`) and local directory targets from both `failed_<id>.txt` and `--files-from-raw` retry lists (`ExportFailedPathsFromCsv` and `FilterFailedListFile`), logging a clear warning when inaccessible directories are skipped so all actual failed files retry cleanly.
- **Per-Run Timestamped Reports & Embedded HTML Report History Dropdown**:
  - Every run, resume, and retry now writes its own timestamped HTML/CSV/TXT report (`_run`, `_resume`, `_retry`) instead of overwriting prior attempts.
  - Added a shared per-profile manifest (`<Profile>_history.js`) and an embedded **Report History** `<select>` dropdown directly inside the HTML Audit Report header so users can switch between all current and historical attempts right inside the browser.

### `v2.1.6` (2026-12-01)
- **Fixed False "No retryable failed file paths were found" Prompt on `Retry Failed Files Only` CSV Fallback**:
  - Replaced the PowerShell CSV fallback loop (which failed silently on private `ParseCsvLine` visibility and PowerShell 5.1 `ArrayList.ToArray()` overload mismatch) with a fast native C# `[DataTransferTool.TransferEventStore]::ExportFailedPathsFromCsv()` method and made `ParseCsvLine` `public`.
  - Extracts, normalizes, and deduplicates `FAILED` file paths from 500k+ row `_events.csv` logs in milliseconds using `FileShare.ReadWrite` and UTF-8 without BOM.

### `v2.1.5` (2026-12-01)
- **Fixed Grayed-Out `Retry Failed Files Only` After Resume**:
  - Updated `TransferEventStore.OpenStreams` to preserve existing failed paths (`FileMode.Append` with `FileShare.ReadWrite`) on resumed runs instead of truncating `failed_<id>.txt` to 0 bytes.
  - Updated `Update-ActionButtonStates` and `Start-ProfileJob` so **Retry Failed Files Only** stays enabled whenever failures exist in either `failed_<id>.txt` or `_events.csv`, automatically reconstructing the deduplicated `--files-from-raw` retry list from `_events.csv` if needed.
- **Added Verified `Skipped/Unchanged` Count in Live Details & HTML Reports**:
  - Live Details stats bar (`$LblEventStats`) and HTML Audit Report KPI cards now display Rclone's verified unchanged count (`Skipped/Unchanged` derived from `stats.checks`) at default `INFO` log level without flooding the UI or CSV with hundreds of thousands of skipped-file rows.

### `v2.1.4` (2026-11-30)
- **Made `Disable HTTP/2 for Rclone (--disable-http2)` Enabled by Default**: Changed the default of `DisableHttp2` to `true` for new installs and existing configs missing the key (respecting explicit user uncheck once saved).
- **Fixed Progress Text Cutoff & App-Wide UI Text Clipping**:
  - Converted the bottom-right progress area (`$PnlLogRight`) to an auto-sizing `FlowLayoutPanel` so long labels like `Progress (FRAM_backup-gcs): 92% | ETA 2h 14m` or `Scanning (...): 12% (14250/121346)` never cut off.
  - Widened the Profiles grid `Progress / Speed` column (`185px`), enabled hover cell tooltips (`ShowCellToolTips`) on both `$DgvProfiles` and `$DgvDetails`, anchored `$LblEventStats` with `AutoEllipsis`, and expanded the HTTP/2 help label height (`44px`) in **Configuration Settings**.
- **Added Live Scanning Progress & Live Details Visibility During Resume**:
  - During `--fast-list` directory scanning and file comparison on resume, the progress bar now animates (`Marquee` during listing, or exact `%` of `StatsChecks / StatsTotalChecks`), the Profiles grid and progress header display live checked counts & elapsed time, the pinned Live Details banner shows currently comparing files, and **Live Details** displays live `SCANNING` rows (`Time = SCAN`) until uploads begin.

### `v2.1.3` (2026-11-30)
- **Added Optional `Disable HTTP/2 for Rclone (--disable-http2)` Setting**:
  - Added a **Disable HTTP/2 for Rclone (`--disable-http2`; use HTTP/1.1)** checkbox with inline explanatory help text in **Configuration Settings** (persisted as `DisableHttp2` in `settings.json`, default `false`).
  - When enabled, passes `--disable-http2` to Rclone so each transfer thread uses its own TLS 1.2/1.3 HTTP/1.1 connection instead of sharing one HTTP/2 TCP connection (preserving full HTTPS encryption in transit while helping GCS bulk upload throughput over VPN/WAN).
  - Documented the setting, encryption parity, and workload trade-offs in `USER_GUIDE.md` Section 3.1.

### `v2.1.2` (2026-11-30)
- **Added Live `Size` & Rolling `Speed` Telemetry for `gcloud storage` (`LOCAL <-> GCS`)**: `Parse-JobLogLine` now resolves local file byte sizes via `.NET FileInfo` on `Copying file://...` events and computes rolling transfer speed (`MB/s`) and cumulative session bytes for Live Details, Profiles grid, and HTML reports.
- **Extracted Readable URL-Decoded Paths on CLI Errors**: Replaced generic `(CLI Error)` labels with the actual URL-decoded `gs://...` or local file path extracted from `ERROR:` lines (converting `%2F` / `%20` to `/` and spaces).
- **Added Mirror Mode Engine-Switch Warning (`LastEngineUsed`)**: Tracks whether a profile last ran with `Rclone` or `gcloud` and prompts a safety confirmation warning before switching engines on a **Mirror** profile to prevent unintended deletions of directory markers or differently-excluded objects.

### `v2.1.1` (2026-11-30)
- **Fixed 5x Redundant Rescans During Simulated Run (`--retries 1`)**: `Build-ProfileCommandPlan` now passes `--retries 1` during `--dry-run` previews (retaining `--retries 5` for real transfers) so IO/permission errors on large directories do not trigger 5 repeated full-tree scans or inflate `Missing/To Copy` counts.
- **Fixed Non-File Error Path Prefixes (`Format-FullSourcePath`)**: Prevented prepending the local source drive (e.g., `F:\`) to sentinel error labels (`(Transfer Error)`, `(CLI Error)`) and Rclone remote descriptions (`GCS bucket ...`), eliminating display artifacts like `F:\(Transfer Error)` and `F:\GCS bucket ...`.
- **Added One-Click `Errors Only (N)` Toggle in Simulated Run Preview**: Added an **`Errors Only (N)`** button in the Preview modal (backed by the dedicated failures buffer) so all `Access is denied` / IO error paths can be isolated in one click even on 100k+ file scans, and kept the live status banner focused on actionable file paths.

### `v2.1.0` (2026-11-30)
- **Live Non-Blocking Simulated Run (Differences Preview) Status Modal**:
  - Clicking **PREVIEW / Simulated Run** now opens the Differences Preview modal immediately instead of waiting for `--dry-run` to finish on large (`100k+` file) directories.
  - Displays a live animated scan progress bar, elapsed timer, real-time counters (**Checked/Matched**, **Missing/To Copy + estimated size**, **Delete**, **Errors**, **Exclusions**), a live currently-comparing / latest-difference status banner, real-time streaming rows in the table, and a **Cancel Scan** button that cleanly stops the scan at any time.
  - Keeps **Proceed & Run Now** disabled during scanning and automatically enables it once comparison completes.

### `v2.0.9` (2026-11-30)
- **Fixed HTML Audit Report Column Spacing (`Time` & `Status`)**: Applied `white-space: nowrap` and dedicated padding (`.col-nw`) to `Time`, `Status`, `Size`, and `Speed` columns in both the Errors summary and main Event Details table so timestamps and status badges (`FAILED`, `COPIED`, `SKIPPED`) never wrap awkwardly onto two lines.
- **Upgraded HTML Audit Report with Live-Details-Style Filtering, Search & Sorting**:
  - Made **Errors & Warnings** cleanly collapsible (`<details>`) so **Transfer Event Details** is immediately visible without scrolling.
  - Added combinable **`Copied` / `Skipped` / `Failed / Warn`** checkboxes, one-click **`All` / `Copied Only` / `Skipped Only` / `Failed Only`** pills (plus clickable KPI summary cards), instant search with a **Clear** button, and clickable **ascending/descending column sorting** across `Time`, `Status`, `File / Object`, `Size` (byte-aware), `Speed` (rate-aware), and `Reason`.

### `v2.0.8` (2026-11-30)
- **Fixed GCS Bucket & Project Wipe When Saving Profile From Non-Endpoint Tabs**: Fixed `Save-ProfileFromEditor` to check `$Global:SrcProvider` / `$Global:DstProvider` instead of `$CmbDstBucList.Visible` / `$CmbDstProjList.Visible` (which returned `$false` whenever Tab 2 `2. Source & Destination` was hidden, silently clearing `DstBuc` to `""` and causing `gs:///...` / `can't make bucket without project number` errors on resume).
- **Added Pre-Flight GCS Bucket Validation**: Added `Test-ProfileEndpointsReady` before `Start-ProfileJob` and `Show-SimulatedRunDialog` so any profile with a missing or invalid GCS bucket immediately displays a clear warning instead of failing mid-transfer.
- **Added `--gcs-no-check-bucket` & Numeric Project-Number Guard**: Prevented Rclone from attempting bucket creation on existing GCS buckets and restricted `--gcs-project-number` to numeric values only.

### `v2.0.7` (2026-11-30)
- **Fixed Missing Buttons in `4. Exclusion Filters` & Added Global Exclusion Filters**:
  - Refactored Profile Editor Tab 4 (`4. Exclusion Filters`) to a dock-safe layout so **`+ Add Pattern`**, **`Edit Selected`**, **`- Remove`**, **`Reset Defaults`**, and **`Edit Global Filters...`** are always visible at every window size/DPI (plus double-click to edit patterns).
  - Added **Global Exclusion Filters** (`Settings -> Global Exclusion Filters...`, inside **Configuration Settings**, and from Tab 4) with additive runtime merging across all profiles, controlled per-profile via the **`Also apply Global Exclusion Filters`** checkbox (enabled by default).
- **Fixed Clipped Help Text in `Configuration Settings`**:
  - Expanded multi-line help labels for Service Account and Google Drive Custom OAuth sections so second lines are never hidden behind input fields, and set `UseMnemonic = $false` so `&` characters render cleanly.
- **Added Right-Click `Assign to Group >` Context Menu**:
  - Right-clicking any profile in the main Profiles grid now selects the row and provides a dynamic **`Assign to Group >`** submenu listing all existing groups (with a checkmark on the current group) plus **`+ New Group...`**.

### `v2.0.6` (2026-11-30)
- **Unified 3-Mode GCS Authentication Switcher & Scoped Instant Sign-Out**:
  - Upgraded the GCS Auth dropdown in Source/Target panels to explicitly select **`GCS OAuth (gcloud SDK)`**, **`GCS OAuth (Rclone)`**, or **`Service Account (.json)`** — automatically syncing when **Force Rclone Engine** is selected in the Profile Editor.
  - Made **Sign Out** mode-scoped and fast: signing out of **GCS OAuth (Rclone)** clears `[GCSBridge]` in `<1s` without touching `gcloud`, and signing out of **GCS OAuth (gcloud SDK)** clears `gcloud` credentials without auto-switching to Rclone.
- **Fixed Dark Mode `Login/Auth` Contrast & Button Overlap**:
  - Replaced stacked `Login/Auth` + `Sign Out` buttons with a clean visibility swap (high-contrast blue/white `Login/Auth` when disconnected; readable `Sign Out` when connected) and added a global Dark Mode disabled-button `Paint` handler so disabled buttons never render black-on-dark.
- **Fixed Missing Empty GCS Folders in Directory Browser**:
  - Added direct GCS JSON API v1 listing (`delimiter=/&includeFoldersAsPrefixes=true`) using the active Rclone OAuth or `gcloud`/Service Account bearer token so empty folders created in the Google Cloud Console and Managed/HNS folders always appear in the browser (with automatic fallback to `rclone lsjson` / `gcloud storage ls`).

### `v2.0.5` (2026-11-30)
- **Fixed Per-Profile Exclusion Filters & Folder Checkboxes**:
  - Added `ConvertTo-RcloneExcludePatterns` and `--ignore-case` so default/custom Windows-style patterns (e.g., `*\thumbs.db`, `*\System Volume Information\`, `*.tmp`, `Archive\`, or bare folder/file names) are properly normalized into depth-independent, case-insensitive Rclone `--exclude-from` rules (`**/thumbs.db`, `**/Archive/**`, etc.).
  - Fixed `Save-ProfileFromEditor` so modifying a profile without reloading the Source folder tree in Tab 2 preserves existing folder checkboxes (`Exclusions` and `IncludedItems`) instead of clearing them.
  - Unified Rclone execution to run a single root command with `--exclude-from` instead of splitting into per-subfolder runs, preserving full relative paths and running `--fast-list` only once.
- **Full Source Paths & True Matched/Unchanged Counts in Simulated Run Preview**:
  - Added `Format-FullSourcePath` and widened the Preview **File / Object (Full Source Path)** column (`620px`, with hover tooltips) so every planned item displays its complete source path (e.g., `E:\FRAM\...` or `gs://bucket/...`).
  - Wired Rclone's `stats.checks` into Simulated Run KPIs so **Matched/Unchanged** reflects all verified source-to-destination files alongside active exclusion rule counts.

### `v2.0.4` (2026-11-30)
- **Fixed Item Count / Button Overlap & Status Column Truncation**: Replaced fixed X-coordinates in the bottom header bar with a left-docked `FlowLayoutPanel` so long item/byte counters (e.g., `Item(s): 63095 of 73057 (543.39 GB / 587.88 GB)`) never overlap the **Open HTML Report**, **Open CSV**, or **Open TXT** buttons, and widened the Live Details `Status` column to `98px` so `TRANSFERRING` displays in full.
- **Fixed Stale HTML Report While Running**: Clicking **Open HTML Report** during an active or paused transfer now flushes the live CSV stream (using `FileShare.ReadWrite`) and generates a fresh on-demand HTML snapshot (`Status: Running` / `Paused`) instead of opening an outdated report from a prior run.
- **All-Objects Paginated HTML Report + 2,500-Row Live Details Memory Cap**:
  - Capped the in-memory **Live Details** ring buffer (`TransferEventStore`) at **2,500 rows** to keep desktop RAM flat on massive jobs.
  - Upgraded `Write-HtmlAuditReport` with a fast C# `BuildHtmlDataPayload` exporter that embeds **100% of retained transfer objects** from `_events.csv` as compact JS data with client-side pagination (`250 / 500 / 1000` rows/page) and instant search/filtering across all 60,000+ rows.

### `v2.0.3` (2026-11-29)
- **Fixed Immediate Rclone Exit Code 2 on GCS Transfers**: Removed the unsupported `--gcs-chunk-size` flag from GCS Rclone commands (retaining `--drive-chunk-size 64M` for Google Drive only, along with `--transfers`, `--checkers`, `--multi-thread-streams 4`, and `--buffer-size 32M`).
- **Fixed Silent CLI Error Dropping in Raw Console & Audit Logs**: Updated `Parse-JobLogLine` to match mixed-case Rclone/gcloud CLI errors (`Error:`, `Fatal error:`, `unknown flag`) case-insensitively and added a non-zero exit fallback event in `Complete-ProfileJob` so CLI errors always appear in Raw Console, CSV, and HTML reports.
- **Fixed Blank HTML Audit Report on Resumed Transfers**: Updated `Write-HtmlAuditReport` to backfill recent events and failures from the cumulative `_events.csv` on disk whenever a resumed session has fewer events in memory, and display cumulative copied counts/bytes across resume sessions.

### `v2.0.2` (2026-11-29)
- **Fixed Severe Multi-Threading Bottleneck on GCS & Local Transfers**: Removed unconditional `--tpslimit` and `--drive-pacer-min-sleep 50ms` from non-Google-Drive Rclone transfers so GCS and Local jobs run at full unthrottled parallelism.
- **Provider-Aware Rclone & `gcloud storage` Concurrency Tuning**:
  - Expanded selectable **Transfer Threads** from `1-6` to **`1-16`** in both Global Settings and the Profile Editor (`Worker Threads`).
  - **GCS / Local**: Automatically sets `--checkers = max(8, 2 x transfers)`, `--multi-thread-streams 4`, `--gcs-chunk-size 64M`, and `--buffer-size 32M`.
  - **Google Drive**: Auto-caps concurrent transfers at `4` with `--tpslimit` and `--drive-pacer-min-sleep 50ms` + `--drive-chunk-size 64M` to prevent `403` quota errors (logging an explicit note when capped).
  - **`gcloud storage`**: Maps configured thread counts to `CLOUDSDK_STORAGE_PROCESS_COUNT` and `CLOUDSDK_STORAGE_THREAD_COUNT`.
- **Added Live Multi-Threading Observability (Raw Console & Live Details)**:
  - Logs an **Effective Concurrency Header** and sanitized CLI command at the start of every job in **Raw Console** and the `.txt` audit log.
  - Emits a clean human-readable `[STATS] Active Threads: N/M | Speed | Bytes (%) | ETA` line every 3 seconds in **Raw Console**.
  - Displays `Threads: N/M active` in the pinned **Live Details** active-transfer banner.

### `v2.0.1` (2026-11-29)
- **Fixed Premature `100%` Progress & Frozen Total Item Counts**: `Parse-JobLogLine` now continuously parses Rclone's 3-second `stats` JSON updates so `TotalItems`, `BytesTransferred`, `TotalBytes`, and `ETA` update dynamically throughout long-running transfers. Running progress is calculated from transferred/total bytes (with item-count fallback) and capped at `99%` until the transfer process exits.
- **Added Real-Time In-Flight File Display (`TRANSFERRING`)**: Added a pinned live transfer banner at the top of the **Live Details** tab and live `TRANSFERRING` rows (`Time = LIVE`) showing currently transferring files, per-file `%`, transferred/total bytes, and live transfer speed without polluting completed CSV audit logs.
- **Fixed Windows PowerShell 5.1 8.3 Short `%TEMP%` Path Compatibility**: Replaced PowerShell `-LiteralPath` file cmdlets on `%TEMP%` paths with native `.NET` `System.IO.File` / `FileInfo` APIs across job streaming, retry-failed temp lists, simulated runs, and exit cleanup to prevent path resolution errors on short-name temp directories (`~1`).
- **Fixed PowerShell 5.1 / `ps2exe` WinForms Collection Initialization**: Replaced untyped `Object[]` `.AddRange(@(...))` calls on `DataGridView.Columns`, `MenuStrip`, `ToolStrip`, and `StatusStrip` with explicit typed `.Add()` loops, and normalized script encoding to pure ASCII.
- **Fixed Legacy Migrated Profile Display & Schema Defaults**: Ensured migrated `tasks_v1.json` records populate all required profile properties (`StartDate`, `CompleteDate`, `Exclusions`, `CustomFilters`) and display `Completed` instead of `100% (0 copied)` when legacy byte/item counters are zero.

### `v2.0.0` (2026-11-29)
- **Profile Manager Desktop Architecture**: Upgraded the interface to a full profile-driven desktop layout with MenuStrip, Action ToolStrip, StatusStrip, System Tray (`NotifyIcon`), Group Filtering, Live Search, and a split Profiles/Queue grid + Live Details/Raw Console bottom pane.
- **4 Sync Modes & Differences Preview**: Added `Backup`, `Mirror`, `Move`, and `Two-Way Sync` (`rclone bisync`) modes plus a pre-run **Simulated Run (Differences Preview)** modal (`--dry-run`).
- **Preemptible Pause/Resume & Live Queue**: Added non-blocking `100ms` timer-driven job execution, `<5ms` process-tree suspend/resume, live queue reordering (**Up**, **Down**, **Run Next**, **Dequeue**), and non-blocking 5-category Tabbed Profile Editor.
- **High-Scale 500k+ Event Logging & Scheduled CLI**: Added disk-backed `TransferEventStore` (`HTML`, `CSV`, and `TXT` logs) and Windows Task Scheduler integration with `-RunProfile "<Name>"` headless execution.

---

## Guide Maintenance Policy

This `USER_GUIDE.md` is maintained in sync with `data_transfer_tool.ps1`. Whenever a new version of the PowerShell script is released:
1. The **Version & Compatibility** header in this guide and the version/executable references in **all markdown files** (`README.md`, `USER_GUIDE.md`, `architecture.md`, `admin-guide.md`, and `developer-guide.md`) are updated to match the latest build package version (e.g., `v2.1.15`), incrementing the patch/minor version after bug fixes.
2. A dated entry summarizing all bug fixes and enhancements is added under **Section 6. Changelog**.
3. **Real Sanitized Screenshots Only**: Visuals in `docs/images/` must always be real screenshots of the application rendered with **example profiles and example log data** (never real profile names, internal bucket names, credentials, or production report logs).
4. Any new configuration parameters, UI controls, CLI flags, or authentication mechanisms are added to the corresponding sections.
5. Obsolete instructions or legacy workflows are revised or archived.


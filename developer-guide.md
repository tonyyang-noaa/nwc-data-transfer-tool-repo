# Data Transfer Tool — Developer Guide (`v2.1.15`)

> **NOAA Scientific Product Disclaimer**
>
> *This repository is a scientific product and is not official communication of the National Oceanic and Atmospheric Administration, or the United States Department of Commerce. All NOAA GitHub project code is provided on an 'as is' basis and the user assumes responsibility for its use.*

---

## 1. Repository Layout

```text
nwc-data-transfer-tool-repo/
├── data_transfer_tool.ps1       # Monolithic WinForms + CLI + C# Add-Type application (~5,500 lines)
├── DataTransferTool_v2.1.15.exe  # Compiled STA Windows executable (built via ps2exe)
├── network_transfer.ico         # Application icon embedded in EXE and WinForms
├── README.md                    # Repository overview and feature documentation
├── USER_GUIDE.md                # End-user guide and dated Changelog (Section 6)
├── architecture.md              # System architecture and component diagrams
├── admin-guide.md               # Deployment, security, and Task Scheduler operations
└── developer-guide.md           # This file
```

---

## 2. Critical PowerShell 5.1 & `ps2exe` Engineering Rules

Because `DataTransferTool_vX.Y.Z.exe` is compiled with Windows PowerShell 5.1 `ps2exe` (`-STA -noConsole`), **every PR/edit must obey these platform constraints**:

1. **100% Pure ASCII Source (`0` Non-ASCII Characters):**
   * PowerShell 5.1 reads `.ps1` files without a UTF-8 BOM as Windows-1252. Non-ASCII characters (em-dashes, smart quotes, Unicode arrows) cause cascading parser errors. Always verify `nonAscii == 0` before committing.
2. **Never Use `.AddRange(@(...))` on WinForms Collections:**
   * PowerShell `@(...)` creates `System.Object[]`, which fails strict overload resolution in `ps2exe` for `DataGridView.Columns.AddRange`, `ToolStrip.Items.AddRange`, and `MenuStrip.DropDownItems.AddRange`.
   * **Required pattern:**
     ```powershell
     foreach ($col in @($c1, $c2, $c3)) { [void]$Dgv.Columns.Add($col) }
     ```
3. **Never Use PowerShell `-LiteralPath` Cmdlets on `%TEMP%` Paths:**
   * On Windows systems with 8.3 short usernames (e.g., `C:\Users\TONY~1.YAN\AppData\Local\Temp`), PS 5.1 cmdlets (`Test-Path -LiteralPath`, `Get-Content -LiteralPath`, `Remove-Item -LiteralPath`) can throw `An object at the specified path ... does not exist`.
   * **Required pattern:** Use `[System.IO.File]::Exists(...)`, `[System.IO.File]::ReadAllText(...)`, `[System.IO.File]::WriteAllText(...)`, `[System.IO.File]::Delete(...)`, and `New-Object System.IO.FileInfo(...)`.
4. **Never Gate Profile Saves on `.Visible`:**
   * In WinForms, child controls on inactive tabs return `.Visible == $false`. Always check backing state (`$Global:SrcProvider`, `$Global:DstProvider`) rather than UI `.Visible` when reading/saving profile fields (`Save-ProfileFromEditor`).
5. **Dual-Side & Tab-Control Dark Mode Styling:**
   * Disabled `Flat` buttons ignore `ForeColor` in WinForms; `Set-FlatButton` attaches a custom `Paint` handler for Dark Mode disabled contrast.
   * Use `$lbl.UseMnemonic = $false` on any label containing literal `&` characters.

---

## 3. Codebase Map (`data_transfer_tool.ps1`)

| Line Range | Section / Key Functions |
| :--- | :--- |
| `L1–L538` | `param([string]$RunProfile)` + embedded C# `DataTransferTool.TransferEvent`, `TransferEventStore`, `ProcessTreeHelper` |
| `L539–L912` | Global state, `%APPDATA%\DataTransferTool` setup, `Load-Settings`/`Save-Settings`, `Ensure-ProfileSchema`, `Load-Tasks`/`Save-Tasks`, `Set-RcloneEnvironment`, `Set-GCloudEnvironment` |
| `L913–L1584` | WinForms Main Window (`MenuStrip`, `ToolStrip`, `StatusStrip`, `NotifyIcon`, `DgvProfiles`, `DgvDetails`, `RtbLog`), 5-tab `ProfileEditorForm`, `Build-BrowserPanel`, `Update-Theme` |
| `L1585–L2190` | `Refresh-DetailsGrid`, `Write-HtmlAuditReport`, `Invoke-CliProcessNonBlocking`, `Show-FilterDialog`, `Show-SettingsDialog` |
| `L2191–L2664` | Cloud & local directory listing (`Get-CloudItems` with GCS JSON API v1 + fallbacks, `Update-Directory`) |
| `L2665–L3314` | Profile helpers, `schtasks.exe` scheduler (`Set-ProfileSchedule`), `Sync-GroupDropdowns`, `Sync-TasksToUI`, `Show-ProfileEditor`, `Save-ProfileFromEditor`, Live Queue (`Add-ProfileToQueue`, `Move-QueuedProfile`), `Open-ProfileArtifact` |
| `L3315–L4316` | Event wiring, dynamic `CtxProfiles` `Assign to Group` submenu, `Invoke-GlobalSignOut`, `Handle-AuthTypeChange`, `Handle-AuthClick`, `Handle-ProviderChange` |
| `L4317–L5151` | Transfer Engine: `ConvertTo-RcloneExcludePatterns`, `Format-FullSourcePath`, `Build-ProfileCommandPlan`, `Parse-JobLogLine`, `Start-ProfileJob`, `Pause-Or-ResumeProfileJob`, `Stop-ProfileJob`, `Drain-JobLogStream`, `Complete-ProfileJob` |
| `L5152–L5406` | `Show-SimulatedRunDialog` (non-blocking `150ms` live preview modal), `Format-EtaSeconds`, `Get-JobProgressMetrics` |
| `L5407–L5513` | `100ms` `$Global:JobTimer`, `Invoke-HeadlessProfileRun`, `FormClosing` cleanup, `$Form.ShowDialog()` |

---

## 4. Extending & Modifying Key Subsystems

### 4.1 Adding a New Profile Field
1. Add the property and default value to `$defaults` inside `Ensure-ProfileSchema` (`L846+`).
2. Populate the UI control in `Show-ProfileEditor` (`L2999+`) and persist it in `Save-ProfileFromEditor` (`L3097+`).
3. Keep backward compatibility with `tasks_v1.json` records that lack the property.

### 4.2 Modifying Rclone / `gcloud` Flags
* Always verify new Rclone flags against the installed binary (`rclone help flags <backend>`) and test with `--dry-run` before releasing (e.g., Rclone GCS has no `--gcs-chunk-size` flag; only `--drive-chunk-size` exists).
* Keep `--retries 1` for `$DryRun -eq $true` and `--retries 5` for production runs.

### 4.3 Updating the HTML Audit Report
* `Write-HtmlAuditReport` (`L1666+`) embeds all CSV rows via `TransferEventStore.BuildHtmlDataPayload(...)` as a compact JS array `DATA`.
* Keep `.col-nw { white-space: nowrap; }` on `Time`, `Status`, `Size`, and `Speed` cells, and preserve client-side pagination + 6-column sort + checkbox/pill/search filters.

---

## 5. Verification, Testing & Release Build Workflow

### 5.1 Pre-Release Checks (PowerShell 7 + Windows PowerShell 5.1)
```powershell
# 1. Verify 0 AST parse errors in both PS7 and Windows PowerShell 5.1
powershell.exe -NoProfile -Command '$e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path "data_transfer_tool.ps1"),[ref]$null,[ref]$e); Write-Output ("PS5.1 AST Errors: " + $e.Count)'

# 2. Verify pure ASCII (must be 0)
$t = [System.IO.File]::ReadAllText('data_transfer_tool.ps1')
$bad = 0; for($i=0;$i -lt $t.Length;$i++){ if([int]$t[$i] -gt 127){ $bad++ } }; Write-Output "NonASCII: $bad"

# 3. Verify zero commercial product name references across code and docs
Select-String -Path data_transfer_tool.ps1, USER_GUIDE.md, README.md, architecture.md, admin-guide.md, developer-guide.md -Pattern '<commercial-brand>' -CaseSensitive:$false
```

### 5.2 Compiling the Standalone Executable (`ps2exe`)
Always compile using **Windows PowerShell 5.1** (`powershell.exe`, not `pwsh`) with `-STA -noConsole`:
```powershell
powershell.exe -NoProfile -Command "Import-Module ps2exe -ErrorAction Stop; Invoke-PS2EXE -inputFile 'data_transfer_tool.ps1' -outputFile 'DataTransferTool_v2.1.15.exe' -iconFile 'network_transfer.ico' -title 'Data Transfer Tool v2.1.15' -product 'Data Transfer Tool' -version '2.1.15.0' -STA -noConsole"
```

### 5.3 Documentation Sync Checklist
Whenever releasing a new version after bug fixes or feature work:
1. Update `$Global:AppVersion` in `data_transfer_tool.ps1`.
2. Update `USER_GUIDE.md` header, ASCII layout version, and add a dated entry under **Section 6. Changelog**.
3. Update `README.md` version metadata.
4. Keep `architecture.md`, `admin-guide.md`, and `developer-guide.md` aligned with any architectural or CLI changes.

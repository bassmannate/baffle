# Baffle v0.4.1 Beta Smoke-Test Checklist

Use this copy-friendly checklist to verify release artifacts across Linux, Windows, Android, and physical IR loader hardware. Report issues using the [Bug Report Template](#bug-report-template) below and attach diagnostic logs from **About (`i`) → Copy Logs to Clipboard** or **Save Log File (.log)**.

---

## 1. Desktop Linux (`Baffle-<version>-x86_64.AppImage` & `baffle-linux-x64-<version>.tar.gz`)

- [ ] **AppImage Quick Check (`Baffle-<version>-x86_64.AppImage`)**: Verify checksum against `SHA256SUMS.txt`, run `chmod +x Baffle-0.4.1-x86_64.AppImage && ./Baffle-0.4.1-x86_64.AppImage` (or with `APPIMAGE_EXTRACT_AND_RUN=1` if FUSE is unavailable), and confirm:
  - App launches cleanly and **About (`i`)** displays `v0.4.1+3`.
  - Drag-and-drop a `.wav` file onto the window imports into the next open slot.
  - **Add WAVs...** opens the host `zenity`/`kdialog` dialog cleanly (verifying unmodified `PATH` in `AppRun`).
  - USB drive scan and live hotplug detection work when connecting/disconnecting a SonicIR or test USB drive.
- [ ] **Tarball Extract & Launch**: Verify checksum against `SHA256SUMS.txt`, extract with `tar -xzf baffle-linux-x64-<version>.tar.gz`, and launch `./baffle` from the extracted folder. Confirm **About (`i`)** displays `v0.4.1+3`.
- [ ] **Native Pickers (`zenity` / `kdialog`)**: Test **Browse Folder...**, **Add WAVs...**, **Import Folder...**, and per-slot assign/replace. Verify `zenity` (or `kdialog` fallback) opens cleanly.
- [ ] **Cancel Is Not an Error**: Cancel each native file/folder dialog and verify Baffle returns cleanly without displaying an error snackbar or corrupting existing slots.
- [ ] **Drag-and-Drop — Spaces in Filename**: Drag a `.wav` file containing spaces (e.g., `My 4x12 V30.wav`) onto the window; verify it loads into the next open slot without percent-encoding artifacts (`%20`).
- [ ] **Drag-and-Drop — Folder**: Drag a folder containing `.wav` files onto the window; verify sorted import into open slots (or replace-all confirmation when slots are occupied).
- [ ] **Drag-and-Drop — Mixed Files**: Drag a mix of `.wav` and non-WAV files (e.g., `.txt`, `.png`); verify `.wav` files import and non-WAV items are skipped with a concise notice.
- [ ] **Drag-and-Drop — Modal-Open Guard**: Open **About**, **Rig Banks**, or **Sync Preview**, then drop a `.wav` onto the window; verify slots behind the dialog are **not** modified.
- [ ] **Rig Banks Save / Load / Backwards Compatibility**:
  - Save an 11-slot arrangement (with active Tone Shaping) to a new Rig Bank, clear/modify slots, then reload the bank and verify slots + Tone Shaping restore cleanly.
  - Load a legacy Rig Bank (`bank.json` without a `toneShaping` field) if available; verify it loads with Tone Shaping bypassed by default.
- [ ] **Tone Shaping Panel & Reset**: Expand **Tone Shaping (HPF / LPF / EQ)**, toggle HPF/LPF and adjust Low/Mid/High EQ sliders, confirm the active indicator badge appears, then click **Reset / Bypass** and verify all stages return to bypassed defaults.
- [ ] **Sync Preview — Cancel vs Confirm**:
  - Click **Sync to Pedal** with pending changes; inspect target path, slot writes/renames, byte/sample counts, `_baffle_backup/` list, and `FILELIST` notice.
  - Click **Cancel** and verify zero files were created or modified on the target drive/folder.
  - Click **Sync to Pedal** again and click **Confirm Sync**; verify files write cleanly and a post-sync confirmation appears.
- [ ] **Diagnostic Logs**: Open **About (`i`)**, verify recent `USB`/`DSP`/`SYNC`/`BANK` entries appear, test **Copy Logs to Clipboard**, and test **Save Log File (.log)** (`baffle_diagnostics_YYYYMMDD_HHMMSS.log`).

---

## 2. Desktop Windows (`baffle-windows-x64-<version>.zip`)

- [ ] **Extract & Launch (No Missing DLLs)**: Verify checksum against `SHA256SUMS.txt`, extract the `.zip` archive to a normal user folder, and launch `baffle.exe`. Confirm it starts cleanly without missing VCRUNTIME/DLL dialogs and shows `v0.4.1+3` in **About (`i`)**.
- [ ] **PowerShell `-STA` File & Folder Dialogs**: Test **Browse Folder...**, **Add WAVs...**, **Import Folder...**, and per-slot assign/replace. Verify Unicode paths/spaces work and canceling a dialog does not raise an error.
- [ ] **Win32 `WM_DROPFILES` Drag-and-Drop**: Drag `.wav` files (including names with spaces), a folder of `.wav` files, and a mixed `.wav` + non-WAV selection from File Explorer onto the Baffle window; verify import behavior and modal-open guard match Linux.
  - *UIPI Note*: Standard Windows User Interface Privilege Isolation (UIPI) blocks drag-and-drop from an elevated (Administrator) File Explorer window into a non-elevated Baffle process. Confirm testing is done with both Explorer and Baffle running at standard user privilege.
- [ ] **Pre-Sync Preview & Backup**: Run a sync against a staging folder or USB drive; confirm **Sync Preview** accurately lists writes, renames, `_baffle_backup/` archiving, and `FILELIST` removal before confirming, and verify `_baffle_backup/<YYYYMMDD_HHMMSS>/` preserves replaced files.
- [ ] **Diagnostic Logs**: Verify **About (`i`) → Copy Logs to Clipboard** and **Save Log File (.log)** work cleanly on Windows.

---

## 3. Android (`baffle-android-<version>.apk`)

- [ ] **Install APK**: Verify checksum against `SHA256SUMS.txt` and sideload `baffle-android-<version>.apk` onto an Android device *(note: beta builds are signed with Gradle's debug key)*. Confirm **About (`i`)** displays `v0.4.1+3`.
- [ ] **SAF USB-OTG Drive Permission & Sync**: Connect a SonicIR pedal (or FAT32 test USB drive) via USB-OTG, tap **Select SonicIR USB Drive (SAF)**, grant folder access, scan slots, sync changes, and confirm `FILELIST` is removed and `_baffle_backup/` is written over SAF. Test **Change Drive** and **Disconnect SAF**.
- [ ] **System WAV Picker**: Import `.wav` files via the Android system picker (`ACTION_OPEN_DOCUMENT`) into open slots and per-slot assign/replace; confirm cancel does not trigger an error.
- [ ] **Narrow-Screen Overflow Check**: Inspect the main screen in portrait mode (including expanded **Tone Shaping**, **Sync Preview**, **Rig Banks**, and **About & Diagnostics** dialogs) and verify there are no RenderFlex overflow stripes or clipped action buttons.
- [ ] **Rig Bank Round-Trip**: Save a Rig Bank on Android, modify slots, and test both **Load** and **Load & Sync** back to the SAF drive.
- [ ] **Tone Shaping Active Export**: Enable HPF/LPF/3-band EQ, open **Sync Preview** to confirm active Tone Shaping is displayed, sync to the drive, and verify valid `3,116`-byte WAV output.

---

## 4. Sonicake SonicIR Physical Hardware Check

- [ ] **Volume Detection**: Connect the Sonicake SonicIR over USB (desktop or Android USB-OTG) and confirm Baffle auto-detects and scans the volume cleanly.
- [ ] **11 Slots (`01 `–`11 `)**: Verify all 11 dial positions display in order and prefix formatting (`01 ` through `11 `) matches the pedal's slot numbering.
- [ ] **Exact Output Format**: Inspect synced root `.wav` files on the pedal and confirm each is exactly **`3,116` bytes** (`1,024` samples, `44.1 kHz`, `24-bit` mono uncompressed PCM WAV).
- [ ] **Backup Archiving**: Place an unprefixed stray `.wav` and/or overwrite an occupied slot; confirm replaced and displaced/unprefixed root WAVs are safely archived into `_baffle_backup/<YYYYMMDD_HHMMSS>/` rather than permanently deleted.
- [ ] **`FILELIST` Cleanup Before Power Cycle**: Confirm `FILELIST` (any case) is removed from the drive root after sync, safely eject/unmount the USB drive, and disconnect USB.
- [ ] **Hardware Playback Check**: Power-cycle the SonicIR pedal, step through all 11 dial positions with guitar/bass, and verify the pedal boots cleanly, re-indexes, and plays every slot with expected tone and no silence/glitches.

---

## 5. M-Vave IR Box Hardware Discovery Worksheet

> **Status**: M-Vave IR Box is currently an **unverified placeholder** in Baffle. Fill out this worksheet once physical hardware is available before enabling M-Vave sync or companion control.

- **Hardware / Firmware Revision**: `___________________________`
- **Connection Mode & OS Detection**:
  - [ ] Mounts as USB Mass Storage? (Yes / No): `_____`
  - [ ] Volume Label / Filesystem (e.g., FAT32 / exFAT): `___________________________`
  - [ ] Other USB / BLE / MIDI interfaces exposed (VID:PID, MIDI ports, BLE GATT services): `___________________________`
- **Factory Storage Layout**:
  - [ ] Total IR slot count (e.g., 32 / other): `_____`
  - [ ] Exact filename / prefix convention (include spaces, zero-padding, case): `___________________________`
  - [ ] Index, preset, or config files present on drive (names & contents): `___________________________`
- **Factory WAV Format**:
  - [ ] Sample rate (Hz): `________`
  - [ ] Bit depth & format (e.g., 24-bit PCM / 32-bit float): `________`
  - [ ] Channels (mono / stereo): `________`
  - [ ] Sample length & exact file byte size: `________ samples / ________ bytes`
- **Companion Tone Controls (HPF / LPF / EQ)**:
  - [ ] Are HPF / LPF / EQ parameters stored in pedal config files, controlled via USB/BLE/MIDI sysex, or baked into IR WAVs? `___________________________`
  - [ ] Exact parameter ranges / step sizes observed in vendor software: `___________________________`
- **Additional Notes / Captures**:
  - `____________________________________________________________________`

---

## Bug Report Template

Copy and fill out this template when opening a GitHub issue:

````markdown
### Summary
<!-- Brief description of the issue -->

### Environment
- **Baffle Version**: v0.4.1+3 (check About `i`)
- **Platform & OS Version**: <!-- e.g., Ubuntu 24.04 x64 / Windows 11 23H2 / Android 14 -->
- **Artifact / Install Source**: <!-- e.g., GitHub Release .AppImage / .tar.gz / .zip / .apk / local build -->
- **Hardware Pedal (if applicable)**: <!-- e.g., Sonicake SonicIR / Staging folder only -->

### Steps to Reproduce
1.
2.
3.

### Expected Behavior
<!-- What you expected to happen -->

### Actual Behavior
<!-- What actually happened (include error message or screenshot if helpful) -->

### Diagnostic Logs
<!-- Open About (`i`) -> Copy Logs to Clipboard, or attach the file from Save Log File (.log) -->
<details>
<summary>Baffle Diagnostic Report</summary>

```text
(paste diagnostic report here)
```

</details>
````

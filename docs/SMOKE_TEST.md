# Baffle v0.6.1 Beta Smoke-Test Checklist

Use this copy-friendly checklist to verify release artifacts across Linux, Windows, Android, and physical IR loader hardware. Report issues using the [Bug Report Template](#bug-report-template) below and attach diagnostic logs from **About (`i`) → Copy Logs to Clipboard** or **Save Log File (.log)**.

---

## 1. Desktop Linux (`Baffle-<version>-x86_64.AppImage` & `baffle-linux-x64-<version>.tar.gz`)

- [ ] **AppImage Quick Check (`Baffle-<version>-x86_64.AppImage`)**: Verify checksum against `SHA256SUMS.txt`, run `chmod +x Baffle-0.6.1-x86_64.AppImage && ./Baffle-0.6.1-x86_64.AppImage` (or with `APPIMAGE_EXTRACT_AND_RUN=1` if FUSE is unavailable), and confirm:
  - App launches cleanly and **About (`i`)** displays `v0.6.1+6`.
  - Drag-and-drop a `.wav` file onto the window imports into the next open slot.
  - **Add WAVs...** opens the host `zenity`/`kdialog` dialog cleanly (verifying unmodified `PATH` in `AppRun`).
  - USB drive scan and live hotplug detection work when connecting/disconnecting a SonicIR or test USB drive.
- [ ] **Tarball Extract & Launch**: Verify checksum against `SHA256SUMS.txt`, extract with `tar -xzf baffle-linux-x64-<version>.tar.gz`, and launch `./baffle` from the extracted folder. Confirm **About (`i`)** displays `v0.6.1+6`.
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

- [ ] **Extract & Launch (No Missing DLLs)**: Verify checksum against `SHA256SUMS.txt`, extract the `.zip` archive to a normal user folder, and launch `baffle.exe`. Confirm it starts cleanly without missing VCRUNTIME/DLL dialogs and shows `v0.6.1+6` in **About (`i`)**.
- [ ] **PowerShell `-STA` File & Folder Dialogs**: Test **Browse Folder...**, **Add WAVs...**, **Import Folder...**, and per-slot assign/replace. Verify Unicode paths/spaces work and canceling a dialog does not raise an error.
- [ ] **Win32 `WM_DROPFILES` Drag-and-Drop**: Drag `.wav` files (including names with spaces), a folder of `.wav` files, and a mixed `.wav` + non-WAV selection from File Explorer onto the Baffle window; verify import behavior and modal-open guard match Linux.
  - *UIPI Note*: Standard Windows User Interface Privilege Isolation (UIPI) blocks drag-and-drop from an elevated (Administrator) File Explorer window into a non-elevated Baffle process. Confirm testing is done with both Explorer and Baffle running at standard user privilege.
- [ ] **Pre-Sync Preview & Backup**: Run a sync against a staging folder or USB drive; confirm **Sync Preview** accurately lists writes, renames, `_baffle_backup/` archiving, and `FILELIST` removal before confirming, and verify `_baffle_backup/<YYYYMMDD_HHMMSS>/` preserves replaced files.
- [ ] **Diagnostic Logs**: Verify **About (`i`) → Copy Logs to Clipboard** and **Save Log File (.log)** work cleanly on Windows.

---

## 3. Android (`baffle-android-<version>.apk`)

- [ ] **Install APK**: Verify checksum against `SHA256SUMS.txt` and sideload `baffle-android-<version>.apk` onto an Android device *(release-tagged APKs are signed with the project release keystore; non-tag CI artifacts fall back to debug signing)*. Confirm **About (`i`)** displays `v0.6.1+6`.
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
- [ ] **One-Click Restore from `_baffle_backup/` (6B Pending)**: Click **Restore Backup...**, confirm backups list newest first, verify **Cancel** leaves the drive untouched, run a **Single Slot** and **Full Backup Set** restore, confirm bytes are restored verbatim and `_baffle_backup/` remains intact/un-nested, confirm `FILELIST` is removed, and verify fresh rescan + status banner. *(Also test over Android SAF USB-OTG.)*

---

## 5. M-Vave IR Box Hardware Discovery Worksheet

> **Status**: Hardware discovery completed on **2026-12-25** on Linux Mint (`USB-MIDI` transport confirmed; no USB mass storage). Full app integration is planned for **Milestone 5C** (USB-MIDI only; BLE deferred).

### 5A. Verified Live on Hardware (Linux Mint, 2026-12-25)

- **USB Identity**:
  - [x] VID:PID `4353:4b4d`, Jieli Technology `"SINCO"`, `bcdDevice 1.00` *(device serial number intentionally omitted from public repo)*.
- **USB Interfaces & OS Detection**:
  - [x] Mounts as USB Mass Storage? **No** (no USB mass storage, no serial port, no new `hidraw` device).
  - [x] Exposed USB interfaces: **USB Audio** (44.1 kHz stereo playback/capture; playback loops straight back to capture, bypassing IR) + **USB-MIDI 1.0** (EP 4 IN/OUT, 64-byte bulk).
  - [x] MIDI port names: Linux ALSA `hw:1,0,0` / `SINCO MIDI 1` (client `20:0`). *(Windows WinMM typically reports `USB-Midi` — still to confirm on Windows hardware; planned UI will offer a selectable MIDI port with `SINCO` / `USB-Midi` hint matching.)*
- **Protocol Framing (USB-MIDI SysEx)**:
  - [x] Strictly request/response; emits no unsolicited MIDI; ignores Program Change and Universal Device Inquiry (`F0 7E ...`).
  - [x] Inner frame: `00 59 <cmd> <len:u24 LE> <body> <cs>`, where `cs = (~sum(body)) & 0xFF` (empty body → `0xFF`).
  - [x] USB-MIDI SysEx wrapping: 8→7 bit LSB-first packing with trailing flush byte inside `F0 ... F7` (no manufacturer ID; frames begin `F0 00 32`).
- **Live Verified Commands**:
  - [x] `0x11` device query → decoded `IR-BOX_010` (27-byte body, checksum `0x5E`).
  - [x] `0x23` active slot read (type `4`, addr `0x20000000`, len `1`) → returned `0x1B` (wire index `27` = display slot `28`, checksum `0xBF`).

### 5B. Upstream Protocol Reference (Unverified Live — Confirm in Milestone 5C-2)

Referenced from MIT-licensed [mvave-irbox-tools](https://github.com/marco-jardim/mvave-irbox-tools) (pure-Dart codec, safety guard, client, and backup service implemented and unit-tested in **Milestone 5C-1**; all read/write flows below require live hardware verification once native OS USB-MIDI bridges land in **Milestone 5C-2**):

- **Preset & IR Layout (`8,192` bytes/slot)**:
  - 32 slots (display `01`–`32`, wire `0`–`31`), 8,192-byte preset blocks:
    - `0x0000` (`0`, 17 B): NUL-terminated ASCII preset name (max 16 printable chars; post-NUL leftovers may exist).
    - `0x0011` (`17`, 1 B): `cab_on` (`0`/`1`; occasional `0xFF` observed on factory slots 7, 25, 30).
    - `0x0012` (`18`, 1 B): `eq_on` (`0`/`1`; takes effect with `Refresh(1)`, not `Refresh(2)`).
    - `0x0013` (`19`, 5 B): `"patch"` header magic.
    - `0x0018` (`24`, 20 B CAB header + 6,144 B IR = `6,164` B total `24..6187`): `"CAB\0"` (`24..27`), `cab_name[14]` (`28..41`), `cab_type = 0x02` (`42`), `volume` `0`–`127` at `0x002B` (`43`), and 2,048-sample (~46.4 ms) 44.1 kHz signed 24-bit LE mono IR at `0x002C` (`44..6187`). **Note:** uploading the `6,164`-byte IR block at `0x0018` covers offset `0x002B`, so callers must preserve/re-send the current volume byte inside the CAB header.
    - `0x1C00` (`7168`, 40 B): 9-band EQ block (`7168..7207`), including reserved byte at `0x1C15` (`7189`, observed `0xFF`).
  - Untouched bytes must be preserved (`0xFF` padding at `6188`–`7167` and `7208`–`8191`, `eq_reserved` at `7189`, post-NUL name leftovers, and occasional `cab_on = 0xFF` on factory slots).
- **Name Table & Transfer Limits**:
  - Name table (`type 5`, `0x80000000`, `544` bytes = `32 × 17`-byte NUL-terminated ASCII entries, max 16 chars + NUL): must be read in a single 544-byte request (device ignores offsets).
  - Normal reads up to `1,000` bytes (never cross preset offset `8,192`); writes in `173`-byte chunks waiting for ACK `0x00` per chunk.
  - Unsupported region types return error ACK status `1` (`00 59 00 01 00 00 01 FE`) rather than a `0x23` frame; unmapped type 4/5 reads return a stale buffer with a valid checksum.
- **Edit Lifecycle**:
  - Write to RAM working copy (`0x0000`–`0x1FFF`) → Refresh (`0xA0000000`, mode `1` IR/`cab_on`/`eq_on`, `2` EQ bands, `3` volume) → write 24-byte header (`0x0000`) → Save (`type 5`, `0xF0000000 + slot`, data `[0x00]`; target slot must be active — saving to a non-active slot is untested).
  - Select active slot: `type 4`, `0xE0000000 + i`, data `[i]`.
  - Raw preset flash is readable at `type 5` / `0x70000000`–`0x7003FFFF` via `0x23` (**never** write to `0x7xxxxxxx`).
- **Physical Controls**:
  - Physical knobs (`LOW CUT`, `HI CUT`, `VOL`) and bypass state are unreadable over MIDI.

### 5C. Transport & Safety Decisions (Milestone 5C)

- **Transport Scope**: USB-MIDI only for Milestone 5C (Linux ALSA RawMIDI, Windows WinMM, Android `MidiManager`). BLE is deferred (unreliable on Linux; may revisit on Android later).
- **Hard Safety Refusals**: Never issue command `0x21` (ERASE), writes to `0x7xxxxxxx`, OTA SysEx (`F0 22 24 35 7F F7`), or BLE OTA UUIDs (`ae00`–`ae02`).
- **Mandatory Auto-Backup**: Automatically back up all 32 slots (`slot_00.bin`–`slot_31.bin` + `manifest.json`) locally before any persistent write. Backups stay local and gitignored (factory IRs belong to M-Vave).

### 5D. Live Linux Mint 5C-2A Hardware Verification Checklist (Read & Backup Gate)

> **Verified Live on Linux Mint (2026-12-25)**: 32/32 slots backed up cleanly to `~/.local/share/baffle/mvave_backups/20261225_192138` (`262,144` bytes total, `Bad headers: []`, `Unique IR payloads: 32/32`, `readChunkSize = 128` B reliable). Display slots `07` (`Marshall 1960B 3`), `25` (`MesaRectifierV30`), and `30` (`TP5 421 BASS`) confirmed live to carry `cab_on = 0xFF`. *(Windows WinMM and Android `MidiManager` runtime verification remain pending GitHub Actions CI builds and physical hardware tests.)*

- [x] **Port Detection**: `SINCO MIDI 1 (hw:X,0,0)` detected and auto-selected cleanly on Linux Mint.
- [x] **Connect & Identify**: Connected as `IR-BOX_010` with live active slot readback.
- [x] **Single 544-Byte Name Table Read**: All 32 preset names (`01`–`32`) read cleanly.
- [x] **Slot Waveform & Metadata Inspect (Read-Only)**: Verified `cab_on = 0xFF` on display slots `07` (`Marshall 1960B 3`), `25` (`MesaRectifierV30`), and `30` (`TP5 421 BASS`).
- [x] **Full 32-Slot Backup & Integrity Check**: Verified `32/32` unique IR payloads, `262,144` bytes total, `Bad headers: []`, `manifest.json` CRC32 entries intact at `~/.local/share/baffle/mvave_backups/20261225_192138`.

### 5E. Cautious Single-Slot Live Linux Mint 5C-2B Smoke Test (Write, Verify & Restore)

> **Verified Live on Linux Mint**: Cautious single-slot (`32`) flow passed live on Linux Mint as reported by the product owner (verified backup gate, WAV staging, dry-run confirmation, write + raw-flash read-back verify, power-cycle persistence, and single-slot Restore from verified backup). Two small UX items discovered during this live run (clearing stale `Verified on flash` banners immediately when starting a new write/restore and placing `Restore Slot from Backup...` directly in the inspector action bar) were addressed in Milestone 5D (`v0.5.0+4`).

- [x] **Confirm Verified Backup Active**: Verified green **`32 slots · CRC32 verified`** badge and unlocked **Load WAV...** / **Restore Slot from Backup...** on `IR-BOX_010`.
- [x] **Stage a Single WAV on Slot `32` (No Auto-Write)**: Staged WAV locally on display slot `32` with `Staged (not yet written)`, `Shaped / Raw` toggle, and live Tone Shaping preview without auto-writing.
- [x] **Dry-Run Confirmation Dialog**: Verified dry-run diff (`target slot`, backup receipt, name diff, resample summary, peak dBFS, Tone Shaping status, and preserved metadata/padding) before writing.
- [x] **Write & Raw-Flash Read-Back Verify**: Confirmed step progress and green **`Verified on flash`** read-back verification on slot `32`.
- [x] **Power-Cycle Persistence Check**: Confirmed slot `32` retained the written IR, name, and preserved metadata across power cycle.
- [x] **Single-Slot Restore from Verified Backup**: Confirmed **Restore Slot from Backup...** restored original slot `32` cleanly with **`Verified on flash`** read-back.

### 5F. Live Linux Mint 6A Results (Verified 2026-12-25 · CI Passed on `787b1fa`)

- [x] **Release `v0.5.0` Published**: Tag on 5D/`b2e5d6b`.
- [x] **GitHub Actions CI**: Run for Milestone 6A (`787b1fa`) passed.
- [x] **Linux GTK Runtime Window Icon**: Visually verified on Linux Mint desktop.
- [x] **M-Vave IR Box Auto-Detect & Read-Only Load**: Auto-detected and loaded memory cleanly on plug-in.
- [x] **Hotplug Disconnect & Reconnect**: Both disconnect and reconnect handled cleanly.
- [x] **Manual Disconnect Suppression**: Clicking **Disconnect** keeps the pedal disconnected across 2-second polls until physically unplugged and replugged.
- [ ] **Dual-Device Conflict Dialog**: Live check with SonicIR + M-Vave IR Box attached simultaneously pending (SonicIR not on hand during 6A/6B).

### 5G. Live Linux Mint 6B M-Vave 9-Band Parametric EQ Smoke Test (Partially Verified 2026-12-26)

> **Status (2026-12-26, Linux Mint)**: 2D EQ graph rendering/interaction and saved EQ reboot persistence passed live on M-Vave IR Box (`IR-BOX_010`). Live audio listening pass remains pending (no instrument at hand during 6B testing).
> **Safety Note**: Start on a **single slot** (e.g., Slot `32`) only after confirming the green **`32 slots · CRC32 verified`** badge is active. Keep `cab_on` / `0x1C15` untouched.

- [x] **2D EQ Graph & Interaction**: Connected M-Vave IR Box (`IR-BOX_010`) — 9-band 2D EQ graph renders cleanly and functions correctly (chips, nodes, sliders, and controls).
- [x] **Save EQ & Reboot Persistence**: Saved EQ curve persists after pedal reboot and reloads cleanly in Baffle.
- [ ] **Live Audio Listening Pass**: Play an instrument through the pedal while toggling **EQ On** (`Refresh(1)`), dragging nodes/sliders with **Live Preview** (`Refresh(2)`), clicking **Revert**, and confirming audible tone changes match the curve.
- [ ] **Desktop EQ Slider Scroll-Wheel & Touchpad Control (Linux & Windows — v0.6.1)**: Hover over the Frequency, Gain (`0.5 dB` steps), and Q sliders on an editable peaking band and test both mouse wheel and two-finger touchpad scroll up (increase) and down (decrease). Confirm smooth clamping at min/max, parent pane stays stationary while scrolling an enabled slider, locked/disabled/non-editable sliders (e.g., HPF Gain/Q) ignore scroll/pan-zoom and pass through to the parent pane, and **Live Preview** coalesces rapid ticks without flooding USB-MIDI.
- [ ] **Desktop EQ Graph Hover + Scroll-Wheel / Touchpad Q (Linux & Windows — v0.6.1)**: Hover over a peaking band node (`Peak 1–5`, bands `3–7`) on the 2D EQ graph (confirming subtle hover highlight/cursor) and scroll up with mouse wheel or two-finger touchpad (higher Q / narrower bell) and down (lower Q / wider bell). Confirm an unselected peaking node becomes selected and syncs chips/sliders, Freq/Gain does not drift during touchpad scrolling, parent pane stays stationary, scrolling over non-Q bands (`HPF`, `Low Shelf`, `High Shelf`, `LPF`) or empty graph space passes through to scroll the pane cleanly, and `0x1C15` stays preserved on Save.
- [ ] **Desktop Shift + Scroll Fine Adjustment (Linux & Windows — v0.6.1)**: Hold **Shift** while scrolling (mouse wheel and two-finger touchpad) over Frequency (`~1.4%`, min `±1 Hz`), Gain (`±0.1 dB`), Q slider (exact `±0.1`), and a hovered peaking graph node (exact `±0.1`). Verify scroll direction remains consistent even if the OS/window manager remaps Shift+scroll to the horizontal axis (`dx < 0` increases, `dx > 0` decreases).
- [ ] **Android Two-Finger Pinch-to-Q (Android — v0.6.1)**: Select a peaking band (`Peak 1–5`) on Android and pinch two fingers together on the 2D EQ graph (increases Q / narrows bell) or spread fingers apart (decreases Q / widens bell). Confirm clamping at `Q 0.1..16.0`, Frequency and Gain remain frozen during the pinch and after lifting one finger until all fingers lift, fresh single-finger tap-to-select and drag (Freq/Gain) continue working identically, and non-Q bands (`HPF`, `Low Shelf`, `High Shelf`, `LPF`) cleanly ignore pinches.

### 5H. Pending Cross-Platform M-Vave Smoke Tests

- [ ] **Windows WinMM Port Name & Runtime** *(compiles cleanly in CI; Windows hardware test pending)*: Confirm Windows MIDI port name (`USB-Midi` vs `SINCO`), port hint matching, SysEx read/inspect, slot-switch, and 32-slot backup on Windows hardware.
- [ ] **Android `MidiManager` USB-OTG** *(compiles cleanly in CI; Android hardware test pending)*: Confirm USB-MIDI enumeration, async `openDevice`, SysEx reassembly, unplug handling, and 32-slot backup over USB-OTG on Android.

---

## 6. `v0.6.1` Prerelease Verification Checklist

Use this quick checklist once the `v0.6.1` GitHub prerelease is published:

- [ ] **Download & Verify Checksums**: Download `SHA256SUMS.txt` and target artifacts (`Baffle-0.6.1-x86_64.AppImage`, `baffle-linux-x64-v0.6.1.tar.gz`, `baffle-windows-x64-v0.6.1.zip`, `baffle-android-v0.6.1.apk`) from the [GitHub Releases page](https://github.com/bassmannate/baffle/releases) and verify SHA-256 checksums (`sha256sum --ignore-missing -c SHA256SUMS.txt` or PowerShell `Get-FileHash`).
- [ ] **Linux AppImage / Tarball Sanity Check**: Launch `Baffle-0.6.1-x86_64.AppImage` (confirm **About (`i`)** displays `v0.6.1+6`), verify custom app icon, wide-desktop short-window scrolling, M-Vave 9-band EQ slider wheel & hover-node Q adjustment, and live audio listening pass / dual-device conflict dialog / SonicIR restore when hardware is on hand.
- [ ] **Windows `.zip` + WinMM Runtime Check** *(when convenient)*: Extract `baffle-windows-x64-v0.6.1.zip`, launch `baffle.exe` (`v0.6.1+6`), verify PowerShell `-STA` pickers, non-elevated `WM_DROPFILES` drag-and-drop, M-Vave IR Box over WinMM USB-MIDI (including `512` B reads via **Read Benchmark** and 32-slot backup), and EQ slider wheel & hover-node Q controls.
- [ ] **Android `.apk` + SAF & `MidiManager` Runtime Check** *(when convenient)*: Sideload release-signed `baffle-android-v0.6.1.apk` (`v0.6.1+6`), verify adaptive icon, SonicIR USB-OTG SAF drive sync/restore + narrow-screen layout, M-Vave IR Box over USB-OTG Android `MidiManager` (including `512` B reads via **Read Benchmark**), and two-finger pinch-to-Q on the 2D EQ graph.

---

## Bug Report Template

Copy and fill out this template when opening a GitHub issue:

````markdown
### Summary
<!-- Brief description of the issue -->

### Environment
- **Baffle Version**: v0.6.1+6 (check About `i`)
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

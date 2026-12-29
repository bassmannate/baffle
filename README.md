# Baffle: Impulse Response Converter & Manager

Baffle is a cross-platform Flutter desktop and mobile application for converting, normalizing, and syncing guitar and bass cabinet Impulse Response (IR) WAV files to hardware IR loader pedals.

## Download

Download prebuilt releases from the [GitHub Releases page](https://github.com/bassmannate/baffle/releases).

> **Note:** `v0.*` beta builds are published as **prereleases**, so they do not appear under `/releases/latest` — use the full [Releases list](https://github.com/bassmannate/baffle/releases) instead.

Available artifacts per release:
- **Linux (x64)**: `Baffle-<version>-x86_64.AppImage` and `baffle-linux-x64-<version>.tar.gz`
- **Windows (x64)**: `baffle-windows-x64-<version>.zip`
- **Android**: `baffle-android-<version>.apk`
- **Checksums**: `SHA256SUMS.txt`

## Supported Hardware Targets

- **Sonicake SonicIR** *(Hardware-verified · v0.6.1 beta target)*: USB mass storage, 11 dial slots (`01 `–`11 `), 44.1 kHz / 24-bit / mono uncompressed PCM WAV, 1024 samples (`3,116` bytes), automatic `FILELIST` re-index cleanup, optional pre-baked HPF/LPF/3-band EQ tone shaping, and one-click `_baffle_backup/` Restore.
- **M-Vave IR Box** *(Live-verified on Linux Mint · v0.6.1 beta target)*: USB-MIDI 1.0 SysEx protocol (`4353:4b4d` `"SINCO"`, no USB mass storage; 32 slots, 44.1 kHz / 24-bit / mono / 2,048-sample IRs in 8,192-byte preset blocks) with zero-dependency native bridges (Linux ALSA RawMIDI, Windows WinMM, Android `MidiManager`), hard safety refusals (`MvaveSafetyGuard`), USB-MIDI read/inspect (`512` B default read chunk size with `128` B fallback), verified 32-slot local CRC32 backup (verified in ~5 seconds on Linux Mint at `512` B), backup-gated single-slot IR write with mandatory post-save raw-flash read-back verification, single-slot Restore from verified backup, and live 9-band parametric EQ editing (interactive 2D node graph, color-coordinated band chips, selected-band sliders with Linux/Windows scroll-wheel control, desktop hover + scroll-wheel Q adjustment on peaking graph nodes, Android two-finger pinch-to-Q, throttled `Refresh(2)`/`Refresh(1)` RAM preview, Revert, and backup-gated Save + read-back verification preserving `0x1C15` verbatim; *2D EQ UI and reboot persistence verified on Linux Mint — live audio listening pass and v0.6.1 interaction hardware verification pending*). Android also includes a zero-dependency, F-Droid-compatible **read-only BLE hardware probe spike** (Milestone 7B, awaiting real Android + M-Vave IR Box test report ahead of full BLE transport integration in Milestone 7C; Linux and Windows remain USB-MIDI only). Bulk 32-slot restore remains deferred. *(Windows WinMM and Android `MidiManager` compile cleanly in GitHub Actions CI; hands-on runtime hardware tests on Windows and Android remain pending.)*

## Zero-Dependency Architecture

Baffle is built with **strictly zero external pub dependencies** — only the Flutter SDK and `flutter_test` are used. No external audio packages, FFI bindings, or native audio binaries are required.

- `lib/core/` — Single-source-of-truth application metadata (`AppInfo`: name, version, app ID, repository URL, and Android platform channel).
- `lib/dsp/` — Pure-Dart WAV parser (16-bit PCM, 24-bit PCM, 32-bit IEEE float, `WAVE_FORMAT_EXTENSIBLE`), stereo-to-mono downmixer, windowed-sinc resampler, `Float64` Transposed Direct Form II RBJ biquad tone-shaping stage (`biquad_filter.dart`: 12 dB/oct Butterworth HPF/LPF + Low Shelf / Mid Peaking / High Shelf EQ, bypassed by default for bit-exact pass-through), analytical RBJ magnitude-response evaluator (`biquad_response.dart`), peak-preserving waveform envelope & metrics helper (`waveform_preview.dart`), truncation with optional cosine tail fade-out, Peak/RMS normalizer with peak-clip safety, and 24-bit mono 44.1 kHz WAV encoder.
- `lib/midi/` — Pure-Dart M-Vave IR Box USB-MIDI SysEx 8↔7-bit framing & non-bypassable `MvaveSafetyGuard` (`mvave_protocol.dart`), 8,192-byte preset block & 544-byte name-table codec (`mvave_preset_codec.dart`), abstract `MvaveMidiTransport` + `SINCO`/`USB-Midi` port hint matcher (`midi_transport.dart`), zero-dependency `MethodChannelMvaveTransport` (`method_channel_mvave_transport.dart`, backed by native ALSA RawMIDI in `linux/runner/midi_bridge.*`, WinMM in `windows/runner/midi_bridge.*`, and Android `MidiManager` in `android/.../MidiBridge.kt` over `MethodChannel('baffle/midi')`), deterministic in-memory `FakeMvaveTransport` (`fake_mvave_transport.dart`), and serialized `MvaveIrBoxClient` with explicit backup-gated Save (`mvave_client.dart`).
- `lib/models/` — `DeviceProfile` (`Sonicake SonicIR` hardware-verified USB mass-storage profile and `M-Vave IR Box` USB-MIDI Read, Backup & Safe Write profile) and `IrSlot` / `SlotEntry` state + FAT32/exFAT filename sanitization and leading prefix stripping.
- `lib/services/` — Pure-Dart `UsbDriveService` (Linux/Windows/Android volume detection, Android SAF USB-OTG bridge `SafBridge`, safe `_baffle_backup/` sync, dry-run `previewSync`, `FILELIST`/`FILELIST.*` removal, byte verification), unified `DeviceConnectionCoordinator` (SonicIR USB storage + read-only M-Vave USB-MIDI startup/hotplug detection, conflict deduplication, busy/dirty-session protection, manual Disconnect suppression, and hot-unplug handling), zero-dependency `DesktopPickerService` (`zenity`/`kdialog` on Linux and UTF-8 `powershell.exe -STA` `System.Windows.Forms` dialogs on Windows), zero-dependency native desktop drag-and-drop `FileDropService` (`MethodChannel('baffle/file_drop')` backed by GTK3 `"text/uri-list"` in `linux/runner/` and Win32 `WM_DROPFILES` in `windows/runner/`), bounded ring-buffer `DiagnosticLogger`, cross-platform `PlatformPaths`, local-only 32-slot `MvaveBackupService` (`slot_00.bin`–`slot_31.bin` + CRC32 `manifest.json`), and portable `RigBankService` local preset storage (backed by lightweight zero-dependency Kotlin `SafUsbBridge.kt` / `MainActivity.kt` on `MethodChannel('io.github.bassmannate.baffle/platform')`).
- `lib/ui/` — Dark-mode Material 3 SonicIR 11-slot manager, M-Vave IR Box 32-slot manager (`MvaveManagerView`), multi-device conflict resolution modal (`DeviceConflictDialog`), batch DSP control bar with live zero-dependency `CustomPainter` RBJ biquad frequency-response curve (`BiquadCurveView`), responsive IR waveform preview (`IrWaveformPreview` with sample/duration/peak dBFS stats and `Shaped`/`Raw` toggle when source audio is available), `Add WAVs...`, `Import Folder...`, and window-wide `.wav` / folder drag-and-drop on desktop (SAF picker on Android), reorderable slot list, inline rename dialog, Pre-Sync Preview & Backup Confirmation dialog (`SyncPreviewDialog`), Rig Banks preset manager dialog, About & Tester Diagnostics dialog, drive warnings, and post-sync confirmation.

## Automatic Device Detection & Multi-Device Conflict Resolution

- **Unified Launch & Hotplug Detection**: `DeviceConnectionCoordinator` polls both Sonicake SonicIR USB mass-storage drives (including already-permitted Android SAF volumes without looping permission prompts) and M-Vave IR Box USB-MIDI endpoints (`SINCO`, `IR-Box`, `M-Vave`, `USB-Midi`) on a shared 2-second timer (paused when the app is inactive and logging only state transitions to `DiagnosticLogger`).
- **Read-Only M-Vave Auto-Connect**: Periodic MIDI probing uses a static read-only `MethodChannelMvaveTransport.probePorts()` call that never disturbs an open ALSA RawMIDI / WinMM / `MidiManager` handle. When a single M-Vave endpoint is detected while idle, Baffle switches to the M-Vave view and performs a **strictly read-only** handshake (`0x11` query, `0x23` active slot, name table, and active slot raw-flash read in `512`-byte chunks — configurable down to `128` B — never issuing writes, erases, `Refresh`, or `Save`).
- **Multi-Device Conflict Dialog (`DeviceConflictDialog`)**: When 2+ compatible devices are detected simultaneously (**SonicIR + M-Vave**, **2+ M-Vave endpoints**, or **2+ SonicIR candidate drives**), Baffle opens a single modal chooser displaying each device's family badge, label, path/port ID, and **Decide Later** option. Choosing or dismissing deduplicates on the sorted device-ID signature until the attached set changes or the user taps **Scan Devices** / **Switch Device**.
- **Busy Guard & Manual Disconnect**: Active sync/write/restore/backup/picker operations or unsaved staged edits suppress automatic view switches and conflict dialogs until idle (surfacing a non-blocking notice). Clicking **Disconnect** keeps that device disconnected across polls until it is unplugged and replugged or the user manually reconnects / rescans.

## Cross-Platform Custom App Icons

All platform icons are generated from the single source of truth `linux/packaging/baffle.png` (no third-party icon packages):
- **Windows**: `windows/runner/resources/app_icon.ico` with 7 RGBA PNG-compressed frames (`16`, `24`, `32`, `48`, `64`, `128`, `256` px) referenced by `windows/runner/Runner.rc`.
- **Android**: Legacy mipmap launcher PNGs (`48`–`192` px) plus adaptive icon support under `android/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml` using `#161A21` (`ic_launcher_background.xml`) and padded 108dp foreground PNGs (`72/108` centered safe zone).
- **Linux**: `linux/packaging/baffle.png` is installed into `data/baffle.png` via `linux/CMakeLists.txt` and loaded at runtime in `linux/runner/my_application.cc` relative to `/proc/self/exe` (failing silently if missing so unbundled/test runs never crash; compatible with `scripts/package_appimage.sh`).

See [PROJECT_CONTEXT.md](PROJECT_CONTEXT.md) for architecture rules and [SPEC.md](SPEC.md) for detailed format and device specifications.

## SonicIR 11-Slot Manager & Safe USB Sync

1. **Select or Browse Drive**:
   - **Linux & Windows**: Pick an auto-detected USB volume, click **Browse Folder...** to open a native OS directory picker (useful for local staging folders or manually mounted drives), or enter a directory path manually, then click **Scan Drive**.
     - *Linux note*: Native file/folder pickers use `zenity` (preferred) with automatic fallback to `kdialog`. If neither is installed (`sudo apt install zenity` or `sudo apt install kdialog`), Baffle displays a clear notice and manual path entry remains available.
     - *Windows note*: Native file/folder pickers use built-in `powershell.exe` (`-NoProfile -NonInteractive -STA`, UTF-8 output) with `System.Windows.Forms.OpenFileDialog` / `FolderBrowserDialog` — no extra tools required.
   - **Android (USB-OTG via SAF)**: Tap **Select SonicIR USB Drive (SAF)** in the Android USB-OTG bar to grant persistable Storage Access Framework folder access to your OTG-connected SonicIR pedal (with **Change Drive**, **Disconnect SAF**, live connection status, and native Android `ACTION_OPEN_DOCUMENT` WAV importing).
2. **Drive Safety Checks**: OS metadata folders (`.Trash-*`, `System Volume Information`, `$RECYCLE.BIN`, `.Spotlight-V100`, `.fseventsd`, `_baffle_backup`) are ignored. Any 0-byte/invalid WAVs are flagged as `Corrupt`, and any unprefixed or out-of-range root WAVs are flagged so they don't shift dial slots `01`–`11`.
3. **Configure Batch DSP, Optional Tone Shaping, Live Visual Previews & Import/Arrange Slots**: Choose **Peak** or **RMS** normalization (with peak-clip safety), adjust target level and cosine tail fade-out, and optionally expand **Tone Shaping (HPF / LPF / EQ)** to preview the live RBJ biquad magnitude-response curve (20 Hz–20 kHz log-frequency plot) as you dial 12 dB/oct Butterworth HPF (20–400 Hz), LPF (2–18 kHz), and 3-band EQ (Low Shelf, parametric Mid with Freq/Q, High Shelf, ±12 dB) before truncation and normalization (defaults to bypassed for bit-exact pass-through, with a `Flat (bypass)` indicator, active stage badge, and one-click **Reset / Bypass**). Tap any dial slot to inspect its **IR Waveform Preview** (`samples · ms · peak dBFS`, plus a live **Shaped / Raw** comparison toggle whenever source audio is loaded locally or from a Rig Bank). Import WAVs using any of:
   - **Desktop Drag-and-Drop (Linux & Windows)**: Drag and drop `.wav`/`.WAV` files or folders directly onto the Baffle window. Dropped WAVs fill consecutive open slots (or prompt to replace from Slot 01 when all 11 slots are full); dropped folders expand sorted `.wav` files using the folder import flow; non-WAV files in mixed drops are skipped with a concise notice; drops while a modal dialog is open are safely blocked until the dialog is closed.
     - *Windows note*: Standard Windows User Interface Privilege Isolation (UIPI) blocks drag-and-drop from an elevated (Administrator) File Explorer window into a non-elevated application process. Run both Explorer and Baffle at normal user privilege for drag-and-drop. *(Windows x64 native runner C++ compilation — including Win32 `WM_DROPFILES` and WinMM USB-MIDI — is verified in GitHub Actions CI; hands-on Windows desktop smoke testing remains pending.)*
   - **Picker & Slot Controls**: Use **Add WAVs...** (fills empty slots or prompts if full), **Import Folder...** (scans `.wav` files in sorted order to fill empty slots or confirm replacing all), or per-slot assign/replace buttons; rename IRs inline or drag handles to reorder slots `01`–`11`.
4. **Pre-Sync Preview & Safe Sync to Pedal**:
   - Clicking **Sync to Pedal** opens a **Pre-Sync Preview & Confirmation Dialog** summarizing the target path and device profile, slots to write/rename (with target byte size and sample count), slots to remove/clear, whether `FILELIST` (or the profile's index file) will be deleted, and which existing/unprefixed root WAVs will be archived to `_baffle_backup/`. If there are no changes, Baffle shows a concise *"Nothing to sync"* notice without touching the drive.
   - Once confirmed, pending WAVs are pre-converted in memory via `lib/dsp/` to `44.1 kHz / 24-bit mono / 1024 samples` (`3,116` bytes).
   - Replaced, cleared, corrupt, or displaced root `.wav` files are archived to `_baffle_backup/<YYYYMMDD_HHMMSS>/` on the drive.
   - Reordered/renamed pedal files are moved via two-phase temp staging to prevent collisions.
   - `FILELIST` (case-insensitive) is removed from the drive root so the SonicIR rebuilds its index on reboot, and all written slot files are verified to equal `3,116` bytes.
   - Safely eject/unmount the USB drive before disconnecting or restarting the pedal.
   - **One-Click Restore (`Restore Backup...`)**: Browse `_baffle_backup/` snapshots (newest first, supporting both desktop timestamped subdirectories and Android SAF flat backups), pick a **Full Backup Set** or **Single Slot (`01`–`11`)**, review the dry-run confirmation dialog, and copy backup WAV bytes **verbatim** back to the pedal root (zero DSP/resampling, leaving `_baffle_backup/` untouched, deleting `FILELIST`, and triggering a fresh rescan).

5. **M-Vave IR Box Live 9-Band Parametric EQ Editor**:
   - Interactive pure-Flutter 2D frequency-response graph (log `20 Hz–20 kHz` X-axis, `±12 dB` Y-axis) with 9 color-coordinated draggable nodes, 9 matching selector chips below the graph, and selected-band enable/bypass + Frequency, Gain, and Q sliders.
   - **Desktop Scroll-Wheel & Touchpad Controls (Linux & Windows)**: Scroll up/down with a mouse wheel or two-finger touchpad scroll directly over the enabled Frequency, Gain (`0.5 dB` per notch), or Q sliders without scrolling the parent pane; hover/target any peaking band node (`Peak 1–5`, bands `3–7`) on the 2D EQ graph and scroll up/down to adjust Q (narrower/wider bell, automatically selecting the node) while off-node and non-Q-editable band (`HPF`, `Low Shelf`, `High Shelf`, `LPF`) scrolls pass through normally. Hold **Shift + scroll** (mouse wheel or touchpad, including OS horizontal-axis remapping) for fine adjustment (`~1.4%` / `±1 Hz` min Frequency, `±0.1 dB` Gain, and exact `±0.1` Q).
   - **Android Two-Finger Pinch-to-Q**: Pinch two fingers together on the 2D EQ graph to increase Q (narrower peak) or spread them apart to decrease Q (wider bell) for the currently selected peaking band (`Peak 1–5`), freezing single-finger Freq/Gain drag until all fingers lift so nodes never jump on pinch transitions.
   - Reuses pure-Dart RBJ biquad math (`lib/dsp/biquad_filter.dart` / `biquad_response.dart`), enforces the verified 40-byte `0x1C00..0x1C27` layout while preserving reserved byte `0x1C15` verbatim, and gates RAM preview/flash Save behind a verified 32-slot backup.
   - Live RAM preview coalesces rapid drags, wheel ticks, and pinch updates via `MvaveEqPreviewThrottler` (`Refresh(2)` for EQ bands, `Refresh(1)` for global `eq_on`), with **Revert** and dry-run **Save EQ to Slot** + raw-flash read-back verification. Unsaved EQ edits defer coordinator hotplug polls until saved or reverted.
   - **Read-Only `readChunkSize` Benchmark**: Click **Read Benchmark** in the M-Vave toolbar (while connected, idle, and with no unsaved EQ edits) to benchmark candidate read chunk sizes (`128`, `192`, `240`, `256`, `384`, `512` B) against a `128` B baseline on a single 8,192-byte preset block using strictly read-only `0x23` commands (zero writes, saves, or refreshes), inspect byte-for-byte + CRC32 verification results, and copy a plain-text report. Production default `readChunkSize` is now `512` B (verified on Linux Mint `IR-BOX_010` at ~2.9x faster than `128` B with zero errors; Windows WinMM and Android `MidiManager` remain untested at `512` B — use **Read Benchmark** to verify on those platforms).

6. **Local Rig Banks & Tester Diagnostics**:
   - Open **Rig Banks** from the top bar to save any 11-slot arrangement (with notes and self-contained copied `slot_01.wav`–`slot_11.wav` files) to your local library (`$XDG_DATA_HOME/baffle/banks` or `$HOME/.local/share/baffle/banks` on Linux, `%APPDATA%\baffle\banks` on Windows, and app files dir on Android). Reload, rename, delete, or **Load & Sync** directly through the safe backup + `FILELIST` pipeline.
   - Open **About & Diagnostics** (`i` icon in the top bar) to inspect environment details, supported hardware specs, live ring-buffer diagnostic logs (500-entry cap), copy logs to the clipboard, or export a timestamped `baffle_diagnostics_YYYYMMDD_HHMMSS.log` file.

## Prebuilt Releases & Beta Smoke Testing

Prebuilt artifacts for **Linux (x64)**, **Windows (x64)**, and **Android (APK)** — including Windows and Android release builds — are compiled and packaged automatically by GitHub Actions CI (`.github/workflows/ci.yml`) on tagged releases (`v*`) and uploaded as build artifacts on `main` / PR runs.

### Verify Checksums (SHA-256)
Download `SHA256SUMS.txt` alongside your platform archive from the GitHub Release page:

- **Linux / macOS**:
  ```bash
  sha256sum --ignore-missing -c SHA256SUMS.txt
  ```
- **Windows (PowerShell)**:
  ```powershell
  Get-FileHash .\baffle-windows-x64-v0.6.1.zip -Algorithm SHA256
  ```
  Compare the printed hash with the matching line in `SHA256SUMS.txt`.

### Install Release Artifacts
- **Linux AppImage (`Baffle-<version>-x86_64.AppImage`)** *(recommended portable single-file executable)*:
  ```bash
  chmod +x Baffle-0.6.1-x86_64.AppImage
  ./Baffle-0.6.1-x86_64.AppImage
  ```
  *(Requires standard GTK3 runtime libraries; if FUSE is unavailable on your distro, run with `APPIMAGE_EXTRACT_AND_RUN=1 ./Baffle-0.6.1-x86_64.AppImage`. Install `zenity` or `kdialog` for native file/folder pickers.)*
- **Linux Tarball (`baffle-linux-x64-<version>.tar.gz`)**:
  ```bash
  tar -xzf baffle-linux-x64-v0.6.1.tar.gz
  cd baffle-linux-x64-v0.6.1
  ./baffle
  ```
  *(Requires standard GTK3 runtime libraries; install `zenity` or `kdialog` for native file/folder pickers.)*
- **Windows (`baffle-windows-x64-<version>.zip`)**:
  Extract the `.zip` archive to a user-writable folder and run `baffle.exe` (keep all bundled `.dll` files and the `data/` folder alongside `baffle.exe`).
- **Android (`baffle-android-<version>.apk`)**:
  Transfer and sideload the APK on your Android device (allow installs from your browser/file manager if prompted). GitHub Actions CI signs release APKs when the repository secrets `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, and `ANDROID_KEY_PASSWORD` are configured and verifies the resulting certificate with `apksigner` (failing if an `Android Debug` certificate is detected). Tag builds (`refs/tags/*`) fail closed if signing secrets are missing; non-tag branch/PR builds emit a warning and fall back to Gradle's debug signing config.

### Beta Tester Smoke-Test Checklist
See [docs/SMOKE_TEST.md](docs/SMOKE_TEST.md) for the step-by-step verification checklist across Linux, Windows, Android, physical Sonicake SonicIR hardware, the M-Vave IR Box hardware discovery worksheet, and the bug report template.

## Building & Testing

### Prerequisites
- Flutter SDK (with Linux, Windows, and/or Android toolchains configured for your target platform).
- On Linux source builds, ALSA development headers (`libasound2-dev`) are required for the zero-dependency ALSA RawMIDI bridge. *(AppImages intentionally resolve `libasound.so.2` from the host audio stack.)*

### Run Static Analysis & Tests
```bash
flutter analyze
flutter test
```

### Build & Run
- **Linux**:
  ```bash
  flutter run -d linux
  flutter build linux --release
  ```
- **Windows**:
  ```bash
  flutter run -d windows
  flutter build windows --release
  ```
- **Android**:
  ```bash
  flutter run -d android
  flutter build apk --release
  ```

## Current Status

**`v0.6.1` (`0.6.1+6`) — M-Vave 9-Band EQ Interaction Enhancements & Milestone 7B Android BLE Probe Spike *(Pending Hardware Verification)***: Builds on released **`v0.6.0`** (`104f2a6`) with strictly **zero third-party runtime dependencies**:
- **Milestone 7B (Android-Only Read-Only BLE Probe Spike)**: Added F-Droid-compatible Android BLE manifest/Gradle configuration (`dependenciesInfo` disabled, zero `INTERNET` permission), zero-dependency Kotlin `BleBridge.kt` (`MethodChannel('baffle/ble')`, API 33+ GATT overloads with `< 33` fallbacks, OTA `ae00`–`ae02` strictly blocked), pure-Dart `MvaveRawFrameAssembler` + read-only `runMvaveBleProbe` (`0x11` query settle probe + 544 B name table + 128 B slot 01 flash header), and an Android-only **BLE Probe (Read-Only)** dialog in `MvaveManagerView`. Awaiting real Android + M-Vave IR Box hardware test report; full BLE transport integration is planned for **Milestone 7C** (Linux and Windows remain USB-MIDI only; version held at `0.6.1+6`).
- **v0.6.1 EQ Interaction Enhancements**: Added Linux/Windows mouse-wheel and two-finger touchpad scroll control on EQ Frequency, Gain (`0.5 dB` step), and Q sliders (with parent-pane scroll isolation, smooth trackpad delta accumulation, and active pane-scroll deferral), Linux/Windows hover + scroll Q adjustment on peaking 2D EQ graph nodes (`Peak 1–5`, with subtle hover cue and automatic node selection), **Shift + scroll** fine adjustment (`~1.4%` Freq, `0.1 dB` Gain, exact `±0.1` Q, including OS horizontal-axis remapping), and Android two-finger pinch-to-Q (`newQ = (startQ / scale).clamp(0.1, 16.0)`) with single-finger drag freeze across pinch transitions — all routed through the existing coalescing `MvaveEqPreviewThrottler` and dirty-tracking pipeline.
- **Milestone 6A (`787b1fa`)**: Cross-platform custom app icons (Windows `.ico`, Android adaptive/legacy mipmaps, Linux GTK runtime icon) and unified `DeviceConnectionCoordinator` + `DeviceConflictDialog` auto-connect/hotplug detection (verified on Linux Mint).
- **Milestone 6B (`9681121`)**: SonicIR one-click Restore from `_baffle_backup/` (full set or single slot, verbatim byte restore) and live M-Vave 9-band parametric EQ 2D graph editor (2D graph interaction and reboot persistence verified on Linux Mint).
- **Milestone 6C (`c675e4a`)**: Fail-closed Android release keystore signing in GitHub Actions CI (all 4 repository signing secrets saved by the repo owner) and read-only M-Vave `readChunkSize` benchmark (Linux Mint `IR-BOX_010` display `05` / wire `4`, 8,192 B, CRC32 `D40558A9`, 0 errors: `128` B = `630.6 ms` / `12,990 B/s` vs `512` B = `216.7 ms` / `37,802 B/s`).
- **Milestone 6D (`7236f06`)**: Promoted `MethodChannelMvaveTransport.defaultReadChunkSize` from `128` B to **`512` B** (~2.9× faster, keeping configurable `128` B fallback, `128` B benchmark baseline, and `173` B write chunks); full 32-slot Linux backup verified at `512` B in ~5 seconds.
- **Wide-Desktop Short-Window Scroll Fix (`593eed9`)**: Replaced nested `SliverFillRemaining` / `440 px` floor in `MvaveManagerView` with an `Expanded` two-pane `Row` so both panes scroll independently on short wide windows (`1280x540` regression test added; verified on Linux).

**Deferred / Untested Hardware Checks at `v0.6.1`**:
- M-Vave EQ v0.6.1 desktop wheel & hover-node Q feel + live audio listening pass (Linux)
- M-Vave EQ v0.6.1 Android two-finger pinch-to-Q touch check (Android)
- Dual-device SonicIR + M-Vave conflict dialog (Linux)
- SonicIR restore / power-cycle (Linux)
- Windows runtime (including `512` B reads & desktop EQ wheel interactions)
- Android runtime (including `512` B reads & pinch-to-Q)

*(Pre-existing deferred Android build warnings: `AGP 9` deprecation notices and `MidiBridge.kt:376 registerDeviceCallback`.)* See [STATUS.md](STATUS.md) for the full roadmap and [docs/SMOKE_TEST.md](docs/SMOKE_TEST.md) for the verification checklist.

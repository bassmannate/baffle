# Baffle: Impulse Response Converter & Manager

Baffle is a cross-platform Flutter desktop and mobile application for converting, normalizing, and syncing guitar and bass cabinet Impulse Response (IR) WAV files to hardware IR loader pedals.

## Supported Hardware Targets

- **Sonicake SonicIR** *(Hardware-verified · v0.1.0 active target)*: USB mass storage, 11 dial slots (`01 `–`11 `), 44.1 kHz / 24-bit / mono uncompressed PCM WAV, 1024 samples (`3,116` bytes), automatic `FILELIST` re-index cleanup, optional pre-baked HPF/LPF/3-band EQ tone shaping.
- **M-Vave IR Box** *(Placeholder — pending hardware verification)*: 44.1 kHz / 24-bit / mono / 2048-sample target placeholder and companion HPF/LPF/EQ concept modeled. Slot count, filename prefix, volume label, index cache filename, and USB/BLE/MIDI transport protocol remain unverified and pending direct hardware confirmation.

## Zero-Dependency Architecture

Baffle is built with **strictly zero external pub dependencies** — only the Flutter SDK and `flutter_test` are used. No external audio packages, FFI bindings, or native audio binaries are required.

- `lib/core/` — Single-source-of-truth application metadata (`AppInfo`: name, version, app ID, repository URL, and Android platform channel).
- `lib/dsp/` — Pure-Dart WAV parser (16-bit PCM, 24-bit PCM, 32-bit IEEE float, `WAVE_FORMAT_EXTENSIBLE`), stereo-to-mono downmixer, windowed-sinc resampler, `Float64` Transposed Direct Form II RBJ biquad tone-shaping stage (`biquad_filter.dart`: 12 dB/oct Butterworth HPF/LPF + Low Shelf / Mid Peaking / High Shelf EQ, bypassed by default for bit-exact pass-through), truncation with optional cosine tail fade-out, Peak/RMS normalizer with peak-clip safety, and 24-bit mono 44.1 kHz WAV encoder.
- `lib/models/` — `DeviceProfile` (`Sonicake SonicIR` hardware-verified profile and `M-Vave IR Box` unverified placeholder profile with `isHardwareVerified` and tone-shaping capability flags) and `IrSlot` / `SlotEntry` state + FAT32/exFAT filename sanitization and leading prefix stripping.
- `lib/services/` — Pure-Dart `UsbDriveService` (Linux/Windows/Android volume detection, Android SAF USB-OTG bridge `SafBridge`, safe `_baffle_backup/` sync, dry-run `previewSync`, `FILELIST`/`FILELIST.*` removal, byte verification), zero-dependency `DesktopPickerService` (`zenity`/`kdialog` on Linux and UTF-8 `powershell.exe -STA` `System.Windows.Forms` dialogs on Windows), zero-dependency native desktop drag-and-drop `FileDropService` (`MethodChannel('baffle/file_drop')` backed by GTK3 `"text/uri-list"` in `linux/runner/` and Win32 `WM_DROPFILES` in `windows/runner/`), bounded ring-buffer `DiagnosticLogger`, cross-platform `PlatformPaths`, and portable `RigBankService` local preset storage (backed by lightweight zero-dependency Kotlin `SafUsbBridge.kt` / `MainActivity.kt` on `MethodChannel('io.github.bassmannate.baffle/platform')`).
- `lib/ui/` — Dark-mode Material 3 SonicIR 11-slot manager, batch DSP control bar (`Add WAVs...`, `Import Folder...`, and window-wide `.wav` / folder drag-and-drop on desktop; SAF picker on Android), reorderable slot list, inline rename dialog, Pre-Sync Preview & Backup Confirmation dialog (`SyncPreviewDialog`), Rig Banks preset manager dialog, About & Tester Diagnostics dialog, drive warnings, and post-sync confirmation.

See [PROJECT_CONTEXT.md](PROJECT_CONTEXT.md) for architecture rules and [SPEC.md](SPEC.md) for detailed format and device specifications.

## SonicIR 11-Slot Manager & Safe USB Sync

1. **Select or Browse Drive**:
   - **Linux & Windows**: Pick an auto-detected USB volume, click **Browse Folder...** to open a native OS directory picker (useful for local staging folders or manually mounted drives), or enter a directory path manually, then click **Scan Drive**.
     - *Linux note*: Native file/folder pickers use `zenity` (preferred) with automatic fallback to `kdialog`. If neither is installed (`sudo apt install zenity` or `sudo apt install kdialog`), Baffle displays a clear notice and manual path entry remains available.
     - *Windows note*: Native file/folder pickers use built-in `powershell.exe` (`-NoProfile -NonInteractive -STA`, UTF-8 output) with `System.Windows.Forms.OpenFileDialog` / `FolderBrowserDialog` — no extra tools required.
   - **Android (USB-OTG via SAF)**: Tap **Select SonicIR USB Drive (SAF)** in the Android USB-OTG bar to grant persistable Storage Access Framework folder access to your OTG-connected SonicIR pedal (with **Change Drive**, **Disconnect SAF**, live connection status, and native Android `ACTION_OPEN_DOCUMENT` WAV importing).
2. **Drive Safety Checks**: OS metadata folders (`.Trash-*`, `System Volume Information`, `$RECYCLE.BIN`, `.Spotlight-V100`, `.fseventsd`, `_baffle_backup`) are ignored. Any 0-byte/invalid WAVs are flagged as `Corrupt`, and any unprefixed or out-of-range root WAVs are flagged so they don't shift dial slots `01`–`11`.
3. **Configure Batch DSP, Optional Tone Shaping & Import/Arrange Slots**: Choose **Peak** or **RMS** normalization (with peak-clip safety), adjust target level and cosine tail fade-out, and optionally expand **Tone Shaping (HPF / LPF / EQ)** to pre-bake 12 dB/oct Butterworth HPF (20–400 Hz), LPF (2–18 kHz), and 3-band EQ (Low Shelf, parametric Mid with Freq/Q, High Shelf, ±12 dB) into converted IRs before truncation and normalization (defaults to bypassed for bit-exact pass-through, with an active indicator badge and one-click **Reset / Bypass**). Import WAVs using any of:
   - **Desktop Drag-and-Drop (Linux & Windows)**: Drag and drop `.wav`/`.WAV` files or folders directly onto the Baffle window. Dropped WAVs fill consecutive open slots (or prompt to replace from Slot 01 when all 11 slots are full); dropped folders expand sorted `.wav` files using the folder import flow; non-WAV files in mixed drops are skipped with a concise notice; drops while a modal dialog is open are safely blocked until the dialog is closed.
     - *Windows note*: Standard Windows User Interface Privilege Isolation (UIPI) blocks drag-and-drop from an elevated (Administrator) File Explorer window into a non-elevated application process. Run both Explorer and Baffle at normal user privilege for drag-and-drop. *(Windows native runner C++ changes are pending automated MSVC compile verification in Milestone 4D GitHub Actions CI.)*
   - **Picker & Slot Controls**: Use **Add WAVs...** (fills empty slots or prompts if full), **Import Folder...** (scans `.wav` files in sorted order to fill empty slots or confirm replacing all), or per-slot assign/replace buttons; rename IRs inline or drag handles to reorder slots `01`–`11`.
4. **Pre-Sync Preview & Safe Sync to Pedal**:
   - Clicking **Sync to Pedal** opens a **Pre-Sync Preview & Confirmation Dialog** summarizing the target path and device profile, slots to write/rename (with target byte size and sample count), slots to remove/clear, whether `FILELIST` (or the profile's index file) will be deleted, and which existing/unprefixed root WAVs will be archived to `_baffle_backup/`. If there are no changes, Baffle shows a concise *"Nothing to sync"* notice without touching the drive.
   - Once confirmed, pending WAVs are pre-converted in memory via `lib/dsp/` to `44.1 kHz / 24-bit mono / 1024 samples` (`3,116` bytes).
   - Replaced, cleared, corrupt, or displaced root `.wav` files are archived to `_baffle_backup/<YYYYMMDD_HHMMSS>/` on the drive.
   - Reordered/renamed pedal files are moved via two-phase temp staging to prevent collisions.
   - `FILELIST` (case-insensitive) is removed from the drive root so the SonicIR rebuilds its index on reboot, and all written slot files are verified to equal `3,116` bytes.
   - Safely eject/unmount the USB drive before disconnecting or restarting the pedal.

5. **Local Rig Banks & Tester Diagnostics**:
   - Open **Rig Banks** from the top bar to save any 11-slot arrangement (with notes and self-contained copied `slot_01.wav`–`slot_11.wav` files) to your local library (`$XDG_DATA_HOME/baffle/banks` or `$HOME/.local/share/baffle/banks` on Linux, `%APPDATA%\baffle\banks` on Windows, and app files dir on Android). Reload, rename, delete, or **Load & Sync** directly through the safe backup + `FILELIST` pipeline.
   - Open **About & Diagnostics** (`i` icon in the top bar) to inspect environment details, supported hardware specs, live ring-buffer diagnostic logs (500-entry cap), copy logs to the clipboard, or export a timestamped `baffle_diagnostics_YYYYMMDD_HHMMSS.log` file.

## Building & Testing

### Prerequisites
- Flutter SDK (with Linux, Windows, and/or Android toolchains configured for your target platform).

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

**Milestone 4C Complete**: Pure-Dart DSP engine (`lib/dsp/` including `Float64` Transposed Direct Form II RBJ biquad HPF/LPF/3-band EQ in `lib/dsp/biquad_filter.dart`), cross-platform USB mass-storage & Android SAF USB-OTG scanner/sync (`lib/services/usb_drive_service.dart`, `lib/services/saf_bridge.dart`, `android/app/src/main/kotlin/io/github/bassmannate/baffle/SafUsbBridge.kt`), zero-dependency desktop native file/folder picker (`lib/services/desktop_picker_service.dart`: `zenity`/`kdialog` on Linux, PowerShell `OpenFileDialog`/`FolderBrowserDialog` on Windows), zero-dependency native desktop drag-and-drop (`lib/services/file_drop_service.dart`, Linux GTK3 `linux/runner/my_application.cc`, and Windows Win32 `WM_DROPFILES` in `windows/runner/flutter_window.*` — Windows C++ binary build pending Milestone 4D GitHub Actions CI verification), SonicIR 11-slot studio UI with collapsible **Tone Shaping (HPF / LPF / EQ)** controls, desktop import controls (`Add WAVs...`, `Import Folder...`, `Browse Folder...`, and window-wide file/folder drop), Pre-Sync Preview & Backup Confirmation dialog (`lib/ui/sync_preview_dialog.dart`), Android SAF controls, bounded ring-buffer `DiagnosticLogger`, About & Tester Diagnostics dialog (`lib/ui/about_dialog.dart`) with explicit hardware verification status badges (**M-Vave IR Box** clearly labeled *Placeholder — pending hardware verification*), and portable local **Rig Banks** preset storage (`lib/services/rig_bank_service.dart`, `lib/ui/rig_bank_dialog.dart`) with backwards-compatible optional `toneShaping` persistence are complete and verified (96 passing tests, zero external dependencies). Up next is **Milestone 4D** (GitHub Actions CI/CD, desktop/mobile packaging, and release smoke testing) and future hardware-verified M-Vave IR Box protocol support. See [STATUS.md](STATUS.md) for the full roadmap.

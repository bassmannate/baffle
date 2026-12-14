# Baffle: Impulse Response Converter & Manager

Baffle is a cross-platform Flutter desktop and mobile application for converting, normalizing, and syncing guitar and bass cabinet Impulse Response (IR) WAV files to hardware IR loader pedals.

## Supported Hardware Targets

- **Sonicake SonicIR** *(v0.1.0 active target)*: USB mass storage, 11 dial slots (`01 `–`11 `), 44.1 kHz / 24-bit / mono uncompressed PCM WAV, 1024 samples (`3,116` bytes), automatic `FILELIST` re-index cleanup.
- **M-Vave IR Box** *(Coming Soon)*: 32 slots, 44.1 kHz / 24-bit / mono / 2048 samples; MIDI / BLE transport with per-slot EQ, HPF, and LPF controls planned.

## Zero-Dependency Architecture

Baffle is built with **strictly zero external pub dependencies** — only the Flutter SDK and `flutter_test` are used. No external audio packages, FFI bindings, or native audio binaries are required.

- `lib/core/` — Single-source-of-truth application metadata (`AppInfo`: name, version, app ID, repository URL, and Android platform channel).
- `lib/dsp/` — Pure-Dart WAV parser (16-bit PCM, 24-bit PCM, 32-bit IEEE float, `WAVE_FORMAT_EXTENSIBLE`), stereo-to-mono downmixer, windowed-sinc resampler, truncation with optional cosine tail fade-out, Peak/RMS normalizer with peak-clip safety, and 24-bit mono 44.1 kHz WAV encoder.
- `lib/models/` — `DeviceProfile` (`Sonicake SonicIR`, `M-Vave IR Box`) and `IrSlot` / `SlotEntry` state + FAT32/exFAT filename sanitization and leading prefix stripping.
- `lib/services/` — Pure-Dart `UsbDriveService` (Linux/Windows/Android volume detection, zero-dependency desktop `Process.run` pickers & Android SAF USB-OTG bridge `SafBridge`, safe `_baffle_backup/` sync, `FILELIST`/`FILELIST.*` removal, byte verification), bounded ring-buffer `DiagnosticLogger`, cross-platform `PlatformPaths`, and portable `RigBankService` local preset storage (backed by lightweight zero-dependency Kotlin `SafUsbBridge.kt` / `MainActivity.kt` on `MethodChannel('io.github.bassmannate.baffle/platform')`).
- `lib/ui/` — Dark-mode Material 3 SonicIR 11-slot manager, batch DSP control bar, reorderable slot list, inline rename dialog, Rig Banks preset manager dialog, About & Tester Diagnostics dialog, drive warnings, and post-sync confirmation.

See [PROJECT_CONTEXT.md](PROJECT_CONTEXT.md) for architecture rules and [SPEC.md](SPEC.md) for detailed format and device specifications.

## SonicIR 11-Slot Manager & Safe USB Sync

1. **Select or Browse Drive**:
   - **Linux & Windows**: Pick an auto-detected USB volume, use **Browse Folder**, or enter a directory path manually, then click **Scan Drive**.
   - **Android (USB-OTG via SAF)**: Tap **Select SonicIR USB Drive (SAF)** in the Android USB-OTG bar to grant persistable Storage Access Framework folder access to your OTG-connected SonicIR pedal (with **Change Drive**, **Disconnect SAF**, live connection status, and native Android `ACTION_OPEN_DOCUMENT` WAV importing).
2. **Drive Safety Checks**: OS metadata folders (`.Trash-*`, `System Volume Information`, `$RECYCLE.BIN`, `.Spotlight-V100`, `.fseventsd`, `_baffle_backup`) are ignored. Any 0-byte/invalid WAVs are flagged as `Corrupt`, and any unprefixed or out-of-range root WAVs are flagged so they don't shift dial slots `01`–`11`.
3. **Configure Batch DSP & Arrange Slots**: Choose **Peak** or **RMS** normalization (with peak-clip safety), adjust target level and cosine tail fade-out, batch-import local WAVs, rename IRs inline, or drag handles to reorder slots `01`–`11`.
4. **Sync to Pedal**:
   - Pending WAVs are pre-converted in memory via `lib/dsp/` to `44.1 kHz / 24-bit mono / 1024 samples` (`3,116` bytes).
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

**Milestone 3 Complete (3A + 3B)**: Pure-Dart DSP engine (`lib/dsp/`), cross-platform USB mass-storage & Android SAF USB-OTG scanner/sync (`lib/services/usb_drive_service.dart`, `lib/services/saf_bridge.dart`, `android/app/src/main/kotlin/io/github/bassmannate/baffle/SafUsbBridge.kt`), SonicIR 11-slot studio UI with Android SAF controls (`lib/ui/`), bounded ring-buffer `DiagnosticLogger`, About & Tester Diagnostics dialog (`lib/ui/about_dialog.dart`), and portable local **Rig Banks** preset storage (`lib/services/rig_bank_service.dart`, `lib/ui/rig_bank_dialog.dart`) are complete and verified (54 passing tests, zero external dependencies). Up next is **Milestone 4** (CI/CD release workflows and M-Vave IR Box support). See [STATUS.md](STATUS.md) for the full roadmap.

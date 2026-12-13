# Baffle — Project Status & Milestones

## Milestone 1: Scaffolding, Specs, and Pure-Dart DSP Engine *(Complete)*
- [x] Initialize cross-platform Flutter project (`linux`, `windows`, `android`) with strictly zero external dependencies.
- [x] Create directory skeleton (`lib/dsp/`, `lib/devices/`, `lib/storage/`, `lib/ui/`, `test/dsp/`).
- [x] Author `PROJECT_CONTEXT.md`, `SPEC.md`, `STATUS.md`, and `README.md`.
- [x] Implement pure-Dart WAV parser (16-bit PCM, 24-bit PCM, 32-bit IEEE float, `WAVE_FORMAT_EXTENSIBLE`) in `lib/dsp/wav_codec.dart`.
- [x] Implement stereo-to-mono downmixing, Kaiser-windowed sinc resampling (`lib/dsp/resampler.dart`), truncation/zero-padding with conditional cosine tail fade-out, Peak/RMS normalization with peak-clip safety (`lib/dsp/ir_processor.dart`), and 24-bit mono 44.1 kHz WAV encoder.
- [x] Add comprehensive unit tests in `test/dsp/wav_dsp_test.dart` (`flutter test` and `flutter analyze` passing).

## Milestone 2: DeviceProfile, SonicIR Slot Manager UI, and Desktop USB Sync *(Complete)*
- [x] Implement `DeviceProfile` (`lib/models/device_profile.dart`) with active `Sonicake SonicIR` (11 slots, 44.1 kHz / 24-bit mono / 1024 samples = 3,116 bytes, `FILELIST` cache removal) and `M-Vave IR Box` (`comingSoon = true`, 32 slots, 2048 samples).
- [x] Implement `IrSlot` / `SlotEntry` (`lib/models/ir_slot.dart`) tracking slot status (`empty`, `onPedal`, `pendingConvert`, `renamed`, `corrupt`) and FAT32/exFAT filename sanitization + leading numeric prefix stripping.
- [x] Implement pure-Dart `UsbDriveService` (`lib/services/usb_drive_service.dart`) with Linux (`/proc/mounts` + `/media`/`/run/media`/`/mnt` scans), Windows, and Android removable USB volume detection, SonicIR pedal prioritization (`FILELIST` / `01 `..`11 ` `.wav`), zero-dependency `Process.run` native folder/WAV pickers (`zenity`/`kdialog`/PowerShell) with manual path fallback, OS metadata directory filtering (`.Trash-*`, `System Volume Information`, `$RECYCLE.BIN`, etc.), 0-byte/invalid WAV detection, `_baffle_backup/<timestamp>/` archiving, collision-safe temp staging for slot swaps, `FILELIST` deletion, and 3,116-byte post-write verification.
- [x] Build dark-mode Material 3 SonicIR 11-slot manager & batch DSP UI (`lib/ui/slot_manager_screen.dart`, `lib/ui/widgets/dsp_control_bar.dart`, `lib/ui/widgets/slot_tile.dart`, `lib/main.dart`) with automatic startup drive selection & scanning, compact Refresh Drives button, 2-second live USB hotplug mount/unmount polling, Peak/RMS normalization controls, cosine fade toggle/length slider, batch WAV import, `ReorderableListView` drag-and-drop slot ordering, inline rename dialog, drive warning banner, and post-sync safe-eject confirmation dialog.
- [x] Add unit and widget tests in `test/services/usb_drive_service_test.dart`, `test/ui/slot_manager_test.dart`, and `test/widget_test.dart`.

## Milestone 3: Android SAF USB OTG & Automated Release Builds *(Planned)*
- [ ] Implement Android Storage Access Framework (SAF) transport for USB OTG drives.
- [ ] Set up GitHub Actions CI/CD release workflows for Linux (AppImage / `.deb`), Windows, and Android (APK).

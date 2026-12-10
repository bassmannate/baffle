# Baffle — Project Status & Milestones

## Milestone 1: Scaffolding, Specs, and Pure-Dart DSP Engine *(Complete)*
- [x] Initialize cross-platform Flutter project (`linux`, `windows`, `android`) with strictly zero external dependencies.
- [x] Create directory skeleton (`lib/dsp/`, `lib/devices/`, `lib/storage/`, `lib/ui/`, `test/dsp/`).
- [x] Author `PROJECT_CONTEXT.md`, `SPEC.md`, `STATUS.md`, and `README.md`.
- [x] Implement pure-Dart WAV parser (16-bit PCM, 24-bit PCM, 32-bit IEEE float, `WAVE_FORMAT_EXTENSIBLE`) in `lib/dsp/wav_codec.dart`.
- [x] Implement stereo-to-mono downmixing, Kaiser-windowed sinc resampling (`lib/dsp/resampler.dart`), truncation/zero-padding with conditional cosine tail fade-out, Peak/RMS normalization with peak-clip safety (`lib/dsp/ir_processor.dart`), and 24-bit mono 44.1 kHz WAV encoder.
- [x] Add comprehensive unit tests in `test/dsp/wav_dsp_test.dart` (`flutter test` and `flutter analyze` passing).

## Milestone 2: DeviceProfile, SonicIR Slot Manager UI, and Desktop USB Sync *(Planned)*
- [ ] Define `DeviceProfile` and `StorageTransport` abstractions.
- [ ] Implement `SonicakeSonicIrProfile` and `UsbMassStorageTransport` (`dart:io` for Linux and Windows).
- [ ] Build SonicIR 11-slot manager UI with batch conversion, slot-number prefixing, and automated SonicIR cache/index file cleanup before safe eject.

## Milestone 3: Android SAF USB OTG & Automated Release Builds *(Planned)*
- [ ] Implement Android Storage Access Framework (SAF) transport for USB OTG drives.
- [ ] Set up GitHub Actions CI/CD release workflows for Linux (AppImage / `.deb`), Windows, and Android (APK).


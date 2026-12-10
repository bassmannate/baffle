# Baffle: Impulse Response Converter & Manager

Baffle is a cross-platform Flutter desktop and mobile application for converting, normalizing, and syncing guitar and bass cabinet Impulse Response (IR) WAV files to hardware IR loader pedals.

## Supported Hardware Targets

- **Sonicake SonicIR** *(v0.1.0 target)*: USB mass storage, 11 dial slots, 44.1 kHz / 24-bit / mono uncompressed PCM WAV, 1024 samples.
- **M-Vave IR Box** *(planned)*: MIDI / BLE transport with per-slot EQ, HPF, and LPF controls.

## Zero-Dependency Architecture

Baffle is built with **strictly zero external pub dependencies** — only the Flutter SDK and `flutter_test` are used. No external audio packages, FFI bindings, or native audio binaries are required.

- `lib/dsp/` — Pure-Dart WAV parser (16-bit PCM, 24-bit PCM, 32-bit IEEE float, `WAVE_FORMAT_EXTENSIBLE`), stereo-to-mono downmixer, windowed-sinc resampler, truncation with optional cosine tail fade-out, Peak/RMS normalizer with peak-clip safety, and 24-bit mono 44.1 kHz WAV encoder.
- `lib/devices/` — Hardware `DeviceProfile` definitions decoupled from DSP logic.
- `lib/storage/` — Cross-platform `StorageTransport` layer (`dart:io` on Linux/Windows, Android Storage Access Framework for USB OTG).
- `lib/ui/` — Flutter slot manager and batch conversion interface.

See [PROJECT_CONTEXT.md](PROJECT_CONTEXT.md) for architecture rules and [SPEC.md](SPEC.md) for detailed format and device specifications.

## Building & Testing

### Prerequisites
- Flutter SDK (with Linux, Windows, and/or Android toolchains configured for your target platform).

### Run Unit Tests
```bash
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

**Milestone 1 (Complete)**: Project scaffolding, documentation specs, pure-Dart WAV DSP conversion engine (`lib/dsp/`), and unit test suite (`test/dsp/wav_dsp_test.dart`) are complete and passing. Up next is **Milestone 2** (`DeviceProfile`, SonicIR 11-slot manager UI, and desktop USB mass-storage sync). See [STATUS.md](STATUS.md) for the full roadmap.

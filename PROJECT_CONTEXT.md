# Baffle — Project Context & Architecture Rules

## Overview

Baffle is a cross-platform Flutter application targeting **Linux**, **Windows**, and **Android** for converting, normalizing, and managing guitar/bass cabinet Impulse Response (IR) WAV files for hardware IR loader pedals.

---

## Core Architectural Rules

### 1. Strictly Zero-Dependency (`pubspec.yaml`)
- `pubspec.yaml` must depend **only** on the Flutter SDK (`flutter`) and `flutter_test`.
- Do **not** add external audio libraries, FFI bindings, or native binary packages.
- All DSP, WAV decoding/encoding, and device protocol logic is implemented in pure Dart.

### 2. Pure-Dart DSP Engine (`lib/dsp/`)
`lib/dsp/` is completely decoupled from UI, storage, and hardware device specifics. It provides:
- **WAV Parsing**: Pure-Dart RIFF/WAVE reader supporting 16-bit PCM, 24-bit PCM, 32-bit IEEE float, and `WAVE_FORMAT_EXTENSIBLE` (mono or multi-channel, any sample rate).
- **Stereo-to-Mono Downmixing**: Sums multi-channel inputs to mono with proper gain scaling to prevent clipping.
- **Windowed-Sinc Resampling**: High-quality band-limited sample-rate conversion (e.g., 48 kHz / 96 kHz → 44.1 kHz).
- **Truncation & Cosine Tail Fade-Out**: Truncates or zero-pads IRs to the target sample length (e.g., 1024 samples) with an optional raised-cosine fade-out on the tail to eliminate truncation clicks.
- **Volume Normalization**: Supports both **Peak** and **RMS** normalization modes with mandatory **peak-clip safety** (ensuring no output sample exceeds ±1.0 / full scale).
- **WAV Encoding**: Pure-Dart RIFF/WAVE writer producing 24-bit mono 44.1 kHz uncompressed PCM WAV files (and configurable for future device targets).

### 3. Hardware Abstraction Layer (`lib/devices/` & `lib/storage/`)
Keep DSP logic strictly separated from hardware profiles and I/O transports:
- **`DeviceProfile` (`lib/devices/`)**: Describes a hardware pedal's capabilities, audio format requirements (sample rate, bit depth, channels, sample length), slot count, filename conventions, and optional device-specific parameters.
  - **v0.1.0**: `SonicakeSonicIrProfile` (11 slots, 44.1 kHz / 24-bit / mono / 1024 samples, USB mass storage).
  - **Planned**: `MVaveIrBoxProfile` (future `MidiTransport` / `BleTransport` + EQ / HPF / LPF controls).
- **`StorageTransport` (`lib/storage/`)**: Abstracts reading, writing, deleting, and syncing files to a target device or volume.
  - **v0.1.0**: `UsbMassStorageTransport` for USB mass-storage pedals like the Sonicake SonicIR.
  - **Planned**: `MidiTransport` and `BleTransport` for MIDI/BLE-controlled pedals like the M-Vave IR Box.

### 4. Cross-Platform Storage Abstraction (`lib/storage/`)
- **Linux & Windows**: Direct filesystem access via `dart:io`.
- **Android**: Android Storage Access Framework (SAF) via platform channels for accessing USB OTG mass-storage drives without requiring legacy external-storage permissions.

### 5. Documentation Discipline
- **Keep `README.md` and `STATUS.md` updated at the completion of every milestone.**

---

## Directory Layout

```text
lib/
  dsp/       # Pure-Dart WAV parsing, resampling, downmixing, normalization, encoding
  devices/   # DeviceProfile definitions (SonicIR, planned M-Vave IR Box)
  storage/   # StorageTransport abstractions (dart:io desktop, Android SAF USB OTG)
  ui/        # Flutter UI widgets, screens, and slot management views
test/
  dsp/       # Unit tests for WAV I/O and DSP pipeline
```


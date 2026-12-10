# Baffle — Technical Specification

## v0.1.0 Target Hardware: Sonicake SonicIR

| Property | Specification |
| --- | --- |
| **Connection** | USB Mass Storage (appears as a removable USB drive) |
| **Dial Slots** | 11 slots (Slots 1–11) |
| **Sample Rate** | 44.1 kHz (44,100 Hz) |
| **Bit Depth** | 24-bit signed integer PCM |
| **Channels** | 1 (Mono) |
| **Format** | Uncompressed PCM WAV (`formatTag = 1`) |
| **Length** | 1024 samples (~23.22 ms at 44.1 kHz) |

---

## Supported Input Formats

Baffle's pure-Dart WAV parser must accept any valid RIFF/WAVE file with:
- **Encodings**:
  - 16-bit signed integer PCM (`WAVE_FORMAT_PCM`)
  - 24-bit signed integer PCM (`WAVE_FORMAT_PCM`)
  - 32-bit IEEE floating-point (`WAVE_FORMAT_IEEE_FLOAT`)
  - `WAVE_FORMAT_EXTENSIBLE` (resolving the sub-format GUID to PCM or IEEE float)
- **Channels**: Mono, stereo, or multi-channel (downmixed to mono).
- **Sample Rates**: Any standard or non-standard sample rate (resampled to 44.1 kHz via windowed-sinc resampling).
- **Non-audio chunks**: Gracefully skip unknown or metadata chunks (e.g., `LIST`, `INFO`, `bext`, `JUNK`, `fact`, `cue `).

---

## DSP Processing Pipeline

1. **Decode**: Parse WAV header and normalize all input samples to 64-bit floating-point (`double`) in `[-1.0, 1.0]`.
2. **Downmix**: Average multi-channel audio to mono.
3. **Resample**: Convert to target sample rate (44,100 Hz) using a windowed-sinc resampler when source rate ≠ target rate.
4. **Truncate / Pad**: Truncate to 1024 samples (or zero-pad if shorter) with an optional raised-cosine fade-out on the tail.
5. **Normalize**: Apply user-selected Peak or RMS normalization with hard peak-clip safety (clamping/scaling so peak magnitude never exceeds full scale).
6. **Encode**: Write 24-bit little-endian signed PCM mono 44.1 kHz WAV.

---

## SonicIR Sync Requirements

- **Slot-Number Filename Prefixing**: Output filenames written to the SonicIR volume are prefixed with their assigned slot number (`1`–`11`) so the pedal maps them deterministically to its 11 dial positions.
- **Batch Conversion**: Convert and stage all assigned slots in a single batch operation before syncing to the USB volume.
- **Cache/Index File Removal**: Automatically detect and delete the SonicIR cache/index file on the USB volume after writing updated IRs so the pedal rebuilds its internal index cleanly upon next boot/mount, prior to safely ejecting the drive.

---

## Future Hardware Targets (Post-v0.1.0)

- **M-Vave IR Box**:
  - `MidiTransport` / `BleTransport` over USB MIDI and Bluetooth Low Energy.
  - Per-slot EQ, High-Pass Filter (HPF), and Low-Pass Filter (LPF) controls.


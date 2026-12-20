import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/biquad_filter.dart';
import 'package:baffle/dsp/ir_processor.dart';
import 'package:baffle/dsp/resampler.dart';
import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:flutter_test/flutter_test.dart';

// Standard WAVE_FORMAT_EXTENSIBLE SubFormat GUIDs.
const List<int> _kGuidPcm = <int>[
  0x01, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x10, 0x00,
  0x80, 0x00, 0x00, 0xAA,
  0x00, 0x38, 0x9B, 0x71,
];

const List<int> _kGuidIeeeFloat = <int>[
  0x03, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x10, 0x00,
  0x80, 0x00, 0x00, 0xAA,
  0x00, 0x38, 0x9B, 0x71,
];

/// Test helper representing a raw RIFF sub-chunk.
class _RawChunk {
  const _RawChunk(this.id, this.payload);

  final String id;
  final Uint8List payload;
}

/// Builds a valid RIFF/WAVE file from an ordered list of raw sub-chunks,
/// inserting even-byte RIFF padding after odd-sized chunk payloads.
Uint8List _buildRiffWave(List<_RawChunk> chunks) {
  final builder = BytesBuilder(copy: false);
  for (final chunk in chunks) {
    assert(chunk.id.length == 4);
    builder.add(ascii.encode(chunk.id));
    final sizeBytes = Uint8List(4);
    ByteData.sublistView(sizeBytes).setUint32(0, chunk.payload.length, Endian.little);
    builder.add(sizeBytes);
    builder.add(chunk.payload);
    if (chunk.payload.length.isOdd) {
      builder.addByte(0);
    }
  }
  final body = builder.toBytes();
  final total = Uint8List(12 + body.length);
  total.setRange(0, 4, ascii.encode('RIFF'));
  ByteData.sublistView(total).setUint32(4, 4 + body.length, Endian.little);
  total.setRange(8, 12, ascii.encode('WAVE'));
  total.setRange(12, 12 + body.length, body);
  return total;
}

Uint8List _buildStandardFmt({
  required int formatTag,
  required int channels,
  required int sampleRate,
  required int bitsPerSample,
}) {
  final bytesPerSample = bitsPerSample ~/ 8;
  final blockAlign = channels * bytesPerSample;
  final byteRate = sampleRate * blockAlign;
  final payload = Uint8List(16);
  final view = ByteData.sublistView(payload);
  view.setUint16(0, formatTag, Endian.little);
  view.setUint16(2, channels, Endian.little);
  view.setUint32(4, sampleRate, Endian.little);
  view.setUint32(8, byteRate, Endian.little);
  view.setUint16(12, blockAlign, Endian.little);
  view.setUint16(14, bitsPerSample, Endian.little);
  return payload;
}

Uint8List _buildExtensibleFmt({
  required int channels,
  required int sampleRate,
  required int bitsPerSample,
  required List<int> subformatGuid,
  int channelMask = 0x00000003,
}) {
  final bytesPerSample = bitsPerSample ~/ 8;
  final blockAlign = channels * bytesPerSample;
  final byteRate = sampleRate * blockAlign;
  final payload = Uint8List(40);
  final view = ByteData.sublistView(payload);
  view.setUint16(0, 0xFFFE, Endian.little);
  view.setUint16(2, channels, Endian.little);
  view.setUint32(4, sampleRate, Endian.little);
  view.setUint32(8, byteRate, Endian.little);
  view.setUint16(12, blockAlign, Endian.little);
  view.setUint16(14, bitsPerSample, Endian.little);
  view.setUint16(16, 22, Endian.little); // cbSize
  view.setUint16(18, bitsPerSample, Endian.little); // validBitsPerSample
  view.setUint32(20, channelMask, Endian.little);
  payload.setRange(24, 40, subformatGuid);
  return payload;
}

Uint8List _encodePcm16Interleaved(List<int> samples) {
  final out = Uint8List(samples.length * 2);
  final view = ByteData.sublistView(out);
  for (int i = 0; i < samples.length; i++) {
    view.setInt16(i * 2, samples[i], Endian.little);
  }
  return out;
}

Uint8List _encodePcm24Interleaved(List<int> samples) {
  final out = Uint8List(samples.length * 3);
  for (int i = 0; i < samples.length; i++) {
    final clamped = samples[i].clamp(-8388608, 8388607);
    final raw = clamped < 0 ? clamped + 0x1000000 : clamped;
    out[i * 3] = raw & 0xFF;
    out[i * 3 + 1] = (raw >> 8) & 0xFF;
    out[i * 3 + 2] = (raw >> 16) & 0xFF;
  }
  return out;
}

Uint8List _encodeFloat32Interleaved(List<double> samples) {
  final out = Uint8List(samples.length * 4);
  final view = ByteData.sublistView(out);
  for (int i = 0; i < samples.length; i++) {
    view.setFloat32(i * 4, samples[i], Endian.little);
  }
  return out;
}

double _computeRms(Float64List samples) {
  double sumSq = 0.0;
  for (int i = 0; i < samples.length; i++) {
    sumSq += samples[i] * samples[i];
  }
  return math.sqrt(sumSq / samples.length);
}

double _computePeak(Float64List samples) {
  double peak = 0.0;
  for (int i = 0; i < samples.length; i++) {
    final a = samples[i].abs();
    if (a > peak) peak = a;
  }
  return peak;
}

void main() {
  const decoder = WavDecoder();
  const encoder = WavEncoder();
  const resampler = WindowedSincResampler();
  const processor = IrProcessor();

  group('WavDecoder', () {
    test('decodes 16-bit signed PCM mono WAV accurately', () {
      final rawSamples = <int>[0, 16384, -16384, 32767, -32768];
      final wav = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildStandardFmt(
            formatTag: 1,
            channels: 1,
            sampleRate: 44100,
            bitsPerSample: 16,
          ),
        ),
        _RawChunk('data', _encodePcm16Interleaved(rawSamples)),
      ]);

      final decoded = decoder.decode(wav);
      expect(decoded.sampleRate, 44100);
      expect(decoded.originalChannels, 1);
      expect(decoded.originalBitDepth, 16);
      expect(decoded.samples.length, 5);
      expect(decoded.samples[0], 0.0);
      expect(decoded.samples[1], closeTo(0.5, 1e-12));
      expect(decoded.samples[2], closeTo(-0.5, 1e-12));
      expect(decoded.samples[3], closeTo(32767 / 32768.0, 1e-12));
      expect(decoded.samples[4], closeTo(-1.0, 1e-12));
    });

    test('decodes 24-bit signed PCM mono WAV accurately', () {
      final rawSamples = <int>[0, 4194304, -4194304, 8388607, -8388608, -1, 1];
      final wav = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildStandardFmt(
            formatTag: 1,
            channels: 1,
            sampleRate: 48000,
            bitsPerSample: 24,
          ),
        ),
        _RawChunk('data', _encodePcm24Interleaved(rawSamples)),
      ]);

      final decoded = decoder.decode(wav);
      expect(decoded.sampleRate, 48000);
      expect(decoded.originalChannels, 1);
      expect(decoded.originalBitDepth, 24);
      expect(decoded.samples.length, rawSamples.length);
      expect(decoded.samples[0], 0.0);
      expect(decoded.samples[1], closeTo(0.5, 1e-12));
      expect(decoded.samples[2], closeTo(-0.5, 1e-12));
      expect(decoded.samples[3], closeTo(8388607 / 8388608.0, 1e-12));
      expect(decoded.samples[4], closeTo(-1.0, 1e-12));
      expect(decoded.samples[5], closeTo(-1 / 8388608.0, 1e-12));
      expect(decoded.samples[6], closeTo(1 / 8388608.0, 1e-12));
    });

    test('decodes 32-bit IEEE float mono WAV accurately', () {
      final rawSamples = <double>[0.0, 0.25, -0.75, 1.0, -1.0];
      final wav = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildStandardFmt(
            formatTag: 3,
            channels: 1,
            sampleRate: 96000,
            bitsPerSample: 32,
          ),
        ),
        _RawChunk('data', _encodeFloat32Interleaved(rawSamples)),
      ]);

      final decoded = decoder.decode(wav);
      expect(decoded.sampleRate, 96000);
      expect(decoded.originalChannels, 1);
      expect(decoded.originalBitDepth, 32);
      expect(decoded.samples.length, rawSamples.length);
      for (int i = 0; i < rawSamples.length; i++) {
        expect(decoded.samples[i], closeTo(rawSamples[i], 1e-6));
      }
    });

    test('decodes WAVE_FORMAT_EXTENSIBLE with PCM and IEEE float GUIDs', () {
      // 24-bit PCM via WAVE_FORMAT_EXTENSIBLE
      final pcmExtWav = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildExtensibleFmt(
            channels: 1,
            sampleRate: 48000,
            bitsPerSample: 24,
            subformatGuid: _kGuidPcm,
            channelMask: 0x00000004,
          ),
        ),
        _RawChunk('data', _encodePcm24Interleaved(<int>[4194304, -8388608])),
      ]);
      final pcmDecoded = decoder.decode(pcmExtWav);
      expect(pcmDecoded.sampleRate, 48000);
      expect(pcmDecoded.originalBitDepth, 24);
      expect(pcmDecoded.samples[0], closeTo(0.5, 1e-12));
      expect(pcmDecoded.samples[1], closeTo(-1.0, 1e-12));

      // 32-bit IEEE Float via WAVE_FORMAT_EXTENSIBLE
      final floatExtWav = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildExtensibleFmt(
            channels: 2,
            sampleRate: 96000,
            bitsPerSample: 32,
            subformatGuid: _kGuidIeeeFloat,
          ),
        ),
        _RawChunk(
          'data',
          _encodeFloat32Interleaved(<double>[0.8, 0.2, -0.4, 0.4]),
        ),
      ]);
      final floatDecoded = decoder.decode(floatExtWav);
      expect(floatDecoded.sampleRate, 96000);
      expect(floatDecoded.originalChannels, 2);
      expect(floatDecoded.originalBitDepth, 32);
      expect(floatDecoded.samples.length, 2);
      expect(floatDecoded.samples[0], closeTo(0.5, 1e-6));
      expect(floatDecoded.samples[1], closeTo(0.0, 1e-6));
    });

    test('downmixes stereo and multi-channel audio to mono by averaging', () {
      // Stereo 16-bit PCM: (L=0.5, R=0.25) -> 0.375; (L=-1.0, R=0.5) -> -0.25;
      // (L=-1.0, R=-1.0) -> -1.0 (no clipping).
      final stereoWav = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildStandardFmt(
            formatTag: 1,
            channels: 2,
            sampleRate: 44100,
            bitsPerSample: 16,
          ),
        ),
        _RawChunk(
          'data',
          _encodePcm16Interleaved(<int>[
            16384, 8192,
            -32768, 16384,
            -32768, -32768,
          ]),
        ),
      ]);

      final stereoDecoded = decoder.decode(stereoWav);
      expect(stereoDecoded.originalChannels, 2);
      expect(stereoDecoded.samples.length, 3);
      expect(stereoDecoded.samples[0], closeTo(0.375, 1e-12));
      expect(stereoDecoded.samples[1], closeTo(-0.25, 1e-12));
      expect(stereoDecoded.samples[2], closeTo(-1.0, 1e-12));

      // 4-channel 32-bit float: [0.8, 0.4, -0.4, 0.0] -> average = 0.2
      final quadWav = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildStandardFmt(
            formatTag: 3,
            channels: 4,
            sampleRate: 48000,
            bitsPerSample: 32,
          ),
        ),
        _RawChunk(
          'data',
          _encodeFloat32Interleaved(<double>[0.8, 0.4, -0.4, 0.0]),
        ),
      ]);

      final quadDecoded = decoder.decode(quadWav);
      expect(quadDecoded.originalChannels, 4);
      expect(quadDecoded.samples.length, 1);
      expect(quadDecoded.samples[0], closeTo(0.2, 1e-6));
    });

    test('skips unknown RIFF metadata chunks with even-byte padding', () {
      // Include odd-sized payloads in JUNK, bext, LIST, smpl, and cue chunks
      // before fmt, between fmt and data, and after data.
      final wav = _buildRiffWave(<_RawChunk>[
        _RawChunk('JUNK', Uint8List.fromList(<int>[1, 2, 3])), // odd (3 bytes)
        _RawChunk(
          'bext',
          Uint8List.fromList(List<int>.filled(27, 0x41)), // odd (27 bytes)
        ),
        _RawChunk(
          'fmt ',
          _buildStandardFmt(
            formatTag: 1,
            channels: 1,
            sampleRate: 44100,
            bitsPerSample: 24,
          ),
        ),
        _RawChunk(
          'LIST',
          Uint8List.fromList(ascii.encode('INFOINAM\x05\x00\x00\x00Test!')),
        ), // odd (17 bytes)
        _RawChunk('fact', Uint8List(4)),
        _RawChunk('data', _encodePcm24Interleaved(<int>[2097152, -4194304])),
        _RawChunk('smpl', Uint8List(15)), // odd trailing chunk
        _RawChunk('cue ', Uint8List(9)), // odd trailing chunk
      ]);

      final decoded = decoder.decode(wav);
      expect(decoded.sampleRate, 44100);
      expect(decoded.originalBitDepth, 24);
      expect(decoded.samples.length, 2);
      expect(decoded.samples[0], closeTo(0.25, 1e-12));
      expect(decoded.samples[1], closeTo(-0.5, 1e-12));
    });

    test('throws FormatException on invalid or corrupt WAV inputs', () {
      // Too short
      expect(
        () => decoder.decode(Uint8List(8)),
        throwsA(isA<FormatException>()),
      );

      // Bad RIFF magic
      expect(
        () => decoder.decode(Uint8List.fromList(ascii.encode('OggS1234WAVE'))),
        throwsA(isA<FormatException>()),
      );

      // Missing data chunk
      final noData = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildStandardFmt(
            formatTag: 1,
            channels: 1,
            sampleRate: 44100,
            bitsPerSample: 16,
          ),
        ),
      ]);
      expect(() => decoder.decode(noData), throwsA(isA<FormatException>()));

      // Unsupported format tag (ADPCM = 0x0002)
      final unsupportedTag = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildStandardFmt(
            formatTag: 2,
            channels: 1,
            sampleRate: 44100,
            bitsPerSample: 16,
          ),
        ),
        _RawChunk('data', Uint8List(4)),
      ]);
      expect(
        () => decoder.decode(unsupportedTag),
        throwsA(isA<FormatException>()),
      );

      // Unsupported WAVE_FORMAT_EXTENSIBLE GUID
      final badGuid = _buildRiffWave(<_RawChunk>[
        _RawChunk(
          'fmt ',
          _buildExtensibleFmt(
            channels: 1,
            sampleRate: 44100,
            bitsPerSample: 24,
            subformatGuid: List<int>.filled(16, 0xFF),
          ),
        ),
        _RawChunk('data', Uint8List(6)),
      ]);
      expect(() => decoder.decode(badGuid), throwsA(isA<FormatException>()));

      // Truncated data chunk (declares more bytes than exist in buffer)
      final validWav = encoder.encode(Float64List.fromList(<double>[0.1, 0.2]));
      final truncated = validWav.sublist(0, validWav.length - 2);
      expect(() => decoder.decode(truncated), throwsA(isA<FormatException>()));
    });
  });

  group('WindowedSincResampler', () {
    test('bypasses resampling when inputSampleRate == targetSampleRate', () {
      final input = Float64List.fromList(<double>[0.0, 0.25, -0.5, 0.75, -1.0]);
      final output = resampler.resample(
        input,
        inputSampleRate: 44100,
        targetSampleRate: 44100,
      );
      expect(output, orderedEquals(input));
      expect(identical(output, input), isFalse);
    });

    test('accurately resamples 1 kHz sine wave from 48 kHz to 44.1 kHz', () {
      const inputRate = 48000;
      const targetRate = 44100;
      const freq = 1000.0;
      const inputCount = 4800; // 100 ms

      final input = Float64List(inputCount);
      for (int i = 0; i < inputCount; i++) {
        input[i] = math.sin(2.0 * math.pi * freq * i / inputRate);
      }

      final output = resampler.resample(
        input,
        inputSampleRate: inputRate,
        targetSampleRate: targetRate,
      );

      expect(output.length, 4410);

      // Evaluate interior region away from filter boundary transients.
      const margin = 128;
      double maxError = 0.0;
      for (int i = margin; i < output.length - margin; i++) {
        final expected = math.sin(2.0 * math.pi * freq * i / targetRate);
        final err = (output[i] - expected).abs();
        if (err > maxError) maxError = err;
      }
      expect(maxError, lessThan(1e-3));
    });

    test('accurately resamples 1 kHz sine wave from 96 kHz to 44.1 kHz', () {
      const inputRate = 96000;
      const targetRate = 44100;
      const freq = 1000.0;
      const inputCount = 9600; // 100 ms

      final input = Float64List(inputCount);
      for (int i = 0; i < inputCount; i++) {
        input[i] = math.sin(2.0 * math.pi * freq * i / inputRate);
      }

      final output = resampler.resample(
        input,
        inputSampleRate: inputRate,
        targetSampleRate: targetRate,
      );

      expect(output.length, 4410);

      const margin = 160;
      double maxError = 0.0;
      for (int i = margin; i < output.length - margin; i++) {
        final expected = math.sin(2.0 * math.pi * freq * i / targetRate);
        final err = (output[i] - expected).abs();
        if (err > maxError) maxError = err;
      }
      expect(maxError, lessThan(1e-3));
    });

    test('attenuates frequencies above 44.1 kHz Nyquist (anti-aliasing)', () {
      const inputRate = 96000;
      const targetRate = 44100;
      // 30 kHz is well above 22.05 kHz output Nyquist and must be filtered out.
      const aliasFreq = 30000.0;
      const inputCount = 9600;

      final input = Float64List(inputCount);
      for (int i = 0; i < inputCount; i++) {
        input[i] = math.sin(2.0 * math.pi * aliasFreq * i / inputRate);
      }

      final output = resampler.resample(
        input,
        inputSampleRate: inputRate,
        targetSampleRate: targetRate,
      );

      const margin = 160;
      double maxAliased = 0.0;
      for (int i = margin; i < output.length - margin; i++) {
        final mag = output[i].abs();
        if (mag > maxAliased) maxAliased = mag;
      }
      // Expect > 60 dB stopband rejection (< 0.001 amplitude).
      expect(maxAliased, lessThan(1e-3));
    });
  });

  group('WavEncoder & 24-bit round-trip', () {
    test('writes exact 44-byte RIFF/WAVE PCM header and clamps to 24-bit', () {
      final samples = Float64List(1024);
      samples[0] = 0.0;
      samples[1] = 0.5;
      samples[2] = -0.5;
      samples[3] = 1.5; // should clamp to +8388607
      samples[4] = -1.5; // should clamp to -8388608
      samples[5] = 1.0; // should clamp to +8388607
      samples[6] = -1.0; // exact -8388608

      final bytes = encoder.encode(samples);
      expect(bytes.length, 44 + 1024 * 3);

      final view = ByteData.sublistView(bytes);
      expect(ascii.decode(bytes.sublist(0, 4)), 'RIFF');
      expect(view.getUint32(4, Endian.little), 36 + 1024 * 3);
      expect(ascii.decode(bytes.sublist(8, 12)), 'WAVE');
      expect(ascii.decode(bytes.sublist(12, 16)), 'fmt ');
      expect(view.getUint32(16, Endian.little), 16);
      expect(view.getUint16(20, Endian.little), 1); // PCM
      expect(view.getUint16(22, Endian.little), 1); // Mono
      expect(view.getUint32(24, Endian.little), 44100); // Sample rate
      expect(view.getUint32(28, Endian.little), 132300); // Byte rate
      expect(view.getUint16(32, Endian.little), 3); // Block align
      expect(view.getUint16(34, Endian.little), 24); // Bits per sample
      expect(ascii.decode(bytes.sublist(36, 40)), 'data');
      expect(view.getUint32(40, Endian.little), 1024 * 3);

      final decoded = decoder.decode(bytes);
      expect(decoded.sampleRate, 44100);
      expect(decoded.originalChannels, 1);
      expect(decoded.originalBitDepth, 24);
      expect(decoded.samples.length, 1024);
      expect(decoded.samples[0], 0.0);
      expect(decoded.samples[1], closeTo(0.5, 1e-7));
      expect(decoded.samples[2], closeTo(-0.5, 1e-7));
      expect(decoded.samples[3], closeTo(8388607 / 8388608.0, 1e-12));
      expect(decoded.samples[4], closeTo(-1.0, 1e-12));
      expect(decoded.samples[5], closeTo(8388607 / 8388608.0, 1e-12));
      expect(decoded.samples[6], closeTo(-1.0, 1e-12));
    });

    test('round-trips a full 24-bit waveform within 1 LSB', () {
      final original = Float64List(1024);
      for (int i = 0; i < original.length; i++) {
        original[i] = 0.9 * math.sin(2.0 * math.pi * 7 * i / original.length);
      }

      final wavBytes = encoder.encode(original);
      final decoded = decoder.decode(wavBytes);
      expect(decoded.samples.length, original.length);

      const oneLsb = 1.0 / 8388608.0;
      for (int i = 0; i < original.length; i++) {
        expect((decoded.samples[i] - original[i]).abs(), lessThanOrEqualTo(oneLsb));
      }
    });
  });

  group('IrProcessor', () {
    test('truncates to 1024 samples and applies cosine tail taper only when truncated', () {
      // Constant DC 0.5 signal longer than 1024 samples (2000 samples @ 44.1 kHz).
      final longSamples = Float64List(2000)..fillRange(0, 2000, 0.5);
      final longWav = encoder.encode(longSamples, sampleRate: 44100);

      final truncResult = processor.process(
        longWav,
        options: const IrProcessingOptions(
          targetLengthSamples: 1024,
          fadeOutSamples: 48,
          normalizationMode: NormalizationMode.none,
        ),
      );

      expect(truncResult.wasTruncated, isTrue);
      expect(truncResult.wasResampled, isFalse);
      expect(truncResult.processedSamples.length, 1024);

      // Untapered interior (indices 0..975) remains 0.5.
      for (int i = 0; i < 1024 - 48; i++) {
        expect(truncResult.processedSamples[i], closeTo(0.5, 1e-6));
      }

      // Final 48 samples monotonically taper down to 0.0 via raised cosine.
      double prev = truncResult.processedSamples[1024 - 49];
      for (int i = 1024 - 48; i < 1024; i++) {
        expect(truncResult.processedSamples[i], lessThan(prev));
        prev = truncResult.processedSamples[i];
      }
      expect(truncResult.processedSamples[1023], closeTo(0.0, 1e-12));

      // Verify shorter input is zero-padded and NOT faded out.
      final shortSamples = Float64List(512)..fillRange(0, 512, 0.5);
      final shortWav = encoder.encode(shortSamples, sampleRate: 44100);
      final padResult = processor.process(
        shortWav,
        options: const IrProcessingOptions(
          targetLengthSamples: 1024,
          fadeOutSamples: 48,
          normalizationMode: NormalizationMode.none,
        ),
      );

      expect(padResult.wasTruncated, isFalse);
      expect(padResult.processedSamples.length, 1024);
      for (int i = 0; i < 512; i++) {
        expect(padResult.processedSamples[i], closeTo(0.5, 1e-6));
      }
      for (int i = 512; i < 1024; i++) {
        expect(padResult.processedSamples[i], 0.0);
      }

      // Verify exact-length input (1024 samples) is NOT faded out.
      final exactSamples = Float64List(1024)..fillRange(0, 1024, 0.5);
      final exactWav = encoder.encode(exactSamples, sampleRate: 44100);
      final exactResult = processor.process(
        exactWav,
        options: const IrProcessingOptions(
          targetLengthSamples: 1024,
          fadeOutSamples: 48,
          normalizationMode: NormalizationMode.none,
        ),
      );

      expect(exactResult.wasTruncated, isFalse);
      expect(exactResult.processedSamples[1023], closeTo(0.5, 1e-6));

      // Verify configurable 2048-sample target length.
      final long3000 = Float64List(3000)..fillRange(0, 3000, 0.4);
      final res2048 = processor.process(
        encoder.encode(long3000, sampleRate: 44100),
        options: const IrProcessingOptions(
          targetLengthSamples: 2048,
          fadeOutSamples: 48,
          normalizationMode: NormalizationMode.none,
        ),
      );
      expect(res2048.wasTruncated, isTrue);
      expect(res2048.processedSamples.length, 2048);
      expect(res2048.processedSamples[2047], closeTo(0.0, 1e-12));
    });

    test('Peak normalization hits targetPeakDbFs accurately', () {
      final quietIr = Float64List(1024);
      quietIr[10] = 0.05;
      quietIr[11] = -0.025;
      final wav = encoder.encode(quietIr, sampleRate: 44100);

      final result = processor.process(
        wav,
        options: const IrProcessingOptions(
          normalizationMode: NormalizationMode.peak,
          targetPeakDbFs: -0.5,
        ),
      );

      final expectedPeak = math.pow(10.0, -0.5 / 20.0).toDouble();
      expect(_computePeak(result.processedSamples), closeTo(expectedPeak, 1e-6));
      expect(result.processedSamples[10], closeTo(expectedPeak, 1e-6));
      expect(result.processedSamples[11], closeTo(-expectedPeak * 0.5, 1e-6));

      // Decoded output WAV also matches target peak within 24-bit precision.
      final decodedOut = decoder.decode(result.wavBytes);
      expect(_computePeak(decodedOut.samples), closeTo(expectedPeak, 1e-5));
    });

    test('RMS normalization hits targetRmsDbFs when headroom permits', () {
      // Dense sine wave (crest factor = sqrt(2) ≈ 3 dB): at -18 dBFS RMS,
      // peak is ~ -15 dBFS, well below -0.5 dBFS ceiling.
      final dense = Float64List(1024);
      for (int i = 0; i < dense.length; i++) {
        dense[i] = 0.02 * math.sin(2.0 * math.pi * 8 * i / dense.length);
      }
      final wav = encoder.encode(dense, sampleRate: 44100);

      final result = processor.process(
        wav,
        options: const IrProcessingOptions(
          normalizationMode: NormalizationMode.rms,
          targetRmsDbFs: -18.0,
          targetPeakDbFs: -0.5,
        ),
      );

      final expectedRms = math.pow(10.0, -18.0 / 20.0).toDouble();
      final peakCeiling = math.pow(10.0, -0.5 / 20.0).toDouble();
      expect(result.peakLimiterEngaged, isFalse);
      expect(_computeRms(result.processedSamples), closeTo(expectedRms, 1e-5));
      expect(_computePeak(result.processedSamples), lessThan(peakCeiling));
    });

    test('RMS normalization engages peak safety limiter on spiky quiet IRs', () {
      // High crest-factor impulse (single spike in 1024 samples):
      // Even at 0 dBFS peak, RMS is 1/sqrt(1024) = -30.1 dBFS.
      // Trying to boost RMS to -18 dBFS would clip by +12 dB without limiting.
      final spikyIr = Float64List(1024);
      spikyIr[4] = 0.01;
      spikyIr[5] = -0.004;
      final wav = encoder.encode(spikyIr, sampleRate: 44100);

      final result = processor.process(
        wav,
        options: const IrProcessingOptions(
          normalizationMode: NormalizationMode.rms,
          targetRmsDbFs: -18.0,
          targetPeakDbFs: -0.5,
        ),
      );

      final peakCeiling = math.pow(10.0, -0.5 / 20.0).toDouble();
      expect(result.peakLimiterEngaged, isTrue);
      expect(_computePeak(result.processedSamples), closeTo(peakCeiling, 1e-6));
      expect(_computePeak(result.processedSamples), lessThanOrEqualTo(1.0));

      // Verify encoded 24-bit WAV output also respects ceiling with zero clipping.
      final decodedOut = decoder.decode(result.wavBytes);
      expect(_computePeak(decodedOut.samples), closeTo(peakCeiling, 1e-5));
    });

    test('end-to-end converts 96 kHz stereo 32-bit float WAV with metadata to SonicIR spec', () {
      // Create a 96 kHz stereo 32-bit float damped cabinet-like IR (4096 frames)
      // with extra RIFF metadata chunks.
      const frames = 4096;
      final interleaved = <double>[];
      for (int i = 0; i < frames; i++) {
        final env = math.exp(-i / 600.0);
        final left = 0.2 * env * math.cos(2.0 * math.pi * 800.0 * i / 96000.0);
        final right = 0.1 * env * math.cos(2.0 * math.pi * 800.0 * i / 96000.0);
        interleaved.add(left);
        interleaved.add(right);
      }

      final inputWav = _buildRiffWave(<_RawChunk>[
        _RawChunk('JUNK', Uint8List(5)),
        _RawChunk(
          'fmt ',
          _buildExtensibleFmt(
            channels: 2,
            sampleRate: 96000,
            bitsPerSample: 32,
            subformatGuid: _kGuidIeeeFloat,
          ),
        ),
        _RawChunk('data', _encodeFloat32Interleaved(interleaved)),
        _RawChunk('bext', Uint8List(11)),
      ]);

      final result = processor.process(
        inputWav,
        options: const IrProcessingOptions(
          targetSampleRate: 44100,
          targetLengthSamples: 1024,
          fadeOutSamples: 48,
          normalizationMode: NormalizationMode.peak,
          targetPeakDbFs: -0.5,
        ),
      );

      expect(result.sourceAudio.sampleRate, 96000);
      expect(result.sourceAudio.originalChannels, 2);
      expect(result.sourceAudio.originalBitDepth, 32);
      expect(result.wasResampled, isTrue);
      expect(result.wasTruncated, isTrue);
      expect(result.wavBytes.length, 44 + 1024 * 3);

      // Re-decode output and verify SonicIR target properties.
      final outAudio = decoder.decode(result.wavBytes);
      expect(outAudio.sampleRate, 44100);
      expect(outAudio.originalChannels, 1);
      expect(outAudio.originalBitDepth, 24);
      expect(outAudio.samples.length, 1024);

      final expectedPeak = math.pow(10.0, -0.5 / 20.0).toDouble();
      expect(_computePeak(outAudio.samples), closeTo(expectedPeak, 1e-5));
      expect(outAudio.samples.last, closeTo(0.0, 1e-6));
    });

    test('bypassed ToneShapingSettings produces bit-identical Milestone 1 output', () {
      const frames = 2048;
      final samples = Float64List(frames);
      for (int i = 0; i < frames; i++) {
        final env = math.exp(-i / 320.0);
        samples[i] = 0.4 * env * math.sin(2.0 * math.pi * 650.0 * i / 44100.0);
      }
      final inputWav = encoder.encode(samples, sampleRate: 44100);

      final defaultResult = processor.process(
        inputWav,
        options: const IrProcessingOptions(
          targetSampleRate: 44100,
          targetLengthSamples: 1024,
          fadeOutSamples: 48,
          normalizationMode: NormalizationMode.peak,
          targetPeakDbFs: -0.5,
        ),
      );

      final explicitBypassResult = processor.process(
        inputWav,
        options: const IrProcessingOptions(
          targetSampleRate: 44100,
          targetLengthSamples: 1024,
          fadeOutSamples: 48,
          normalizationMode: NormalizationMode.peak,
          targetPeakDbFs: -0.5,
          toneShaping: ToneShapingSettings(
            hpfEnabled: false,
            hpfHz: 250.0,
            lpfEnabled: false,
            lpfHz: 3000.0,
            lowShelfGainDb: 0.0,
            midGainDb: 0.0,
            highShelfGainDb: 0.0,
          ),
        ),
      );

      expect(defaultResult.toneShapingApplied, isFalse);
      expect(explicitBypassResult.toneShapingApplied, isFalse);
      expect(explicitBypassResult.wavBytes, orderedEquals(defaultResult.wavBytes));
      expect(
        explicitBypassResult.processedSamples,
        orderedEquals(defaultResult.processedSamples),
      );
    });

    test('active HPF/LPF/EQ shapes spectrum while staying normalized and clip-free', () {
      // Composite signal: 60 Hz rumble + 1 kHz midrange + 12 kHz fizz.
      const frames = 2048;
      final samples = Float64List(frames);
      for (int i = 0; i < frames; i++) {
        samples[i] =
            0.35 * math.sin(2.0 * math.pi * 60.0 * i / 44100.0) +
            0.25 * math.sin(2.0 * math.pi * 1000.0 * i / 44100.0) +
            0.35 * math.sin(2.0 * math.pi * 12000.0 * i / 44100.0);
      }
      final inputWav = encoder.encode(samples, sampleRate: 44100);

      final logger = DiagnosticLogger(capacity: 50);
      final loggedProcessor = IrProcessor(logger: logger);

      final bypassed = loggedProcessor.process(
        inputWav,
        options: const IrProcessingOptions(
          normalizationMode: NormalizationMode.none,
        ),
      );

      final shapedUnnormalized = loggedProcessor.process(
        inputWav,
        options: const IrProcessingOptions(
          normalizationMode: NormalizationMode.none,
          toneShaping: ToneShapingSettings(
            hpfEnabled: true,
            hpfHz: 300.0,
            lpfEnabled: true,
            lpfHz: 2500.0,
          ),
        ),
      );

      expect(shapedUnnormalized.toneShapingApplied, isTrue);
      // Removing both 60 Hz and 12 kHz significantly reduces total RMS energy.
      expect(
        _computeRms(shapedUnnormalized.processedSamples),
        lessThan(_computeRms(bypassed.processedSamples) * 0.7),
      );

      // Aggressive +12 dB boosts across all 3 EQ bands must still normalize
      // cleanly below targetPeakDbFs with zero clipping or NaN/Inf.
      final boostedNormalized = loggedProcessor.process(
        inputWav,
        sourceLabel: 'BoostCab.wav',
        options: const IrProcessingOptions(
          normalizationMode: NormalizationMode.peak,
          targetPeakDbFs: -0.5,
          toneShaping: ToneShapingSettings(
            hpfEnabled: true,
            hpfHz: 80.0,
            lpfEnabled: true,
            lpfHz: 8000.0,
            lowShelfGainDb: 12.0,
            midGainDb: 12.0,
            midHz: 1000.0,
            midQ: 1.5,
            highShelfGainDb: 12.0,
          ),
        ),
      );

      final expectedPeak = math.pow(10.0, -0.5 / 20.0).toDouble();
      expect(boostedNormalized.toneShapingApplied, isTrue);
      expect(boostedNormalized.wavBytes.length, 3116);
      expect(
        boostedNormalized.processedSamples.every((s) => s.isFinite),
        isTrue,
      );
      expect(
        _computePeak(boostedNormalized.processedSamples),
        closeTo(expectedPeak, 1e-5),
      );
      expect(
        _computePeak(boostedNormalized.processedSamples),
        lessThanOrEqualTo(1.0),
      );

      // DiagnosticLogger recorded concise tone-shaping summary for the conversion.
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.dsp &&
              e.message.contains('BoostCab.wav') &&
              e.message.contains('tone(HPF=80Hz, LPF=8000Hz'),
        ),
        isTrue,
      );
    });
  });
}


import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Decoded audio representation holding normalized mono samples in [-1.0, 1.0].
class WavAudio {
  const WavAudio({
    required this.sampleRate,
    required this.originalChannels,
    required this.originalBitDepth,
    required this.samples,
  });

  /// Sample rate in Hz (e.g. 44100, 48000, 96000).
  final int sampleRate;

  /// Number of channels in the original source WAV file before mono downmix.
  final int originalChannels;

  /// Bit depth per sample in the original source WAV file (e.g. 16, 24, 32).
  final int originalBitDepth;

  /// Normalized mono floating-point samples in [-1.0, 1.0].
  final Float64List samples;

  /// Number of mono sample frames.
  int get sampleCount => samples.length;

  /// Duration in seconds.
  double get durationSeconds =>
      sampleRate > 0 ? samples.length / sampleRate : 0.0;
}

/// Pure-Dart RIFF/WAVE decoder supporting 16-bit PCM, 24-bit PCM, 32-bit IEEE
/// float, and `WAVE_FORMAT_EXTENSIBLE` formats with automatic mono downmixing.
class WavDecoder {
  const WavDecoder();

  static const int _formatPcm = 0x0001;
  static const int _formatIeeeFloat = 0x0003;
  static const int _formatExtensible = 0xFFFE;

  // KSDATAFORMAT_SUBTYPE_PCM: 00000001-0000-0010-8000-00aa00389b71
  static const List<int> _subformatPcmGuid = <int>[
    0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA,
    0x00, 0x38, 0x9B, 0x71,
  ];

  // KSDATAFORMAT_SUBTYPE_IEEE_FLOAT: 00000003-0000-0010-8000-00aa00389b71
  static const List<int> _subformatIeeeFloatGuid = <int>[
    0x03, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA,
    0x00, 0x38, 0x9B, 0x71,
  ];

  /// Decodes raw RIFF/WAVE bytes into normalized mono [WavAudio].
  ///
  /// Throws [FormatException] if the data is malformed, truncated, or uses an
  /// unsupported encoding.
  WavAudio decode(Uint8List bytes) {
    if (bytes.length < 12) {
      throw FormatException(
        'Invalid WAV file: expected at least 12 bytes, got ${bytes.length}.',
      );
    }

    final view = ByteData.sublistView(bytes);
    final riffTag = _readChunkId(bytes, 0);
    if (riffTag != 'RIFF') {
      throw FormatException(
        'Invalid WAV header: expected "RIFF" chunk ID, found "$riffTag".',
      );
    }

    final riffSize = view.getUint32(4, Endian.little);
    if (riffSize < 4) {
      throw FormatException(
        'Invalid RIFF chunk size: $riffSize (must be at least 4).',
      );
    }

    final waveTag = _readChunkId(bytes, 8);
    if (waveTag != 'WAVE') {
      throw FormatException(
        'Invalid WAV header: expected "WAVE" format ID, found "$waveTag".',
      );
    }

    // Walk RIFF sub-chunks while honoring declared RIFF boundary when smaller
    // than the buffer, and catching chunks that overrun the available bytes.
    final declaredRiffEnd = 8 + riffSize;
    final walkLimit = math.min(bytes.length, declaredRiffEnd);

    _WavFormat? format;
    int? dataStart;
    int? dataSize;

    int offset = 12;
    while (offset + 8 <= walkLimit) {
      final chunkId = _readChunkId(bytes, offset);
      final chunkSize = view.getUint32(offset + 4, Endian.little);
      final chunkDataStart = offset + 8;
      final chunkDataEnd = chunkDataStart + chunkSize;

      if (chunkDataEnd > bytes.length) {
        throw FormatException(
          'Corrupt WAV file: chunk "$chunkId" at offset $offset declares '
          '$chunkSize bytes, exceeding file length (${bytes.length}).',
        );
      }

      if (chunkId == 'fmt ') {
        format = _parseFmtChunk(bytes, view, chunkDataStart, chunkSize);
      } else if (chunkId == 'data') {
        dataStart = chunkDataStart;
        dataSize = chunkSize;
      }

      // RIFF chunks are word-aligned (2-byte boundary).
      offset = chunkDataEnd + (chunkSize.isOdd ? 1 : 0);
    }

    if (format == null) {
      throw const FormatException('Invalid WAV file: missing "fmt " chunk.');
    }
    if (dataStart == null || dataSize == null) {
      throw const FormatException('Invalid WAV file: missing "data" chunk.');
    }

    if (dataSize % format.blockAlign != 0) {
      throw FormatException(
        'Corrupt WAV data chunk: size ($dataSize bytes) is not a multiple of '
        'blockAlign (${format.blockAlign} bytes).',
      );
    }

    final frameCount = dataSize ~/ format.blockAlign;
    final monoSamples = Float64List(frameCount);
    final channels = format.channels;
    final bytesPerSample = format.bitsPerSample ~/ 8;
    final invChannels = 1.0 / channels;

    for (int frame = 0; frame < frameCount; frame++) {
      final frameOffset = dataStart + frame * format.blockAlign;
      double sum = 0.0;
      for (int ch = 0; ch < channels; ch++) {
        final sampleOffset = frameOffset + ch * bytesPerSample;
        sum += _readSample(bytes, view, sampleOffset, format);
      }
      monoSamples[frame] = channels == 1 ? sum : sum * invChannels;
    }

    return WavAudio(
      sampleRate: format.sampleRate,
      originalChannels: format.channels,
      originalBitDepth: format.bitsPerSample,
      samples: monoSamples,
    );
  }

  _WavFormat _parseFmtChunk(
    Uint8List bytes,
    ByteData view,
    int start,
    int size,
  ) {
    if (size < 16) {
      throw FormatException(
        'Invalid "fmt " chunk: expected at least 16 bytes, got $size.',
      );
    }

    final rawFormatTag = view.getUint16(start, Endian.little);
    final channels = view.getUint16(start + 2, Endian.little);
    final sampleRate = view.getUint32(start + 4, Endian.little);
    final blockAlign = view.getUint16(start + 12, Endian.little);
    final bitsPerSample = view.getUint16(start + 14, Endian.little);

    if (channels < 1) {
      throw FormatException('Invalid channel count: $channels.');
    }
    if (sampleRate < 1) {
      throw FormatException('Invalid sample rate: $sampleRate.');
    }
    if (bitsPerSample == 0 || bitsPerSample % 8 != 0) {
      throw FormatException('Invalid bitsPerSample: $bitsPerSample.');
    }

    final expectedBlockAlign = channels * (bitsPerSample ~/ 8);
    if (blockAlign < expectedBlockAlign) {
      throw FormatException(
        'Invalid blockAlign: $blockAlign (expected at least '
        '$expectedBlockAlign for $channels ch @ $bitsPerSample-bit).',
      );
    }

    int effectiveFormatTag = rawFormatTag;
    if (rawFormatTag == _formatExtensible) {
      if (size < 40) {
        throw FormatException(
          'Invalid WAVE_FORMAT_EXTENSIBLE "fmt " chunk: expected at least '
          '40 bytes, got $size.',
        );
      }
      final cbSize = view.getUint16(start + 16, Endian.little);
      if (cbSize < 22) {
        throw FormatException(
          'Invalid WAVE_FORMAT_EXTENSIBLE extension size: $cbSize '
          '(expected at least 22).',
        );
      }
      final validBits = view.getUint16(start + 18, Endian.little);
      if (validBits > bitsPerSample) {
        throw FormatException(
          'Invalid WAVE_FORMAT_EXTENSIBLE validBitsPerSample ($validBits) '
          'exceeds container bitsPerSample ($bitsPerSample).',
        );
      }

      final guidStart = start + 24;
      if (_matchesGuid(bytes, guidStart, _subformatPcmGuid)) {
        effectiveFormatTag = _formatPcm;
      } else if (_matchesGuid(bytes, guidStart, _subformatIeeeFloatGuid)) {
        effectiveFormatTag = _formatIeeeFloat;
      } else {
        throw const FormatException(
          'Unsupported WAVE_FORMAT_EXTENSIBLE subformat GUID.',
        );
      }
    }

    final _SampleEncoding encoding;
    if (effectiveFormatTag == _formatPcm) {
      if (bitsPerSample == 16) {
        encoding = _SampleEncoding.pcm16;
      } else if (bitsPerSample == 24) {
        encoding = _SampleEncoding.pcm24;
      } else {
        throw FormatException(
          'Unsupported PCM bit depth: $bitsPerSample-bit '
          '(supported: 16-bit and 24-bit signed PCM).',
        );
      }
    } else if (effectiveFormatTag == _formatIeeeFloat) {
      if (bitsPerSample == 32) {
        encoding = _SampleEncoding.ieeeFloat32;
      } else {
        throw FormatException(
          'Unsupported IEEE float bit depth: $bitsPerSample-bit '
          '(supported: 32-bit IEEE float).',
        );
      }
    } else {
      throw FormatException(
        'Unsupported WAV audio format tag: '
        '0x${rawFormatTag.toRadixString(16).padLeft(4, '0')}.',
      );
    }

    return _WavFormat(
      encoding: encoding,
      channels: channels,
      sampleRate: sampleRate,
      blockAlign: blockAlign,
      bitsPerSample: bitsPerSample,
    );
  }

  double _readSample(
    Uint8List bytes,
    ByteData view,
    int offset,
    _WavFormat format,
  ) {
    switch (format.encoding) {
      case _SampleEncoding.pcm16:
        return view.getInt16(offset, Endian.little) / 32768.0;
      case _SampleEncoding.pcm24:
        return Pcm24Codec.decodeNormalizedAt(bytes, offset);
      case _SampleEncoding.ieeeFloat32:
        final value = view.getFloat32(offset, Endian.little);
        if (!value.isFinite) {
          throw FormatException(
            'Corrupt WAV float sample at byte offset $offset: $value.',
          );
        }
        return value;
    }
  }

  String _readChunkId(Uint8List bytes, int offset) {
    return latin1.decode(bytes.sublist(offset, offset + 4));
  }

  bool _matchesGuid(Uint8List bytes, int offset, List<int> expected) {
    for (int i = 0; i < 16; i++) {
      if (bytes[offset + i] != expected[i]) {
        return false;
      }
    }
    return true;
  }
}

/// Pure-Dart RIFF/WAVE PCM encoder producing 24-bit signed little-endian mono
/// WAV files (defaulting to 44,100 Hz).
class WavEncoder {
  const WavEncoder();

  static const int _headerSize = 44;
  static const int _formatPcm = 1;
  static const int _channels = 1;
  static const int _bitsPerSample = 24;
  static const int _bytesPerSample = Pcm24Codec.bytesPerSample;
  static const int _blockAlign = _channels * _bytesPerSample; // 3

  /// Encodes normalized mono [samples] into a 24-bit signed little-endian mono
  /// RIFF/WAVE PCM byte buffer.
  ///
  /// At the default [sampleRate] of 44,100 Hz, writes a standard 44-byte header
  /// with `blockAlign = 3` and `byteRate = 132300`. Samples are clamped to
  /// `[-8388608, 8388607]`.
  Uint8List encode(
    Float64List samples, {
    int sampleRate = 44100,
  }) {
    if (sampleRate < 1) {
      throw ArgumentError.value(
        sampleRate,
        'sampleRate',
        'Sample rate must be positive.',
      );
    }

    final dataSize = samples.length * _bytesPerSample;
    final padByte = dataSize.isOdd ? 1 : 0;
    final totalSize = _headerSize + dataSize + padByte;
    final riffChunkSize = 36 + dataSize + padByte;
    final byteRate = sampleRate * _blockAlign;

    final out = Uint8List(totalSize);
    final view = ByteData.sublistView(out);

    // RIFF header
    _writeAscii(out, 0, 'RIFF');
    view.setUint32(4, riffChunkSize, Endian.little);
    _writeAscii(out, 8, 'WAVE');

    // fmt sub-chunk (16-byte PCM)
    _writeAscii(out, 12, 'fmt ');
    view.setUint32(16, 16, Endian.little);
    view.setUint16(20, _formatPcm, Endian.little);
    view.setUint16(22, _channels, Endian.little);
    view.setUint32(24, sampleRate, Endian.little);
    view.setUint32(28, byteRate, Endian.little);
    view.setUint16(32, _blockAlign, Endian.little);
    view.setUint16(34, _bitsPerSample, Endian.little);

    // data sub-chunk
    _writeAscii(out, 36, 'data');
    view.setUint32(40, dataSize, Endian.little);

    int offset = _headerSize;
    for (int i = 0; i < samples.length; i++) {
      Pcm24Codec.encodeNormalizedSampleAt(out, offset, samples[i]);
      offset += _bytesPerSample;
    }

    return out;
  }

  void _writeAscii(Uint8List buffer, int offset, String value) {
    final encoded = ascii.encode(value);
    buffer.setRange(offset, offset + encoded.length, encoded);
  }
}

/// Shared pure-Dart signed 24-bit little-endian PCM codec reused by both the
/// WAV encoder/decoder and hardware preset IR codecs (e.g., M-Vave IR Box).
abstract final class Pcm24Codec {
  /// Number of bytes per signed 24-bit sample.
  static const int bytesPerSample = 3;

  /// Minimum signed 24-bit sample value (`-2^23`).
  static const int minInt24 = -8388608;

  /// Maximum signed 24-bit sample value (`2^23 - 1`).
  static const int maxInt24 = 8388607;

  /// Full-scale divisor (`2^23`).
  static const double fullScale = 8388608.0;

  /// Decodes one signed 24-bit little-endian sample at [offset].
  static int decodeInt24At(Uint8List bytes, int offset) {
    int raw =
        bytes[offset] | (bytes[offset + 1] << 8) | (bytes[offset + 2] << 16);
    if ((raw & 0x800000) != 0) {
      raw -= 0x1000000;
    }
    return raw;
  }

  /// Decodes one signed 24-bit little-endian sample at [offset] into a
  /// normalized double in `[-1.0, 1.0)`.
  static double decodeNormalizedAt(Uint8List bytes, int offset) {
    return decodeInt24At(bytes, offset) / fullScale;
  }

  /// Quantizes a normalized floating-point sample in `[-1.0, 1.0]` to signed
  /// 24-bit PCM range `[-8388608, 8388607]`.
  static int quantizeNormalizedSample(double sample) {
    if (sample.isNaN) {
      return 0;
    }
    if (sample >= 1.0) {
      return maxInt24;
    }
    if (sample <= -1.0) {
      return minInt24;
    }
    final scaled = (sample * fullScale).round();
    return scaled.clamp(minInt24, maxInt24);
  }

  /// Writes one signed 24-bit little-endian integer [value] at [offset].
  static void encodeInt24At(Uint8List out, int offset, int value) {
    if (value < minInt24 || value > maxInt24) {
      throw RangeError.range(value, minInt24, maxInt24, 'value');
    }
    final raw = value < 0 ? value + 0x1000000 : value;
    out[offset] = raw & 0xFF;
    out[offset + 1] = (raw >> 8) & 0xFF;
    out[offset + 2] = (raw >> 16) & 0xFF;
  }

  /// Quantizes and writes one normalized double [sample] at [offset].
  static void encodeNormalizedSampleAt(
    Uint8List out,
    int offset,
    double sample,
  ) {
    encodeInt24At(out, offset, quantizeNormalizedSample(sample));
  }

  /// Decodes a byte buffer (length must be a multiple of 3) into signed 24-bit
  /// integer samples.
  static Int32List decodeInt24(Uint8List bytes) {
    if (bytes.length % bytesPerSample != 0) {
      throw ArgumentError.value(
        bytes.length,
        'bytes.length',
        '24-bit PCM byte length must be a multiple of $bytesPerSample.',
      );
    }
    final sampleCount = bytes.length ~/ bytesPerSample;
    final out = Int32List(sampleCount);
    for (int i = 0; i < sampleCount; i++) {
      out[i] = decodeInt24At(bytes, i * bytesPerSample);
    }
    return out;
  }

  /// Decodes a byte buffer (length must be a multiple of 3) into normalized
  /// mono floating-point samples in `[-1.0, 1.0)`.
  static Float64List decodeNormalized(Uint8List bytes) {
    if (bytes.length % bytesPerSample != 0) {
      throw ArgumentError.value(
        bytes.length,
        'bytes.length',
        '24-bit PCM byte length must be a multiple of $bytesPerSample.',
      );
    }
    final sampleCount = bytes.length ~/ bytesPerSample;
    final out = Float64List(sampleCount);
    for (int i = 0; i < sampleCount; i++) {
      out[i] = decodeNormalizedAt(bytes, i * bytesPerSample);
    }
    return out;
  }

  /// Encodes signed 24-bit integer [samples] into little-endian 3-byte words.
  static Uint8List encodeInt24(List<int> samples) {
    final out = Uint8List(samples.length * bytesPerSample);
    for (int i = 0; i < samples.length; i++) {
      encodeInt24At(out, i * bytesPerSample, samples[i]);
    }
    return out;
  }

  /// Encodes normalized mono [samples] into signed 24-bit little-endian bytes.
  static Uint8List encodeNormalized(List<double> samples) {
    final out = Uint8List(samples.length * bytesPerSample);
    for (int i = 0; i < samples.length; i++) {
      encodeNormalizedSampleAt(out, i * bytesPerSample, samples[i]);
    }
    return out;
  }
}

enum _SampleEncoding {
  pcm16,
  pcm24,
  ieeeFloat32,
}

class _WavFormat {
  const _WavFormat({
    required this.encoding,
    required this.channels,
    required this.sampleRate,
    required this.blockAlign,
    required this.bitsPerSample,
  });

  final _SampleEncoding encoding;
  final int channels;
  final int sampleRate;
  final int blockAlign;
  final int bitsPerSample;
}


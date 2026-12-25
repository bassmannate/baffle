import 'dart:math' as math;
import 'dart:typed_data';

import '../services/diagnostic_logger.dart';
import 'biquad_filter.dart';
import 'resampler.dart';
import 'wav_codec.dart';

/// Volume normalization strategy applied to a processed Impulse Response.
enum NormalizationMode {
  /// Do not apply volume normalization.
  none,

  /// Scale gain so the absolute sample peak matches `targetPeakDbFs`.
  peak,

  /// Scale gain so the signal RMS matches `targetRmsDbFs`, capped by a peak
  /// safety limiter at `targetPeakDbFs` to prevent clipping.
  rms,
}

/// Configuration for the pure-Dart IR DSP conversion pipeline.
class IrProcessingOptions {
  const IrProcessingOptions({
    this.targetSampleRate = 44100,
    this.targetLengthSamples = 1024,
    this.fadeOutSamples = 48,
    this.normalizationMode = NormalizationMode.peak,
    this.targetPeakDbFs = -0.5,
    this.targetRmsDbFs = -18.0,
    this.toneShaping = ToneShapingSettings.bypassed,
  });

  /// Target output sample rate in Hz (default 44,100 Hz for SonicIR).
  final int targetSampleRate;

  /// Target output IR length in samples (default 1024, configurable to 2048).
  final int targetLengthSamples;

  /// Number of trailing samples for the raised-cosine fade-out taper applied
  /// when the resampled IR is truncated.
  final int fadeOutSamples;

  /// Volume normalization mode (`none`, `peak`, or `rms`).
  final NormalizationMode normalizationMode;

  /// Target peak level in dBFS (also used as the hard peak safety ceiling when
  /// [normalizationMode] is [NormalizationMode.rms]).
  final double targetPeakDbFs;

  /// Target RMS level in dBFS when [normalizationMode] is
  /// [NormalizationMode.rms].
  final double targetRmsDbFs;

  /// Optional pre-baked companion tone-shaping stage (HPF / LPF / 3-band EQ).
  /// Defaults to [ToneShapingSettings.bypassed] for bit-exact pass-through.
  final ToneShapingSettings toneShaping;

  IrProcessingOptions copyWith({
    int? targetSampleRate,
    int? targetLengthSamples,
    int? fadeOutSamples,
    NormalizationMode? normalizationMode,
    double? targetPeakDbFs,
    double? targetRmsDbFs,
    ToneShapingSettings? toneShaping,
  }) {
    return IrProcessingOptions(
      targetSampleRate: targetSampleRate ?? this.targetSampleRate,
      targetLengthSamples: targetLengthSamples ?? this.targetLengthSamples,
      fadeOutSamples: fadeOutSamples ?? this.fadeOutSamples,
      normalizationMode: normalizationMode ?? this.normalizationMode,
      targetPeakDbFs: targetPeakDbFs ?? this.targetPeakDbFs,
      targetRmsDbFs: targetRmsDbFs ?? this.targetRmsDbFs,
      toneShaping: toneShaping ?? this.toneShaping,
    );
  }
}

/// Detailed output of [IrProcessor.process], including both encoded WAV bytes
/// and DSP inspection metadata.
class IrProcessingResult {
  const IrProcessingResult({
    required this.wavBytes,
    required this.processedSamples,
    required this.sourceAudio,
    required this.wasResampled,
    required this.wasTruncated,
    required this.peakLimiterEngaged,
    required this.appliedGainLinear,
    this.toneShapingApplied = false,
  });

  /// Final 24-bit signed little-endian mono WAV file bytes.
  final Uint8List wavBytes;

  /// Final processed mono samples in [-1.0, 1.0] prior to 24-bit quantization.
  final Float64List processedSamples;

  /// Decoded mono source audio and original WAV metadata.
  final WavAudio sourceAudio;

  /// True when sample-rate conversion was executed.
  final bool wasResampled;

  /// True when the resampled signal exceeded `targetLengthSamples` and was
  /// truncated (triggering the cosine tail fade-out when `fadeOutSamples > 0`).
  final bool wasTruncated;

  /// True when RMS normalization gain was capped by the `targetPeakDbFs` safety
  /// limiter to prevent clipping.
  final bool peakLimiterEngaged;

  /// Linear gain multiplier applied during the normalization stage.
  final double appliedGainLinear;

  /// True when non-bypassed [ToneShapingSettings] were applied before
  /// truncation and normalization.
  final bool toneShapingApplied;
}

/// End-to-end Impulse Response DSP processor:
///
/// decode -> mono downmix -> resample -> optional ToneShapingSettings
/// (HPF / LPF / 3-band EQ) -> truncate/zero-pad -> conditional cosine fade-out
/// -> normalize (with RMS peak-clip safety) -> encode 24-bit mono WAV.
class IrProcessor {
  const IrProcessor({
    this.decoder = const WavDecoder(),
    this.resampler = const WindowedSincResampler(),
    this.encoder = const WavEncoder(),
    this.logger,
  });

  final WavDecoder decoder;
  final WindowedSincResampler resampler;
  final WavEncoder encoder;
  final DiagnosticLogger? logger;

  /// Processes raw input WAV bytes and returns the encoded 24-bit mono WAV
  /// bytes directly.
  Uint8List processWavBytes(
    Uint8List inputWavBytes, {
    IrProcessingOptions options = const IrProcessingOptions(),
    String? sourceLabel,
  }) {
    return process(
      inputWavBytes,
      options: options,
      sourceLabel: sourceLabel,
    ).wavBytes;
  }

  /// Processes raw input WAV bytes through the full IR DSP pipeline and returns
  /// an [IrProcessingResult] with encoded WAV bytes and processing metadata.
  IrProcessingResult process(
    Uint8List inputWavBytes, {
    IrProcessingOptions options = const IrProcessingOptions(),
    String? sourceLabel,
  }) {
    final activeLogger = logger ?? DiagnosticLogger.instance;
    final labelPrefix =
        (sourceLabel != null && sourceLabel.isNotEmpty) ? '$sourceLabel: ' : '';

    try {
      _validateOptions(options);

      // 1 & 2. Decode WAV and downmix to mono.
      final source = decoder.decode(inputWavBytes);

      // 3. Resample (bypassed when inputSampleRate == targetSampleRate).
      final bool wasResampled = source.sampleRate != options.targetSampleRate;
      final Float64List resampled = resampler.resample(
        source.samples,
        inputSampleRate: source.sampleRate,
        targetSampleRate: options.targetSampleRate,
      );

      // 4–7. Apply optional tone-shaping, truncate/pad, conditional fade-out,
      //      and volume normalization.
      final bool toneShapingApplied = !options.toneShaping.isBypassed;
      final bool wasTruncated = resampled.length > options.targetLengthSamples;
      final bool fadeApplied = wasTruncated && options.fadeOutSamples > 0;
      final _PostResampleOutcome postResample = _processResampled(
        resampled,
        options,
      );
      final Float64List sized = postResample.samples;
      final normResult = postResample.normalization;

      // 8. Encode to 24-bit mono WAV.
      final Uint8List wavBytes = encoder.encode(
        sized,
        sampleRate: options.targetSampleRate,
      );

      final gainDb = normResult.appliedGainLinear > 0
          ? 20.0 * (math.log(normResult.appliedGainLinear) / math.ln10)
          : double.negativeInfinity;
      final gainText = gainDb.isFinite
          ? '${gainDb >= 0 ? '+' : ''}${gainDb.toStringAsFixed(2)} dB'
          : '-inf dB';
      final normDesc = switch (options.normalizationMode) {
        NormalizationMode.none => 'norm=off',
        NormalizationMode.peak =>
          'norm=peak(${options.targetPeakDbFs.toStringAsFixed(1)} dBFS, gain $gainText)',
        NormalizationMode.rms =>
          'norm=rms(${options.targetRmsDbFs.toStringAsFixed(1)} dBFS, '
              'ceiling ${options.targetPeakDbFs.toStringAsFixed(1)} dBFS, '
              'gain $gainText${normResult.peakLimiterEngaged ? ', peak-limited' : ''})',
      };
      final toneDesc = toneShapingApplied
          ? ', tone(${options.toneShaping.describeActiveSummary()})'
          : '';

      activeLogger.info(
        LogCategory.dsp,
        '${labelPrefix}Converted '
        '${source.sampleRate} Hz/${source.originalBitDepth}-bit/${source.originalChannels}ch '
        '(${source.sampleCount} smp) -> '
        '${options.targetSampleRate} Hz/24-bit/1ch '
        '(${options.targetLengthSamples} smp, ${wavBytes.length} B) '
        '[${wasResampled ? 'resampled' : 'native-rate'}, '
        '${wasTruncated ? 'truncated${fadeApplied ? '+fade(${options.fadeOutSamples})' : ''}' : 'padded/exact'}, '
        '$normDesc$toneDesc]',
      );

      return IrProcessingResult(
        wavBytes: wavBytes,
        processedSamples: sized,
        sourceAudio: source,
        wasResampled: wasResampled,
        wasTruncated: wasTruncated,
        peakLimiterEngaged: normResult.peakLimiterEngaged,
        appliedGainLinear: normResult.appliedGainLinear,
        toneShapingApplied: toneShapingApplied,
      );
    } catch (e) {
      activeLogger.error(
        LogCategory.dsp,
        '${labelPrefix}DSP conversion failed: $e',
      );
      rethrow;
    }
  }

  /// Applies the post-resample pipeline stages (optional tone shaping,
  /// truncation/zero-padding, conditional cosine tail fade-out, and
  /// normalization) to already-resampled mono samples without WAV encoding or
  /// diagnostic log output. Useful for real-time UI waveform previews.
  Float64List shapeAndNormalizeSamples(
    Float64List resampledSamples, {
    IrProcessingOptions options = const IrProcessingOptions(),
  }) {
    _validateOptions(options);
    return _processResampled(resampledSamples, options).samples;
  }

  static _PostResampleOutcome _processResampled(
    Float64List resampled,
    IrProcessingOptions options,
  ) {
    final bool toneShapingApplied = !options.toneShaping.isBypassed;
    final Float64List shaped;
    if (toneShapingApplied) {
      final filtered = applyToneShaping(
        resampled,
        options.targetSampleRate.toDouble(),
        options.toneShaping,
      );
      shaped =
          filtered is Float64List ? filtered : Float64List.fromList(filtered);
    } else {
      shaped = resampled;
    }

    final bool wasTruncated = shaped.length > options.targetLengthSamples;
    final Float64List sized = _truncateOrPad(
      shaped,
      options.targetLengthSamples,
    );

    if (wasTruncated && options.fadeOutSamples > 0) {
      _applyCosineFadeOut(sized, options.fadeOutSamples);
    }

    final normResult = _normalize(sized, options);
    return _PostResampleOutcome(
      samples: sized,
      normalization: normResult,
    );
  }

  static void _validateOptions(IrProcessingOptions options) {
    if (options.targetSampleRate < 1) {
      throw ArgumentError.value(
        options.targetSampleRate,
        'options.targetSampleRate',
        'Target sample rate must be positive.',
      );
    }
    if (options.targetLengthSamples < 1) {
      throw ArgumentError.value(
        options.targetLengthSamples,
        'options.targetLengthSamples',
        'Target length must be positive.',
      );
    }
    if (options.fadeOutSamples < 0) {
      throw ArgumentError.value(
        options.fadeOutSamples,
        'options.fadeOutSamples',
        'Fade-out sample count cannot be negative.',
      );
    }
    if (options.targetPeakDbFs > 0.0 || !options.targetPeakDbFs.isFinite) {
      throw ArgumentError.value(
        options.targetPeakDbFs,
        'options.targetPeakDbFs',
        'Target peak dBFS must be finite and <= 0.0.',
      );
    }
    if (options.targetRmsDbFs > 0.0 || !options.targetRmsDbFs.isFinite) {
      throw ArgumentError.value(
        options.targetRmsDbFs,
        'options.targetRmsDbFs',
        'Target RMS dBFS must be finite and <= 0.0.',
      );
    }
    options.toneShaping.validate();
  }

  static Float64List _truncateOrPad(Float64List samples, int targetLength) {
    final result = Float64List(targetLength);
    final copyLength = math.min(samples.length, targetLength);
    result.setRange(0, copyLength, samples);
    return result;
  }

  static void _applyCosineFadeOut(Float64List samples, int fadeOutSamples) {
    final fadeLen = math.min(fadeOutSamples, samples.length);
    if (fadeLen <= 0) {
      return;
    }
    final start = samples.length - fadeLen;
    for (int i = 0; i < fadeLen; i++) {
      final double t = (i + 1) / fadeLen;
      final double taper = 0.5 * (1.0 + math.cos(math.pi * t));
      samples[start + i] *= taper;
    }
  }

  static _NormalizationOutcome _normalize(
    Float64List samples,
    IrProcessingOptions options,
  ) {
    if (options.normalizationMode == NormalizationMode.none ||
        samples.isEmpty) {
      return const _NormalizationOutcome(
        appliedGainLinear: 1.0,
        peakLimiterEngaged: false,
      );
    }

    double peak = 0.0;
    double sumSq = 0.0;
    for (int i = 0; i < samples.length; i++) {
      final s = samples[i];
      final absVal = s.abs();
      if (absVal > peak) {
        peak = absVal;
      }
      sumSq += s * s;
    }

    if (peak == 0.0) {
      return const _NormalizationOutcome(
        appliedGainLinear: 1.0,
        peakLimiterEngaged: false,
      );
    }

    final double targetPeakLinear = _dbToLinear(options.targetPeakDbFs);
    double gain = 1.0;
    bool peakLimiterEngaged = false;

    switch (options.normalizationMode) {
      case NormalizationMode.none:
        gain = 1.0;
      case NormalizationMode.peak:
        gain = targetPeakLinear / peak;
      case NormalizationMode.rms:
        final double rms = math.sqrt(sumSq / samples.length);
        final double targetRmsLinear = _dbToLinear(options.targetRmsDbFs);
        final double desiredGain = targetRmsLinear / rms;
        final double maxSafeGain = targetPeakLinear / peak;
        if (desiredGain > maxSafeGain) {
          gain = maxSafeGain;
          peakLimiterEngaged = true;
        } else {
          gain = desiredGain;
        }
    }

    for (int i = 0; i < samples.length; i++) {
      final scaled = samples[i] * gain;
      samples[i] = scaled.clamp(-1.0, 1.0);
    }

    return _NormalizationOutcome(
      appliedGainLinear: gain,
      peakLimiterEngaged: peakLimiterEngaged,
    );
  }

  static double _dbToLinear(double db) {
    return math.pow(10.0, db / 20.0).toDouble();
  }
}

class _NormalizationOutcome {
  const _NormalizationOutcome({
    required this.appliedGainLinear,
    required this.peakLimiterEngaged,
  });

  final double appliedGainLinear;
  final bool peakLimiterEngaged;
}

class _PostResampleOutcome {
  const _PostResampleOutcome({
    required this.samples,
    required this.normalization,
  });

  final Float64List samples;
  final _NormalizationOutcome normalization;
}


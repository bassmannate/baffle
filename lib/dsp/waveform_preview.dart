import 'dart:math' as math;

/// Min/max amplitude peak envelope for a single horizontal rendering bucket.
class WaveformBucket {
  const WaveformBucket({
    required this.min,
    required this.max,
  });

  /// Minimum sample value within this bucket (typically in `[-1.0, 1.0]`).
  final double min;

  /// Maximum sample value within this bucket (typically in `[-1.0, 1.0]`).
  final double max;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WaveformBucket && other.min == min && other.max == max;

  @override
  int get hashCode => Object.hash(min, max);

  @override
  String toString() =>
      'WaveformBucket(min: ${min.toStringAsFixed(4)}, '
      'max: ${max.toStringAsFixed(4)})';
}

/// Summary audio metrics computed from normalized mono PCM samples.
class WaveformStats {
  const WaveformStats({
    required this.sampleCount,
    required this.sampleRate,
    required this.durationMs,
    required this.peakLinear,
    required this.peakDbFs,
  });

  /// Empty stats for silent / unloaded waveforms.
  static const WaveformStats empty = WaveformStats(
    sampleCount: 0,
    sampleRate: 44100,
    durationMs: 0.0,
    peakLinear: 0.0,
    peakDbFs: null,
  );

  /// Total mono sample count.
  final int sampleCount;

  /// Audio sample rate in Hz.
  final int sampleRate;

  /// Total duration in milliseconds at [sampleRate].
  final double durationMs;

  /// Maximum absolute sample amplitude (linear, `0.0` for silence).
  final double peakLinear;

  /// Peak amplitude in dBFS (`20 * log10(peakLinear)`), or `null` for silence
  /// so callers never format `-Infinity` or `NaN` in UI strings.
  final double? peakDbFs;

  /// True when the signal contains no non-zero audio energy.
  bool get isSilent => peakDbFs == null;

  /// Formats [sampleCount] with thousands separators (e.g., `1,024`, `2,048`).
  String formatSampleCount() {
    final digits = sampleCount.toString();
    if (digits.length <= 3) {
      return digits;
    }
    final buf = StringBuffer();
    final leading = digits.length % 3;
    if (leading > 0) {
      buf.write(digits.substring(0, leading));
      if (leading < digits.length) {
        buf.write(',');
      }
    }
    for (int i = leading; i < digits.length; i += 3) {
      if (i > leading) {
        buf.write(',');
      }
      buf.write(digits.substring(i, i + 3));
    }
    return buf.toString();
  }

  /// Formats [durationMs] cleanly (e.g., `23.2 ms`).
  String formatDurationMs({int fractionDigits = 1}) {
    final safe = durationMs.isFinite && durationMs >= 0.0 ? durationMs : 0.0;
    return '${safe.toStringAsFixed(fractionDigits)} ms';
  }

  /// Formats [peakDbFs] cleanly, returning `'Silent'` instead of `-Infinity`.
  String formatPeakDbFs({int fractionDigits = 1}) {
    final db = peakDbFs;
    if (db == null || !db.isFinite) {
      return 'Silent';
    }
    final normalized = db.abs() < 0.05 ? 0.0 : db;
    return '${normalized.toStringAsFixed(fractionDigits)} dBFS';
  }

  /// Concise single-line metadata readout (`1,024 smp · 23.2 ms · -0.5 dBFS`).
  String formatSummary() =>
      '${formatSampleCount()} smp · ${formatDurationMs()} · ${formatPeakDbFs()}';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WaveformStats &&
          other.sampleCount == sampleCount &&
          other.sampleRate == sampleRate &&
          other.durationMs == durationMs &&
          other.peakLinear == peakLinear &&
          other.peakDbFs == peakDbFs;

  @override
  int get hashCode =>
      Object.hash(sampleCount, sampleRate, durationMs, peakLinear, peakDbFs);
}

/// Precomputed waveform envelope buckets and summary metrics ready for
/// zero-dependency `CustomPainter` rendering.
class WaveformPreviewData {
  const WaveformPreviewData({
    required this.buckets,
    required this.stats,
  });

  static const WaveformPreviewData empty = WaveformPreviewData(
    buckets: <WaveformBucket>[],
    stats: WaveformStats.empty,
  );

  /// Peak-preserving min/max buckets across the waveform duration.
  final List<WaveformBucket> buckets;

  /// Sample count, duration, and peak dBFS metrics.
  final WaveformStats stats;

  bool get isEmpty => stats.sampleCount == 0 || buckets.isEmpty;
}

/// Pure-Dart waveform downsampling and audio summary metrics helper.
class WaveformPreview {
  const WaveformPreview._();

  /// Default horizontal bucket resolution for compact IR waveform previews.
  static const int defaultBucketCount = 180;

  /// Linear amplitude floor below which a waveform is treated as silent
  /// (`-240 dBFS`) so UI strings never emit `-Infinity`.
  static const double silencePeakThreshold = 1e-12;

  /// Downsamples normalized mono [samples] into peak-preserving min/max
  /// [WaveformBucket]s for rendering at arbitrary pixel widths.
  ///
  /// - Empty input or non-positive [bucketCount] returns an empty list.
  /// - When `samples.length <= bucketCount`, preserves one exact bucket per
  ///   sample (`min == max == sample`).
  /// - When `samples.length > bucketCount`, partitions `[0, samples.length)`
  ///   into [bucketCount] contiguous ranges and records exact min/max peaks so
  ///   transients are never missed.
  static List<WaveformBucket> computeBuckets(
    List<double> samples, {
    int bucketCount = defaultBucketCount,
  }) {
    if (samples.isEmpty || bucketCount <= 0) {
      return const <WaveformBucket>[];
    }

    final total = samples.length;
    if (total <= bucketCount) {
      return List<WaveformBucket>.generate(total, (i) {
        final v = _sanitizeSample(samples[i]);
        return WaveformBucket(min: v, max: v);
      }, growable: false);
    }

    return List<WaveformBucket>.generate(bucketCount, (b) {
      final start = (b * total) ~/ bucketCount;
      final end = ((b + 1) * total) ~/ bucketCount;
      double minVal = double.infinity;
      double maxVal = double.negativeInfinity;
      for (int i = start; i < end; i++) {
        final v = _sanitizeSample(samples[i]);
        if (v < minVal) minVal = v;
        if (v > maxVal) maxVal = v;
      }
      if (!minVal.isFinite || !maxVal.isFinite) {
        return const WaveformBucket(min: 0.0, max: 0.0);
      }
      return WaveformBucket(min: minVal, max: maxVal);
    }, growable: false);
  }

  /// Computes sample count, duration in milliseconds, linear peak, and safe
  /// peak dBFS (`null` when silent) for [samples] at [sampleRate].
  static WaveformStats computeStats(
    List<double> samples, {
    required int sampleRate,
  }) {
    final safeSampleRate = sampleRate > 0 ? sampleRate : 0;
    final count = samples.length;
    final durationMs = (count > 0 && safeSampleRate > 0)
        ? (count * 1000.0) / safeSampleRate
        : 0.0;

    double peakLinear = 0.0;
    for (int i = 0; i < count; i++) {
      final absVal = _sanitizeSample(samples[i]).abs();
      if (absVal > peakLinear) {
        peakLinear = absVal;
      }
    }

    final double? peakDbFs;
    if (peakLinear <= silencePeakThreshold) {
      peakDbFs = null;
    } else {
      final db = 20.0 * (math.log(peakLinear) / math.ln10);
      peakDbFs = db.isFinite ? db : null;
    }

    return WaveformStats(
      sampleCount: count,
      sampleRate: safeSampleRate,
      durationMs: durationMs,
      peakLinear: peakLinear,
      peakDbFs: peakDbFs,
    );
  }

  /// Builds combined [WaveformPreviewData] (envelope buckets + summary stats)
  /// from [samples] at [sampleRate].
  static WaveformPreviewData build(
    List<double> samples, {
    required int sampleRate,
    int bucketCount = defaultBucketCount,
  }) {
    return WaveformPreviewData(
      buckets: computeBuckets(samples, bucketCount: bucketCount),
      stats: computeStats(samples, sampleRate: sampleRate),
    );
  }

  static double _sanitizeSample(double value) => value.isFinite ? value : 0.0;
}


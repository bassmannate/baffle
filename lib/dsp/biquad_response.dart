import 'dart:math' as math;

import 'biquad_filter.dart';

/// A single evaluated point `(frequencyHz, magnitudeDb)` on a filter frequency
/// response sweep.
class FrequencyResponsePoint {
  const FrequencyResponsePoint({
    required this.frequencyHz,
    required this.magnitudeDb,
  });

  /// Evaluation frequency in Hz.
  final double frequencyHz;

  /// Filter magnitude response at [frequencyHz] in decibels (dB).
  final double magnitudeDb;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FrequencyResponsePoint &&
          other.frequencyHz == frequencyHz &&
          other.magnitudeDb == magnitudeDb;

  @override
  int get hashCode => Object.hash(frequencyHz, magnitudeDb);

  @override
  String toString() =>
      'FrequencyResponsePoint(${frequencyHz.toStringAsFixed(1)} Hz, '
      '${magnitudeDb.toStringAsFixed(2)} dB)';
}

/// Evaluated combined magnitude-response curve across a log-spaced frequency
/// sweep for [ToneShapingSettings].
class BiquadResponseCurve {
  const BiquadResponseCurve({
    required this.sampleRate,
    required this.minFrequencyHz,
    required this.maxFrequencyHz,
    required this.isBypassed,
    required this.points,
  });

  /// Sample rate used to evaluate the discrete-time RBJ transfer functions.
  final double sampleRate;

  /// Lowest swept frequency in Hz (default 20 Hz).
  final double minFrequencyHz;

  /// Highest swept frequency in Hz (`min(20000 Hz, sampleRate / 2)`).
  final double maxFrequencyHz;

  /// True when no tone-shaping stages are active (flat 0.0 dB curve).
  final bool isBypassed;

  /// Log-spaced evaluated response points ordered from [minFrequencyHz] to
  /// [maxFrequencyHz].
  final List<FrequencyResponsePoint> points;
}

/// Pure-Dart RBJ biquad magnitude-response evaluator locked directly to
/// [BiquadFilter] and [buildToneShapingFilters].
class BiquadResponse {
  const BiquadResponse._();

  /// Default minimum sweep frequency in Hz.
  static const double defaultMinFrequencyHz = 20.0;

  /// Default upper sweep frequency cap in Hz.
  static const double defaultMaxFrequencyHz = 20000.0;

  /// Default number of log-spaced sweep points (~160–220 for smooth curves).
  static const int defaultPointCount = 192;

  /// Default lower magnitude floor in dB to avoid `-Infinity` / `NaN`.
  static const double defaultFloorDb = -96.0;

  static const double _stageMinMagSq = 1e-18;

  /// Evaluates the exact squared magnitude `|H(e^(j*omega))|^2` of a single
  /// normalized [BiquadFilter] (`a0 = 1`) at [frequencyHz] and [sampleRate].
  ///
  /// Uses the numerically stable half-angle identity `phi = sin(omega / 2)^2`,
  /// avoiding low-frequency floating-point cancellation near DC.
  static double magnitudeSquared(
    BiquadFilter filter, {
    required double frequencyHz,
    required double sampleRate,
  }) {
    if (!sampleRate.isFinite || sampleRate <= 0.0) {
      throw ArgumentError.value(
        sampleRate,
        'sampleRate',
        'Sample rate must be finite and positive.',
      );
    }
    if (!frequencyHz.isFinite || frequencyHz < 0.0) {
      throw ArgumentError.value(
        frequencyHz,
        'frequencyHz',
        'Frequency must be finite and non-negative.',
      );
    }

    final clampedFreq = frequencyHz.clamp(0.0, sampleRate * 0.5);
    final omega = 2.0 * math.pi * clampedFreq / sampleRate;
    final sinHalf = math.sin(omega * 0.5);
    final phi = sinHalf * sinHalf;

    final b0 = filter.b0;
    final b1 = filter.b1;
    final b2 = filter.b2;
    final a1 = filter.a1;
    final a2 = filter.a2;

    final bSum = b0 + b1 + b2;
    final aSum = 1.0 + a1 + a2;

    final num =
        bSum * bSum -
        4.0 * (b0 * b1 + 4.0 * b0 * b2 + b1 * b2) * phi +
        16.0 * b0 * b2 * phi * phi;
    final den =
        aSum * aSum -
        4.0 * (a1 + 4.0 * a2 + a1 * a2) * phi +
        16.0 * a2 * phi * phi;

    if (!num.isFinite || !den.isFinite || den <= 1e-30) {
      return 0.0;
    }
    final ratio = num / den;
    if (!ratio.isFinite || ratio <= 0.0) {
      return 0.0;
    }
    return ratio;
  }

  /// Evaluates a single [BiquadFilter]'s magnitude response in dB, safely
  /// floored at [floorDb].
  static double magnitudeDb(
    BiquadFilter filter, {
    required double frequencyHz,
    required double sampleRate,
    double floorDb = defaultFloorDb,
  }) {
    final magSq = magnitudeSquared(
      filter,
      frequencyHz: frequencyHz,
      sampleRate: sampleRate,
    );
    final db = _magSqToDb(magSq);
    if (!db.isFinite || db < floorDb) {
      return floorDb;
    }
    return db;
  }

  /// Evaluates the combined cascade magnitude response in dB of [filters] at
  /// [frequencyHz] and [sampleRate], safely floored at [floorDb].
  static double cascadeMagnitudeDb(
    List<BiquadFilter> filters, {
    required double frequencyHz,
    required double sampleRate,
    double floorDb = defaultFloorDb,
  }) {
    if (filters.isEmpty) {
      return 0.0;
    }
    double totalDb = 0.0;
    for (int i = 0; i < filters.length; i++) {
      final magSq = magnitudeSquared(
        filters[i],
        frequencyHz: frequencyHz,
        sampleRate: sampleRate,
      );
      totalDb += _magSqToDb(magSq);
    }
    if (!totalDb.isFinite || totalDb < floorDb) {
      return floorDb;
    }
    return totalDb;
  }

  /// Evaluates the combined magnitude response in dB of [settings] at a single
  /// [frequencyHz] and [sampleRate].
  static double toneShapingMagnitudeDb(
    ToneShapingSettings settings, {
    required double frequencyHz,
    double sampleRate = 44100.0,
    double floorDb = defaultFloorDb,
  }) {
    final filters = buildToneShapingFilters(sampleRate, settings);
    return cascadeMagnitudeDb(
      filters,
      frequencyHz: frequencyHz,
      sampleRate: sampleRate,
      floorDb: floorDb,
    );
  }

  /// Evaluates the combined magnitude-response curve for [settings] across
  /// [pointCount] log-spaced frequencies from [minFrequencyHz] up to
  /// `min(maxFrequencyHz, sampleRate / 2)`.
  static BiquadResponseCurve computeCurve({
    required ToneShapingSettings settings,
    double sampleRate = 44100.0,
    double minFrequencyHz = defaultMinFrequencyHz,
    double maxFrequencyHz = defaultMaxFrequencyHz,
    int pointCount = defaultPointCount,
    double floorDb = defaultFloorDb,
  }) {
    if (!sampleRate.isFinite || sampleRate <= 0.0) {
      throw ArgumentError.value(
        sampleRate,
        'sampleRate',
        'Sample rate must be finite and positive.',
      );
    }
    if (pointCount < 2) {
      throw ArgumentError.value(
        pointCount,
        'pointCount',
        'Point count must be at least 2.',
      );
    }
    if (!minFrequencyHz.isFinite || minFrequencyHz <= 0.0) {
      throw ArgumentError.value(
        minFrequencyHz,
        'minFrequencyHz',
        'Minimum frequency must be finite and positive.',
      );
    }
    if (!maxFrequencyHz.isFinite || maxFrequencyHz <= 0.0) {
      throw ArgumentError.value(
        maxFrequencyHz,
        'maxFrequencyHz',
        'Maximum frequency must be finite and positive.',
      );
    }

    final nyquist = sampleRate * 0.5;
    final effectiveMaxHz = math.min(maxFrequencyHz, nyquist);
    final effectiveMinHz = minFrequencyHz < effectiveMaxHz
        ? minFrequencyHz
        : effectiveMaxHz * 0.5;

    final filters = buildToneShapingFilters(sampleRate, settings);
    final isBypassed = filters.isEmpty;
    final logRatio = math.log(effectiveMaxHz / effectiveMinHz);
    final lastIndex = pointCount - 1;

    final points = List<FrequencyResponsePoint>.generate(pointCount, (i) {
      final double freq;
      if (i == 0) {
        freq = effectiveMinHz;
      } else if (i == lastIndex) {
        freq = effectiveMaxHz;
      } else {
        freq = effectiveMinHz * math.exp(logRatio * (i / lastIndex));
      }
      final double db = isBypassed
          ? 0.0
          : cascadeMagnitudeDb(
              filters,
              frequencyHz: freq,
              sampleRate: sampleRate,
              floorDb: floorDb,
            );
      return FrequencyResponsePoint(
        frequencyHz: freq,
        magnitudeDb: db.isFinite ? db : floorDb,
      );
    }, growable: false);

    return BiquadResponseCurve(
      sampleRate: sampleRate,
      minFrequencyHz: effectiveMinHz,
      maxFrequencyHz: effectiveMaxHz,
      isBypassed: isBypassed,
      points: points,
    );
  }

  static double _magSqToDb(double magSq) {
    final safeMagSq = (magSq.isFinite && magSq > _stageMinMagSq)
        ? magSq
        : _stageMinMagSq;
    return 10.0 * (math.log(safeMagSq) / math.ln10);
  }
}


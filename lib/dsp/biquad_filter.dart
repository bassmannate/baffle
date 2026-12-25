import 'dart:math' as math;
import 'dart:typed_data';

/// Pure-Dart 2nd-order IIR biquad filter designed from the Robert
/// Bristow-Johnson (RBJ) Audio EQ Cookbook and processed in `Float64` (`double`)
/// precision using **Transposed Direct Form II**.
///
/// Cutoff and center frequencies are safely clamped inside
/// `(10 Hz, sampleRate * 0.48)` and non-finite inputs (`NaN` / `Infinity`) are
/// rejected or guarded so filter state remains numerically stable.
class BiquadFilter {
  BiquadFilter._({
    required this.b0,
    required this.b1,
    required this.b2,
    required this.a1,
    required this.a2,
  });

  /// Butterworth 2nd-order Q factor (`1 / sqrt(2) ≈ 0.70710678`, 12 dB/oct).
  static const double butterworthQ = math.sqrt1_2;

  /// Minimum safe cutoff/center frequency in Hz.
  static const double minFrequencyHz = 10.0;

  /// Maximum safe cutoff/center frequency as a fraction of sample rate.
  static const double maxNyquistFraction = 0.48;

  /// Minimum safe Q factor to avoid extreme resonance / instability.
  static const double minQ = 0.05;

  /// Maximum safe Q factor.
  static const double maxQ = 20.0;

  /// Minimum safe shelf slope `S`.
  static const double minSlope = 0.1;

  /// Maximum safe shelf slope `S` (1.0 is maximally steep monotonic shelf).
  static const double maxSlope = 1.0;

  /// Normalized feedforward coefficients (`b0/a0`, `b1/a0`, `b2/a0`).
  final double b0;
  final double b1;
  final double b2;

  /// Normalized feedback coefficients (`a1/a0`, `a2/a0`).
  final double a1;
  final double a2;

  // Transposed Direct Form II delay registers.
  double _z1 = 0.0;
  double _z2 = 0.0;

  /// Computes the upper safe frequency clamp (`sampleRate * 0.48`).
  static double maxFrequencyHz(double sampleRate) =>
      sampleRate * maxNyquistFraction;

  /// Clamps [frequencyHz] safely inside `(10 Hz, sampleRate * 0.48)` after
  /// verifying [sampleRate] and [frequencyHz] are finite.
  static double clampFrequency(double frequencyHz, double sampleRate) {
    _validateSampleRate(sampleRate);
    _requireFinite(frequencyHz, 'frequencyHz');
    final upper = maxFrequencyHz(sampleRate);
    // Keep strictly inside (10 Hz, sampleRate * 0.48) while tolerating boundary
    // requests gracefully.
    const lowerEps = 1e-6;
    final lowerBound = minFrequencyHz + lowerEps;
    final upperBound = upper - lowerEps;
    if (upperBound <= lowerBound) {
      return (minFrequencyHz + upper) * 0.5;
    }
    return frequencyHz.clamp(lowerBound, upperBound);
  }

  /// Creates a 2nd-order high-pass filter (default Butterworth `Q = 1/sqrt(2)`,
  /// 12 dB/oct roll-off).
  factory BiquadFilter.highPass({
    required double sampleRate,
    required double frequencyHz,
    double q = butterworthQ,
  }) {
    final f0 = clampFrequency(frequencyHz, sampleRate);
    final safeQ = _validateAndClampQ(q, 'q');

    final w0 = 2.0 * math.pi * f0 / sampleRate;
    final cosW0 = math.cos(w0);
    final sinW0 = math.sin(w0);
    final alpha = sinW0 / (2.0 * safeQ);

    final b0 = (1.0 + cosW0) * 0.5;
    final b1 = -(1.0 + cosW0);
    final b2 = (1.0 + cosW0) * 0.5;
    final a0 = 1.0 + alpha;
    final a1 = -2.0 * cosW0;
    final a2 = 1.0 - alpha;

    return _normalized(b0: b0, b1: b1, b2: b2, a0: a0, a1: a1, a2: a2);
  }

  /// Creates a 2nd-order low-pass filter (default Butterworth `Q = 1/sqrt(2)`,
  /// 12 dB/oct roll-off).
  factory BiquadFilter.lowPass({
    required double sampleRate,
    required double frequencyHz,
    double q = butterworthQ,
  }) {
    final f0 = clampFrequency(frequencyHz, sampleRate);
    final safeQ = _validateAndClampQ(q, 'q');

    final w0 = 2.0 * math.pi * f0 / sampleRate;
    final cosW0 = math.cos(w0);
    final sinW0 = math.sin(w0);
    final alpha = sinW0 / (2.0 * safeQ);

    final b0 = (1.0 - cosW0) * 0.5;
    final b1 = 1.0 - cosW0;
    final b2 = (1.0 - cosW0) * 0.5;
    final a0 = 1.0 + alpha;
    final a1 = -2.0 * cosW0;
    final a2 = 1.0 - alpha;

    return _normalized(b0: b0, b1: b1, b2: b2, a0: a0, a1: a1, a2: a2);
  }

  /// Creates an RBJ low-shelf EQ filter with configurable [frequencyHz],
  /// [gainDb], and shelf [slope] (or optional explicit [q]).
  factory BiquadFilter.lowShelf({
    required double sampleRate,
    required double frequencyHz,
    required double gainDb,
    double slope = 1.0,
    double? q,
  }) {
    final f0 = clampFrequency(frequencyHz, sampleRate);
    _requireFinite(gainDb, 'gainDb');

    final w0 = 2.0 * math.pi * f0 / sampleRate;
    final cosW0 = math.cos(w0);
    final sinW0 = math.sin(w0);
    final a = math.pow(10.0, gainDb / 40.0).toDouble();
    final alpha = _shelfAlpha(sinW0: sinW0, a: a, slope: slope, q: q);
    final twoSqrtAAlpha = 2.0 * math.sqrt(a) * alpha;

    final b0 = a * ((a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha);
    final b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosW0);
    final b2 = a * ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha);
    final a0 = (a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha;
    final a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosW0);
    final a2 = (a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha;

    return _normalized(b0: b0, b1: b1, b2: b2, a0: a0, a1: a1, a2: a2);
  }

  /// Creates an RBJ peaking EQ filter with configurable center [frequencyHz],
  /// [gainDb], and quality factor [q].
  factory BiquadFilter.peakingEQ({
    required double sampleRate,
    required double frequencyHz,
    required double gainDb,
    double q = 1.0,
  }) {
    final f0 = clampFrequency(frequencyHz, sampleRate);
    _requireFinite(gainDb, 'gainDb');
    final safeQ = _validateAndClampQ(q, 'q');

    final w0 = 2.0 * math.pi * f0 / sampleRate;
    final cosW0 = math.cos(w0);
    final sinW0 = math.sin(w0);
    final a = math.pow(10.0, gainDb / 40.0).toDouble();
    final alpha = sinW0 / (2.0 * safeQ);

    final b0 = 1.0 + alpha * a;
    final b1 = -2.0 * cosW0;
    final b2 = 1.0 - alpha * a;
    final a0 = 1.0 + alpha / a;
    final a1 = -2.0 * cosW0;
    final a2 = 1.0 - alpha / a;

    return _normalized(b0: b0, b1: b1, b2: b2, a0: a0, a1: a1, a2: a2);
  }

  /// Creates an RBJ high-shelf EQ filter with configurable [frequencyHz],
  /// [gainDb], and shelf [slope] (or optional explicit [q]).
  factory BiquadFilter.highShelf({
    required double sampleRate,
    required double frequencyHz,
    required double gainDb,
    double slope = 1.0,
    double? q,
  }) {
    final f0 = clampFrequency(frequencyHz, sampleRate);
    _requireFinite(gainDb, 'gainDb');

    final w0 = 2.0 * math.pi * f0 / sampleRate;
    final cosW0 = math.cos(w0);
    final sinW0 = math.sin(w0);
    final a = math.pow(10.0, gainDb / 40.0).toDouble();
    final alpha = _shelfAlpha(sinW0: sinW0, a: a, slope: slope, q: q);
    final twoSqrtAAlpha = 2.0 * math.sqrt(a) * alpha;

    final b0 = a * ((a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha);
    final b1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cosW0);
    final b2 = a * ((a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha);
    final a0 = (a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha;
    final a1 = 2.0 * ((a - 1.0) - (a + 1.0) * cosW0);
    final a2 = (a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha;

    return _normalized(b0: b0, b1: b1, b2: b2, a0: a0, a1: a1, a2: a2);
  }

  /// Processes a single `Float64` sample using Transposed Direct Form II.
  ///
  /// Non-finite inputs (`NaN` / `Infinity`) are sanitized to `0.0` so internal
  /// delay registers cannot diverge.
  double processSample(double input) {
    final x = input.isFinite ? input : 0.0;
    final y = b0 * x + _z1;
    _z1 = b1 * x - a1 * y + _z2;
    _z2 = b2 * x - a2 * y;
    if (!y.isFinite) {
      reset();
      return 0.0;
    }
    return y;
  }

  /// Processes [samples] in place.
  void processInPlace(List<double> samples) {
    for (int i = 0; i < samples.length; i++) {
      samples[i] = processSample(samples[i]);
    }
  }

  /// Resets internal filter delay registers to zero.
  void reset() {
    _z1 = 0.0;
    _z2 = 0.0;
  }

  static BiquadFilter _normalized({
    required double b0,
    required double b1,
    required double b2,
    required double a0,
    required double a1,
    required double a2,
  }) {
    if (!a0.isFinite || a0.abs() < 1e-18) {
      throw StateError('Unstable biquad denominator a0=$a0.');
    }
    final invA0 = 1.0 / a0;
    final nb0 = b0 * invA0;
    final nb1 = b1 * invA0;
    final nb2 = b2 * invA0;
    final na1 = a1 * invA0;
    final na2 = a2 * invA0;
    if (!nb0.isFinite ||
        !nb1.isFinite ||
        !nb2.isFinite ||
        !na1.isFinite ||
        !na2.isFinite) {
      throw StateError('Non-finite biquad coefficients computed.');
    }
    return BiquadFilter._(
      b0: nb0,
      b1: nb1,
      b2: nb2,
      a1: na1,
      a2: na2,
    );
  }

  static void _validateSampleRate(double sampleRate) {
    if (!sampleRate.isFinite || sampleRate <= minFrequencyHz / maxNyquistFraction) {
      throw ArgumentError.value(
        sampleRate,
        'sampleRate',
        'Sample rate must be finite and greater than '
            '${(minFrequencyHz / maxNyquistFraction).toStringAsFixed(2)} Hz.',
      );
    }
  }

  static void _requireFinite(double value, String name) {
    if (!value.isFinite) {
      throw ArgumentError.value(value, name, '$name must be finite.');
    }
  }

  static double _validateAndClampQ(double q, String name) {
    _requireFinite(q, name);
    if (q <= 0.0) {
      throw ArgumentError.value(q, name, '$name must be positive.');
    }
    return q.clamp(minQ, maxQ);
  }

  static double _shelfAlpha({
    required double sinW0,
    required double a,
    required double slope,
    required double? q,
  }) {
    if (q != null) {
      final safeQ = _validateAndClampQ(q, 'q');
      return sinW0 / (2.0 * safeQ);
    }
    _requireFinite(slope, 'slope');
    if (slope <= 0.0) {
      throw ArgumentError.value(slope, 'slope', 'Shelf slope must be positive.');
    }
    final safeSlope = slope.clamp(minSlope, maxSlope);
    final radicand = math.max(
      1e-9,
      (a + 1.0 / a) * (1.0 / safeSlope - 1.0) + 2.0,
    );
    return (sinW0 * 0.5) * math.sqrt(radicand);
  }
}

/// Immutable companion tone-shaping configuration (HPF, LPF, and 3-band EQ)
/// baked into exported Impulse Responses when enabled.
///
/// Defaults are completely bypassed (`isBypassed == true`), guaranteeing
/// bit-exact Milestone 1–4B DSP output unless explicitly enabled or adjusted.
class ToneShapingSettings {
  const ToneShapingSettings({
    this.hpfEnabled = false,
    this.hpfHz = defaultHpfHz,
    this.lpfEnabled = false,
    this.lpfHz = defaultLpfHz,
    this.lowShelfGainDb = 0.0,
    this.lowShelfHz = defaultLowShelfHz,
    this.lowShelfSlope = defaultShelfSlope,
    this.midGainDb = 0.0,
    this.midHz = defaultMidHz,
    this.midQ = defaultMidQ,
    this.highShelfGainDb = 0.0,
    this.highShelfHz = defaultHighShelfHz,
    this.highShelfSlope = defaultShelfSlope,
  });

  /// Default bypassed preset.
  static const ToneShapingSettings bypassed = ToneShapingSettings();

  /// Gain threshold in dB below which an EQ band is treated as bypassed.
  static const double gainBypassEpsilon = 1e-6;

  static const double defaultHpfHz = 80.0;
  static const double minHpfHz = 20.0;
  static const double maxHpfHz = 400.0;

  static const double defaultLpfHz = 8000.0;
  static const double minLpfHz = 2000.0;
  static const double maxLpfHz = 18000.0;

  static const double defaultLowShelfHz = 120.0;
  static const double defaultMidHz = 1000.0;
  static const double minMidHz = 250.0;
  static const double maxMidHz = 4000.0;

  static const double defaultMidQ = 1.0;
  static const double minMidQ = 0.5;
  static const double maxMidQ = 4.0;

  static const double defaultHighShelfHz = 4000.0;
  static const double defaultShelfSlope = 1.0;

  static const double minGainDb = -12.0;
  static const double maxGainDb = 12.0;

  /// Enables the 2nd-order Butterworth high-pass filter (12 dB/oct).
  final bool hpfEnabled;

  /// High-pass cutoff frequency in Hz (default 80 Hz; UI range 20–400 Hz).
  final double hpfHz;

  /// Enables the 2nd-order Butterworth low-pass filter (12 dB/oct).
  final bool lpfEnabled;

  /// Low-pass cutoff frequency in Hz (default 8000 Hz; UI range 2000–18000 Hz).
  final double lpfHz;

  /// Low-shelf EQ gain in dB (default 0.0 dB; UI range ±12 dB).
  final double lowShelfGainDb;

  /// Low-shelf corner frequency in Hz (default 120 Hz).
  final double lowShelfHz;

  /// Low-shelf slope parameter `S` (default 1.0).
  final double lowShelfSlope;

  /// Mid peaking EQ gain in dB (default 0.0 dB; UI range ±12 dB).
  final double midGainDb;

  /// Mid peaking EQ center frequency in Hz (default 1000 Hz; UI range 250–4000 Hz).
  final double midHz;

  /// Mid peaking EQ quality factor Q (default 1.0; UI range 0.5–4.0).
  final double midQ;

  /// High-shelf EQ gain in dB (default 0.0 dB; UI range ±12 dB).
  final double highShelfGainDb;

  /// High-shelf corner frequency in Hz (default 4000 Hz).
  final double highShelfHz;

  /// High-shelf slope parameter `S` (default 1.0).
  final double highShelfSlope;

  /// True when HPF and LPF are disabled and all EQ gains are effectively 0 dB.
  bool get isBypassed =>
      !hpfEnabled &&
      !lpfEnabled &&
      lowShelfGainDb.isFinite &&
      midGainDb.isFinite &&
      highShelfGainDb.isFinite &&
      lowShelfGainDb.abs() <= gainBypassEpsilon &&
      midGainDb.abs() <= gainBypassEpsilon &&
      highShelfGainDb.abs() <= gainBypassEpsilon;

  /// Validates that all tone-shaping numeric parameters are finite and positive
  /// where required. Throws [ArgumentError] on invalid values.
  void validate() {
    BiquadFilter._requireFinite(hpfHz, 'toneShaping.hpfHz');
    BiquadFilter._requireFinite(lpfHz, 'toneShaping.lpfHz');
    BiquadFilter._requireFinite(lowShelfGainDb, 'toneShaping.lowShelfGainDb');
    BiquadFilter._requireFinite(lowShelfHz, 'toneShaping.lowShelfHz');
    BiquadFilter._requireFinite(lowShelfSlope, 'toneShaping.lowShelfSlope');
    BiquadFilter._requireFinite(midGainDb, 'toneShaping.midGainDb');
    BiquadFilter._requireFinite(midHz, 'toneShaping.midHz');
    BiquadFilter._requireFinite(midQ, 'toneShaping.midQ');
    BiquadFilter._requireFinite(highShelfGainDb, 'toneShaping.highShelfGainDb');
    BiquadFilter._requireFinite(highShelfHz, 'toneShaping.highShelfHz');
    BiquadFilter._requireFinite(highShelfSlope, 'toneShaping.highShelfSlope');
    if (midQ <= 0.0) {
      throw ArgumentError.value(
        midQ,
        'toneShaping.midQ',
        'Mid Q must be positive.',
      );
    }
    if (lowShelfSlope <= 0.0) {
      throw ArgumentError.value(
        lowShelfSlope,
        'toneShaping.lowShelfSlope',
        'Low-shelf slope must be positive.',
      );
    }
    if (highShelfSlope <= 0.0) {
      throw ArgumentError.value(
        highShelfSlope,
        'toneShaping.highShelfSlope',
        'High-shelf slope must be positive.',
      );
    }
  }

  /// Number of individual tone-shaping stages currently active.
  int get activeStageCount {
    int count = 0;
    if (hpfEnabled) count++;
    if (lpfEnabled) count++;
    if (lowShelfGainDb.abs() > gainBypassEpsilon) count++;
    if (midGainDb.abs() > gainBypassEpsilon) count++;
    if (highShelfGainDb.abs() > gainBypassEpsilon) count++;
    return count;
  }

  /// Concise human-readable summary of active stages for logs and previews.
  String describeActiveSummary() {
    if (isBypassed) {
      return 'bypassed';
    }
    final parts = <String>[];
    if (hpfEnabled) {
      parts.add('HPF=${hpfHz.round()}Hz');
    }
    if (lpfEnabled) {
      parts.add('LPF=${lpfHz.round()}Hz');
    }
    if (lowShelfGainDb.abs() > gainBypassEpsilon) {
      parts.add('Low=${_formatDb(lowShelfGainDb)}@${lowShelfHz.round()}Hz');
    }
    if (midGainDb.abs() > gainBypassEpsilon) {
      parts.add(
        'Mid=${_formatDb(midGainDb)}@${midHz.round()}Hz(Q${midQ.toStringAsFixed(1)})',
      );
    }
    if (highShelfGainDb.abs() > gainBypassEpsilon) {
      parts.add('High=${_formatDb(highShelfGainDb)}@${highShelfHz.round()}Hz');
    }
    return parts.join(', ');
  }

  static String _formatDb(double db) {
    final sign = db >= 0 ? '+' : '';
    return '$sign${db.toStringAsFixed(1)}dB';
  }

  ToneShapingSettings copyWith({
    bool? hpfEnabled,
    double? hpfHz,
    bool? lpfEnabled,
    double? lpfHz,
    double? lowShelfGainDb,
    double? lowShelfHz,
    double? lowShelfSlope,
    double? midGainDb,
    double? midHz,
    double? midQ,
    double? highShelfGainDb,
    double? highShelfHz,
    double? highShelfSlope,
  }) {
    return ToneShapingSettings(
      hpfEnabled: hpfEnabled ?? this.hpfEnabled,
      hpfHz: hpfHz ?? this.hpfHz,
      lpfEnabled: lpfEnabled ?? this.lpfEnabled,
      lpfHz: lpfHz ?? this.lpfHz,
      lowShelfGainDb: lowShelfGainDb ?? this.lowShelfGainDb,
      lowShelfHz: lowShelfHz ?? this.lowShelfHz,
      lowShelfSlope: lowShelfSlope ?? this.lowShelfSlope,
      midGainDb: midGainDb ?? this.midGainDb,
      midHz: midHz ?? this.midHz,
      midQ: midQ ?? this.midQ,
      highShelfGainDb: highShelfGainDb ?? this.highShelfGainDb,
      highShelfHz: highShelfHz ?? this.highShelfHz,
      highShelfSlope: highShelfSlope ?? this.highShelfSlope,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'hpfEnabled': hpfEnabled,
        'hpfHz': hpfHz,
        'lpfEnabled': lpfEnabled,
        'lpfHz': lpfHz,
        'lowShelfGainDb': lowShelfGainDb,
        'lowShelfHz': lowShelfHz,
        'lowShelfSlope': lowShelfSlope,
        'midGainDb': midGainDb,
        'midHz': midHz,
        'midQ': midQ,
        'highShelfGainDb': highShelfGainDb,
        'highShelfHz': highShelfHz,
        'highShelfSlope': highShelfSlope,
      };

  /// Deserializes [ToneShapingSettings] from JSON, gracefully defaulting any
  /// missing, wrong-typed, or non-finite fields to bypassed defaults.
  factory ToneShapingSettings.fromJson(Map<String, dynamic> json) {
    return ToneShapingSettings(
      hpfEnabled: _readBool(json['hpfEnabled'], false),
      hpfHz: _readFiniteDouble(json['hpfHz'], defaultHpfHz, min: 1.0),
      lpfEnabled: _readBool(json['lpfEnabled'], false),
      lpfHz: _readFiniteDouble(json['lpfHz'], defaultLpfHz, min: 1.0),
      lowShelfGainDb: _readFiniteDouble(
        json['lowShelfGainDb'],
        0.0,
        min: -48.0,
        max: 48.0,
      ),
      lowShelfHz: _readFiniteDouble(
        json['lowShelfHz'],
        defaultLowShelfHz,
        min: 1.0,
      ),
      lowShelfSlope: _readFiniteDouble(
        json['lowShelfSlope'],
        defaultShelfSlope,
        min: BiquadFilter.minSlope,
        max: BiquadFilter.maxSlope,
      ),
      midGainDb: _readFiniteDouble(
        json['midGainDb'],
        0.0,
        min: -48.0,
        max: 48.0,
      ),
      midHz: _readFiniteDouble(json['midHz'], defaultMidHz, min: 1.0),
      midQ: _readFiniteDouble(
        json['midQ'],
        defaultMidQ,
        min: BiquadFilter.minQ,
        max: BiquadFilter.maxQ,
      ),
      highShelfGainDb: _readFiniteDouble(
        json['highShelfGainDb'],
        0.0,
        min: -48.0,
        max: 48.0,
      ),
      highShelfHz: _readFiniteDouble(
        json['highShelfHz'],
        defaultHighShelfHz,
        min: 1.0,
      ),
      highShelfSlope: _readFiniteDouble(
        json['highShelfSlope'],
        defaultShelfSlope,
        min: BiquadFilter.minSlope,
        max: BiquadFilter.maxSlope,
      ),
    );
  }

  static bool _readBool(Object? raw, bool fallback) {
    return raw is bool ? raw : fallback;
  }

  static double _readFiniteDouble(
    Object? raw,
    double fallback, {
    double? min,
    double? max,
  }) {
    if (raw is! num) {
      return fallback;
    }
    final value = raw.toDouble();
    if (!value.isFinite) {
      return fallback;
    }
    var result = value;
    if (min != null && result < min) {
      result = min;
    }
    if (max != null && result > max) {
      result = max;
    }
    return result;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ToneShapingSettings &&
        other.hpfEnabled == hpfEnabled &&
        other.hpfHz == hpfHz &&
        other.lpfEnabled == lpfEnabled &&
        other.lpfHz == lpfHz &&
        other.lowShelfGainDb == lowShelfGainDb &&
        other.lowShelfHz == lowShelfHz &&
        other.lowShelfSlope == lowShelfSlope &&
        other.midGainDb == midGainDb &&
        other.midHz == midHz &&
        other.midQ == midQ &&
        other.highShelfGainDb == highShelfGainDb &&
        other.highShelfHz == highShelfHz &&
        other.highShelfSlope == highShelfSlope;
  }

  @override
  int get hashCode => Object.hash(
        hpfEnabled,
        hpfHz,
        lpfEnabled,
        lpfHz,
        lowShelfGainDb,
        lowShelfHz,
        lowShelfSlope,
        midGainDb,
        midHz,
        midQ,
        highShelfGainDb,
        highShelfHz,
        highShelfSlope,
      );

  @override
  String toString() => 'ToneShapingSettings(${describeActiveSummary()})';
}

/// Builds the ordered cascade of active RBJ [BiquadFilter] stages for
/// [settings] at [sampleRate].
///
/// Returns an empty list when [settings.isBypassed] is `true`. Both audio
/// processing ([applyToneShaping]) and frequency-response visualization reuse
/// this exact stage list and RBJ coefficient calculation.
List<BiquadFilter> buildToneShapingFilters(
  double sampleRate,
  ToneShapingSettings settings,
) {
  settings.validate();
  if (settings.isBypassed) {
    return const <BiquadFilter>[];
  }

  final filters = <BiquadFilter>[];

  if (settings.hpfEnabled) {
    filters.add(
      BiquadFilter.highPass(
        sampleRate: sampleRate,
        frequencyHz: settings.hpfHz,
      ),
    );
  }

  if (settings.lpfEnabled) {
    filters.add(
      BiquadFilter.lowPass(
        sampleRate: sampleRate,
        frequencyHz: settings.lpfHz,
      ),
    );
  }

  if (settings.lowShelfGainDb.abs() > ToneShapingSettings.gainBypassEpsilon) {
    filters.add(
      BiquadFilter.lowShelf(
        sampleRate: sampleRate,
        frequencyHz: settings.lowShelfHz,
        gainDb: settings.lowShelfGainDb,
        slope: settings.lowShelfSlope,
      ),
    );
  }

  if (settings.midGainDb.abs() > ToneShapingSettings.gainBypassEpsilon) {
    filters.add(
      BiquadFilter.peakingEQ(
        sampleRate: sampleRate,
        frequencyHz: settings.midHz,
        gainDb: settings.midGainDb,
        q: settings.midQ,
      ),
    );
  }

  if (settings.highShelfGainDb.abs() > ToneShapingSettings.gainBypassEpsilon) {
    filters.add(
      BiquadFilter.highShelf(
        sampleRate: sampleRate,
        frequencyHz: settings.highShelfHz,
        gainDb: settings.highShelfGainDb,
        slope: settings.highShelfSlope,
      ),
    );
  }

  return filters;
}

/// Applies the configured HPF, LPF, and 3-band EQ stages in `Float64` precision.
///
/// Returns [samples] unchanged when [settings.isBypassed] is `true` or when
/// [samples] is empty. Otherwise returns a new [Float64List] containing the
/// cascaded biquad output.
List<double> applyToneShaping(
  List<double> samples,
  double sampleRate,
  ToneShapingSettings settings,
) {
  settings.validate();
  if (settings.isBypassed || samples.isEmpty) {
    return samples;
  }

  final filters = buildToneShapingFilters(sampleRate, settings);

  if (filters.isEmpty) {
    return samples;
  }

  final out = Float64List(samples.length);
  for (int i = 0; i < samples.length; i++) {
    double s = samples[i];
    if (!s.isFinite) {
      s = 0.0;
    }
    for (int f = 0; f < filters.length; f++) {
      s = filters[f].processSample(s);
    }
    out[i] = s;
  }
  return out;
}

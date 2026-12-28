// Pure-Dart M-Vave IR Box 9-band parametric EQ model, RBJ biquad curve
// evaluator, diff helper, and coalescing live RAM preview throttler.
//
// Strictly matches the verified 40-byte 0x1C00..0x1C27 hardware layout in
// [MvaveEqBlock] while preserving reserved byte `0x1C15` verbatim.

import 'dart:async';
import 'dart:math' as math;

import '../dsp/biquad_filter.dart';
import '../dsp/biquad_response.dart';
import 'mvave_preset_codec.dart';

/// Filter topology for each of the 9 M-Vave IR Box onboard EQ bands.
enum MvaveEqBandType {
  highPass,
  lowShelf,
  peaking,
  highShelf,
  lowPass,
}

/// Verified parameter bounds for the M-Vave IR Box 9-band parametric EQ.
abstract final class MvaveEqLimits {
  static const int bandCount = 9;
  static const int minFreqHz = 20;
  static const int maxFreqHz = 20000;
  static const int minGainTenthsDb = -120; // -12.0 dB
  static const int maxGainTenthsDb = 120; // +12.0 dB
  static const int minQTenths = 1; // Q 0.1
  static const int maxQTenths = 160; // Q 16.0
  static const int defaultPeakQTenths = 5; // Q 0.5
  static const double defaultSampleRate = 44100.0;

  /// Standard mouse-wheel delta per notch (in logical pixels) used to scale
  /// desktop scroll-wheel steps across Linux GTK and Windows Win32.
  static const double wheelNotchPx = 120.0;

  /// Maximum effective notches applied per single scroll event so fast wheel
  /// flicks never jump end-to-end.
  static const int maxWheelNotchesPerEvent = 3;

  /// Normalized logarithmic step per wheel notch for Frequency (`20 Hz..20 kHz`).
  static const double freqWheelStepNorm = 0.02;

  /// Fine normalized logarithmic step per notch for Frequency (Shift+scroll,
  /// ~1.4% per notch; guaranteed `±1 Hz` minimum when not at bounds).
  static const double freqWheelFineStepNorm = 0.002;

  /// Linear gain step per wheel notch in tenths of a dB (`5` = `0.5 dB`).
  static const int gainWheelStepTenthsDb = 5;

  /// Fine linear gain step per notch in tenths of a dB (Shift+scroll, `1` =
  /// `0.1 dB`, exact hardware minimum step).
  static const int gainWheelFineStepTenthsDb = 1;

  /// Normalized logarithmic step per wheel notch for Q (`0.1..16.0`).
  static const double qWheelStepNorm = 0.04;

  /// Fine Q step per notch in tenths (Shift+scroll, `1` = `0.1`, exact
  /// hardware minimum step).
  static const int qWheelFineStepTenths = 1;

  /// Accumulated logical pixel delta per step for smooth / trackpad scroll
  /// gestures (`PointerPanZoomUpdateEvent` or smooth/small `PointerScrollEvent`).
  static const double smoothScrollStepPx = 32.0;

  /// Minimum absolute pixel delta for a non-trackpad `PointerScrollEvent` to be
  /// treated as an immediate discrete mouse-wheel notch (covers Linux GTK
  /// ~48–53 px and Windows Win32 100–120 px notches while smoothing smaller
  /// touchpad ticks).
  static const double discreteWheelMinDeltaPx = 40.0;

  /// Idle gap after which partial smooth-scroll accumulator remainder resets.
  static const Duration smoothScrollIdleReset = Duration(milliseconds: 250);
}

/// Converts a quantized frequency (`20..20000` Hz) to normalized `[0.0, 1.0]`
/// logarithmic slider position.
double mvaveEqFreqToNorm(int freqHz) {
  final minLog = math.log(MvaveEqLimits.minFreqHz);
  final span = math.log(MvaveEqLimits.maxFreqHz) - minLog;
  final clamped =
      freqHz.clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz);
  return ((math.log(clamped) - minLog) / span).clamp(0.0, 1.0);
}

/// Converts a normalized `[0.0, 1.0]` logarithmic slider position to quantized
/// integer Hz (`20..20000`).
int mvaveEqNormToFreq(double norm) {
  final t = norm.clamp(0.0, 1.0);
  final hz = MvaveEqLimits.minFreqHz *
      math.exp(t * math.log(MvaveEqLimits.maxFreqHz / MvaveEqLimits.minFreqHz));
  return hz.round().clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz);
}

/// Converts a quantized Q in tenths (`1..160`, i.e., `0.1..16.0`) to
/// normalized `[0.0, 1.0]` logarithmic slider position.
double mvaveEqQToNorm(int qTenths) {
  final minLog = math.log(MvaveEqLimits.minQTenths);
  final span = math.log(MvaveEqLimits.maxQTenths) - minLog;
  final clamped =
      qTenths.clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
  return ((math.log(clamped) - minLog) / span).clamp(0.0, 1.0);
}

/// Converts a normalized `[0.0, 1.0]` logarithmic slider position to quantized
/// Q in tenths (`1..160`, i.e., `0.1..16.0`).
int mvaveEqNormToQ(double norm) {
  final t = norm.clamp(0.0, 1.0);
  final q = MvaveEqLimits.minQTenths *
      math.exp(
        t * math.log(MvaveEqLimits.maxQTenths / MvaveEqLimits.minQTenths),
      );
  return q.round().clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
}

/// Resolves the effective scalar scroll delta from a 2D scroll vector `(dx, dy)`.
///
/// Normally returns [dy]. When [shiftPressed] is true (OS Shift+scroll often
/// remaps vertical scroll onto the horizontal axis) and [dy] is zero or
/// negligible compared to [dx] (`|dy| < |dx| * 0.25`), falls back to [dx].
///
/// Sign convention matches `PointerScrollEvent.scrollDelta`: negative increases
/// the parameter/Q, positive decreases it. For `PointerPanZoomUpdateEvent`,
/// pass `dx: -panDelta.dx, dy: -panDelta.dy` to match Flutter's `Scrollable`.
double resolveMvaveEqScrollDelta({
  required double dx,
  required double dy,
  required bool shiftPressed,
}) {
  final safeDx = dx.isFinite ? dx : 0.0;
  final safeDy = dy.isFinite ? dy : 0.0;
  if (shiftPressed &&
      safeDx != 0.0 &&
      (safeDy == 0.0 || safeDy.abs() < safeDx.abs() * 0.25)) {
    return safeDx;
  }
  return safeDy;
}

/// Computes the signed, clamped wheel notch count for a vertical scroll delta.
///
/// Scroll up (`scrollDeltaDy < 0`) yields a positive count (`+1..+3`);
/// scroll down (`scrollDeltaDy > 0`) yields a negative count (`-1..-3`).
int mvaveEqWheelSignedNotches(double scrollDeltaDy) {
  if (!scrollDeltaDy.isFinite || scrollDeltaDy == 0.0) {
    return 0;
  }
  final magnitude = (scrollDeltaDy.abs() / MvaveEqLimits.wheelNotchPx)
      .round()
      .clamp(1, MvaveEqLimits.maxWheelNotchesPerEvent);
  return scrollDeltaDy < 0 ? magnitude : -magnitude;
}

/// Per-control accumulator smoothing small trackpad/touchpad scroll deltas
/// (`PointerPanZoomUpdateEvent` or smooth/small `PointerScrollEvent`) while
/// letting discrete mouse wheel notches step immediately on the first tick.
class MvaveEqScrollAccumulator {
  MvaveEqScrollAccumulator({
    this.stepThresholdPx = MvaveEqLimits.smoothScrollStepPx,
    this.discreteMinDeltaPx = MvaveEqLimits.discreteWheelMinDeltaPx,
    this.idleReset = MvaveEqLimits.smoothScrollIdleReset,
  });

  final double stepThresholdPx;
  final double discreteMinDeltaPx;
  final Duration idleReset;

  double _accumulatedPx = 0.0;
  Object? _lastTargetKey;
  bool? _lastFine;
  Duration? _lastTimestamp;

  /// Clears any partial remainder and context state.
  void reset() {
    _accumulatedPx = 0.0;
    _lastTargetKey = null;
    _lastFine = null;
    _lastTimestamp = null;
  }

  /// Consumes an effective scroll [deltaPx] (negative = increase, positive =
  /// decrease) and returns the signed notch count (`-3..+3`, or `0` while
  /// accumulating below [stepThresholdPx]).
  int consume({
    required double deltaPx,
    required bool isTrackpad,
    required bool fine,
    required Object targetKey,
    required Duration timestamp,
  }) {
    if (!deltaPx.isFinite || deltaPx == 0.0) {
      return 0;
    }

    // Classic discrete mouse-wheel ticks respond immediately on the first tick.
    if (!isTrackpad && deltaPx.abs() >= discreteMinDeltaPx) {
      reset();
      return mvaveEqWheelSignedNotches(deltaPx);
    }

    final bool targetChanged =
        _lastTargetKey != null && _lastTargetKey != targetKey;
    final bool fineChanged = _lastFine != null && _lastFine != fine;
    final bool idleExpired = _lastTimestamp != null &&
        (timestamp - _lastTimestamp!).abs() > idleReset;
    final bool directionChanged =
        _accumulatedPx != 0.0 && (_accumulatedPx.sign != deltaPx.sign);

    if (targetChanged || fineChanged || idleExpired || directionChanged) {
      _accumulatedPx = 0.0;
    }

    _lastTargetKey = targetKey;
    _lastFine = fine;
    _lastTimestamp = timestamp;

    _accumulatedPx += deltaPx;
    final rawSteps = (_accumulatedPx.abs() / stepThresholdPx).floor();
    if (rawSteps <= 0) {
      return 0;
    }

    final sign = _accumulatedPx < 0 ? 1 : -1;
    if (rawSteps > MvaveEqLimits.maxWheelNotchesPerEvent) {
      _accumulatedPx = 0.0;
      return sign * MvaveEqLimits.maxWheelNotchesPerEvent;
    }

    _accumulatedPx -= _accumulatedPx.sign * rawSteps * stepThresholdPx;
    return sign * rawSteps;
  }
}

/// Steps a quantized EQ Frequency (`20..20000` Hz) by [signedNotches].
///
/// When [fine] is true (Shift+scroll), uses `0.002` normalized log-span per
/// notch (~1.4%) instead of `0.02`, guaranteeing at least `±1 Hz` when not
/// already at a bound.
int stepMvaveEqFreqByNotches(
  int currentHz,
  int signedNotches, {
  bool fine = false,
}) {
  final clampedCurrent =
      currentHz.clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz);
  if (signedNotches == 0) return clampedCurrent;

  final stepNorm = fine
      ? MvaveEqLimits.freqWheelFineStepNorm
      : MvaveEqLimits.freqWheelStepNorm;
  final nextNorm =
      (mvaveEqFreqToNorm(clampedCurrent) + signedNotches * stepNorm)
          .clamp(0.0, 1.0);
  var nextHz = mvaveEqNormToFreq(nextNorm);
  if (nextHz == clampedCurrent) {
    final direction = signedNotches > 0 ? 1 : -1;
    nextHz = (clampedCurrent + direction)
        .clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz);
  }
  return nextHz;
}

/// Steps a quantized EQ Frequency (`20..20000` Hz) for a desktop scroll-wheel
/// event (`scrollDeltaDy < 0` increases, `scrollDeltaDy > 0` decreases).
int stepMvaveEqFreqForScroll(
  int currentHz,
  double scrollDeltaDy, {
  bool fine = false,
}) {
  return stepMvaveEqFreqByNotches(
    currentHz,
    mvaveEqWheelSignedNotches(scrollDeltaDy),
    fine: fine,
  );
}

/// Steps a quantized EQ Gain (`-120..+120` tenths dB) by [signedNotches].
///
/// Normal mode steps by `0.5 dB` (`5` tenths) per notch; [fine] mode
/// (Shift+scroll) steps by `0.1 dB` (`1` tenth, exact hardware minimum).
int stepMvaveEqGainByNotches(
  int currentTenthsDb,
  int signedNotches, {
  bool fine = false,
}) {
  final clampedCurrent = currentTenthsDb.clamp(
    MvaveEqLimits.minGainTenthsDb,
    MvaveEqLimits.maxGainTenthsDb,
  );
  if (signedNotches == 0) return clampedCurrent;

  final stepTenths = fine
      ? MvaveEqLimits.gainWheelFineStepTenthsDb
      : MvaveEqLimits.gainWheelStepTenthsDb;
  return (clampedCurrent + signedNotches * stepTenths).clamp(
    MvaveEqLimits.minGainTenthsDb,
    MvaveEqLimits.maxGainTenthsDb,
  );
}

/// Steps a quantized EQ Gain (`-120..+120` tenths dB) for a desktop
/// scroll-wheel event (`0.5 dB` normal, `0.1 dB` fine).
int stepMvaveEqGainForScroll(
  int currentTenthsDb,
  double scrollDeltaDy, {
  bool fine = false,
}) {
  return stepMvaveEqGainByNotches(
    currentTenthsDb,
    mvaveEqWheelSignedNotches(scrollDeltaDy),
    fine: fine,
  );
}

/// Steps a quantized EQ Q (`1..160` tenths, i.e., `0.1..16.0`) by
/// [signedNotches].
///
/// Normal mode uses `0.04` normalized log-span per notch; [fine] mode
/// (Shift+scroll) steps by exact `±0.1` (`1` raw unit, hardware minimum).
int stepMvaveEqQByNotches(
  int currentQTenths,
  int signedNotches, {
  bool fine = false,
}) {
  final clampedCurrent =
      currentQTenths.clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
  if (signedNotches == 0) return clampedCurrent;

  if (fine) {
    return (clampedCurrent +
            signedNotches * MvaveEqLimits.qWheelFineStepTenths)
        .clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
  }

  final nextNorm = (mvaveEqQToNorm(clampedCurrent) +
          signedNotches * MvaveEqLimits.qWheelStepNorm)
      .clamp(0.0, 1.0);
  var nextQ = mvaveEqNormToQ(nextNorm);
  if (nextQ == clampedCurrent) {
    final direction = signedNotches > 0 ? 1 : -1;
    nextQ = (clampedCurrent + direction)
        .clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
  }
  return nextQ;
}

/// Steps a quantized EQ Q (`1..160` tenths, i.e., `0.1..16.0`) for a desktop
/// scroll-wheel event (`scrollDeltaDy < 0` increases Q, `scrollDeltaDy > 0`
/// decreases Q).
int stepMvaveEqQForScroll(
  int currentQTenths,
  double scrollDeltaDy, {
  bool fine = false,
}) {
  return stepMvaveEqQByNotches(
    currentQTenths,
    mvaveEqWheelSignedNotches(scrollDeltaDy),
    fine: fine,
  );
}

/// Computes the quantized Q in tenths (`1..160`) for a two-finger pinch scale
/// gesture: `newQ = (startQ / scale).clamp(0.1, 16.0)`.
///
/// Spreading fingers apart (`scale > 1.0`) lowers Q (wider bell); pinching
/// fingers together (`scale < 1.0`) raises Q (narrower bell).
int computeMvaveEqPinchQTenths({
  required double startQ,
  required double scale,
}) {
  const minQ = MvaveEqLimits.minQTenths / 10.0;
  const maxQ = MvaveEqLimits.maxQTenths / 10.0;
  if (!startQ.isFinite || !scale.isFinite || scale <= 0.0) {
    return (startQ.isFinite ? startQ * 10.0 : MvaveEqLimits.defaultPeakQTenths)
        .round()
        .clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
  }
  final nextQ = (startQ / scale).clamp(minQ, maxQ);
  return (nextQ * 10.0)
      .round()
      .clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
}

/// Immutable decoded model for one of the 9 M-Vave EQ bands (`index 0..8`).
class MvaveEqBand {
  const MvaveEqBand({
    required this.index,
    required this.type,
    required this.enabled,
    required this.frequencyHz,
    required this.gainTenthsDb,
    required this.qTenths,
  });

  /// 0-based band index (`0..8`): `[HPF, LowShelf, Peak1..5, HighShelf, LPF]`.
  final int index;

  /// Topology of this band.
  final MvaveEqBandType type;

  /// Whether this band is enabled (`bandEnable[index] != 0`).
  final bool enabled;

  /// Quantized frequency in Hz (`20..20000`).
  final int frequencyHz;

  /// Signed gain in tenths of a dB (`-120..+120` for shelves and peaks).
  final int gainTenthsDb;

  /// Quality factor Q in tenths (`1..160` for peaking bands).
  final int qTenths;

  /// 1-based band number (`1..9`).
  int get bandNumber => index + 1;

  /// True for low shelf, peak 1–5, and high shelf bands.
  bool get supportsGain =>
      type == MvaveEqBandType.lowShelf ||
      type == MvaveEqBandType.peaking ||
      type == MvaveEqBandType.highShelf;

  /// True only for peaking bands (`index 2..6`).
  bool get supportsQ => type == MvaveEqBandType.peaking;

  /// Gain in dB (`-12.0..+12.0`).
  double get gainDb => supportsGain ? gainTenthsDb / 10.0 : 0.0;

  /// Quality factor Q (`0.1..16.0` for peaking bands).
  double get q => supportsQ ? qTenths / 10.0 : BiquadFilter.butterworthQ;

  /// Compact label shown inside chips and tooltips.
  String get shortLabel => switch (index) {
        0 => 'HPF',
        1 => 'Low',
        2 => 'P1',
        3 => 'P2',
        4 => 'P3',
        5 => 'P4',
        6 => 'P5',
        7 => 'High',
        8 => 'LPF',
        _ => 'B${index + 1}',
      };

  /// Full readable label for the selected-band inspector.
  String get displayName => switch (index) {
        0 => 'Band 1 · High-Pass',
        1 => 'Band 2 · Low Shelf',
        2 => 'Band 3 · Peak 1',
        3 => 'Band 4 · Peak 2',
        4 => 'Band 5 · Peak 3',
        5 => 'Band 6 · Peak 4',
        6 => 'Band 7 · Peak 5',
        7 => 'Band 8 · High Shelf',
        8 => 'Band 9 · Low-Pass',
        _ => 'Band ${index + 1}',
      };

  /// Formatted frequency readout matching the quantized integer Hz value.
  String formatFrequency() => formatMvaveEqFreqHz(frequencyHz);

  /// Formatted signed gain readout (e.g., `+3.5 dB`, `0.0 dB`, `-2.0 dB`).
  String formatGainDb() => formatMvaveEqGainTenthsDb(gainTenthsDb);

  /// Formatted Q readout (e.g., `Q 1.0`, `Q 0.5`).
  String formatQ() => 'Q ${(qTenths / 10.0).toStringAsFixed(1)}';

  MvaveEqBand copyWith({
    bool? enabled,
    int? frequencyHz,
    int? gainTenthsDb,
    int? qTenths,
  }) {
    return MvaveEqBand(
      index: index,
      type: type,
      enabled: enabled ?? this.enabled,
      frequencyHz: (frequencyHz ?? this.frequencyHz)
          .clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz),
      gainTenthsDb: (gainTenthsDb ?? this.gainTenthsDb)
          .clamp(MvaveEqLimits.minGainTenthsDb, MvaveEqLimits.maxGainTenthsDb),
      qTenths: (qTenths ?? this.qTenths)
          .clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths),
    );
  }

  /// Builds the pure-Dart RBJ [BiquadFilter] corresponding to this band, or
  /// returns `null` when [enabled] is `false`.
  BiquadFilter? toBiquadFilter({
    double sampleRate = MvaveEqLimits.defaultSampleRate,
  }) {
    if (!enabled) {
      return null;
    }
    final freq = frequencyHz
        .clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz)
        .toDouble();
    return switch (type) {
      MvaveEqBandType.highPass => BiquadFilter.highPass(
          sampleRate: sampleRate,
          frequencyHz: freq,
        ),
      MvaveEqBandType.lowShelf => BiquadFilter.lowShelf(
          sampleRate: sampleRate,
          frequencyHz: freq,
          gainDb: gainTenthsDb / 10.0,
        ),
      MvaveEqBandType.peaking => BiquadFilter.peakingEQ(
          sampleRate: sampleRate,
          frequencyHz: freq,
          gainDb: gainTenthsDb / 10.0,
          q: (qTenths / 10.0).clamp(0.1, 16.0),
        ),
      MvaveEqBandType.highShelf => BiquadFilter.highShelf(
          sampleRate: sampleRate,
          frequencyHz: freq,
          gainDb: gainTenthsDb / 10.0,
        ),
      MvaveEqBandType.lowPass => BiquadFilter.lowPass(
          sampleRate: sampleRate,
          frequencyHz: freq,
        ),
    };
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MvaveEqBand &&
          other.index == index &&
          other.type == type &&
          other.enabled == enabled &&
          other.frequencyHz == frequencyHz &&
          other.gainTenthsDb == gainTenthsDb &&
          other.qTenths == qTenths;

  @override
  int get hashCode =>
      Object.hash(index, type, enabled, frequencyHz, gainTenthsDb, qTenths);
}

/// Formats an integer Hz value for compact chip and slider readouts.
String formatMvaveEqFreqHz(int hz) {
  if (hz >= 1000) {
    final khz = hz / 1000.0;
    if ((khz - khz.roundToDouble()).abs() < 0.005) {
      return '${khz.round()} kHz';
    }
    return '${khz.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '')} kHz';
  }
  return '$hz Hz';
}

/// Formats a signed tenths-of-dB integer (e.g., `+2.5 dB`, `0.0 dB`, `-4.0 dB`).
String formatMvaveEqGainTenthsDb(int tenthsDb) {
  final db = tenthsDb / 10.0;
  if (tenthsDb > 0) {
    return '+${db.toStringAsFixed(1)} dB';
  }
  if (tenthsDb < 0) {
    return '${db.toStringAsFixed(1)} dB';
  }
  return '0.0 dB';
}

/// Decodes all 9 bands (`[HPF, LowShelf, Peak1..5, HighShelf, LPF]`) from a
/// 40-byte [MvaveEqBlock].
List<MvaveEqBand> decodeMvaveEqBands(MvaveEqBlock block) {
  return List<MvaveEqBand>.unmodifiable(<MvaveEqBand>[
    MvaveEqBand(
      index: 0,
      type: MvaveEqBandType.highPass,
      enabled: block.bandEnable[0] != 0,
      frequencyHz: block.hpfFreqHz,
      gainTenthsDb: 0,
      qTenths: 7,
    ),
    MvaveEqBand(
      index: 1,
      type: MvaveEqBandType.lowShelf,
      enabled: block.bandEnable[1] != 0,
      frequencyHz: block.lowShelfFreqHz,
      gainTenthsDb: block.lowShelfGainTenthsDb,
      qTenths: 7,
    ),
    for (int p = 0; p < 5; p++)
      MvaveEqBand(
        index: 2 + p,
        type: MvaveEqBandType.peaking,
        enabled: block.bandEnable[2 + p] != 0,
        frequencyHz: block.peakFreqHz[p],
        gainTenthsDb: block.peakGainTenthsDb[p],
        qTenths: block.peakQRaw[p],
      ),
    MvaveEqBand(
      index: 7,
      type: MvaveEqBandType.highShelf,
      enabled: block.bandEnable[7] != 0,
      frequencyHz: block.highShelfFreqHz,
      gainTenthsDb: block.highShelfGainTenthsDb,
      qTenths: 7,
    ),
    MvaveEqBand(
      index: 8,
      type: MvaveEqBandType.lowPass,
      enabled: block.bandEnable[8] != 0,
      frequencyHz: block.lpfFreqHz,
      gainTenthsDb: 0,
      qTenths: 7,
    ),
  ]);
}

/// Returns a new [MvaveEqBlock] updating ONLY [updated]'s fields inside [base].
///
/// Guarantees `base.reservedByte` (`0x1C15`) and every other band's bytes are
/// preserved bit-identically.
MvaveEqBlock updateMvaveEqBand(MvaveEqBlock base, MvaveEqBand updated) {
  final nextEnable = List<int>.from(base.bandEnable);
  final nextPeakQ = List<int>.from(base.peakQRaw);
  final nextPeakGain = List<int>.from(base.peakGainTenthsDb);
  final nextPeakFreq = List<int>.from(base.peakFreqHz);
  var nextLowGain = base.lowShelfGainTenthsDb;
  var nextHighGain = base.highShelfGainTenthsDb;
  var nextLowFreq = base.lowShelfFreqHz;
  var nextHighFreq = base.highShelfFreqHz;
  var nextLpfFreq = base.lpfFreqHz;
  var nextHpfFreq = base.hpfFreqHz;

  final clampedFreq = updated.frequencyHz
      .clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz);
  final clampedGain = updated.gainTenthsDb
      .clamp(MvaveEqLimits.minGainTenthsDb, MvaveEqLimits.maxGainTenthsDb);
  final clampedQ =
      updated.qTenths.clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);

  nextEnable[updated.index] = updated.enabled ? 1 : 0;

  switch (updated.index) {
    case 0:
      nextHpfFreq = clampedFreq;
    case 1:
      nextLowFreq = clampedFreq;
      nextLowGain = clampedGain;
    case 2:
    case 3:
    case 4:
    case 5:
    case 6:
      final p = updated.index - 2;
      nextPeakFreq[p] = clampedFreq;
      nextPeakGain[p] = clampedGain;
      nextPeakQ[p] = clampedQ;
    case 7:
      nextHighFreq = clampedFreq;
      nextHighGain = clampedGain;
    case 8:
      nextLpfFreq = clampedFreq;
    default:
      throw RangeError.range(
        updated.index,
        0,
        MvaveEqLimits.bandCount - 1,
        'updated.index',
      );
  }

  return base.copyWith(
    bandEnable: nextEnable,
    peakQRaw: nextPeakQ,
    peakGainTenthsDb: nextPeakGain,
    lowShelfGainTenthsDb: nextLowGain,
    highShelfGainTenthsDb: nextHighGain,
    peakFreqHz: nextPeakFreq,
    lowShelfFreqHz: nextLowFreq,
    highShelfFreqHz: nextHighFreq,
    lpfFreqHz: nextLpfFreq,
    hpfFreqHz: nextHpfFreq,
  );
}

/// Human-readable change description for a single EQ band.
class MvaveEqBandDiff {
  const MvaveEqBandDiff({
    required this.bandIndex,
    required this.bandLabel,
    required this.summary,
  });

  final int bandIndex;
  final String bandLabel;
  final String summary;
}

/// Lists all bands whose decoded parameters differ between [before] and [after].
List<MvaveEqBandDiff> diffMvaveEqBlocks(
  MvaveEqBlock before,
  MvaveEqBlock after,
) {
  final a = decodeMvaveEqBands(before);
  final b = decodeMvaveEqBands(after);
  final diffs = <MvaveEqBandDiff>[];
  for (int i = 0; i < MvaveEqLimits.bandCount; i++) {
    final prev = a[i];
    final next = b[i];
    final parts = <String>[];
    if (prev.enabled != next.enabled) {
      parts.add(next.enabled ? 'On' : 'Off');
    }
    if (prev.frequencyHz != next.frequencyHz) {
      parts.add('${prev.formatFrequency()} -> ${next.formatFrequency()}');
    }
    if (prev.supportsGain && prev.gainTenthsDb != next.gainTenthsDb) {
      parts.add('${prev.formatGainDb()} -> ${next.formatGainDb()}');
    }
    if (prev.supportsQ && prev.qTenths != next.qTenths) {
      parts.add('${prev.formatQ()} -> ${next.formatQ()}');
    }
    if (parts.isNotEmpty) {
      diffs.add(
        MvaveEqBandDiff(
          bandIndex: i,
          bandLabel: prev.displayName,
          summary: parts.join(' · '),
        ),
      );
    }
  }
  return List<MvaveEqBandDiff>.unmodifiable(diffs);
}

/// Counts differing raw bytes between two 40-byte [MvaveEqBlock] instances.
int countDifferingEqBytes(MvaveEqBlock before, MvaveEqBlock after) {
  final a = before.rawBytes;
  final b = after.rawBytes;
  int count = 0;
  for (int i = 0; i < MvavePresetLayout.eqLength; i++) {
    if (a[i] != b[i]) {
      count++;
    }
  }
  return count;
}

/// Evaluated composite and optional selected-band magnitude response data for
/// rendering the 9-band parametric EQ graph.
class MvaveEqCurveData {
  const MvaveEqCurveData({
    required this.minFrequencyHz,
    required this.maxFrequencyHz,
    required this.compositePoints,
    this.selectedBandPoints,
  });

  final double minFrequencyHz;
  final double maxFrequencyHz;
  final List<FrequencyResponsePoint> compositePoints;
  final List<FrequencyResponsePoint>? selectedBandPoints;
}

/// Evaluates the composite magnitude response (enabled bands only) and the
/// optional selected-band highlight curve across `20 Hz..20,000 Hz`.
MvaveEqCurveData computeMvaveEqCurve(
  MvaveEqBlock eq, {
  int? selectedBandIndex,
  double sampleRate = MvaveEqLimits.defaultSampleRate,
  int pointCount = BiquadResponse.defaultPointCount,
}) {
  final bands = decodeMvaveEqBands(eq);
  final activeFilters = <BiquadFilter>[];
  BiquadFilter? selectedFilter;

  for (final band in bands) {
    final filter = band.toBiquadFilter(sampleRate: sampleRate);
    if (filter != null) {
      activeFilters.add(filter);
      if (selectedBandIndex != null && band.index == selectedBandIndex) {
        selectedFilter = filter;
      }
    }
  }

  const minFreq = 20.0;
  final maxFreq = math.min(20000.0, sampleRate * 0.49);
  final logRatio = math.log(maxFreq / minFreq);
  final last = pointCount - 1;

  final compositePoints = <FrequencyResponsePoint>[];
  final selectedPoints =
      selectedFilter != null ? <FrequencyResponsePoint>[] : null;

  for (int i = 0; i < pointCount; i++) {
    final freq = i == 0
        ? minFreq
        : (i == last
            ? maxFreq
            : minFreq * math.exp(logRatio * (i / last)));
    final compDb = activeFilters.isEmpty
        ? 0.0
        : BiquadResponse.cascadeMagnitudeDb(
            activeFilters,
            frequencyHz: freq,
            sampleRate: sampleRate,
            floorDb: -36.0,
          );
    compositePoints.add(
      FrequencyResponsePoint(
        frequencyHz: freq,
        magnitudeDb: compDb.isFinite ? compDb : 0.0,
      ),
    );
    if (selectedFilter != null && selectedPoints != null) {
      final selDb = BiquadResponse.magnitudeDb(
        selectedFilter,
        frequencyHz: freq,
        sampleRate: sampleRate,
        floorDb: -36.0,
      );
      selectedPoints.add(
        FrequencyResponsePoint(
          frequencyHz: freq,
          magnitudeDb: selDb.isFinite ? selDb : 0.0,
        ),
      );
    }
  }

  return MvaveEqCurveData(
    minFrequencyHz: minFreq,
    maxFrequencyHz: maxFreq,
    compositePoints: List<FrequencyResponsePoint>.unmodifiable(compositePoints),
    selectedBandPoints: selectedPoints != null
        ? List<FrequencyResponsePoint>.unmodifiable(selectedPoints)
        : null,
  );
}

/// Coalescing async throttler preventing SysEx flooding during interactive
/// 2D node/slider drags while guaranteeing the final value is delivered.
class MvaveEqPreviewThrottler<T> {
  MvaveEqPreviewThrottler({
    required this.onSend,
    this.interval = const Duration(milliseconds: 120),
    this.onError,
  });

  final Future<void> Function(T value) onSend;
  final Duration interval;
  final void Function(Object error)? onError;

  Timer? _timer;
  bool _inFlight = false;
  bool _hasPending = false;
  T? _pendingValue;
  bool _disposed = false;
  int _generation = 0;

  /// True while a send is in flight or queued.
  bool get hasActivity => _inFlight || _hasPending;

  /// Queues [value] for throttled delivery. Replaces any unsent pending value
  /// so rapid drags coalesce down to the latest state.
  void schedule(T value) {
    if (_disposed) return;
    _pendingValue = value;
    _hasPending = true;
    if (_inFlight || _timer != null) {
      return;
    }
    _timer = Timer(interval, _flush);
  }

  /// Drops any queued unsent value without affecting an in-flight call.
  void cancel() {
    _generation++;
    _timer?.cancel();
    _timer = null;
    _hasPending = false;
    _pendingValue = null;
  }

  /// Permanently cancels pending work and prevents future sends.
  void dispose() {
    _disposed = true;
    cancel();
  }

  Future<void> _flush() async {
    _timer = null;
    if (_disposed || _inFlight || !_hasPending) {
      return;
    }
    final value = _pendingValue as T;
    _pendingValue = null;
    _hasPending = false;
    _inFlight = true;
    final gen = _generation;

    try {
      await onSend(value);
    } catch (e) {
      if (!_disposed && gen == _generation) {
        onError?.call(e);
      }
    } finally {
      _inFlight = false;
      if (!_disposed && _hasPending && _timer == null) {
        _timer = Timer(interval, _flush);
      }
    }
  }
}


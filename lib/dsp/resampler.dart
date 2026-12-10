import 'dart:math' as math;
import 'dart:typed_data';

/// High-quality pure-Dart Kaiser-windowed sinc sample-rate converter with
/// band-limited anti-aliasing low-pass filtering below Nyquist.
class WindowedSincResampler {
  const WindowedSincResampler({
    this.lobes = 32,
    this.kaiserBeta = 8.0,
    this.cutoffRatio = 0.925,
  });

  /// Number of sinc zero-crossings (lobes) on each side of the kernel center.
  final int lobes;

  /// Kaiser window shape parameter controlling stopband attenuation (~80 dB at
  /// `kaiserBeta = 8.0`).
  final double kaiserBeta;

  /// Low-pass cutoff fraction of Nyquist (must be in `(0.0, 1.0]`). Setting
  /// slightly below `1.0` leaves transition bandwidth so aliasing is attenuated
  /// before folding back at Nyquist.
  final double cutoffRatio;

  /// Resamples [input] from [inputSampleRate] to [targetSampleRate].
  ///
  /// Bypasses resampling and returns an exact copy of [input] when
  /// `inputSampleRate == targetSampleRate`.
  Float64List resample(
    Float64List input, {
    required int inputSampleRate,
    required int targetSampleRate,
  }) {
    if (inputSampleRate < 1) {
      throw ArgumentError.value(
        inputSampleRate,
        'inputSampleRate',
        'Input sample rate must be positive.',
      );
    }
    if (targetSampleRate < 1) {
      throw ArgumentError.value(
        targetSampleRate,
        'targetSampleRate',
        'Target sample rate must be positive.',
      );
    }
    if (lobes < 1) {
      throw ArgumentError.value(lobes, 'lobes', 'Lobes must be positive.');
    }
    if (cutoffRatio <= 0.0 || cutoffRatio > 1.0) {
      throw ArgumentError.value(
        cutoffRatio,
        'cutoffRatio',
        'Cutoff ratio must be in (0.0, 1.0].',
      );
    }

    if (input.isEmpty) {
      return Float64List(0);
    }

    if (inputSampleRate == targetSampleRate) {
      return Float64List.fromList(input);
    }

    final inputLength = input.length;
    final step = inputSampleRate / targetSampleRate;
    final outputLength = math.max(
      1,
      (inputLength * targetSampleRate / inputSampleRate).round(),
    );
    final output = Float64List(outputLength);

    // Band-limited sinc scale factor:
    // - Downsampling: low-pass below output Nyquist (target / input * cutoffRatio)
    // - Upsampling: anti-imaging low-pass below input Nyquist (cutoffRatio)
    final double scale = targetSampleRate < inputSampleRate
        ? (targetSampleRate / inputSampleRate) * cutoffRatio
        : cutoffRatio;

    // Extend kernel half-width inversely with scale so it always spans [lobes]
    // zero-crossings of the low-pass sinc kernel.
    final double halfWidth = lobes / scale;
    final double invHalfWidth = 1.0 / halfWidth;
    final double invI0Beta = 1.0 / _besselI0(kaiserBeta);

    for (int outIdx = 0; outIdx < outputLength; outIdx++) {
      final double center = outIdx * step;
      final int firstTap = (center - halfWidth).ceil();
      final int lastTap = (center + halfWidth).floor();

      double weightedSum = 0.0;
      double totalWeight = 0.0;

      for (int tap = firstTap; tap <= lastTap; tap++) {
        final double dist = center - tap;
        final double normPos = dist * invHalfWidth;
        final double windowArg = 1.0 - normPos * normPos;
        if (windowArg <= 0.0) {
          continue;
        }

        final double window =
            _besselI0(kaiserBeta * math.sqrt(windowArg)) * invI0Beta;
        final double sincVal = _sinc(scale * dist);
        final double weight = sincVal * window;

        totalWeight += weight;
        if (tap >= 0 && tap < inputLength) {
          weightedSum += input[tap] * weight;
        }
      }

      output[outIdx] = totalWeight != 0.0 ? weightedSum / totalWeight : 0.0;
    }

    return output;
  }

  static double _sinc(double x) {
    if (x.abs() < 1e-12) {
      return 1.0;
    }
    final double piX = math.pi * x;
    return math.sin(piX) / piX;
  }

  /// Modified Bessel function of the first kind of order zero, I_0(x).
  static double _besselI0(double x) {
    double sum = 1.0;
    double term = 1.0;
    final double halfX = x * 0.5;
    final double halfXSq = halfX * halfX;
    for (int k = 1; k <= 32; k++) {
      term *= halfXSq / (k * k);
      sum += term;
      if (term < sum * 1e-15) {
        break;
      }
    }
    return sum;
  }
}


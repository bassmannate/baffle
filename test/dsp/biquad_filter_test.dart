import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/biquad_filter.dart';
import 'package:flutter_test/flutter_test.dart';

Float64List _generateSine({
  required double frequencyHz,
  required double sampleRate,
  required int length,
  double amplitude = 0.5,
}) {
  final out = Float64List(length);
  for (int i = 0; i < length; i++) {
    out[i] = amplitude * math.sin(2.0 * math.pi * frequencyHz * i / sampleRate);
  }
  return out;
}

double _steadyStateRms(List<double> samples, {required int skipSamples}) {
  double sumSq = 0.0;
  final count = samples.length - skipSamples;
  for (int i = skipSamples; i < samples.length; i++) {
    sumSq += samples[i] * samples[i];
  }
  return math.sqrt(sumSq / count);
}

double _gainDb(List<double> input, List<double> output, {required int skip}) {
  final inRms = _steadyStateRms(input, skipSamples: skip);
  final outRms = _steadyStateRms(output, skipSamples: skip);
  return 20.0 * (math.log(outRms / inRms) / math.ln10);
}

void main() {
  const sampleRate = 44100.0;

  group('ToneShapingSettings', () {
    test('defaults to bypassed and applyToneShaping returns bit-identical samples', () {
      const settings = ToneShapingSettings();
      expect(settings.isBypassed, isTrue);
      expect(settings.activeStageCount, 0);
      expect(settings.describeActiveSummary(), 'bypassed');

      final input = Float64List.fromList(<double>[
        0.0,
        0.1234567890123456,
        -0.9876543210987654,
        0.5,
        -0.25,
        1e-9,
      ]);

      final output = applyToneShaping(input, sampleRate, settings);
      expect(identical(output, input), isTrue);
      for (int i = 0; i < input.length; i++) {
        expect(output[i], equals(input[i]));
      }
    });

    test('JSON round-trips cleanly and defaults missing or invalid fields', () {
      const configured = ToneShapingSettings(
        hpfEnabled: true,
        hpfHz: 110.0,
        lpfEnabled: true,
        lpfHz: 7500.0,
        lowShelfGainDb: -3.5,
        lowShelfHz: 140.0,
        lowShelfSlope: 0.85,
        midGainDb: 4.0,
        midHz: 1250.0,
        midQ: 1.8,
        highShelfGainDb: 2.5,
        highShelfHz: 4500.0,
        highShelfSlope: 0.9,
      );

      expect(configured.isBypassed, isFalse);
      expect(configured.activeStageCount, 5);
      expect(configured.describeActiveSummary(), contains('HPF=110Hz'));
      expect(configured.describeActiveSummary(), contains('LPF=7500Hz'));

      final decoded = ToneShapingSettings.fromJson(configured.toJson());
      expect(decoded, equals(configured));

      // Missing fields default to bypassed.
      final fromEmpty = ToneShapingSettings.fromJson(const <String, dynamic>{});
      expect(fromEmpty, equals(ToneShapingSettings.bypassed));
      expect(fromEmpty.isBypassed, isTrue);

      // Partial fields with invalid/non-finite values safely fall back.
      final fromPartial = ToneShapingSettings.fromJson(<String, dynamic>{
        'hpfEnabled': true,
        'hpfHz': double.nan,
        'midGainDb': 3.0,
        'midQ': 'not_a_number',
        'highShelfGainDb': double.infinity,
      });
      expect(fromPartial.hpfEnabled, isTrue);
      expect(fromPartial.hpfHz, ToneShapingSettings.defaultHpfHz);
      expect(fromPartial.midGainDb, 3.0);
      expect(fromPartial.midQ, ToneShapingSettings.defaultMidQ);
      expect(fromPartial.highShelfGainDb, 0.0);
    });
  });

  group('BiquadFilter frequency response', () {
    test('HPF strongly attenuates 30 Hz at 200 Hz cutoff and passes 2 kHz near 0 dB', () {
      const length = 8820; // 200 ms @ 44.1 kHz
      const skip = 2205;

      final lowSine = _generateSine(
        frequencyHz: 30.0,
        sampleRate: sampleRate,
        length: length,
      );
      final highSine = _generateSine(
        frequencyHz: 2000.0,
        sampleRate: sampleRate,
        length: length,
      );

      const settings = ToneShapingSettings(hpfEnabled: true, hpfHz: 200.0);

      final lowOut = applyToneShaping(lowSine, sampleRate, settings);
      final highOut = applyToneShaping(highSine, sampleRate, settings);

      final lowGainDb = _gainDb(lowSine, lowOut, skip: skip);
      final highGainDb = _gainDb(highSine, highOut, skip: skip);

      // 2nd-order Butterworth HPF at 200 Hz: 30 Hz is ~2.74 octaves below -> ~-33 dB.
      expect(lowGainDb, lessThan(-25.0));
      // 2 kHz is 1 decade above 200 Hz -> ~0.0 dB.
      expect(highGainDb, closeTo(0.0, 0.25));
    });

    test('LPF strongly attenuates 12 kHz at 2 kHz cutoff and passes 200 Hz near 0 dB', () {
      const length = 8820;
      const skip = 2205;

      final lowSine = _generateSine(
        frequencyHz: 200.0,
        sampleRate: sampleRate,
        length: length,
      );
      final highSine = _generateSine(
        frequencyHz: 12000.0,
        sampleRate: sampleRate,
        length: length,
      );

      const settings = ToneShapingSettings(lpfEnabled: true, lpfHz: 2000.0);

      final lowOut = applyToneShaping(lowSine, sampleRate, settings);
      final highOut = applyToneShaping(highSine, sampleRate, settings);

      final lowGainDb = _gainDb(lowSine, lowOut, skip: skip);
      final highGainDb = _gainDb(highSine, highOut, skip: skip);

      // 200 Hz is 1 decade below 2 kHz -> ~0.0 dB.
      expect(lowGainDb, closeTo(0.0, 0.25));
      // 12 kHz is > 2.5 octaves above 2 kHz (plus bilinear warping) -> strongly attenuated.
      expect(highGainDb, lessThan(-28.0));
    });

    test('lowShelf, peakingEQ, and highShelf boost and cut in expected directions', () {
      const length = 8820;
      const skip = 2205;

      final bassSine = _generateSine(
        frequencyHz: 60.0,
        sampleRate: sampleRate,
        length: length,
      );
      final midSine = _generateSine(
        frequencyHz: 1000.0,
        sampleRate: sampleRate,
        length: length,
      );
      final trebleSine = _generateSine(
        frequencyHz: 10000.0,
        sampleRate: sampleRate,
        length: length,
      );

      // Low shelf +6 dB / -6 dB at 200 Hz
      final lowBoost = applyToneShaping(
        bassSine,
        sampleRate,
        const ToneShapingSettings(lowShelfGainDb: 6.0, lowShelfHz: 200.0),
      );
      final lowCut = applyToneShaping(
        bassSine,
        sampleRate,
        const ToneShapingSettings(lowShelfGainDb: -6.0, lowShelfHz: 200.0),
      );
      expect(_gainDb(bassSine, lowBoost, skip: skip), closeTo(6.0, 0.8));
      expect(_gainDb(bassSine, lowCut, skip: skip), closeTo(-6.0, 0.8));

      // Mid peaking +6 dB / -6 dB at 1 kHz, Q = 1.5
      final midBoost = applyToneShaping(
        midSine,
        sampleRate,
        const ToneShapingSettings(midGainDb: 6.0, midHz: 1000.0, midQ: 1.5),
      );
      final midCut = applyToneShaping(
        midSine,
        sampleRate,
        const ToneShapingSettings(midGainDb: -6.0, midHz: 1000.0, midQ: 1.5),
      );
      expect(_gainDb(midSine, midBoost, skip: skip), closeTo(6.0, 0.35));
      expect(_gainDb(midSine, midCut, skip: skip), closeTo(-6.0, 0.35));

      // High shelf +6 dB / -6 dB at 3 kHz
      final highBoost = applyToneShaping(
        trebleSine,
        sampleRate,
        const ToneShapingSettings(highShelfGainDb: 6.0, highShelfHz: 3000.0),
      );
      final highCut = applyToneShaping(
        trebleSine,
        sampleRate,
        const ToneShapingSettings(highShelfGainDb: -6.0, highShelfHz: 3000.0),
      );
      expect(_gainDb(trebleSine, highBoost, skip: skip), closeTo(6.0, 0.8));
      expect(_gainDb(trebleSine, highCut, skip: skip), closeTo(-6.0, 0.8));

      // Every output sample stays finite with zero NaN/Infinity.
      for (final series in <List<double>>[
        lowBoost,
        lowCut,
        midBoost,
        midCut,
        highBoost,
        highCut,
      ]) {
        expect(series.every((s) => s.isFinite), isTrue);
      }
    });
  });

  group('BiquadFilter stability & edge cases', () {
    test('clamps extreme frequencies near DC and Nyquist safely', () {
      final lowClamped = BiquadFilter.clampFrequency(0.001, sampleRate);
      final highClamped = BiquadFilter.clampFrequency(999999.0, sampleRate);
      expect(lowClamped, greaterThan(10.0));
      expect(highClamped, lessThan(sampleRate * 0.48));

      // Constructing filters at extreme frequencies succeeds and stays stable.
      final extremeSettings = const ToneShapingSettings(
        hpfEnabled: true,
        hpfHz: 0.1,
        lpfEnabled: true,
        lpfHz: 40000.0,
        lowShelfGainDb: 12.0,
        lowShelfHz: 1.0,
        midGainDb: -12.0,
        midHz: 30000.0,
        midQ: 4.0,
        highShelfGainDb: 12.0,
        highShelfHz: 35000.0,
      );

      final impulse = Float64List(4096);
      impulse[0] = 1.0;

      final out = applyToneShaping(impulse, sampleRate, extremeSettings);
      expect(out.every((s) => s.isFinite), isTrue);
      expect(out.last.abs(), lessThan(1e-2));
    });

    test('impulse response decays stably to near zero across all filter types', () {
      final filters = <BiquadFilter>[
        BiquadFilter.highPass(sampleRate: sampleRate, frequencyHz: 120.0),
        BiquadFilter.lowPass(sampleRate: sampleRate, frequencyHz: 6000.0),
        BiquadFilter.lowShelf(
          sampleRate: sampleRate,
          frequencyHz: 120.0,
          gainDb: 9.0,
        ),
        BiquadFilter.peakingEQ(
          sampleRate: sampleRate,
          frequencyHz: 1000.0,
          gainDb: 12.0,
          q: 3.0,
        ),
        BiquadFilter.highShelf(
          sampleRate: sampleRate,
          frequencyHz: 4000.0,
          gainDb: -9.0,
        ),
      ];

      for (final filter in filters) {
        final response = Float64List(8192);
        response[0] = 1.0;
        filter.processInPlace(response);

        expect(response.every((s) => s.isFinite), isTrue);
        // Tail energy at ~185 ms must have decayed cleanly.
        double tailPeak = 0.0;
        for (int i = response.length - 256; i < response.length; i++) {
          final mag = response[i].abs();
          if (mag > tailPeak) tailPeak = mag;
        }
        expect(tailPeak, lessThan(1e-4));
      }
    });

    test('rejects non-finite filter parameters and sanitizes non-finite samples', () {
      expect(
        () => BiquadFilter.highPass(sampleRate: sampleRate, frequencyHz: double.nan),
        throwsArgumentError,
      );
      expect(
        () => BiquadFilter.lowPass(
          sampleRate: double.infinity,
          frequencyHz: 1000.0,
        ),
        throwsArgumentError,
      );
      expect(
        () => BiquadFilter.peakingEQ(
          sampleRate: sampleRate,
          frequencyHz: 1000.0,
          gainDb: double.nan,
        ),
        throwsArgumentError,
      );
      expect(
        () => applyToneShaping(
          Float64List(16),
          sampleRate,
          const ToneShapingSettings(midGainDb: double.nan),
        ),
        throwsArgumentError,
      );

      // Non-finite input samples are sanitized to 0.0 without poisoning state.
      final filter = BiquadFilter.lowPass(
        sampleRate: sampleRate,
        frequencyHz: 4000.0,
      );
      final dirty = <double>[0.5, double.nan, double.infinity, double.negativeInfinity, 0.25];
      filter.processInPlace(dirty);
      expect(dirty.every((s) => s.isFinite), isTrue);
    });
  });
}


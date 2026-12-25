import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/biquad_filter.dart';
import 'package:baffle/dsp/biquad_response.dart';
import 'package:flutter_test/flutter_test.dart';

Float64List _generateSine({
  required double frequencyHz,
  required double sampleRate,
  required int length,
}) {
  final out = Float64List(length);
  for (int i = 0; i < length; i++) {
    out[i] = 0.5 * math.sin(2.0 * math.pi * frequencyHz * i / sampleRate);
  }
  return out;
}

double _steadyStateGainDb(
  List<double> input,
  List<double> output, {
  required int skip,
}) {
  double inSq = 0.0;
  double outSq = 0.0;
  for (int i = skip; i < input.length; i++) {
    inSq += input[i] * input[i];
    outSq += output[i] * output[i];
  }
  return 10.0 * (math.log(outSq / inSq) / math.ln10);
}

void main() {
  const sampleRate = 44100.0;

  group('BiquadResponse', () {
    test('neutral/bypassed ToneShapingSettings yields ~0.0 dB flat across sweep', () {
      final curve = BiquadResponse.computeCurve(
        settings: ToneShapingSettings.bypassed,
        sampleRate: sampleRate,
      );

      expect(curve.isBypassed, isTrue);
      expect(curve.points.length, BiquadResponse.defaultPointCount);
      expect(curve.minFrequencyHz, closeTo(20.0, 1e-6));
      expect(curve.maxFrequencyHz, closeTo(20000.0, 1e-6));
      expect(curve.points.first.frequencyHz, closeTo(20.0, 1e-6));
      expect(curve.points.last.frequencyHz, closeTo(20000.0, 1e-6));

      for (int i = 0; i < curve.points.length; i++) {
        final pt = curve.points[i];
        expect(pt.frequencyHz.isFinite, isTrue);
        expect(pt.magnitudeDb, closeTo(0.0, 1e-9));
        if (i > 0) {
          expect(pt.frequencyHz, greaterThan(curve.points[i - 1].frequencyHz));
        }
      }
    });

    test('caps upper sweep frequency at sampleRate / 2 for lower sample rates', () {
      final curve = BiquadResponse.computeCurve(
        settings: ToneShapingSettings.bypassed,
        sampleRate: 22050.0,
      );

      expect(curve.maxFrequencyHz, closeTo(11025.0, 1e-6));
      expect(curve.points.last.frequencyHz, closeTo(11025.0, 1e-6));
    });

    test('HPF attenuates lows, hits ~-3 dB at cutoff, and passes highs near 0 dB', () {
      const settings = ToneShapingSettings(hpfEnabled: true, hpfHz: 200.0);

      final at30 = BiquadResponse.toneShapingMagnitudeDb(
        settings,
        frequencyHz: 30.0,
        sampleRate: sampleRate,
      );
      final atCutoff = BiquadResponse.toneShapingMagnitudeDb(
        settings,
        frequencyHz: 200.0,
        sampleRate: sampleRate,
      );
      final at2k = BiquadResponse.toneShapingMagnitudeDb(
        settings,
        frequencyHz: 2000.0,
        sampleRate: sampleRate,
      );

      expect(at30, lessThan(-28.0));
      expect(atCutoff, closeTo(-3.01, 0.15));
      expect(at2k, closeTo(0.0, 0.15));
    });

    test('LPF passes lows near 0 dB, hits ~-3 dB at cutoff, and attenuates highs', () {
      const settings = ToneShapingSettings(lpfEnabled: true, lpfHz: 2000.0);

      final at100 = BiquadResponse.toneShapingMagnitudeDb(
        settings,
        frequencyHz: 100.0,
        sampleRate: sampleRate,
      );
      final atCutoff = BiquadResponse.toneShapingMagnitudeDb(
        settings,
        frequencyHz: 2000.0,
        sampleRate: sampleRate,
      );
      final at12k = BiquadResponse.toneShapingMagnitudeDb(
        settings,
        frequencyHz: 12000.0,
        sampleRate: sampleRate,
      );

      expect(at100, closeTo(0.0, 0.15));
      expect(atCutoff, closeTo(-3.01, 0.15));
      expect(at12k, lessThan(-28.0));
    });

    test('Mid Peaking EQ boosts and cuts at center Hz and returns toward 0 dB away from center', () {
      const boost = ToneShapingSettings(
        midGainDb: 6.0,
        midHz: 1000.0,
        midQ: 1.5,
      );
      const cut = ToneShapingSettings(
        midGainDb: -6.0,
        midHz: 1000.0,
        midQ: 1.5,
      );

      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          boost,
          frequencyHz: 1000.0,
          sampleRate: sampleRate,
        ),
        closeTo(6.0, 0.05),
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          boost,
          frequencyHz: 40.0,
          sampleRate: sampleRate,
        ),
        closeTo(0.0, 0.15),
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          boost,
          frequencyHz: 14000.0,
          sampleRate: sampleRate,
        ),
        closeTo(0.0, 0.15),
      );

      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          cut,
          frequencyHz: 1000.0,
          sampleRate: sampleRate,
        ),
        closeTo(-6.0, 0.05),
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          cut,
          frequencyHz: 40.0,
          sampleRate: sampleRate,
        ),
        closeTo(0.0, 0.15),
      );
    });

    test('Low Shelf and High Shelf move target bands toward configured gain', () {
      const lowBoost = ToneShapingSettings(
        lowShelfGainDb: 6.0,
        lowShelfHz: 150.0,
      );
      const lowCut = ToneShapingSettings(
        lowShelfGainDb: -6.0,
        lowShelfHz: 150.0,
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          lowBoost,
          frequencyHz: 30.0,
          sampleRate: sampleRate,
        ),
        closeTo(6.0, 0.25),
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          lowBoost,
          frequencyHz: 10000.0,
          sampleRate: sampleRate,
        ),
        closeTo(0.0, 0.1),
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          lowCut,
          frequencyHz: 30.0,
          sampleRate: sampleRate,
        ),
        closeTo(-6.0, 0.25),
      );

      const highBoost = ToneShapingSettings(
        highShelfGainDb: 6.0,
        highShelfHz: 4000.0,
      );
      const highCut = ToneShapingSettings(
        highShelfGainDb: -6.0,
        highShelfHz: 4000.0,
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          highBoost,
          frequencyHz: 15000.0,
          sampleRate: sampleRate,
        ),
        closeTo(6.0, 0.3),
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          highBoost,
          frequencyHz: 60.0,
          sampleRate: sampleRate,
        ),
        closeTo(0.0, 0.1),
      );
      expect(
        BiquadResponse.toneShapingMagnitudeDb(
          highCut,
          frequencyHz: 15000.0,
          sampleRate: sampleRate,
        ),
        closeTo(-6.0, 0.3),
      );
    });

    test('analytical curve matches steady-state applyToneShaping sine response', () {
      const settings = ToneShapingSettings(
        hpfEnabled: true,
        hpfHz: 100.0,
        lpfEnabled: true,
        lpfHz: 6000.0,
        lowShelfGainDb: 3.0,
        midGainDb: -4.5,
        midHz: 1200.0,
        midQ: 1.6,
        highShelfGainDb: 2.5,
      );

      for (final freq in const <double>[80.0, 400.0, 1200.0, 4500.0, 10000.0]) {
        final sine = _generateSine(
          frequencyHz: freq,
          sampleRate: sampleRate,
          length: 12000,
        );
        final processed = applyToneShaping(sine, sampleRate, settings);
        final measuredDb = _steadyStateGainDb(sine, processed, skip: 4000);
        final predictedDb = BiquadResponse.toneShapingMagnitudeDb(
          settings,
          frequencyHz: freq,
          sampleRate: sampleRate,
        );
        expect(predictedDb, closeTo(measuredDb, 0.2));
      }
    });

    test('produces strictly finite dB values at DC, Nyquist, and extreme settings', () {
      const extremeCut = ToneShapingSettings(
        hpfEnabled: true,
        hpfHz: ToneShapingSettings.maxHpfHz,
        lpfEnabled: true,
        lpfHz: ToneShapingSettings.minLpfHz,
        lowShelfGainDb: ToneShapingSettings.minGainDb,
        midGainDb: ToneShapingSettings.minGainDb,
        midHz: ToneShapingSettings.minMidHz,
        midQ: ToneShapingSettings.maxMidQ,
        highShelfGainDb: ToneShapingSettings.minGainDb,
      );
      const extremeBoost = ToneShapingSettings(
        hpfEnabled: true,
        hpfHz: ToneShapingSettings.minHpfHz,
        lpfEnabled: true,
        lpfHz: ToneShapingSettings.maxLpfHz,
        lowShelfGainDb: ToneShapingSettings.maxGainDb,
        midGainDb: ToneShapingSettings.maxGainDb,
        midHz: ToneShapingSettings.maxMidHz,
        midQ: ToneShapingSettings.minMidQ,
        highShelfGainDb: ToneShapingSettings.maxGainDb,
      );

      for (final settings in const <ToneShapingSettings>[
        extremeCut,
        extremeBoost,
      ]) {
        final curve = BiquadResponse.computeCurve(
          settings: settings,
          sampleRate: sampleRate,
          pointCount: 200,
        );
        for (final pt in curve.points) {
          expect(pt.frequencyHz.isFinite, isTrue);
          expect(pt.magnitudeDb.isFinite, isTrue);
          expect(pt.magnitudeDb.isNaN, isFalse);
          expect(pt.magnitudeDb, greaterThanOrEqualTo(BiquadResponse.defaultFloorDb));
        }

        final atDc = BiquadResponse.toneShapingMagnitudeDb(
          settings,
          frequencyHz: 0.0,
          sampleRate: sampleRate,
        );
        final atNyquist = BiquadResponse.toneShapingMagnitudeDb(
          settings,
          frequencyHz: sampleRate * 0.5,
          sampleRate: sampleRate,
        );
        expect(atDc.isFinite, isTrue);
        expect(atNyquist.isFinite, isTrue);
      }
    });
  });
}


import 'dart:typed_data';

import 'package:baffle/dsp/waveform_preview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WaveformPreview', () {
    test('handles empty sample array cleanly with safe silence formatting', () {
      final preview = WaveformPreview.build(
        const <double>[],
        sampleRate: 44100,
        bucketCount: 160,
      );

      expect(preview.isEmpty, isTrue);
      expect(preview.buckets, isEmpty);
      expect(preview.stats.sampleCount, 0);
      expect(preview.stats.durationMs, 0.0);
      expect(preview.stats.peakLinear, 0.0);
      expect(preview.stats.peakDbFs, isNull);
      expect(preview.stats.isSilent, isTrue);
      expect(preview.stats.formatPeakDbFs(), 'Silent');
      expect(preview.stats.formatSummary(), '0 smp · 0.0 ms · Silent');
      expect(preview.stats.formatSummary(), isNot(contains('Infinity')));
      expect(preview.stats.formatSummary(), isNot(contains('NaN')));
    });

    test('handles non-positive bucket count gracefully', () {
      final buckets = WaveformPreview.computeBuckets(
        const <double>[0.1, -0.2, 0.5],
        bucketCount: 0,
      );
      expect(buckets, isEmpty);
    });

    test('preserves exact samples when input has fewer samples than buckets', () {
      final input = <double>[-0.75, 0.0, 0.25, 0.9, -0.1];
      final buckets = WaveformPreview.computeBuckets(input, bucketCount: 120);

      expect(buckets.length, input.length);
      for (int i = 0; i < input.length; i++) {
        expect(buckets[i].min, input[i]);
        expect(buckets[i].max, input[i]);
      }
    });

    test('preserves exact min/max peaks across 1024-sample SonicIR and 2048-sample M-Vave buffers', () {
      // 1,024-sample SonicIR buffer with sharp positive and negative spikes.
      final sonicIr = Float64List(1024);
      sonicIr[17] = 0.9440608762859234; // ~ -0.5 dBFS
      sonicIr[511] = -0.8125;
      sonicIr[900] = 0.33;

      final sonicPreview = WaveformPreview.build(
        sonicIr,
        sampleRate: 44100,
        bucketCount: 128,
      );
      expect(sonicPreview.buckets.length, 128);
      final sonicGlobalMax = sonicPreview.buckets
          .map((b) => b.max)
          .reduce((a, b) => a > b ? a : b);
      final sonicGlobalMin = sonicPreview.buckets
          .map((b) => b.min)
          .reduce((a, b) => a < b ? a : b);
      expect(sonicGlobalMax, closeTo(0.9440608762859234, 1e-12));
      expect(sonicGlobalMin, closeTo(-0.8125, 1e-12));
      expect(sonicPreview.stats.sampleCount, 1024);
      expect(sonicPreview.stats.durationMs, closeTo(1024 * 1000.0 / 44100.0, 1e-9));
      expect(sonicPreview.stats.peakDbFs, closeTo(-0.5, 0.01));
      expect(
        sonicPreview.stats.formatSummary(),
        '1,024 smp · 23.2 ms · -0.5 dBFS',
      );

      // 2,048-sample M-Vave IR buffer.
      final mvaveIr = Float64List(2048);
      mvaveIr[0] = 0.5;
      mvaveIr[2047] = -0.5;
      final mvavePreview = WaveformPreview.build(
        mvaveIr,
        sampleRate: 44100,
        bucketCount: 180,
      );
      expect(mvavePreview.buckets.length, 180);
      expect(mvavePreview.buckets.first.max, 0.5);
      expect(mvavePreview.buckets.last.min, -0.5);
      expect(mvavePreview.stats.sampleCount, 2048);
      expect(mvavePreview.stats.durationMs, closeTo(2048 * 1000.0 / 44100.0, 1e-9));
      expect(mvavePreview.stats.peakDbFs, closeTo(-6.0206, 0.005));
      expect(
        mvavePreview.stats.formatSummary(),
        '2,048 smp · 46.4 ms · -6.0 dBFS',
      );
    });

    test('guards all-zero silence so peak dBFS never emits -Infinity', () {
      final silence = Float64List(1024);
      final preview = WaveformPreview.build(
        silence,
        sampleRate: 44100,
        bucketCount: 64,
      );

      expect(preview.isEmpty, isFalse);
      expect(preview.buckets.length, 64);
      expect(preview.stats.sampleCount, 1024);
      expect(preview.stats.durationMs, closeTo(23.21995, 0.001));
      expect(preview.stats.peakLinear, 0.0);
      expect(preview.stats.peakDbFs, isNull);
      expect(preview.stats.isSilent, isTrue);
      expect(preview.stats.formatPeakDbFs(), 'Silent');
      expect(preview.stats.formatSummary(), '1,024 smp · 23.2 ms · Silent');
    });

    test('sanitizes NaN and Infinity samples cleanly', () {
      final dirty = <double>[double.nan, 0.25, double.infinity, -0.5, double.negativeInfinity];
      final preview = WaveformPreview.build(
        dirty,
        sampleRate: 48000,
        bucketCount: 2,
      );

      expect(preview.stats.peakLinear, 0.5);
      expect(preview.stats.peakDbFs, closeTo(-6.0206, 0.005));
      for (final bucket in preview.buckets) {
        expect(bucket.min.isFinite, isTrue);
        expect(bucket.max.isFinite, isTrue);
      }
    });
  });
}


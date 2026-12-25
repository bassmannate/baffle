import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../dsp/biquad_filter.dart';
import '../../dsp/biquad_response.dart';

/// Zero-dependency live RBJ biquad magnitude-response curve preview rendered
/// with a Flutter [CustomPainter].
class BiquadCurveView extends StatelessWidget {
  const BiquadCurveView({
    super.key,
    required this.settings,
    this.sampleRate = 44100.0,
    this.height = 120.0,
  });

  /// Active companion tone-shaping settings (HPF / LPF / 3-band EQ).
  final ToneShapingSettings settings;

  /// Target hardware sample rate in Hz used to evaluate RBJ transfer functions.
  final double sampleRate;

  /// Height of the response curve card in logical pixels.
  final double height;

  static String _formatSampleRate(double hz) {
    final khz = hz / 1000.0;
    if ((khz - khz.roundToDouble()).abs() < 0.01) {
      return '${khz.round()} kHz';
    }
    return '${khz.toStringAsFixed(1)} kHz';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final curve = BiquadResponse.computeCurve(
      settings: settings,
      sampleRate: sampleRate,
    );
    final isBypassed = curve.isBypassed;

    final containerBg = isDark
        ? const Color(0xFF0E1118)
        : scheme.surfaceContainerLowest;
    final borderColor = isBypassed
        ? scheme.outlineVariant.withValues(alpha: 0.35)
        : scheme.primary.withValues(alpha: 0.45);
    final curveColor = isBypassed
        ? scheme.onSurfaceVariant.withValues(alpha: 0.78)
        : scheme.primary;
    final zeroLineColor = scheme.onSurfaceVariant.withValues(
      alpha: isDark ? 0.55 : 0.48,
    );
    final gridColor = scheme.outlineVariant.withValues(
      alpha: isDark ? 0.32 : 0.4,
    );
    final labelColor = scheme.onSurfaceVariant.withValues(
      alpha: isDark ? 0.85 : 0.9,
    );

    return Container(
      key: const ValueKey<String>('tone_shaping_curve_view'),
      width: double.infinity,
      height: height,
      decoration: BoxDecoration(
        color: containerBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor),
      ),
      child: Stack(
        children: <Widget>[
          Positioned.fill(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: RepaintBoundary(
                child: CustomPaint(
                  key: const ValueKey<String>('biquad_curve_canvas'),
                  painter: BiquadCurvePainter(
                    settings: settings,
                    sampleRate: sampleRate,
                    curve: curve,
                    curveColor: curveColor,
                    fillColor: isBypassed
                        ? Colors.transparent
                        : scheme.primary.withValues(alpha: isDark ? 0.16 : 0.14),
                    gridColor: gridColor,
                    zeroLineColor: zeroLineColor,
                    labelColor: labelColor,
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 5,
            right: 8,
            child: IgnorePointer(
              child: Container(
                key: const ValueKey<String>('biquad_curve_status_badge'),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: (isDark
                          ? const Color(0xFF161A24)
                          : scheme.surfaceContainerHigh)
                      .withValues(alpha: 0.88),
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(
                    color: isBypassed
                        ? scheme.outlineVariant.withValues(alpha: 0.35)
                        : scheme.primary.withValues(alpha: 0.45),
                  ),
                ),
                child: Text(
                  isBypassed
                      ? 'Flat (bypass)'
                      : 'Combined · ${_formatSampleRate(sampleRate)}',
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    color: isBypassed ? scheme.onSurfaceVariant : scheme.primary,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// [CustomPainter] rendering a log-frequency RBJ biquad magnitude curve with
/// frequency/dB grid lines, emphasized 0 dB axis, and translucent 0 dB fill.
class BiquadCurvePainter extends CustomPainter {
  BiquadCurvePainter({
    required this.settings,
    required this.sampleRate,
    required this.curve,
    required this.curveColor,
    required this.fillColor,
    required this.gridColor,
    required this.zeroLineColor,
    required this.labelColor,
  });

  final ToneShapingSettings settings;
  final double sampleRate;
  final BiquadResponseCurve curve;
  final Color curveColor;
  final Color fillColor;
  final Color gridColor;
  final Color zeroLineColor;
  final Color labelColor;

  /// Visual vertical dB range (gives headroom above +12 dB and aligns -24 dB
  /// cleanly at the bottom grid line).
  static const double maxDisplayDb = 15.0;
  static const double minDisplayDb = -24.0;

  static const List<double> _dbTicks = <double>[12.0, 0.0, -12.0, -24.0];
  static const List<double> _freqTicks = <double>[
    20.0,
    100.0,
    1000.0,
    10000.0,
    20000.0,
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 40 || size.height <= 32) {
      return;
    }

    const leftPad = 34.0;
    const rightPad = 12.0;
    const topPad = 14.0;
    const bottomPad = 18.0;

    final plotRect = Rect.fromLTRB(
      leftPad,
      topPad,
      size.width - rightPad,
      size.height - bottomPad,
    );
    if (plotRect.width <= 1 || plotRect.height <= 1) {
      return;
    }

    final minFreq = curve.minFrequencyHz;
    final maxFreq = curve.maxFrequencyHz;
    final logMin = math.log(minFreq);
    final logSpan = math.log(maxFreq) - logMin;
    if (logSpan <= 0.0) {
      return;
    }

    double freqToX(double hz) {
      final t = ((math.log(hz.clamp(minFreq, maxFreq)) - logMin) / logSpan)
          .clamp(0.0, 1.0);
      return plotRect.left + t * plotRect.width;
    }

    double dbToY(double db) {
      final clamped = db.clamp(minDisplayDb, maxDisplayDb);
      final t = (maxDisplayDb - clamped) / (maxDisplayDb - minDisplayDb);
      return plotRect.top + t * plotRect.height;
    }

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.85
      ..style = PaintingStyle.stroke;

    final zeroPaint = Paint()
      ..color = zeroLineColor
      ..strokeWidth = 1.25
      ..style = PaintingStyle.stroke;

    final labelStyle = TextStyle(
      color: labelColor,
      fontSize: 9.5,
      height: 1.0,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );

    // Horizontal dB grid lines & labels (+12, 0, -12, -24 dB)
    for (final db in _dbTicks) {
      final y = dbToY(db);
      final isZero = db == 0.0;
      canvas.drawLine(
        Offset(plotRect.left, y),
        Offset(plotRect.right, y),
        isZero ? zeroPaint : gridPaint,
      );

      final text = db > 0 ? '+${db.round()}' : '${db.round()}';
      _paintText(
        canvas,
        text,
        style: isZero
            ? labelStyle.copyWith(fontWeight: FontWeight.w700)
            : labelStyle,
        anchor: Offset(plotRect.left - 5, y),
        alignRight: true,
        centerVertically: true,
      );
    }

    // Vertical log-frequency grid lines & labels (20 Hz, 100 Hz, 1 kHz, 10 kHz, 20 kHz)
    for (final hz in _freqTicks) {
      if (hz < minFreq * 0.99 || hz > maxFreq * 1.01) {
        continue;
      }
      final x = freqToX(hz);
      canvas.drawLine(
        Offset(x, plotRect.top),
        Offset(x, plotRect.bottom),
        gridPaint,
      );

      final label = _formatFreqLabel(hz);
      final isLeftEdge = (x - plotRect.left).abs() < 8.0;
      final isRightEdge = (plotRect.right - x).abs() < 12.0;
      _paintText(
        canvas,
        label,
        style: labelStyle,
        anchor: Offset(x, plotRect.bottom + 4),
        alignRight: isRightEdge,
        alignCenter: !isLeftEdge && !isRightEdge,
      );
    }

    final points = curve.points;
    if (points.length < 2) {
      return;
    }

    final zeroY = dbToY(0.0);
    final curvePath = Path();
    final fillPath = Path();

    for (int i = 0; i < points.length; i++) {
      final pt = points[i];
      final x = freqToX(pt.frequencyHz);
      final y = dbToY(pt.magnitudeDb);
      if (i == 0) {
        curvePath.moveTo(x, y);
        fillPath.moveTo(x, zeroY);
        fillPath.lineTo(x, y);
      } else {
        curvePath.lineTo(x, y);
        fillPath.lineTo(x, y);
      }
    }
    fillPath.lineTo(freqToX(points.last.frequencyHz), zeroY);
    fillPath.close();

    canvas.save();
    canvas.clipRect(plotRect.inflate(1.0));

    if (fillColor.a > 0) {
      canvas.drawPath(
        fillPath,
        Paint()
          ..color = fillColor
          ..style = PaintingStyle.fill,
      );
    }

    canvas.drawPath(
      curvePath,
      Paint()
        ..color = curveColor
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true
        ..style = PaintingStyle.stroke,
    );

    canvas.restore();
  }

  static String _formatFreqLabel(double hz) {
    if (hz >= 1000.0) {
      return '${(hz / 1000.0).round()}k';
    }
    return '${hz.round()}';
  }

  static void _paintText(
    Canvas canvas,
    String text, {
    required TextStyle style,
    required Offset anchor,
    bool alignRight = false,
    bool alignCenter = false,
    bool centerVertically = false,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final dx = alignRight
        ? anchor.dx - painter.width
        : alignCenter
            ? anchor.dx - painter.width * 0.5
            : anchor.dx;
    final dy = centerVertically ? anchor.dy - painter.height * 0.5 : anchor.dy;
    painter.paint(canvas, Offset(dx, dy));
  }

  @override
  bool shouldRepaint(covariant BiquadCurvePainter oldDelegate) {
    return settings != oldDelegate.settings ||
        sampleRate != oldDelegate.sampleRate ||
        curveColor != oldDelegate.curveColor ||
        fillColor != oldDelegate.fillColor ||
        gridColor != oldDelegate.gridColor ||
        zeroLineColor != oldDelegate.zeroLineColor ||
        labelColor != oldDelegate.labelColor;
  }
}


import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// A-pose body outlines used as the calibration camera guide.
///
/// The outlines come from the neutral SMPL body posed in the A-pose we ask the
/// user to hold, projected at each capture yaw and reduced to its outer contour
/// (`scripts/build_calibration_silhouettes.py` writes the asset). Drawing the
/// contour together with subtle anatomical cues (face vs. back/spine, 3/4 gaze
/// direction, and a ground-plane turntable compass arrow) keeps the camera
/// visible underneath while making front/back and left/right unmistakable.
class CalibrationSilhouettes {
  const CalibrationSilhouettes._(this._views);

  final Map<String, CalibrationSilhouette> _views;

  static const _assetPath = 'assets/calibration/silhouettes.json';
  static CalibrationSilhouettes? _cache;

  static Future<CalibrationSilhouettes> load() async {
    if (_cache != null) return _cache!;
    final raw = json.decode(await rootBundle.loadString(_assetPath))
        as Map<String, dynamic>;
    final views = (raw['views'] as Map<String, dynamic>).map(
      (key, value) => MapEntry(
        key,
        CalibrationSilhouette.fromJson(value as Map<String, dynamic>),
      ),
    );
    return _cache = CalibrationSilhouettes._(views);
  }

  CalibrationSilhouette? operator [](String? view) => _views[view ?? 'front'];
}

class CalibrationSilhouette {
  const CalibrationSilhouette(
      this.points, this.engineTop, this.engineFeet, this.engineMidX);

  /// Normalized by body height: y from 0 (head top) to 1 (feet), x centred on 0.5.
  final List<Offset> points;

  /// Where the native engine would place this body's head top, feet and centre
  /// (it estimates them from shoulders, hips and ankles), in the same coordinates.
  final double engineTop;
  final double engineFeet;
  final double engineMidX;

  factory CalibrationSilhouette.fromJson(Map<String, dynamic> json) {
    final anchors = json['engineAnchors'] as Map<String, dynamic>;
    return CalibrationSilhouette(
      [
        for (final point in json['points'] as List)
          Offset((point[0] as num).toDouble(), (point[1] as num).toDouble()),
      ],
      (anchors['top'] as num).toDouble(),
      (anchors['feet'] as num).toDouble(),
      (anchors['midX'] as num).toDouble(),
    );
  }
}

/// The framing target the native engine checks, in normalized buffer coordinates.
class CalibrationGuide {
  const CalibrationGuide({
    this.bodyHeight = 0.62,
    this.minBodyHeight = 0.40,
    this.maxBodyHeight = 0.85,
    this.maxCentreOffset = 0.10,
    this.bufferAspect = 9 / 16,
  });

  final double bodyHeight;
  final double minBodyHeight;
  final double maxBodyHeight;
  final double maxCentreOffset;

  /// width / height of the camera buffer the preview shows (aspect-filled, mirrored).
  final double bufferAspect;

  factory CalibrationGuide.fromMap(Map<String, dynamic>? map) {
    if (map == null) return const CalibrationGuide();
    double read(String key, double fallback) =>
        (map[key] as num?)?.toDouble() ?? fallback;
    return CalibrationGuide(
      bodyHeight: read('bodyHeight', 0.62),
      minBodyHeight: read('minBodyHeight', 0.40),
      maxBodyHeight: read('maxBodyHeight', 0.85),
      maxCentreOffset: read('maxCentreOffset', 0.10),
      bufferAspect: read('bufferAspect', 9 / 16),
    );
  }
}

/// Where the engine measured the user, in normalized, unmirrored buffer coordinates.
class CalibrationPerson {
  const CalibrationPerson(
      {required this.midX, required this.feet, required this.bodyHeight});

  final double midX;
  final double feet;
  final double bodyHeight;

  static CalibrationPerson? fromMap(Map<String, dynamic>? map) {
    if (map == null) return null;
    return CalibrationPerson(
      midX: (map['midX'] as num).toDouble(),
      feet: (map['feet'] as num).toDouble(),
      bodyHeight: (map['bodyHeight'] as num).toDouble(),
    );
  }
}

/// Outline placement in buffer space: horizontal centre, feet line, and height.
@immutable
class _GuideBox {
  const _GuideBox(this.centreX, this.feet, this.height);

  final double centreX;
  final double feet;
  final double height;

  static _GuideBox lerp(_GuideBox a, _GuideBox b, double t) => _GuideBox(
        a.centreX + (b.centreX - a.centreX) * t,
        a.feet + (b.feet - a.feet) * t,
        a.height + (b.height - a.height) * t,
      );
}

class _GuideBoxTween extends Tween<_GuideBox> {
  _GuideBoxTween({super.end});

  @override
  _GuideBox lerp(double t) => _GuideBox.lerp(begin ?? end!, end ?? begin!, t);
}

/// The outline the user should fill, drawn over the full-screen camera preview.
///
/// It is the engine's framing target made visible: [CalibrationGuide.bodyHeight] tall,
/// centred, standing on the user's feet (how high a body sits in the frame depends on
/// where the phone is, not on the user). Once the user is inside the size and centre
/// tolerances the outline snaps onto them, so a green outline always matches the body.
class CalibrationGuideOverlay extends StatelessWidget {
  const CalibrationGuideOverlay({
    super.key,
    required this.silhouettes,
    required this.view,
    required this.guide,
    required this.person,
    required this.isPassing,
    required this.progress,
  });

  final CalibrationSilhouettes silhouettes;
  final String? view;
  final CalibrationGuide guide;
  final CalibrationPerson? person;
  final bool isPassing;
  final double progress;

  /// Feet line before anyone is in view.
  static const _defaultFeet = 0.88;

  @override
  Widget build(BuildContext context) {
    final p = person;
    final fits = p != null &&
        (p.midX - 0.5).abs() <= guide.maxCentreOffset &&
        p.bodyHeight >= guide.minBodyHeight &&
        p.bodyHeight <= guide.maxBodyHeight;
    final target = fits
        ? _GuideBox(p.midX, p.feet, p.bodyHeight)
        : _GuideBox(0.5, p?.feet ?? _defaultFeet, guide.bodyHeight);
    return TweenAnimationBuilder<_GuideBox>(
      tween: _GuideBoxTween(end: target),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      builder: (context, box, _) => CustomPaint(
        size: Size.infinite,
        painter: CalibrationSilhouettePainter(
          silhouettes: silhouettes,
          view: view,
          bufferAspect: guide.bufferAspect,
          centreX: box.centreX,
          feet: box.feet,
          height: box.height,
          isPassing: isPassing,
          progress: progress,
        ),
      ),
    );
  }
}

/// Screen-space directional metadata for each calibration view on a mirrored front camera.
///
/// - `front`: facing viewer (0°)
/// - `rightfront` (UI "왼쪽"): user turns counter-clockwise to their left → faces screen LEFT
/// - `back` (UI "뒷면"): back facing viewer (180°)
/// - `leftfront` (UI "오른쪽"): user turns to their right → faces screen RIGHT
class CalibrationViewOrientation {
  const CalibrationViewOrientation({
    required this.view,
    required this.isFront,
    required this.isBack,
    required this.screenFacingSign,
    required this.floorAngleRad,
  });

  final String view;
  final bool isFront;
  final bool isBack;

  /// -1 = facing screen left (`rightfront`), +1 = facing screen right (`leftfront`), 0 = front/back.
  final double screenFacingSign;

  /// Angle on the screen-projected floor ellipse (radians, 0 = right, +pi/2 = toward viewer/down,
  /// -pi/2 = away from viewer/up, pi = left).
  final double floorAngleRad;

  static CalibrationViewOrientation resolve(String? rawView) {
    switch (rawView ?? 'front') {
      case 'rightfront':
        // User turns left (60°): faces screen-left & slightly toward viewer (~148° / 8 o'clock).
        return const CalibrationViewOrientation(
          view: 'rightfront',
          isFront: false,
          isBack: false,
          screenFacingSign: -1.0,
          floorAngleRad: 2.58,
        );
      case 'back':
        // User faces away from camera: 12 o'clock on the floor compass.
        return const CalibrationViewOrientation(
          view: 'back',
          isFront: false,
          isBack: true,
          screenFacingSign: 0.0,
          floorAngleRad: -math.pi / 2,
        );
      case 'leftfront':
        // User turns right (-60°): faces screen-right & slightly toward viewer (~32° / 4 o'clock).
        return const CalibrationViewOrientation(
          view: 'leftfront',
          isFront: false,
          isBack: false,
          screenFacingSign: 1.0,
          floorAngleRad: 0.56,
        );
      case 'front':
      default:
        // User faces camera: 6 o'clock on the floor compass.
        return const CalibrationViewOrientation(
          view: 'front',
          isFront: true,
          isBack: false,
          screenFacingSign: 0.0,
          floorAngleRad: math.pi / 2,
        );
    }
  }
}

/// Draws the outline for [view] at a buffer-space placement, mapped the way the
/// preview shows the camera: aspect-filled to the screen and mirrored.
///
/// Includes view-specific anatomical cues (face/clavicles for front, dashed
/// spine/scapulae for back, 3/4 face + gaze chevron for left/right) and a
/// ground-plane turntable compass ring under the feet so the user can tell
/// front vs. back and left vs. right at a glance from 2.5 m away.
class CalibrationSilhouettePainter extends CustomPainter {
  CalibrationSilhouettePainter({
    required this.silhouettes,
    required this.view,
    required this.bufferAspect,
    required this.centreX,
    required this.feet,
    required this.height,
    required this.isPassing,
    required this.progress,
  });

  final CalibrationSilhouettes silhouettes;
  final String? view;
  final double bufferAspect;
  final double centreX;
  final double feet;
  final double height;
  final bool isPassing;
  final double progress;

  static const _lime = Color(0xFFBFED5F);
  static const _amber = Color(0xFFEDC083);

  @override
  void paint(Canvas canvas, Size size) {
    final silhouette = silhouettes[view];
    if (silhouette == null || silhouette.points.isEmpty) return;

    // Preview geometry (AVCaptureVideoPreviewLayer, .resizeAspectFill).
    final shownHeight = size.height > size.width / bufferAspect
        ? size.height
        : size.width / bufferAspect;
    final shownWidth = shownHeight * bufferAspect;
    final left = (size.width - shownWidth) / 2;
    final top = (size.height - shownHeight) / 2;

    // Outline units → screen pixels, lining up the engine's own head-top/feet/centre estimates.
    final unitsToBuffer =
        height / (silhouette.engineFeet - silhouette.engineTop);
    final pixelsPerUnit = unitsToBuffer * shownHeight;
    final headTop = feet - height;
    final anchorX = left + (1 - centreX) * shownWidth; // mirrored, like preview
    Offset toScreen(Offset point) => Offset(
          anchorX - (point.dx - silhouette.engineMidX) * pixelsPerUnit,
          top +
              (headTop + (point.dy - silhouette.engineTop) * unitsToBuffer) *
                  shownHeight,
        );

    final path = Path();
    for (var i = 0; i < silhouette.points.length; i++) {
      final offset = toScreen(silhouette.points[i]);
      i == 0
          ? path.moveTo(offset.dx, offset.dy)
          : path.lineTo(offset.dx, offset.dy);
    }
    path.close();

    final orient = CalibrationViewOrientation.resolve(view);
    final mainColor = isPassing ? _lime : Colors.white.withValues(alpha: 0.86);
    final detailColor =
        isPassing ? _lime.withValues(alpha: 0.90) : Colors.white.withValues(alpha: 0.78);
    final accentColor = isPassing ? _lime : _amber;

    // 1. Perspective turntable compass under the feet (shows exact facing & turn direction).
    _drawFloorCompass(
      canvas: canvas,
      toScreen: toScreen,
      midX: silhouette.engineMidX,
      orient: orient,
      mainColor: mainColor,
      accentColor: accentColor,
      pixelsPerUnit: pixelsPerUnit,
    );

    // 2. Outer contour with subtle dark halo so it stays crisp on bright walls/floors.
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5.2
        ..strokeJoin = StrokeJoin.round
        ..color = Colors.black.withValues(alpha: 0.42),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.6
        ..strokeJoin = StrokeJoin.round
        ..color = mainColor,
    );

    // 3. View-specific anatomical interior cues (Front face/collar vs Back spine/scapulae vs 3/4 gaze).
    _drawAnatomicalCues(
      canvas: canvas,
      toScreen: toScreen,
      midX: silhouette.engineMidX,
      orient: orient,
      detailColor: detailColor,
      accentColor: accentColor,
      pixelsPerUnit: pixelsPerUnit,
    );

    // 4. Hold-still rising translucent fill.
    if (progress > 0) {
      final bounds = path.getBounds();
      canvas.save();
      canvas.clipRect(Rect.fromLTRB(
        bounds.left,
        bounds.bottom - bounds.height * progress,
        bounds.right,
        bounds.bottom,
      ));
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.fill
          ..color = _lime.withValues(alpha: 0.24),
      );
      canvas.restore();
    }
  }

  void _drawAnatomicalCues({
    required Canvas canvas,
    required Offset Function(Offset) toScreen,
    required double midX,
    required CalibrationViewOrientation orient,
    required Color detailColor,
    required Color accentColor,
    required double pixelsPerUnit,
  }) {
    final haloPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 4.2
      ..color = Colors.black.withValues(alpha: 0.36);

    final linePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 2.0
      ..color = detailColor;

    final dotHaloPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = Colors.black.withValues(alpha: 0.40);

    final dotPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = detailColor;

    void strokePath(Path p, {Color? overrideColor, double? width}) {
      if (width != null) {
        haloPaint.strokeWidth = width + 2.2;
        linePaint.strokeWidth = width;
      } else {
        haloPaint.strokeWidth = 4.2;
        linePaint.strokeWidth = 2.0;
      }
      linePaint.color = overrideColor ?? detailColor;
      canvas.drawPath(p, haloPaint);
      canvas.drawPath(p, linePaint);
    }

    void drawEye(Offset normPt, double radiusPx) {
      final c = toScreen(normPt);
      canvas.drawCircle(c, radiusPx + 1.3, dotHaloPaint);
      canvas.drawCircle(c, radiusPx, dotPaint);
    }

    final eyeRadius = (pixelsPerUnit * 0.0056).clamp(1.8, 3.0);

    if (orient.isFront) {
      // FRONT: Minimal architectural brow/eyes + nose bridge + clavicle V + chest contour + navel dot.
      drawEye(Offset(midX - 0.020, 0.062), eyeRadius);
      drawEye(Offset(midX + 0.020, 0.062), eyeRadius);

      // Subtle brow & nose bridge T-line (clean, modern, non-cartoonish)
      final browL = toScreen(Offset(midX + 0.030, 0.050));
      final browR = toScreen(Offset(midX - 0.030, 0.050));
      final noseTop = toScreen(Offset(midX, 0.052));
      final noseBot = toScreen(Offset(midX, 0.082));
      final faceAxis = Path()
        ..moveTo(browL.dx, browL.dy)
        ..lineTo(browR.dx, browR.dy)
        ..moveTo(noseTop.dx, noseTop.dy)
        ..lineTo(noseBot.dx, noseBot.dy);
      strokePath(faceAxis, overrideColor: accentColor.withValues(alpha: 0.92), width: 1.7);

      // Clavicle / collar V
      final colL = toScreen(Offset(midX + 0.080, 0.194));
      final colMid = toScreen(Offset(midX, 0.218));
      final colR = toScreen(Offset(midX - 0.080, 0.194));
      final collar = Path()
        ..moveTo(colL.dx, colL.dy)
        ..quadraticBezierTo(
          (colL.dx + colMid.dx) * 0.5,
          colMid.dy - 1,
          colMid.dx,
          colMid.dy,
        )
        ..quadraticBezierTo(
          (colR.dx + colMid.dx) * 0.5,
          colMid.dy - 1,
          colR.dx,
          colR.dy,
        );
      strokePath(collar, width: 2.0);

      // Subtle chest line & sternum center + navel dot
      final chestL = toScreen(Offset(midX + 0.066, 0.278));
      final chestC = toScreen(Offset(midX, 0.287));
      final chestR = toScreen(Offset(midX - 0.066, 0.278));
      final chest = Path()
        ..moveTo(chestL.dx, chestL.dy)
        ..quadraticBezierTo(chestC.dx, chestC.dy, chestR.dx, chestR.dy);
      strokePath(chest, overrideColor: detailColor.withValues(alpha: 0.62), width: 1.7);

      final navel = toScreen(Offset(midX, 0.415));
      canvas.drawCircle(navel, eyeRadius * 0.95, dotHaloPaint);
      canvas.drawCircle(navel, eyeRadius * 0.72, dotPaint);
    } else if (orient.isBack) {
      // BACK: Rounded occipital nape arc (NO face!), dashed vertical spine, paired shoulder blades.
      final napeL = toScreen(Offset(midX + 0.034, 0.068));
      final napeBot = toScreen(Offset(midX, 0.104));
      final napeR = toScreen(Offset(midX - 0.034, 0.068));
      final nape = Path()
        ..moveTo(napeL.dx, napeL.dy)
        ..quadraticBezierTo(napeBot.dx, napeBot.dy, napeR.dx, napeR.dy);
      strokePath(nape, overrideColor: detailColor.withValues(alpha: 0.68), width: 1.8);

      // Dashed vertical spine line (unmistakable "BACK" cue!)
      final spine = Path();
      const segments = 6;
      const yStart = 0.175;
      const yEnd = 0.455;
      for (var i = 0; i < segments; i++) {
        final t0 = yStart + (yEnd - yStart) * (i / segments);
        final t1 = yStart + (yEnd - yStart) * ((i + 0.62) / segments);
        final a = toScreen(Offset(midX, t0));
        final b = toScreen(Offset(midX, t1));
        spine
          ..moveTo(a.dx, a.dy)
          ..lineTo(b.dx, b.dy);
      }
      strokePath(spine, overrideColor: accentColor, width: 2.4);

      // Paired shoulder blades (scapulae)
      for (final side in [-1.0, 1.0]) {
        final topS = toScreen(Offset(midX + side * 0.068, 0.216));
        final midS = toScreen(Offset(midX + side * 0.040, 0.268));
        final botS = toScreen(Offset(midX + side * 0.052, 0.320));
        final scap = Path()
          ..moveTo(topS.dx, topS.dy)
          ..quadraticBezierTo(midS.dx, midS.dy, botS.dx, botS.dy);
        strokePath(scap, width: 2.0);
      }

      // Rear lower-back / glute cue
      final gluteL = toScreen(Offset(midX + 0.064, 0.500));
      final gluteC = toScreen(Offset(midX, 0.520));
      final gluteR = toScreen(Offset(midX - 0.064, 0.500));
      final glute = Path()
        ..moveTo(gluteL.dx, gluteL.dy)
        ..quadraticBezierTo(gluteC.dx, gluteC.dy, gluteR.dx, gluteR.dy);
      strokePath(glute, overrideColor: detailColor.withValues(alpha: 0.65), width: 1.8);
    } else {
      // OBLIQUE 3/4 TURN:
      // rightfront ("왼쪽") -> screenFacingSign == -1 (facing SCREEN LEFT) -> +dx in silhouette coords
      // leftfront ("오른쪽") -> screenFacingSign == +1 (facing SCREEN RIGHT) -> -dx in silhouette coords
      final silDir = -orient.screenFacingSign; // +1 for rightfront, -1 for leftfront
      final headCx = midX + silDir * 0.010;

      // 3/4 face: sleek eye dots + subtle nose profile right inside the SMPL profile edge
      drawEye(Offset(headCx + silDir * 0.032, 0.060), eyeRadius * 0.92);
      drawEye(Offset(headCx + silDir * 0.008, 0.062), eyeRadius);

      final noseTop = toScreen(Offset(headCx + silDir * 0.034, 0.064));
      final noseTip = toScreen(Offset(headCx + silDir * 0.047, 0.078));
      final noseBot = toScreen(Offset(headCx + silDir * 0.034, 0.083));
      final nose = Path()
        ..moveTo(noseTop.dx, noseTop.dy)
        ..lineTo(noseTip.dx, noseTip.dy)
        ..lineTo(noseBot.dx, noseBot.dy);
      strokePath(nose, overrideColor: accentColor, width: 1.9);

      // Subtle 3/4 chest centerline shifted toward the facing side
      final ch0 = toScreen(Offset(midX + silDir * 0.036, 0.205));
      final chMid = toScreen(Offset(midX + silDir * 0.044, 0.310));
      final ch1 = toScreen(Offset(midX + silDir * 0.032, 0.425));
      final torsoAxis = Path()
        ..moveTo(ch0.dx, ch0.dy)
        ..quadraticBezierTo(chMid.dx, chMid.dy, ch1.dx, ch1.dy);
      strokePath(torsoAxis, overrideColor: detailColor.withValues(alpha: 0.72), width: 1.8);

      // Clear floating gaze arrow right beside the head showing exact turn direction!
      final arrowStart = toScreen(Offset(headCx + silDir * 0.082, 0.072));
      final arrowEnd = toScreen(Offset(headCx + silDir * 0.165, 0.072));
      _drawArrow(
        canvas: canvas,
        from: arrowStart,
        to: arrowEnd,
        color: accentColor,
        strokeWidth: 2.8,
        headSize: (pixelsPerUnit * 0.022).clamp(7.0, 11.0),
      );
    }
  }

  /// Draws an elliptical 3D floor turntable compass directly under the feet
  /// with a clear directional pointer showing where the user's chest/toes face.
  void _drawFloorCompass({
    required Canvas canvas,
    required Offset Function(Offset) toScreen,
    required double midX,
    required CalibrationViewOrientation orient,
    required Color mainColor,
    required Color accentColor,
    required double pixelsPerUnit,
  }) {
    final silDir = -orient.screenFacingSign;
    final center = toScreen(Offset(midX + silDir * 0.016, 0.995));
    final rx = (pixelsPerUnit * 0.165).clamp(34.0, 82.0);
    final ry = rx * 0.28;
    final rect = Rect.fromCenter(center: center, width: rx * 2, height: ry * 2);

    // Subtle dark floor pad + crisp ellipse ring
    canvas.drawOval(
      rect,
      Paint()
        ..style = PaintingStyle.fill
        ..color = Colors.black.withValues(alpha: 0.24),
    );
    canvas.drawOval(
      rect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.2
        ..color = Colors.black.withValues(alpha: 0.45),
    );
    canvas.drawOval(
      rect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..color = mainColor.withValues(alpha: 0.75),
    );

    // Facing pointer extending from the compass ring along floorAngleRad.
    final a = orient.floorAngleRad;
    final ux = math.cos(a);
    final uy = math.sin(a);
    final rim = Offset(center.dx + rx * ux, center.dy + ry * uy);
    final tip = Offset(center.dx + (rx * 1.42) * ux, center.dy + (ry * 1.68) * uy);

    // Draw directional pointer triangle on the floor plane
    final dir = tip - rim;
    final len = dir.distance;
    if (len > 2) {
      final nx = dir.dx / len;
      final ny = dir.dy / len;
      final px = -ny;
      final py = nx;
      final halfBase = (rx * 0.16).clamp(6.0, 11.0);
      final tri = Path()
        ..moveTo(tip.dx, tip.dy)
        ..lineTo(rim.dx + px * halfBase, rim.dy + py * halfBase)
        ..lineTo(rim.dx - px * halfBase, rim.dy - py * halfBase)
        ..close();
      canvas.drawPath(
        tri,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.2
          ..strokeJoin = StrokeJoin.round
          ..color = Colors.black.withValues(alpha: 0.55),
      );
      canvas.drawPath(
        tri,
        Paint()
          ..style = PaintingStyle.fill
          ..color = accentColor,
      );
    }

    // For front/back/oblique, also draw a subtle floor-center facing ray so direction reads instantly.
    canvas.drawLine(
      center,
      rim,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 3.8
        ..color = Colors.black.withValues(alpha: 0.40),
    );
    canvas.drawLine(
      center,
      rim,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 2.0
        ..color = accentColor.withValues(alpha: 0.90),
    );
  }

  void _drawArrow({
    required Canvas canvas,
    required Offset from,
    required Offset to,
    required Color color,
    required double strokeWidth,
    required double headSize,
  }) {
    final dx = to.dx - from.dx;
    final dy = to.dy - from.dy;
    final len = math.sqrt(dx * dx + dy * dy);
    if (len < 2) return;
    final ux = dx / len;
    final uy = dy / len;
    const wingAngle = 0.52;
    final c = math.cos(wingAngle);
    final s = math.sin(wingAngle);

    final path = Path()
      ..moveTo(from.dx, from.dy)
      ..lineTo(to.dx, to.dy)
      ..moveTo(to.dx - headSize * (ux * c - uy * s),
          to.dy - headSize * (ux * s + uy * c))
      ..lineTo(to.dx, to.dy)
      ..lineTo(to.dx - headSize * (ux * c + uy * s),
          to.dy - headSize * (-ux * s + uy * c));

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = strokeWidth + 2.4
        ..color = Colors.black.withValues(alpha: 0.52),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = strokeWidth
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant CalibrationSilhouettePainter old) =>
      old.view != view ||
      old.centreX != centreX ||
      old.feet != feet ||
      old.height != height ||
      old.bufferAspect != bufferAspect ||
      old.isPassing != isPassing ||
      old.progress != progress;
}

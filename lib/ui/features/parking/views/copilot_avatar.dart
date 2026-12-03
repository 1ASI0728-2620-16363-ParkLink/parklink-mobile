import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../../core/app_theme.dart';

enum CopilotMood { idle, listening, thinking }

/// Animated companion face for the Copilot assistant.
///
/// Idle: breathes and blinks. Listening: glowing rings plus a voice wave
/// driven by [level] (0..1). Thinking: eyes scan left and right.
class CopilotAvatar extends StatefulWidget {
  const CopilotAvatar({
    this.size = 48,
    this.mood = CopilotMood.idle,
    this.level = 0,
    super.key,
  });
  final double size;
  final CopilotMood mood;
  final double level;
  @override
  State<CopilotAvatar> createState() => _CopilotAvatarState();
}

class _CopilotAvatarState extends State<CopilotAvatar>
    with SingleTickerProviderStateMixin {
  late final AnimationController clock = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 4),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      clock.stop();
    } else if (!clock.isAnimating) {
      clock.repeat();
    }
  }

  @override
  void dispose() {
    clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: switch (widget.mood) {
      CopilotMood.listening => 'Copilot te está escuchando',
      CopilotMood.thinking => 'Copilot está pensando',
      CopilotMood.idle => 'Copilot',
    },
    child: RepaintBoundary(
      child: SizedBox.square(
        dimension: widget.size,
        child: AnimatedBuilder(
          animation: clock,
          builder: (context, _) => CustomPaint(
            painter: _AvatarPainter(
              t: clock.value,
              mood: widget.mood,
              level: widget.level.clamp(0, 1).toDouble(),
            ),
          ),
        ),
      ),
    ),
  );
}

class _AvatarPainter extends CustomPainter {
  _AvatarPainter({required this.t, required this.mood, required this.level});
  final double t, level;
  final CopilotMood mood;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    final c = size.center(Offset.zero);
    final wave = math.sin(t * math.pi * 2);

    // Listening halo.
    if (mood == CopilotMood.listening) {
      for (var i = 0; i < 2; i++) {
        final p = (t * 2 + i / 2) % 1;
        canvas.drawCircle(
          c,
          s * (.40 + .12 * p + .06 * level),
          Paint()
            ..color = appLime.withValues(alpha: (1 - p) * .45)
            ..style = PaintingStyle.stroke
            ..strokeWidth = s * .03,
        );
      }
    }

    // Head: dark rounded squircle with a subtle cyan rim light.
    final breathe = mood == CopilotMood.idle ? wave * .012 : 0.0;
    final head = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: c,
        width: s * (.80 + breathe),
        height: s * (.80 + breathe),
      ),
      Radius.circular(s * .30),
    );
    canvas.drawRRect(
      head,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF2A2F33), Color(0xFF050607)],
        ).createShader(head.outerRect),
    );
    canvas.drawRRect(
      head,
      Paint()
        ..color = appLime.withValues(alpha: .55)
        ..style = PaintingStyle.stroke
        ..strokeWidth = s * .025,
    );

    // Antenna.
    final top = Offset(c.dx, head.top);
    canvas.drawLine(
      top,
      top.translate(0, -s * .07),
      Paint()
        ..color = const Color(0xFF6B7579)
        ..strokeWidth = s * .03
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawCircle(
      top.translate(0, -s * .085),
      s * .035,
      Paint()..color = appLime.withValues(alpha: .6 + .4 * ((wave + 1) / 2)),
    );

    // Eyes.
    final blinking = mood != CopilotMood.listening && t > .93;
    final eyeH = blinking ? s * .02 : s * .15;
    final look = mood == CopilotMood.thinking
        ? math.sin(t * math.pi * 6) * s * .06
        : 0.0;
    final glow = Paint()
      ..color = appLime.withValues(alpha: .35)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, s * .05);
    final eye = Paint()..color = const Color(0xFF7FF6FF);
    for (final dx in [-.16, .16]) {
      final r = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: c.translate(s * dx + look, -s * .05),
          width: s * .11,
          height: eyeH,
        ),
        Radius.circular(s * .06),
      );
      canvas.drawRRect(r.inflate(s * .02), glow);
      canvas.drawRRect(r, eye);
    }

    // Mouth: smile when idle, voice wave when listening, dots when thinking.
    final mouthY = c.dy + s * .17;
    final mouth = Paint()
      ..color = const Color(0xFF7FF6FF)
      ..strokeWidth = s * .03
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    switch (mood) {
      case CopilotMood.listening:
        const bars = 5;
        for (var i = 0; i < bars; i++) {
          final x = c.dx + (i - 2) * s * .07;
          final amp =
              (.25 + level) *
              (.5 + .5 * math.sin(t * math.pi * 16 + i * 1.3)).abs();
          final h = s * (.02 + .09 * amp);
          canvas.drawLine(Offset(x, mouthY - h), Offset(x, mouthY + h), mouth);
        }
      case CopilotMood.thinking:
        for (var i = 0; i < 3; i++) {
          final on = ((t * 3).floor() % 3) == i;
          canvas.drawCircle(
            Offset(c.dx + (i - 1) * s * .09, mouthY),
            s * .025,
            Paint()..color = appLime.withValues(alpha: on ? 1 : .35),
          );
        }
      case CopilotMood.idle:
        canvas.drawArc(
          Rect.fromCenter(
            center: Offset(c.dx, mouthY - s * .05),
            width: s * .22,
            height: s * .12,
          ),
          .2,
          math.pi - .4,
          false,
          mouth,
        );
    }
  }

  @override
  bool shouldRepaint(_AvatarPainter old) =>
      old.t != t || old.mood != mood || old.level != level;
}

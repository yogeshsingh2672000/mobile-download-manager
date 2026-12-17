import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

/// A frosted-glass panel: blurs whatever is behind it, then draws a see-through
/// fill and a thin light edge on top.
///
/// Blur is costly, so use it for a few panels, bars and sheets, not for every
/// row of a long list.
class GlassPanel extends StatelessWidget {
  const GlassPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.borderRadius = 24,
    this.blur = 18,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final double blur;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final radius = BorderRadius.circular(borderRadius);
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: radius,
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Colors.white.withValues(alpha: dark ? 0.14 : 0.55),
                Colors.white.withValues(alpha: dark ? 0.04 : 0.25),
              ],
            ),
            border: Border.all(color: Colors.white.withValues(alpha: dark ? 0.18 : 0.6)),
          ),
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

/// The app's background: a soft gradient with three slowly drifting color
/// blobs, which the glass panels blur. The movement stops when the phone asks
/// for reduced motion.
class GlassBackground extends StatefulWidget {
  const GlassBackground({super.key, required this.child});

  final Widget child;

  @override
  State<GlassBackground> createState() => _GlassBackgroundState();
}

class _GlassBackgroundState extends State<GlassBackground> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 24),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: dark
                  ? const [Color(0xFF0B1020), Color(0xFF161C36)]
                  : const [Color(0xFFF1F4FF), Color(0xFFDCE5FF)],
            ),
          ),
        ),
        RepaintBoundary(
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              final t = _controller.value * 2 * math.pi;
              return Stack(
                children: [
                  _Blob(
                    alignment: Alignment(-0.8 + 0.25 * math.sin(t), -0.75 + 0.15 * math.cos(t)),
                    size: 340,
                    color: scheme.primary,
                  ),
                  _Blob(
                    alignment: Alignment(0.9 + 0.15 * math.cos(t), -0.1 + 0.25 * math.sin(t)),
                    size: 280,
                    color: scheme.tertiary,
                  ),
                  _Blob(
                    alignment: Alignment(-0.3 + 0.3 * math.cos(t), 0.95 + 0.1 * math.sin(t)),
                    size: 320,
                    color: scheme.secondary,
                  ),
                ],
              );
            },
          ),
        ),
        widget.child,
      ],
    );
  }
}

class _Blob extends StatelessWidget {
  const _Blob({required this.alignment, required this.size, required this.color});

  final Alignment alignment;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: alignment,
      child: IgnorePointer(
        child: SizedBox(
          width: size,
          height: size,
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [color.withValues(alpha: 0.55), color.withValues(alpha: 0)],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import '../data/categories.dart';

/// A frosted-glass panel: blurs whatever is behind it, then draws a see-through
/// fill and a thin light edge on top.
///
/// Blur is costly, so use it for a few panels, bars and sheets; list rows use
/// [GlassCard], which looks alike without the blur.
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
    final radius = BorderRadius.circular(borderRadius);
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: DecoratedBox(
          decoration: glassDecoration(context, radius),
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

/// The glass look without the blur, cheap enough for every row of a list.
class GlassCard extends StatelessWidget {
  const GlassCard({super.key, required this.child, this.onTap, this.onLongPress, this.padding = const EdgeInsets.all(14)});

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(22);
    return DecoratedBox(
      decoration: glassDecoration(context, radius, strength: 1.25),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: radius,
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

BoxDecoration glassDecoration(BuildContext context, BorderRadius radius, {double strength = 1}) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  double a(double v) => math.min(1, v * strength);
  return BoxDecoration(
    borderRadius: radius,
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [
        Colors.white.withValues(alpha: a(dark ? 0.13 : 0.55)),
        Colors.white.withValues(alpha: a(dark ? 0.04 : 0.28)),
      ],
    ),
    border: Border.all(color: Colors.white.withValues(alpha: dark ? 0.16 : 0.65)),
  );
}

/// Shows [builder] in a frosted bottom sheet.
///
/// Set [blur] to false over a web page: Android draws web views outside
/// Flutter, so a blur on top of one makes the whole sheet invisible (while it
/// still catches taps). Without blur the sheet is simply more opaque.
Future<T?> showGlassSheet<T>(BuildContext context, WidgetBuilder builder, {bool blur = true}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black.withValues(alpha: 0.35),
    builder: (context) {
      final dark = Theme.of(context).brightness == Brightness.dark;
      final panel = DecoratedBox(
        decoration: BoxDecoration(
          color: (dark ? const Color(0xFF141A30) : const Color(0xFFF4F6FF)).withValues(alpha: blur ? 0.82 : 0.97),
          border: Border(top: BorderSide(color: Colors.white.withValues(alpha: dark ? 0.18 : 0.8))),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              Container(
                width: 42,
                height: 5,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
              Flexible(child: builder(context)),
            ],
          ),
        ),
      );
      return Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(30)),
          child: blur ? BackdropFilter(filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28), child: panel) : panel,
        ),
      );
    },
  );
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

/// Each kind of file gets its own color and icon.
({Color color, IconData icon}) categoryStyle(FileCategory c) => switch (c) {
      FileCategory.video => (color: const Color(0xFF8E6CFF), icon: Icons.movie_rounded),
      FileCategory.audio => (color: const Color(0xFFFF6CA8), icon: Icons.music_note_rounded),
      FileCategory.image => (color: const Color(0xFF2EC4B6), icon: Icons.image_rounded),
      FileCategory.document => (color: const Color(0xFFFF9F45), icon: Icons.description_rounded),
      FileCategory.archive => (color: const Color(0xFFF2C14E), icon: Icons.folder_zip_rounded),
      FileCategory.app => (color: const Color(0xFF4CAF50), icon: Icons.android_rounded),
      FileCategory.other => (color: const Color(0xFF6C8EBF), icon: Icons.insert_drive_file_rounded),
    };

import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';

/// A single glass segment used in the tablet split top-HUD layout.
class SplitHudPanel extends StatelessWidget {
  final Widget child;
  final Color? glowColor;
  final EdgeInsetsGeometry padding;

  const SplitHudPanel({
    super.key,
    required this.child,
    this.glowColor,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
  });

  @override
  Widget build(BuildContext context) {
    final accent = glowColor ?? AppTheme.steelBlue;

    return RepaintBoundary(
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [
              const Color(0xEE2B455E),
              const Color(0xEE182C3F),
              Color.alphaBlend(
                accent.withValues(alpha: 0.12),
                const Color(0xEE142536),
              ),
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            stops: const [0.0, 0.62, 1.0],
          ),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: AppTheme.cream.withValues(alpha: 0.11),
            width: 1.0,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.34),
              blurRadius: 16,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Padding(
          padding: padding,
          child: child,
        ),
      ),
    );
  }
}

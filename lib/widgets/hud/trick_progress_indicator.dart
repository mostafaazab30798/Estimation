// lib/widgets/hud/trick_progress_indicator.dart
//
// Segmented trick progress bar — each segment = one trick out of 13.
// Color responds to player declaration state; segments animate independently.

import 'package:flutter/material.dart';
import '../../theme/app_theme.dart';

/// A segmented bar showing [actual] tricks won out of 13 possible tricks
/// per round. If [declared] is non-null, the bar also draws a "target"
/// marker at the declared position and colors filled segments accordingly.
///
/// Color rules:
///  - Default (no declaration)    → [AppTheme.playerBlue]
///  - Actual == declared          → [AppTheme.playerGreen]
///  - Actual >  declared          → [AppTheme.playerRed]
///  - Near-end, under target      → [AppTheme.playerOrange]
///  - Otherwise                   → [AppTheme.playerBlue]
class TrickProgressIndicator extends StatefulWidget {
  final int actual;
  final int? declared;
  final int tricksPlayedThisRound;
  final bool compact;

  const TrickProgressIndicator({
    super.key,
    required this.actual,
    this.declared,
    this.tricksPlayedThisRound = 0,
    this.compact = false,
  });

  @override
  State<TrickProgressIndicator> createState() =>
      _TrickProgressIndicatorState();
}

class _TrickProgressIndicatorState extends State<TrickProgressIndicator>
    with SingleTickerProviderStateMixin {
  static const _kSegments = 13;
  late final AnimationController _bounceCtrl;
  late final Animation<double> _bounceScale;
  int _prevActual = 0;
  int _bounceFrom = -1;
  int _bounceTo = -1;

  @override
  void initState() {
    super.initState();
    _bounceCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 320),
      value: 1.0,
    );
    _bounceScale = Tween<double>(begin: 0.5, end: 1.0).animate(
      CurvedAnimation(parent: _bounceCtrl, curve: Curves.elasticOut),
    );
    _prevActual = widget.actual;
  }

  @override
  void didUpdateWidget(TrickProgressIndicator old) {
    super.didUpdateWidget(old);
    if (widget.actual != _prevActual) {
      if (widget.actual > _prevActual) {
        _bounceFrom = _prevActual;
        _bounceTo = widget.actual.clamp(0, _kSegments);
        _bounceCtrl.forward(from: 0.0);
      } else {
        _bounceFrom = -1;
        _bounceTo = -1;
        _bounceCtrl.value = 1.0;
      }
      _prevActual = widget.actual;
    }
  }

  @override
  void dispose() {
    _bounceCtrl.dispose();
    super.dispose();
  }

  Color _barColor() {
    final d = widget.declared;
    if (d == null) return AppTheme.playerBlue;
    if (widget.actual == d) return AppTheme.playerGreen;
    if (widget.actual > d) return AppTheme.playerRed;
    if (widget.tricksPlayedThisRound >= 10) return AppTheme.playerOrange;
    return AppTheme.playerBlue;
  }

  @override
  Widget build(BuildContext context) {
    final color = _barColor();
    final segH = widget.compact ? 5.0 : 6.5;
    final labelSize = widget.compact ? 8.0 : 9.5;
    final segmentCount = (widget.declared ?? 0).clamp(0, _kSegments);

    // Max dot size and min gap constants
    final maxSegW = widget.compact ? 5.5 : 7.0;
    final minGap = widget.compact ? 1.5 : 2.0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── Segmented bar ──────────────────────────────────────────
        if (segmentCount > 0) ...[
          LayoutBuilder(
            builder: (context, constraints) {
              final preferredWidth =
                  maxSegW * segmentCount + minGap * (segmentCount - 1);
              final availW = constraints.hasBoundedWidth
                  ? constraints.maxWidth
                  : preferredWidth;

              if (availW <= 0) {
                return SizedBox(height: segH);
              }

              double segW = maxSegW;
              double gap = minGap;

              if (preferredWidth > availW) {
                // Scale strictly without lower-bound clamps that exceed availW.
                final scale = (availW - 0.05).clamp(0.0, availW) / preferredWidth;
                segW = maxSegW * scale;
                gap = segmentCount > 1 ? minGap * scale : 0.0;
              }

              return FittedBox(
                fit: BoxFit.scaleDown,
                alignment: AlignmentDirectional.centerStart,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: List.generate(segmentCount, (i) {
                    final filled = i < widget.actual;
                    final isTarget = i == segmentCount - 1;
                    final isBouncing =
                        filled && i >= _bounceFrom && i < _bounceTo;

                    final dot = SizedBox(
                      width: segW,
                      height: segH,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(2),
                          color: filled ? color : AppTheme.deepNavy,
                          border: Border.all(
                            color: isTarget && !filled
                                ? color.withValues(alpha: 0.7)
                                : (filled
                                    ? Colors.transparent
                                    : AppTheme.steelBlue
                                        .withValues(alpha: 0.2)),
                            width: isTarget && !filled ? 1.0 : 0.7,
                          ),
                          boxShadow: filled
                              ? [
                                  BoxShadow(
                                    color: color.withValues(alpha: 0.35),
                                    blurRadius: 4,
                                  )
                                ]
                              : null,
                        ),
                      ),
                    );

                    return Padding(
                      padding: EdgeInsetsDirectional.only(
                        end: i < segmentCount - 1 ? gap : 0,
                      ),
                      child: isBouncing
                          ? ScaleTransition(scale: _bounceScale, child: dot)
                          : dot,
                    );
                  }),
                ),
              );
            },
          ),
          const SizedBox(height: 3),
        ],

        // ── Fraction label ─────────────────────────────────────────
        Text(
          widget.declared != null
              ? '${widget.actual} / ${widget.declared}'
              : '${widget.actual}',
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.fade,
          style: AppFonts.cooper(
            color: color,
            fontSize: labelSize,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }
}

// lib/widgets/trick_area.dart
//
// Center table area showing the 4 card slots for the current trick.

import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import '../core/utils/game_layout_metrics.dart';
import '../core/models/game_state.dart';
import '../core/models/card.dart';
import '../services/audio_service.dart';
import 'earthquake/earthquake_strike_visuals.dart';
import 'playing_card_widget.dart';

// ---------------------------------------------------------------------------
// Immutable value object bundling the 3 sweeping-animation fields into one,
// so ValueNotifier<_SweepState> replaces 3 setState calls.
// ---------------------------------------------------------------------------
class _SweepState {
  final bool isSweeping;
  final List<TrickCard>? sweepingTrick;
  final int? winnerSeat;

  const _SweepState({
    required this.isSweeping,
    this.sweepingTrick,
    this.winnerSeat,
  });

  static const empty = _SweepState(isSweeping: false);
}

class TrickArea extends StatefulWidget {
  final GameState state;
  final String myPlayerId;
  final Map<int, GlobalKey> playerKeys;
  final Map<int, GlobalKey> areaKeys;

  const TrickArea({
    super.key,
    required this.state,
    required this.myPlayerId,
    required this.playerKeys,
    required this.areaKeys,
  });

  @override
  State<TrickArea> createState() => _TrickAreaState();
}

class _TrickAreaState extends State<TrickArea>
    with SingleTickerProviderStateMixin {
  // ValueNotifier bundles all 3 sweep fields; no setState needed.
  final _sweepState = ValueNotifier<_SweepState>(_SweepState.empty);
  List<TrickCard> _trickCache = [];
  final Set<String> _announcedCardIds = {};
  final GlobalKey _trickAreaKey = GlobalKey();

  // Native animation controller for the pile-fly Phase 3.
  late final AnimationController _sweepCtrl;
  late final CurvedAnimation _sweepCurve;

  @override
  void initState() {
    super.initState();
    _trickCache = List.from(widget.state.currentTrick);
    for (final tc in widget.state.currentTrick) {
      _announcedCardIds.add(tc.card.id);
    }
    _sweepCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 650),
    );
    _sweepCurve = CurvedAnimation(
      parent: _sweepCtrl,
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void dispose() {
    _sweepCurve.dispose();
    _sweepCtrl.dispose();
    _sweepState.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(TrickArea oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.state.currentTrick.isEmpty) {
      _announcedCardIds.clear();
    } else {
      for (final tc in widget.state.currentTrick) {
        if (_announcedCardIds.add(tc.card.id) &&
            !EarthquakeStrikeVisuals.shouldSkipIntro(tc.card.id)) {
          AudioService.instance.playCard();
        }
      }
    }

    List<TrickCard>? completedTrick;
    if (_trickCache.length == 4) {
      completedTrick = List.from(_trickCache);
    } else if (_trickCache.length == 3 && widget.state.currentTrick.isEmpty) {
      // The authoritative reducer resolves the trick atomically. Recover the
      // winning four-card trick so clients that saw only the first three still
      // render the fourth card before collecting the pile.
      final winner =
          widget.state.playerBySeat(widget.state.trickLeaderSeatIndex);
      if (winner.takenTricks.isNotEmpty &&
          winner.takenTricks.last.length == 4) {
        completedTrick = List.from(winner.takenTricks.last);
      }
    }

    if (completedTrick != null && widget.state.currentTrick.isEmpty) {
      final winnerSeat = widget.state.trickLeaderSeatIndex;

      // Set sweep state — no setState needed.
      _sweepState.value = _SweepState(
        isSweeping: true,
        sweepingTrick: completedTrick,
        winnerSeat: winnerSeat,
      );

      // Hold the completed trick briefly, then collect and fly it to the winner.
      _sweepCtrl.reset();
      Future.delayed(const Duration(milliseconds: 430), () {
        if (mounted) {
          AudioService.instance.playCollection();
          _sweepCtrl.forward();
        }
      });

      // Clear sweep state after the full animation.
      Future.delayed(const Duration(milliseconds: 1250), () {
        if (mounted) {
          _sweepState.value = _SweepState.empty;
          _sweepCtrl.reset();
        }
      });
    }
    _trickCache = List.from(widget.state.currentTrick);
  }

  /// Maps a relative seat index to a directional offset vector.
  /// [screenSize] is used when available; otherwise a unit placeholder is
  /// returned and the caller must multiply by actual screen dimensions.
  static Offset _relSeatToOffset(int relSeat, Size? screenSize) {
    // Fractions of screen dimension to travel in the winner's direction.
    const double vertFrac = 0.45; // fraction of screen height for up/down
    const double horizFrac = 0.45; // fraction of screen width  for left/right
    final h = screenSize?.height ?? 1.0;
    final w = screenSize?.width ?? 1.0;
    switch (relSeat) {
      case 0:
        return Offset(0, h * vertFrac); // ↓ bottom (me)
      case 1:
        return Offset(w * horizFrac, 0); // → right
      case 2:
        return Offset(0, -h * vertFrac); // ↑ top
      case 3:
        return Offset(-w * horizFrac, 0); // ← left
      default:
        return Offset.zero;
    }
  }

  @override
  Widget build(BuildContext context) {
    // Recovery can briefly expose the table shell before a complete roster is
    // available. Rendering no trick is safer than throwing on players.first
    // and replacing the game with Flutter's error widget.
    if (widget.state.players.isEmpty) {
      return const SizedBox.shrink();
    }
    return ValueListenableBuilder<_SweepState>(
      valueListenable: _sweepState,
      builder: (context, sweep, _) {
        final isSweeping = sweep.isSweeping;
        final sweepingTrick = sweep.sweepingTrick;
        final winnerSeat = sweep.winnerSeat;

        final trickToDisplay = isSweeping
            ? (sweepingTrick ?? widget.state.currentTrick)
            : widget.state.currentTrick;

        final played = <int, TrickCard>{};
        for (final tc in trickToDisplay) {
          final seat = widget.state.playerById(tc.playerId).seatIndex;
          played[seat] = tc;
        }

        final me = widget.state.players.firstWhere(
          (p) => p.id == widget.myPlayerId,
          orElse: () => widget.state.players.first,
        );
        final mySeat = me.seatIndex;

        return RepaintBoundary(
          child: AspectRatio(
            aspectRatio: 1.0,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final size = constraints.maxWidth;
                final layout = GameLayoutMetrics.of(context);
                final cardW = size * layout.trickCardWidthFraction;
                final cardH = cardW / playingCardAspectRatio;

                Widget animatedCardFor(int relativeSeat) {
                  final absSeat = (mySeat + relativeSeat) % 4;
                  final tc = played[absSeat];

                  Widget cardWidget = _AnimatedCard(
                    trickCard: tc,
                    width: cardW,
                    relativeSeat: relativeSeat,
                    isSweeping: isSweeping,
                  );

                  if (tc != null) {
                    final rand = math.Random(tc.card.id.hashCode);
                    final rotOffset =
                        (rand.nextDouble() * 24 - 12) * math.pi / 180.0;
                    final dx = rand.nextDouble() * 20 - 10;
                    final dy = rand.nextDouble() * 20 - 10;

                    cardWidget = Transform.translate(
                      offset: Offset(dx, dy),
                      child: Transform.rotate(
                        angle: rotOffset,
                        child: cardWidget,
                      ),
                    );
                  }

                  return cardWidget;
                }

                // ── Phase 1 offsets (cards collapse from their slot to center) ──
                final dyOffset = (size / 2) - (size * 0.02 + cardH / 2);
                final dxOffset = (size / 2) - (size * 0.02 + cardW / 2);

                // ── Phase 3 target: recompute with real screen size ──────────────
                // We re-derive relSeat here so the vector is always fresh.
                final screenSize = MediaQuery.of(context).size;
                Offset phase3Target = Offset.zero;
                if (isSweeping && winnerSeat != null) {
                  final relSeat = (winnerSeat - mySeat + 4) % 4;
                  phase3Target = _relSeatToOffset(relSeat, screenSize);
                }

                // ── Sweep pile widget (Phase 1 + Phase 2 via flutter_animate) ───
                Widget buildSweepPile() {
                  Widget sweepingCardFor(
                      int relativeSeat, double dx, double dy) {
                    final absSeat = (mySeat + relativeSeat) % 4;
                    final tc = played[absSeat] ?? played.values.first;
                    final card = _AnimatedCard(
                      trickCard: tc,
                      width: cardW,
                      relativeSeat: relativeSeat,
                      isSweeping: true,
                    );

                    final rand = math.Random(tc.hashCode);
                    final rotOffset =
                        (rand.nextDouble() * 4 - 2) * math.pi / 180.0;
                    final pileOffsetDx = (rand.nextDouble() * 6 - 3);
                    final pileOffsetDy = (rand.nextDouble() * 6 - 3);

                    return card
                        // Let the fourth card visibly land before collecting.
                        .animate(delay: 220.ms)
                        // Phase 1: each card slides to center (200 ms)
                        .move(
                          begin: Offset(dx, dy),
                          end: const Offset(0, 0),
                          duration: 200.ms,
                          curve: Curves.easeInOutCubic,
                        )
                        // Phase 2: tiny random pile scatter + tilt (instant)
                        .then()
                        .move(
                          end: Offset(pileOffsetDx, pileOffsetDy),
                          duration: 1.ms,
                        )
                        .rotate(
                          end: rotOffset,
                          duration: 1.ms,
                        );
                  }

                  return Stack(
                    alignment: Alignment.center,
                    clipBehavior: Clip.none,
                    children: [
                      sweepingCardFor(2, 0, -dyOffset),
                      sweepingCardFor(3, -dxOffset, 0),
                      sweepingCardFor(1, dxOffset, 0),
                      sweepingCardFor(0, 0, dyOffset),
                    ],
                  );
                }

                return SizedBox(
                  key: _trickAreaKey,
                  width: size,
                  height: size,
                  child: Stack(
                    alignment: Alignment.center,
                    clipBehavior: Clip.none,
                    children: [
                      // Cards — normal play OR sweep
                      if (!isSweeping)
                        Stack(
                          alignment: Alignment.center,
                          clipBehavior: Clip.none,
                          children: [
                            Positioned(
                                top: size * 0.02, child: animatedCardFor(2)),
                            Positioned(
                                left: size * 0.02, child: animatedCardFor(3)),
                            Positioned(
                                right: size * 0.02, child: animatedCardFor(1)),
                            Positioned(
                                bottom: size * 0.02, child: animatedCardFor(0)),
                          ],
                        )
                      else
                        // Phase 3: AnimationController drives the pile to the winner.
                        // We use a CurvedAnimation + AnimatedBuilder so we own every
                        // pixel of dx and dy — no flutter_animate involved here.
                        AnimatedBuilder(
                          animation: _sweepCurve,
                          builder: (ctx, child) {
                            final t = _sweepCurve.value;

                            // Translate the pile toward the winner
                            final dx = phase3Target.dx * t;
                            final dy = phase3Target.dy * t;

                            // Subtle rotation and scale during flight
                            final rotation = t * 10 * math.pi / 180.0;
                            final scale = 1.0 - 0.15 * t;

                            return Transform.translate(
                              offset: Offset(dx, dy),
                              child: Transform.rotate(
                                angle: rotation,
                                alignment: Alignment.center,
                                child: Transform.scale(
                                  scale: scale,
                                  alignment: Alignment.center,
                                  child: child,
                                ),
                              ),
                            );
                          },
                          child: buildSweepPile(),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}

class _AnimatedCard extends StatelessWidget {
  final TrickCard? trickCard;
  final double width;
  final int relativeSeat;
  final bool isSweeping;

  const _AnimatedCard({
    this.trickCard,
    required this.width,
    required this.relativeSeat,
    this.isSweeping = false,
  });

  @override
  Widget build(BuildContext context) {
    if (trickCard == null) {
      return SizedBox(
        width: width,
        height: width / playingCardAspectRatio,
      );
    }

    if (isSweeping) {
      return PlayingCardWidget(
        card: trickCard!.card,
        width: width,
        playable: false,
      );
    }

    // Earthquake strike already flew the card onto the table — skip slide-in.
    if (EarthquakeStrikeVisuals.shouldSkipIntro(trickCard!.card.id)) {
      return PlayingCardWidget(
        card: trickCard!.card,
        width: width,
        playable: false,
      );
    }

    // Slide-in animation when the card is first played
    return TweenAnimationBuilder<double>(
      key: ValueKey(trickCard!.card.id),
      tween: Tween(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
      builder: (context, val, child) {
        double dx = 0;
        double dy = 0;
        final offsetDist = 50.0 * (1 - val);
        switch (relativeSeat) {
          case 0:
            dy = offsetDist;
            break; // slide up from bottom
          case 1:
            dx = offsetDist;
            break; // slide left from right
          case 2:
            dy = -offsetDist;
            break; // slide down from top
          case 3:
            dx = -offsetDist;
            break; // slide right from left
        }
        // Shader-backed card contents cannot accept inherited opacity on
        // Impeller. The movement still communicates the card entrance.
        return Transform.translate(offset: Offset(dx, dy), child: child);
      },
      child: PlayingCardWidget(
        card: trickCard!.card,
        width: width,
        playable: false,
      ),
    );
  }
}

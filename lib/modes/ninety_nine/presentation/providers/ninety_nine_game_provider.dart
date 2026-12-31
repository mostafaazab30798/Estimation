// lib/modes/ninety_nine/presentation/providers/ninety_nine_game_provider.dart

import 'dart:async';
import 'package:flutter/foundation.dart';

import 'package:estimation/core/models/card.dart';
import 'package:estimation/core/models/game_reaction.dart';

import 'package:estimation/modes/ninety_nine/domain/models/ninety_nine_game_state.dart';
export 'package:estimation/modes/ninety_nine/domain/models/ninety_nine_game_state.dart';
import 'package:estimation/modes/ninety_nine/networking/ninety_nine_game_client.dart';
import 'package:estimation/networking/messages.dart';

import 'package:estimation/services/audio_service.dart';

class NinetyNineGameProvider extends ChangeNotifier {
  static const int maxLosses = 5;
  Timer? _botTimer;

  final Map<String, GameReaction> _activeReactions = {};
  Map<String, GameReaction> get activeReactions => Map.unmodifiable(_activeReactions);
  final Map<String, Timer> _reactionTimers = {};

  int _groundTotal = 0;
  int _direction = 1; // 1 = clockwise, -1 = counter-clockwise
  int _currentPlayerIndex = 0;
  int _currentRoundNumber = 1;
  List<NinetyNinePlayer> _players = [];
  Map<String, int> _playerLosses = {};
  NinetyNinePhase _phase = NinetyNinePhase.waiting;
  String _cardTheme = 'theme_1';
  NinetyNinePlayer? _roundLoser;
  NinetyNinePlayer? _matchLoser;
  NinetyNinePlayer? _matchWinner;
  PlayingCard? _lastPlayedCard;
  String? _lastPlayedPlayerName;
  List<NinetyNineMove> _moveHistory = [];
  int? _turnDeadlineEpochMs;
  int? _scoringDeadlineEpochMs;
  NinetyNineGameClient? _client;
  void Function(String action, [Map<String, dynamic>? data])? onSendAction;
  String? _myPlayerId;
  bool get isOnline => _client != null;

  void setClient(NinetyNineGameClient? client) {
    _client = client;
  }

  void setPlayerId(String id) {
    _myPlayerId = id;
    notifyListeners();
  }

  void syncState(NinetyNineGameState state) {
    _groundTotal = state.groundTotal;
    _direction = state.direction;
    _currentPlayerIndex = state.currentPlayerIndex;
    _currentRoundNumber = state.currentRoundNumber;
    _players = state.players;
    _playerLosses = state.playerLosses;
    _phase = state.phase;
    _cardTheme = state.cardTheme;
    _roundLoser = state.roundLoserId != null ? state.players.firstWhere((p) => p.id == state.roundLoserId) : null;
    _matchLoser = state.matchLoserId != null ? state.players.firstWhere((p) => p.id == state.matchLoserId) : null;
    _matchWinner = state.matchWinnerId != null ? state.players.firstWhere((p) => p.id == state.matchWinnerId) : null;
    _lastPlayedCard = state.lastPlayedCard;
    _lastPlayedPlayerName = state.lastPlayedPlayerName;
    _moveHistory = List.from(state.moveHistory);
    _turnDeadlineEpochMs = state.turnDeadlineEpochMs;
    _scoringDeadlineEpochMs = state.scoringDeadlineEpochMs;
    notifyListeners();
  }

  // ── Getters ──────────────────────────────────────────────────────────
  int get groundTotal => _groundTotal;
  int get direction => _direction;
  int get currentPlayerIndex => _currentPlayerIndex;
  int get currentRoundNumber => _currentRoundNumber;
  List<NinetyNinePlayer> get players => List.unmodifiable(_players);
  Map<String, int> get playerLosses => Map.unmodifiable(_playerLosses);
  NinetyNinePhase get phase => _phase;
  String get cardTheme => _cardTheme;
  NinetyNinePlayer? get roundLoser => _roundLoser;
  NinetyNinePlayer? get matchLoser => _matchLoser;
  NinetyNinePlayer? get matchWinner => _matchWinner;
  PlayingCard? get lastPlayedCard => _lastPlayedCard;
  String? get lastPlayedPlayerName => _lastPlayedPlayerName;
  List<NinetyNineMove> get moveHistory => List.unmodifiable(_moveHistory);
  int? get turnDeadlineEpochMs => _turnDeadlineEpochMs;
  int? get scoringDeadlineEpochMs => _scoringDeadlineEpochMs;

  List<NinetyNinePlayer> get seatedPlayers {
    final list = _players;
    final localId = localPlayer?.id;
    if (localId == null || list.isEmpty) return List.unmodifiable(list);
    final idx = list.indexWhere((p) => p.id == localId);
    if (idx <= 0) return List.unmodifiable(list);
    return List.unmodifiable([...list.sublist(idx), ...list.sublist(0, idx)]);
  }

  NinetyNinePlayer? get currentPlayer =>
      _players.isNotEmpty && _currentPlayerIndex < _players.length
          ? _players[_currentPlayerIndex]
          : null;

  NinetyNinePlayer? get localPlayer {
    if (_myPlayerId != null) {
      return _players.where((p) => p.id == _myPlayerId).firstOrNull;
    }
    return _players.where((p) => !p.isBot).firstOrNull ?? _players.firstOrNull;
  }

  bool get isLocalPlayerTurn =>
      currentPlayer != null && currentPlayer!.id == _myPlayerId;

  int getPlayerLosses(String playerId) => _playerLosses[playerId] ?? 0;

  @override
  void dispose() {
    _botTimer?.cancel();
    for (final t in _reactionTimers.values) {
      t.cancel();
    }
    _reactionTimers.clear();
    _activeReactions.clear();
    super.dispose();
  }

  // ── Actions ──────────────────────────────────────────────────

  void handleIncomingReaction(Map<String, dynamic> data) {
    try {
      final reaction = GameReaction.fromJson(data);
      _activeReactions[reaction.playerId] = reaction;
      _reactionTimers[reaction.playerId]?.cancel();
      _reactionTimers[reaction.playerId] = Timer(const Duration(milliseconds: 3200), () {
        _activeReactions.remove(reaction.playerId);
        notifyListeners();
      });
      notifyListeners();
    } catch (e) {
      debugPrint('[NinetyNineGameProvider] Error handling incoming reaction: $e');
    }
  }

  void sendReaction(String emoji, [String? text]) {
    final reaction = GameReaction(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      playerId: _myPlayerId ?? '',
      playerName: localPlayer?.name,
      emoji: emoji,
      text: text,
      timestamp: DateTime.now().millisecondsSinceEpoch,
    );
    handleIncomingReaction(reaction.toJson());
    if (onSendAction != null) {
      onSendAction!(ActionType.sendReaction, {
        'reactionId': reaction.id,
        'emoji': emoji,
        'text': text,
        'timestamp': reaction.timestamp,
      });
    } else if (_client != null) {
      _client!.sendAction(ActionType.sendReaction, {
        'reactionId': reaction.id,
        'emoji': emoji,
        'text': text,
        'timestamp': reaction.timestamp,
      });
    }
  }

  void playCard(String playerId, PlayingCard card) {
    AudioService.instance.playCard();
    if (onSendAction != null) {
      onSendAction!(ActionType.playCardNinetyNine, {'card': card.toJson()});
    } else if (_client != null) {
      _client!.sendAction(ActionType.playCardNinetyNine, {'card': card.toJson()});
    }
  }

  void advanceToNextRound() {
    if (onSendAction != null) {
      onSendAction!(ActionType.nextRound);
    } else if (_client != null) {
      _client!.sendAction(ActionType.nextRound);
    }
  }

  void reset() {
    _botTimer?.cancel();
    _botTimer = null;
    for (final t in _reactionTimers.values) {
      t.cancel();
    }
    _reactionTimers.clear();
    _activeReactions.clear();
    _groundTotal = 0;
    _direction = 1;
    _currentPlayerIndex = 0;
    _currentRoundNumber = 1;
    _players = [];
    _playerLosses = {};
    _phase = NinetyNinePhase.waiting;
    _cardTheme = 'theme_1';
    _roundLoser = null;
    _matchLoser = null;
    _matchWinner = null;
    _lastPlayedCard = null;
    _lastPlayedPlayerName = null;
    _moveHistory = [];
    _turnDeadlineEpochMs = null;
    _scoringDeadlineEpochMs = null;
    _client = null;
    _myPlayerId = null;
    notifyListeners();
  }
}


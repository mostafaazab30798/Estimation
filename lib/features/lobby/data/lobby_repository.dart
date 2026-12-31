// lib/features/lobby/data/lobby_repository.dart

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../domain/models/game_room.dart';
import '../domain/models/online_play_status.dart';
import '../domain/models/room_player.dart';
import '../../../core/models/card.dart';
import '../../../core/utils/google_online_auth.dart';
import '../../../services/device_identity_service.dart';

class HeartbeatResult {
  final bool botTakeoverStarted;
  final bool deviceConflict;

  const HeartbeatResult({
    this.botTakeoverStarted = false,
    this.deviceConflict = false,
  });
}

class LeaveActiveGameResult {
  final bool roomTerminated;

  const LeaveActiveGameResult({this.roomTerminated = false});
}

class LobbyRepository {
  final SupabaseClient _client = Supabase.instance.client;

  Future<void> _ensureAuth() async {
    requireGoogleSession(_client);
  }

  Future<GameRoom> createRoom({
    required String playerName,
    required String roomCode,
    required String hostIp,
    required int wsPort,
    String gameType = 'kotchina',
    int expectedPlayers = 4,
  }) async {
    await _ensureAuth();
    final response = await _client.rpc('create_game_room', params: {
      'p_room_code': roomCode,
      'p_player_name': playerName,
      'p_host_ip': hostIp,
      'p_ws_port': wsPort,
      'p_game_type': gameType,
    });

    final roomId = response['room_id'] as String;

    if (expectedPlayers != 4) {
      await _client.rpc('set_private_room_max_players', params: {
        'p_room_id': roomId,
        'p_max_players': expectedPlayers,
      });
    }

    return getRoom(roomId);
  }

  Future<GameRoom> joinRoom({
    required String roomCode,
    required String playerName,
    String? expectedGameType,
  }) async {
    await _ensureAuth();
    final response = await _client.rpc('join_game_room', params: {
      'p_room_code': roomCode,
      'p_player_name': playerName,
    });

    final roomId = response['room_id'] as String;
    final room = await getRoom(roomId);

    if (expectedGameType != null && room.gameType != expectedGameType) {
      // User entered code for wrong game mode
      final targetModeLabel = switch (room.gameType) {
        'kotchina' => 'كوتشينة',
        'ninety_nine' => 'الـ99',
        'basra' => 'بصرة',
        _ => room.gameType,
      };
      throw Exception('هذا الكود مخصص لروم $targetModeLabel');
    }

    return room;
  }

  Future<GameRoom> getRoom(String roomId) async {
    final response =
        await _client.from('game_rooms').select().eq('id', roomId).single();
    return GameRoom.fromJson(response);
  }

  Stream<GameRoom> watchRoom(String roomId) {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) {
      return const Stream.empty();
    }
    return _client
        .from('game_rooms')
        .stream(primaryKey: ['id'])
        .eq('id', roomId)
        .where((events) => events.isNotEmpty)
        .map((events) => GameRoom.fromJson(events.first));
  }

  Stream<List<RoomPlayer>> watchRoomPlayers(String roomId) {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) {
      return Stream.value([]);
    }
    return _client
        .from('room_players')
        .stream(primaryKey: ['id'])
        .eq('room_id', roomId)
        .map((events) => events.map((e) => RoomPlayer.fromJson(e)).toList());
  }

  /// One-shot roster fetch — used to backfill when Realtime misses INSERT/DELETE.
  Future<List<RoomPlayer>> fetchRoomPlayers(
    String roomId, {
    bool activeOnly = false,
  }) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) {
      return [];
    }
    var query = _client.from('room_players').select().eq('room_id', roomId);
    if (activeOnly) {
      final cutoff =
          DateTime.now().toUtc().subtract(const Duration(seconds: 45));
      query = query.or(
        'is_online.eq.true,last_seen.gte.${cutoff.toIso8601String()}',
      );
    }
    final rows = await query.order('joined_at');
    return rows.map((e) => RoomPlayer.fromJson(e)).toList();
  }

  Future<void> startGame(String roomId) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) return;
    await _client.rpc('start_game_room', params: {
      'p_room_id': roomId,
    });
  }

  Future<void> leaveRoom(String roomId, [String? playerId]) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) return;
    final uid = playerId ?? _client.auth.currentUser?.id;
    if (uid != null) {
      await _client
          .from('room_players')
          .delete()
          .eq('room_id', roomId)
          .eq('player_id', uid);
      // If this was the last seated human, close the room immediately instead
      // of leaving it in `playing` until a later heartbeat sweep.
      await processRoomAbsences(roomId);
    }
  }

  Future<void> cancelRoom(String roomId) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) return;
    await _client.rpc('cancel_private_room', params: {'p_room_id': roomId});
  }

  // ── Reconnection & heartbeat ──────────────────────────────────────────

  /// Mark the current user online and refresh last_seen.
  Future<HeartbeatResult> pingHeartbeat(String roomId) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) {
      return const HeartbeatResult();
    }
    try {
      final deviceId = await DeviceIdentityService.getId();
      final raw = await _client.rpc(
        'player_heartbeat',
        params: {'p_room_id': roomId, 'p_device_id': deviceId},
      );
      if (raw is Map) {
        return HeartbeatResult(
          botTakeoverStarted:
              ((raw['bot_takeovers'] as num?)?.toInt() ?? 0) > 0,
          deviceConflict: raw['device_conflict'] == true,
        );
      }
    } catch (e) {
      final errorStr = e.toString();
      if (!errorStr.contains('SocketException') &&
          !errorStr.contains('AuthRetryableFetchException')) {
        debugPrint('[Lobby] pingHeartbeat failed: $e');
      }
    }
    return const HeartbeatResult();
  }

  /// Mark the current user offline (called on app pause / background).
  Future<void> markOffline(String roomId) async {
    try {
      final deviceId = await DeviceIdentityService.getId();
      await _client.rpc('player_go_offline', params: {
        'p_room_id': roomId,
        'p_device_id': deviceId,
      });
    } catch (e) {
      final errorStr = e.toString();
      if (!errorStr.contains('SocketException') &&
          !errorStr.contains('AuthRetryableFetchException')) {
        debugPrint('[Lobby] markOffline failed: $e');
      }
    }
  }

  /// Records an intentional in-game exit. A fully human table terminates when
  /// all four leave; a bot-filled table gets a one-minute empty-room grace.
  Future<LeaveActiveGameResult> leaveActiveGame(String roomId) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) {
      return const LeaveActiveGameResult(roomTerminated: true);
    }
    try {
      final deviceId = await DeviceIdentityService.getId();
      final raw = await _client.rpc('leave_active_game', params: {
        'p_room_id': roomId,
        'p_device_id': deviceId,
      });
      return LeaveActiveGameResult(
        roomTerminated: raw is Map && raw['terminated'] == true,
      );
    } catch (e) {
      debugPrint('[Lobby] leaveActiveGame failed: $e');
      // Preserve the existing recoverable-offline behavior if the new RPC is
      // temporarily unavailable during a rolling backend deployment.
      await markOffline(roomId);
      return const LeaveActiveGameResult();
    }
  }

  /// Returns whether [playerId] is still seated in [roomId].
  Future<bool> isPlayerInRoom(String roomId, String playerId) async {
    try {
      final row = await _client
          .from('room_players')
          .select('id')
          .eq('room_id', roomId)
          .eq('player_id', playerId)
          .maybeSingle();
      return row != null;
    } catch (e) {
      debugPrint('[Lobby] isPlayerInRoom failed: $e');
      return true;
    }
  }

  /// Server-side gate for online matchmaking (grace, ban, active membership).
  ///
  /// Returns null when the RPC fails so callers can keep the last known status
  /// instead of optimistically allowing new online play.
  Future<OnlinePlayStatus?> getOnlinePlayStatus() async {
    try {
      final deviceId = await DeviceIdentityService.getId();
      final raw = await _client.rpc(
        'get_online_play_status',
        params: {'p_device_id': deviceId},
      );
      if (raw is Map<String, dynamic>) {
        return OnlinePlayStatus.fromJson(raw);
      }
    } catch (e) {
      debugPrint('[Lobby] getOnlinePlayStatus failed: $e');
    }
    return null;
  }

  /// Atomically moves an offline/recoverable seat to this installation.
  Future<bool> claimRoomDevice(String roomId) async {
    try {
      final deviceId = await DeviceIdentityService.getId();
      final raw = await _client.rpc('claim_room_device', params: {
        'p_room_id': roomId,
        'p_device_id': deviceId,
      });
      return raw is Map && raw['claimed'] == true;
    } catch (e) {
      debugPrint('[Lobby] claimRoomDevice failed: $e');
      return false;
    }
  }

  Future<RoomPlayer?> fetchCurrentPlayer(String roomId) async {
    final uid = _client.auth.currentUser?.id;
    if (uid == null) return null;
    try {
      final row = await _client
          .from('room_players')
          .select()
          .eq('room_id', roomId)
          .eq('player_id', uid)
          .maybeSingle();
      return row == null ? null : RoomPlayer.fromJson(row);
    } catch (e) {
      debugPrint('[Lobby] fetchCurrentPlayer failed: $e');
      return null;
    }
  }

  /// Sweep absent players for a room (no-op when not a member).
  Future<void> processRoomAbsences(String roomId) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) return;
    try {
      await _client.rpc('process_room_absences', params: {'p_room_id': roomId});
    } catch (e) {
      debugPrint('[Lobby] processRoomAbsences failed: $e');
    }
  }

  // ── State snapshot ────────────────────────────────────────────────────

  /// Fetch the latest persisted **public** GameState snapshot for a room.
  /// Hands are masked server-side; merge your hand via [getMyHandCards].
  Future<Map<String, dynamic>?> getGameStateSnapshot(String roomId) async {
    try {
      final state = await _client.rpc(
        'get_room_public_state',
        params: {'p_room_id': roomId},
      );
      if (state == null) return null;
      return Map<String, dynamic>.from(state as Map);
    } catch (e) {
      debugPrint('[Lobby] getGameStateSnapshot failed: $e');
      return null;
    }
  }

  /// Latest public table with only the caller's real hand merged server-side.
  Future<Map<String, dynamic>?> getMyGameState(String roomId) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) return null;
    try {
      final raw = await _client.rpc(
        'get_my_game_state',
        params: {'p_room_id': roomId},
      );
      if (raw is! Map) return null;
      return Map<String, dynamic>.from(raw);
    } catch (e) {
      debugPrint('[Lobby] getMyGameState failed: $e');
      return null;
    }
  }

  /// Persist a full GameState snapshot (called by host on phase transitions).
  Future<void> saveGameStateSnapshot(
    String roomId,
    Map<String, dynamic> state,
  ) async {
    try {
      await _client.rpc('save_game_state', params: {
        'p_room_id': roomId,
        'p_state': state,
      });
    } catch (e) {
      debugPrint('[Lobby] saveGameStateSnapshot failed: $e');
    }
  }

  // ── Hand cards ────────────────────────────────────────────────────────

  /// Fetch the calling player's private hand via owner-only RPC.
  /// Returns an empty list if no hand has been persisted yet.
  Future<List<PlayingCard>> getMyHandCards(
    String roomId,
    String playerId,
  ) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) {
      return [];
    }
    try {
      final handJson = await _client.rpc(
        'get_my_hand_cards',
        params: {'p_room_id': roomId},
      );
      if (handJson == null) return [];
      return (handJson as List<dynamic>)
          .map((c) => PlayingCard.fromJson(c as Map<String, dynamic>))
          .toList();
    } catch (e) {
      debugPrint('[Lobby] getMyHandCards failed: $e');
      return [];
    }
  }

  /// Host-only: all private hands in a room (for host promotion / recovery).
  Future<Map<String, List<PlayingCard>>> getRoomPrivateHandsForHost(
    String roomId,
  ) async {
    if (roomId.startsWith('test_') || roomId.startsWith('local_')) {
      return {};
    }
    try {
      final raw = await _client.rpc(
        'get_room_private_hands_for_host',
        params: {'p_room_id': roomId},
      );
      if (raw is! Map) return {};
      final result = <String, List<PlayingCard>>{};
      raw.forEach((playerId, handJson) {
        if (handJson is List) {
          result[playerId.toString()] = handJson
              .map((c) => PlayingCard.fromJson(c as Map<String, dynamic>))
              .toList();
        }
      });
      return result;
    } catch (e) {
      debugPrint('[Lobby] getRoomPrivateHandsForHost failed: $e');
      return {};
    }
  }

  /// Persist a player's private hand (called by host after each deal).
  Future<void> savePlayerHand(
    String roomId,
    String playerId,
    List<PlayingCard> hand,
  ) async {
    try {
      await _client.rpc('save_player_hand', params: {
        'p_room_id': roomId,
        'p_player_id': playerId,
        'p_hand_cards': hand.map((c) => c.toJson()).toList(),
      });
    } catch (e) {
      debugPrint('[Lobby] savePlayerHand failed for $playerId: $e');
    }
  }

  // ── Host promotion ─────────────────────────────────────────────────

  /// Atomically try to elect a new host if the current one has been offline
  /// beyond the 60-second grace window defined in the DB function.
  ///
  /// Returns the new host's player_id as a UUID string, or null if no
  /// promotion was needed / possible.
  Future<String?> promoteNewHost(String roomId) async {
    try {
      final result = await _client.rpc(
        'promote_new_host',
        params: {'p_room_id': roomId},
      );
      return result as String?;
    } catch (e) {
      debugPrint('[Lobby] promoteNewHost failed: $e');
      return null;
    }
  }
}

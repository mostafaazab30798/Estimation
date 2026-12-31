import 'dart:async';
import 'dart:io' show Platform;
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'settings_service.dart';

/// Dedicated service managing audio playback and haptic feedback for game events.
class AudioService {
  AudioService._();
  static final AudioService instance = AudioService._();

  final List<AudioPlayer> _cardPool = [];
  int _cardPoolIndex = 0;
  final List<Timer> _hapticTimers = [];
  final Map<String, double> _appliedVolumes = {};
  int _lastCardPlayEpochMs = 0;
  AudioPlayer? get _cardPlayer =>
      _cardPool.isEmpty ? null : _cardPool[_cardPoolIndex++ % _cardPool.length];
  AudioPlayer? _collectPlayer;
  AudioPlayer? _winPlayer;
  AudioPlayer? _defeatPlayer;
  AudioPlayer? _riskPlayer;
  bool _initialized = false;
  Future<void>? _initFuture;

  Future<AudioPlayer> _createSfxPlayer({
    required String assetPath,
    required double volume,
    required PlayerMode mode,
  }) async {
    final player = AudioPlayer();
    // Critical: disable AudioPlayer's default 120Hz FramePositionUpdater!
    // SoundPoolPlayer never emits onComplete, so leaving FramePositionUpdater
    // enabled floods DartMessenger with getCurrentPosition every VSync frame.
    player.positionUpdater = null;
    await player.setPlayerMode(mode);
    await player.setReleaseMode(ReleaseMode.stop);
    await player.setVolume(volume);
    _appliedVolumes[player.playerId] = volume;
    await player.setSource(AssetSource(assetPath));
    return player;
  }

  /// Initializes audio players and pre-loads sound assets for low latency playback.
  Future<void> initialize() {
    if (_initialized) return Future.value();
    return _initFuture ??= _doInitialize().whenComplete(() {
      _initFuture = null;
    });
  }

  Future<void> _doInitialize() async {
    if (_initialized) return;
    try {
      if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
        return;
      }
      await SettingsService.instance.initialize();

      // Prevent SFX players from stealing Android AudioFocus from each other.
      await AudioPlayer.global.setAudioContext(
        AudioContext(
          android: const AudioContextAndroid(
            contentType: AndroidContentType.sonification,
            usageType: AndroidUsageType.game,
            audioFocus: AndroidAudioFocus.none,
          ),
          iOS: AudioContextIOS(
            category: AVAudioSessionCategory.ambient,
          ),
        ),
      );

      final vol = SettingsService.instance.sfxVolume;
      for (var i = 0; i < 3; i++) {
        _cardPool.add(
          await _createSfxPlayer(
            assetPath: 'audio/card_play.mp3',
            volume: 0.6 * vol,
            mode: PlayerMode.lowLatency,
          ),
        );
      }
      _collectPlayer = await _createSfxPlayer(
        assetPath: 'audio/collect_cards.mp3',
        volume: 0.8 * vol,
        mode: PlayerMode.lowLatency,
      );
      _winPlayer = await _createSfxPlayer(
        assetPath: 'audio/win.mp3',
        volume: 0.9 * vol,
        mode: PlayerMode.mediaPlayer,
      );
      _defeatPlayer = await _createSfxPlayer(
        assetPath: 'audio/defeat.mp3',
        volume: 0.8 * vol,
        mode: PlayerMode.mediaPlayer,
      );
      _riskPlayer = await _createSfxPlayer(
        assetPath: 'audio/risk-win.mp3',
        volume: 0.9 * vol,
        mode: PlayerMode.mediaPlayer,
      );

      _initialized = true;
    } catch (e) {
      debugPrint('AudioService initialization error: $e');
    }
  }

  void _triggerHaptic(VoidCallback hapticAction) {
    if (!SettingsService.instance.hapticsEnabled) return;
    try {
      if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
        return;
      }
    } catch (_) {}
    try {
      hapticAction();
    } catch (_) {}
  }

  Future<void> _playPreloaded(AudioPlayer? player, double volume) async {
    if (player == null) return;
    try {
      if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
        return;
      }
    } catch (_) {}
    try {
      final clamped = volume.clamp(0.0, 1.0);
      final prevVol = _appliedVolumes[player.playerId];
      if (prevVol == null || (prevVol - clamped).abs() > 0.01) {
        _appliedVolumes[player.playerId] = clamped;
        await player.setVolume(clamped);
      }
      if (player.state == PlayerState.playing) {
        await player.stop();
      }
      await player.resume();
    } catch (e) {
      debugPrint('AudioService play error: $e');
    }
  }

  /// Plays card swipe sound effect with low latency.
  Future<void> playCard() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastCardPlayEpochMs < 35) return;
    _lastCardPlayEpochMs = now;

    _triggerHaptic(HapticFeedback.selectionClick);

    if (!SettingsService.instance.sfxEnabled) return;
    await _playPreloaded(
      _cardPlayer,
      0.7 * SettingsService.instance.sfxVolume,
    );
  }

  /// Plays trick collection sound.
  Future<void> playCollection() async {
    _triggerHaptic(HapticFeedback.lightImpact);

    if (!SettingsService.instance.sfxEnabled) return;
    await _playPreloaded(
      _collectPlayer,
      0.8 * SettingsService.instance.sfxVolume,
    );
  }

  /// Triggers celebratory haptic and victory fanfare.
  Future<void> playWin() async {
    _triggerHaptic(HapticFeedback.heavyImpact);

    if (!SettingsService.instance.sfxEnabled) return;
    await _playPreloaded(
      _winPlayer,
      0.9 * SettingsService.instance.sfxVolume,
    );
  }

  /// Triggers defeat audio cue.
  Future<void> playDefeat() async {
    _triggerHaptic(HapticFeedback.vibrate);

    if (!SettingsService.instance.sfxEnabled) return;
    await _playPreloaded(
      _defeatPlayer,
      0.8 * SettingsService.instance.sfxVolume,
    );
  }

  /// Triggers high-stake Risk/Dash success fanfare.
  Future<void> playRiskWin() async {
    _triggerHaptic(HapticFeedback.heavyImpact);

    if (!SettingsService.instance.sfxEnabled) return;
    await _playPreloaded(
      _riskPlayer,
      0.9 * SettingsService.instance.sfxVolume,
    );
  }

  /// Triggers earthquake rumble haptics and card slide audio.
  Future<void> playEarthquakeSlam() async {
    try {
      if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
        return;
      }
    } catch (_) {}

    _triggerHaptic(HapticFeedback.heavyImpact);
    _triggerHaptic(HapticFeedback.vibrate);

    // Secondary rumble pulses for real shockwave feel
    _hapticTimers
      ..add(Timer(const Duration(milliseconds: 140), () {
        _triggerHaptic(HapticFeedback.heavyImpact);
      }))
      ..add(Timer(const Duration(milliseconds: 320), () {
        _triggerHaptic(HapticFeedback.vibrate);
      }));

    if (!SettingsService.instance.sfxEnabled) return;
    await _playPreloaded(
      _cardPlayer,
      0.8 * SettingsService.instance.sfxVolume,
    );
  }

  /// Cleanly disposes audio players.
  void dispose() {
    for (final t in _hapticTimers) {
      t.cancel();
    }
    _hapticTimers.clear();
    for (final p in _cardPool) {
      p.dispose();
    }
    _cardPool.clear();
    _appliedVolumes.clear();
    _collectPlayer?.dispose();
    _winPlayer?.dispose();
    _defeatPlayer?.dispose();
    _riskPlayer?.dispose();
    _collectPlayer = null;
    _winPlayer = null;
    _defeatPlayer = null;
    _riskPlayer = null;
    _initialized = false;
  }
}

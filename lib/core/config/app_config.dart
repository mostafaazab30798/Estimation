// W0.9 / W1.10 — Build-time environment selection (no hardcoded credentials).

import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

enum AppEnvironment {
  dev,
  staging,
  production;

  static AppEnvironment parse(String raw) {
    switch (raw.trim().toLowerCase()) {
      case 'dev':
      case 'development':
        return AppEnvironment.dev;
      case 'staging':
      case 'stage':
        return AppEnvironment.staging;
      case 'prod':
      case 'production':
      default:
        return AppEnvironment.production;
    }
  }

  String get label => switch (this) {
        AppEnvironment.dev => 'dev',
        AppEnvironment.staging => 'staging',
        AppEnvironment.production => 'production',
      };
}

class AppConfig {
  AppConfig._();

  static const String _envRaw =
      String.fromEnvironment('APP_ENV', defaultValue: 'production');
  static const String _supabaseUrl =
      String.fromEnvironment('SUPABASE_URL', defaultValue: '');
  static const String _supabaseAnonKey =
      String.fromEnvironment('SUPABASE_ANON_KEY', defaultValue: '');
  static const String _prodProjectRef = String.fromEnvironment(
    'PROD_PROJECT_REF',
    defaultValue: 'eqmkbfxerxqihforsgvx',
  );

  static String? _fallbackEnv;
  static String? _fallbackSupabaseUrl;
  static String? _fallbackSupabaseAnonKey;
  static String? _fallbackProdProjectRef;
  static bool? _fallbackServerAuthority;

  /// Production project ref — staging/dev builds must not target this host.
  static String get productionProjectRef =>
      _prodProjectRef.isNotEmpty &&
              const bool.hasEnvironment('PROD_PROJECT_REF')
          ? _prodProjectRef
          : (_fallbackProdProjectRef ?? _prodProjectRef);

  static AppEnvironment get environment => AppEnvironment.parse(
        const bool.hasEnvironment('APP_ENV')
            ? _envRaw
            : (_fallbackEnv ?? _envRaw),
      );

  static String get supabaseUrl {
    final resolved =
        _supabaseUrl.isNotEmpty ? _supabaseUrl : (_fallbackSupabaseUrl ?? '');
    _requireNonEmpty(resolved, 'SUPABASE_URL');
    return resolved;
  }

  static String get supabaseAnonKey {
    final resolved = _supabaseAnonKey.isNotEmpty
        ? _supabaseAnonKey
        : (_fallbackSupabaseAnonKey ?? '');
    _requireNonEmpty(resolved, 'SUPABASE_ANON_KEY');
    return resolved;
  }

  static bool? get fallbackServerAuthority => _fallbackServerAuthority;

  static bool get isProduction => environment == AppEnvironment.production;

  static bool get usesExplicitDartDefines =>
      _supabaseUrl.isNotEmpty && _supabaseAnonKey.isNotEmpty;

  /// Loads `config/env.<flavor>.json` from bundled assets when plain
  /// `flutter run` was invoked without `--dart-define-from-file`.
  /// Explicit `--dart-define` values always take precedence.
  static Future<void> ensureLoaded({String? flavor}) async {
    if (usesExplicitDartDefines) return;
    final normalized = (flavor ?? 'prod').trim().toLowerCase();
    final assetPath = switch (normalized) {
      'dev' || 'development' => 'config/env.dev.json',
      'staging' || 'stage' => 'config/env.staging.json',
      _ => 'config/env.prod.json',
    };
    try {
      final raw = await rootBundle.loadString(assetPath);
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      _fallbackEnv = decoded['APP_ENV']?.toString();
      _fallbackSupabaseUrl = decoded['SUPABASE_URL']?.toString();
      _fallbackSupabaseAnonKey = decoded['SUPABASE_ANON_KEY']?.toString();
      _fallbackProdProjectRef = decoded['PROD_PROJECT_REF']?.toString();
      final rawAuthority = decoded['SERVER_AUTHORITY']?.toString().toLowerCase();
      if (rawAuthority == 'true') {
        _fallbackServerAuthority = true;
      } else if (rawAuthority == 'false') {
        _fallbackServerAuthority = false;
      }
    } catch (e) {
      debugPrint('[AppConfig] No bundled fallback at $assetPath: $e');
    }
  }

  @visibleForTesting
  static void resetFallbackForTest() {
    _fallbackEnv = null;
    _fallbackSupabaseUrl = null;
    _fallbackSupabaseAnonKey = null;
    _fallbackProdProjectRef = null;
    _fallbackServerAuthority = null;
  }

  /// Call once at startup before [Supabase.initialize].
  static void validateConfiguration() {
    final url = supabaseUrl;
    final key = supabaseAnonKey;

    if (!url.startsWith('https://') && !url.startsWith('http://127.0.0.1')) {
      throw StateError('SUPABASE_URL must be a valid HTTP(S) URL: $url');
    }
    if (key.length < 20) {
      throw StateError('SUPABASE_ANON_KEY looks invalid (too short).');
    }
    if (environment == AppEnvironment.staging &&
        url.contains(productionProjectRef)) {
      throw StateError(
        'Staging build targets production Supabase ($productionProjectRef). '
        'Use a separate staging project in config/env.staging.json.',
      );
    }
    if (environment == AppEnvironment.dev && url.contains(productionProjectRef)) {
      debugPrint(
        '[AppConfig] Warning: dev build is pointed at production Supabase '
        '($productionProjectRef). Prefer config/env.dev.json with local stack.',
      );
    }
  }

  static void _requireNonEmpty(String value, String name) {
    if (value.isNotEmpty) return;
    throw StateError(
      '$name is required. Run with '
      '--dart-define-from-file=config/env.prod.json (see docs/env-setup.md).',
    );
  }

  /// Extracts the project ref from a Supabase project URL host.
  static String? projectRefFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return null;
    final parts = uri.host.split('.');
    if (parts.length >= 3 && parts[1] == 'supabase') return parts[0];
    return null;
  }
}

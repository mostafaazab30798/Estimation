import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:estimation/core/config/app_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppConfig', () {
    tearDown(() {
      AppConfig.resetFallbackForTest();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler('flutter/assets', null);
    });

    test('parses environment label', () {
      expect(AppEnvironment.parse('production').label, 'production');
      expect(AppEnvironment.parse('staging').label, 'staging');
      expect(AppEnvironment.parse('dev').label, 'dev');
    });

    test('projectRefFromUrl extracts Supabase project ref', () {
      expect(
        AppConfig.projectRefFromUrl('https://abcxyz.supabase.co'),
        'abcxyz',
      );
      expect(
        AppConfig.projectRefFromUrl('http://127.0.0.1:54321'),
        isNull,
      );
    });

    test('validateConfiguration requires dart-defines when fallback not loaded', () {
      AppConfig.resetFallbackForTest();
      expect(
        () => AppConfig.validateConfiguration(),
        throwsA(isA<StateError>()),
      );
    });

    test('ensureLoaded loads bundled config/env.prod.json for plain flutter run', () async {
      rootBundle.evict('config/env.prod.json');
      if (!File('config/env.prod.json').existsSync()) {
        final mockBytes = utf8.encode(jsonEncode({
          'APP_ENV': 'production',
          'SUPABASE_URL': 'https://example.supabase.co',
          'SUPABASE_ANON_KEY': 'anon_placeholder_key_over_twenty_chars',
          'SERVER_AUTHORITY': 'true',
        }));
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler('flutter/assets', (message) async {
          return ByteData.sublistView(Uint8List.fromList(mockBytes));
        });
      }
      await AppConfig.ensureLoaded(flavor: 'prod');
      expect(() => AppConfig.validateConfiguration(), returnsNormally);
      expect(AppConfig.isProduction, isTrue);
      expect(AppConfig.fallbackServerAuthority, isTrue);
    });
  });
}

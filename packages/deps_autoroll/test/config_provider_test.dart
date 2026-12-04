// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server_test/test_logging.dart';
import 'package:deps_autoroll/src/config_provider.dart';
import 'package:test/test.dart';

import 'test_fakes.dart';

void main() {
  useTestLoggerPerTest();

  group('DepsAutorollConfig', () {
    test('parses valid JSON, optional audit fields, and serializes back', () {
      final config = DepsAutorollConfig.fromJson(const <String, Object?>{
        'enabled_dependencies': <String>['dart-sdk', 'fuchsia-linux-sdk'],
      });
      expect(config.enabledDependencies, <String>[
        'dart-sdk',
        'fuchsia-linux-sdk',
      ]);
      expect(config.pauseAll, isFalse);
      expect(config.skipAutosubmit, isFalse);
      expect(config.updatedBy, isNull);
      expect(config.updatedAt, isNull);
      expect(config.toJson(), <String, Object?>{
        'enabled_dependencies': <String>['dart-sdk', 'fuchsia-linux-sdk'],
        'pause_all': false,
        'skip_autosubmit': false,
      });

      final stamp = DateTime.utc(2026, 11, 18, 22, 30);
      final pausedConfig = DepsAutorollConfig.fromJson(<String, Object?>{
        'enabled_dependencies': <String>['skia', 'icu', 'skia'],
        'pause_all': true,
        'skip_autosubmit': true,
        'updated_by': '  operator@google.com ',
        'updated_at': stamp.toIso8601String(),
      });
      expect(pausedConfig.enabledDependencies, <String>['skia', 'icu']);
      expect(pausedConfig.pauseAll, isTrue);
      expect(pausedConfig.skipAutosubmit, isTrue);
      expect(pausedConfig.updatedBy, 'operator@google.com');
      expect(pausedConfig.updatedAt, stamp);
      expect(pausedConfig.toJson(), <String, Object?>{
        'enabled_dependencies': <String>['skia', 'icu'],
        'pause_all': true,
        'skip_autosubmit': true,
        'updated_by': 'operator@google.com',
        'updated_at': stamp.toIso8601String(),
      });

      final epochConfig = DepsAutorollConfig.fromJson(<String, Object?>{
        'enabled_dependencies': <String>['skia'],
        'updated_at': stamp.millisecondsSinceEpoch,
      });
      expect(epochConfig.updatedAt, stamp);
    });

    test('supports equality, hashCode, and toString with skipAutosubmit', () {
      const configA = DepsAutorollConfig(
        enabledDependencies: <String>['skia'],
        skipAutosubmit: false,
      );
      const configB = DepsAutorollConfig(
        enabledDependencies: <String>['skia'],
        skipAutosubmit: false,
      );
      const configC = DepsAutorollConfig(
        enabledDependencies: <String>['skia'],
        skipAutosubmit: true,
      );
      expect(configA, equals(configB));
      expect(configA.hashCode, equals(configB.hashCode));
      expect(configA, isNot(equals(configC)));
      expect(configC.toString(), contains('skipAutosubmit: true'));
    });

    test('rejects malformed JSON fields', () {
      expect(
        () => DepsAutorollConfig.fromJson(const <String, Object?>{}),
        throwsFormatException,
      );
      expect(
        () => DepsAutorollConfig.fromJson(const <String, Object?>{
          'enabled_dependencies': 'skia',
        }),
        throwsFormatException,
      );
      expect(
        () => DepsAutorollConfig.fromJson(const <String, Object?>{
          'enabled_dependencies': <Object?>[''],
        }),
        throwsFormatException,
      );
      expect(
        () => DepsAutorollConfig.fromJson(const <String, Object?>{
          'enabled_dependencies': <String>['skia'],
          'pause_all': 'yes',
        }),
        throwsFormatException,
      );
      expect(
        () => DepsAutorollConfig.fromJson(const <String, Object?>{
          'enabled_dependencies': <String>['skia'],
          'skip_autosubmit': 'yes',
        }),
        throwsFormatException,
      );
      expect(
        () => DepsAutorollConfig.fromJson(const <String, Object?>{
          'enabled_dependencies': <String>['skia'],
          'updated_by': 123,
        }),
        throwsFormatException,
      );
      expect(
        () => DepsAutorollConfig.fromJson(const <String, Object?>{
          'enabled_dependencies': <String>['skia'],
          'updated_at': 'not-a-timestamp',
        }),
        throwsFormatException,
      );
    });

    test('copyWith replaces only the specified fields', () {
      const config = DepsAutorollConfig(
        enabledDependencies: <String>['skia', 'icu'],
      );

      final paused = config.copyWith(pauseAll: true);
      expect(paused.enabledDependencies, <String>['skia', 'icu']);
      expect(paused.pauseAll, isTrue);
      expect(paused.skipAutosubmit, isFalse);

      final updated = paused.copyWith(
        enabledDependencies: <String>['icu'],
        skipAutosubmit: true,
        updatedBy: 'ops@google.com',
      );
      expect(
        updated,
        const DepsAutorollConfig(
          enabledDependencies: <String>['icu'],
          pauseAll: true,
          skipAutosubmit: true,
          updatedBy: 'ops@google.com',
        ),
      );
      expect(
        () => updated.enabledDependencies.add('skia'),
        throwsUnsupportedError,
      );
    });
  });

  group('StaticConfigProvider', () {
    test('returns in-memory configuration and reflects updates', () async {
      final provider = StaticConfigProvider(
        const DepsAutorollConfig(enabledDependencies: <String>['skia']),
      );
      expect((await provider.getConfig()).enabledDependencies, <String>[
        'skia',
      ]);

      provider.config = const DepsAutorollConfig(
        enabledDependencies: <String>['skia', 'icu'],
        pauseAll: true,
      );
      final updated = await provider.getConfig();
      expect(updated.enabledDependencies, <String>['skia', 'icu']);
      expect(updated.pauseAll, isTrue);
    });
  });
}

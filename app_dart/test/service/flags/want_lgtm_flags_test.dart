// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/flags/want_lgtm_flags.dart';
import 'package:github/github.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  useTestLoggerPerTest();

  group('WantLgtmFlags', () {
    test('defaultInstance has expected defaults', () {
      const flags = WantLgtmFlags.defaultInstance;
      expect(flags.enabled, isFalse);
      expect(flags.enabledRepos, isEmpty);
    });

    test('isEnabledForRepo returns false when enabled is false', () {
      final flags = WantLgtmFlags(
        enabled: false,
        enabledRepos: ['flutter/cocoon'],
      );
      expect(
        flags.isEnabledForRepo(RepositorySlug('flutter', 'cocoon')),
        isFalse,
      );
      expect(
        flags.isEnabledForRepo(RepositorySlug('flutter', 'flutter')),
        isFalse,
      );
    });

    test('isEnabledForRepo matches case-insensitively and canonicalizes', () {
      final flags = WantLgtmFlags(
        enabled: true,
        enabledRepos: [' flutter/Cocoon ', 'FLUTTER/cocoon'],
      );
      expect(flags.enabledRepos, ['flutter/cocoon']);
      expect(
        flags.isEnabledForRepo(RepositorySlug('flutter', 'cocoon')),
        isTrue,
      );
      expect(
        flags.isEnabledForRepo(RepositorySlug('Flutter', 'COCOON')),
        isTrue,
      );
      expect(
        flags.isEnabledForRepo(RepositorySlug('flutter', 'flutter')),
        isFalse,
      );
    });

    test('rejects malformed repository slugs', () {
      for (final bad in const [
        '',
        'flutter',
        'flutter/',
        '/rfc',
        'flutter/rfc/extra',
        'flutter / rfc',
      ]) {
        expect(
          () => WantLgtmFlags(enabled: true, enabledRepos: [bad]),
          throwsA(isA<FormatException>()),
          reason: 'Expected FormatException for "$bad"',
        );
      }
    });

    test('JSON round-trip preserves values and ignores legacy keys', () {
      final flags = WantLgtmFlags(
        enabled: true,
        enabledRepos: ['flutter/cocoon', 'flutter/rfc'],
      );
      final json = <String, Object?>{...flags.toJson(), 'useForAllRepos': true};
      final decoded = WantLgtmFlags.fromJson(json);

      expect(decoded.enabled, isTrue);
      expect(decoded.enabledRepos, ['flutter/cocoon', 'flutter/rfc']);
    });
  });

  group('DynamicConfig integration', () {
    test('defaultInstance has default ciEnabledRepos and wantLgtm', () {
      expect(DynamicConfig.defaultInstance.ciEnabledRepos, [
        'flutter/cocoon',
        'flutter/flutter',
        'flutter/packages',
      ]);
      expect(DynamicConfig.defaultInstance.ciEnabledRepoSlugs, {
        RepositorySlug('flutter', 'cocoon'),
        RepositorySlug('flutter', 'flutter'),
        RepositorySlug('flutter', 'packages'),
      });
      expect(DynamicConfig.defaultInstance.wantLgtm.enabled, isFalse);
      expect(
        DynamicConfig.defaultInstance.isWantLgtmEnabledForRepo(
          RepositorySlug('flutter', 'cocoon'),
        ),
        isFalse,
      );
    });

    test('parses ciEnabledRepos and wantLgtm from YAML', () {
      const yamlContent = '''
ciEnabledRepos:
  - flutter/Flutter
  - flutter/cocoon
wantLgtm:
  enabled: true
  enabledRepos:
    - flutter/cocoon
    - flutter/rfc
''';
      final yaml = loadYaml(yamlContent) as YamlMap;
      final config = DynamicConfig.fromYaml(yaml);

      expect(config.ciEnabledRepos, ['flutter/flutter', 'flutter/cocoon']);
      expect(config.ciEnabledRepoSlugs, {
        RepositorySlug('flutter', 'flutter'),
        RepositorySlug('flutter', 'cocoon'),
      });
      expect(
        identical(config.ciEnabledRepoSlugs, config.ciEnabledRepoSlugs),
        isTrue,
      );
      expect(
        config.ciEnabledRepoSlugs.contains(
          RepositorySlug('Flutter', 'FLUTTER'),
        ),
        isTrue,
      );
      expect(
        config.ciEnabledRepoSlugs.contains(RepositorySlug('flutter', 'rfc')),
        isFalse,
      );
      expect(config.wantLgtm.enabled, isTrue);
      expect(
        config.isWantLgtmEnabledForRepo(RepositorySlug('flutter', 'rfc')),
        isTrue,
      );
      expect(
        config.isWantLgtmEnabledForRepo(RepositorySlug('flutter', 'flutter')),
        isFalse,
      );
    });

    test('rejects malformed ciEnabledRepos in YAML', () {
      const yamlContent = '''
ciEnabledRepos:
  - not-a-slug
''';
      final yaml = loadYaml(yamlContent) as YamlMap;
      expect(
        () => DynamicConfig.fromYaml(yaml),
        throwsA(isA<FormatException>()),
      );
    });
  });
}

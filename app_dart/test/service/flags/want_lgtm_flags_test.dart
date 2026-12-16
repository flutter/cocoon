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
      expect(flags.useForAllRepos, isFalse);
      expect(flags.enabledRepos, isEmpty);
      expect(flags.requiredRepos, isEmpty);
    });

    test('factory defaults omitted fields to defaultInstance', () {
      final flags = WantLgtmFlags();
      expect(flags.enabled, isFalse);
      expect(flags.useForAllRepos, isFalse);
      expect(flags.enabledRepos, isEmpty);
      expect(flags.requiredRepos, isEmpty);
    });

    test('isEnabledForRepo returns false when enabled is false', () {
      final flags = WantLgtmFlags(
        enabled: false,
        useForAllRepos: true,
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

    test(
      'isEnabledForRepo returns true for any repo when useForAllRepos is true',
      () {
        final flags = WantLgtmFlags(
          enabled: true,
          useForAllRepos: true,
          enabledRepos: [],
        );
        expect(
          flags.isEnabledForRepo(RepositorySlug('flutter', 'cocoon')),
          isTrue,
        );
        expect(
          flags.isEnabledForRepo(RepositorySlug('flutter', 'flutter')),
          isTrue,
        );
      },
    );

    test('isEnabledForRepo matches case-insensitively in enabledRepos', () {
      final flags = WantLgtmFlags(
        enabled: true,
        useForAllRepos: false,
        enabledRepos: ['flutter/Cocoon'],
      );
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

    test('isRequiredForRepo returns false when enabled is false', () {
      final flags = WantLgtmFlags(
        enabled: false,
        useForAllRepos: true,
        enabledRepos: ['flutter/cocoon'],
        requiredRepos: ['flutter/cocoon'],
      );
      expect(
        flags.isRequiredForRepo(RepositorySlug('flutter', 'cocoon')),
        isFalse,
      );
    });

    test('isRequiredForRepo returns false when repo is not enabled', () {
      final flags = WantLgtmFlags(
        enabled: true,
        useForAllRepos: false,
        enabledRepos: ['flutter/flutter'],
        requiredRepos: ['flutter/cocoon'],
      );
      expect(
        flags.isRequiredForRepo(RepositorySlug('flutter', 'cocoon')),
        isFalse,
      );
    });

    test(
      'isRequiredForRepo requires explicit listing even when useForAllRepos is true',
      () {
        final flags = WantLgtmFlags(
          enabled: true,
          useForAllRepos: true,
          enabledRepos: [],
          requiredRepos: ['flutter/cocoon'],
        );
        expect(
          flags.isRequiredForRepo(RepositorySlug('flutter', 'cocoon')),
          isTrue,
        );
        expect(
          flags.isRequiredForRepo(RepositorySlug('flutter', 'flutter')),
          isFalse,
        );
      },
    );

    test(
      'isRequiredForRepo matches case-insensitively when repo is enabled',
      () {
        final flags = WantLgtmFlags(
          enabled: true,
          useForAllRepos: false,
          enabledRepos: ['flutter/Cocoon', 'flutter/flutter'],
          requiredRepos: ['Flutter/Cocoon'],
        );
        expect(
          flags.isRequiredForRepo(RepositorySlug('flutter', 'cocoon')),
          isTrue,
        );
        expect(
          flags.isRequiredForRepo(RepositorySlug('FLUTTER', 'COCOON')),
          isTrue,
        );
        expect(
          flags.isRequiredForRepo(RepositorySlug('flutter', 'flutter')),
          isFalse,
        );
      },
    );

    test('JSON round-trip preserves values', () {
      final flags = WantLgtmFlags(
        enabled: true,
        useForAllRepos: false,
        enabledRepos: ['flutter/cocoon', 'flutter/flutter'],
        requiredRepos: ['flutter/cocoon'],
      );
      final json = flags.toJson();
      final decoded = WantLgtmFlags.fromJson(json);

      expect(decoded.enabled, isTrue);
      expect(decoded.useForAllRepos, isFalse);
      expect(decoded.enabledRepos, ['flutter/cocoon', 'flutter/flutter']);
      expect(decoded.requiredRepos, ['flutter/cocoon']);
    });

    test(
      'fromJson defaults omitted or null requiredRepos to empty list (N-1)',
      () {
        final omitted = WantLgtmFlags.fromJson(<String, Object?>{
          'enabled': true,
          'useForAllRepos': false,
          'enabledRepos': ['flutter/cocoon'],
        });
        expect(omitted.requiredRepos, isEmpty);
        expect(
          omitted.isRequiredForRepo(RepositorySlug('flutter', 'cocoon')),
          isFalse,
        );

        final explicitNull = WantLgtmFlags.fromJson(<String, Object?>{
          'enabled': true,
          'useForAllRepos': false,
          'enabledRepos': ['flutter/cocoon'],
          'requiredRepos': null,
        });
        expect(explicitNull.requiredRepos, isEmpty);
        expect(
          explicitNull.isRequiredForRepo(RepositorySlug('flutter', 'cocoon')),
          isFalse,
        );
      },
    );

    test('requiredRepos is unmodifiable and isolated from caller list', () {
      final source = <String>['flutter/cocoon'];
      final flags = WantLgtmFlags(
        enabled: true,
        enabledRepos: const <String>['flutter/cocoon'],
        requiredRepos: source,
      );
      source.add('flutter/flutter');

      expect(flags.requiredRepos, ['flutter/cocoon']);
      expect(
        () => flags.requiredRepos.add('flutter/packages'),
        throwsUnsupportedError,
      );

      final decoded = WantLgtmFlags.fromJson(<String, Object?>{
        'enabled': true,
        'useForAllRepos': false,
        'enabledRepos': <String>['flutter/cocoon'],
        'requiredRepos': <String>['flutter/cocoon'],
      });
      expect(
        () => decoded.requiredRepos.add('flutter/packages'),
        throwsUnsupportedError,
      );
    });
  });

  group('DynamicConfig integration', () {
    test('defaultInstance contains WantLgtmFlags.defaultInstance', () {
      expect(DynamicConfig.defaultInstance.wantLgtm.enabled, isFalse);
      expect(DynamicConfig.defaultInstance.wantLgtm.requiredRepos, isEmpty);
      expect(
        DynamicConfig.defaultInstance.isWantLgtmEnabledForRepo(
          RepositorySlug('flutter', 'cocoon'),
        ),
        isFalse,
      );
      expect(
        DynamicConfig.defaultInstance.isWantLgtmRequiredForRepo(
          RepositorySlug('flutter', 'cocoon'),
        ),
        isFalse,
      );
    });

    test('parses wantLgtm from YAML without requiredRepos (N-1)', () {
      const yamlContent = '''
wantLgtm:
  enabled: true
  useForAllRepos: false
  enabledRepos:
    - flutter/cocoon
''';
      final yaml = loadYaml(yamlContent) as YamlMap;
      final config = DynamicConfig.fromYaml(yaml);

      expect(config.wantLgtm.enabled, isTrue);
      expect(config.wantLgtm.requiredRepos, isEmpty);
      expect(
        config.isWantLgtmEnabledForRepo(RepositorySlug('flutter', 'cocoon')),
        isTrue,
      );
      expect(
        config.isWantLgtmEnabledForRepo(RepositorySlug('flutter', 'flutter')),
        isFalse,
      );
      expect(
        config.isWantLgtmRequiredForRepo(RepositorySlug('flutter', 'cocoon')),
        isFalse,
      );
    });

    test(
      'parses wantLgtm.requiredRepos from YAML and delegates via isWantLgtmRequiredForRepo',
      () {
        const yamlContent = '''
wantLgtm:
  enabled: true
  useForAllRepos: false
  enabledRepos:
    - flutter/cocoon
    - flutter/flutter
  requiredRepos:
    - flutter/cocoon
    - flutter/packages
''';
        final yaml = loadYaml(yamlContent) as YamlMap;
        final config = DynamicConfig.fromYaml(yaml);

        expect(config.wantLgtm.requiredRepos, [
          'flutter/cocoon',
          'flutter/packages',
        ]);
        expect(
          config.isWantLgtmRequiredForRepo(RepositorySlug('flutter', 'cocoon')),
          isTrue,
        );
        expect(
          config.isWantLgtmRequiredForRepo(RepositorySlug('Flutter', 'COCOON')),
          isTrue,
        );
        expect(
          config.isWantLgtmRequiredForRepo(
            RepositorySlug('flutter', 'flutter'),
          ),
          isFalse,
        );
        expect(
          config.isWantLgtmRequiredForRepo(
            RepositorySlug('flutter', 'packages'),
          ),
          isFalse,
        );
      },
    );
  });
}

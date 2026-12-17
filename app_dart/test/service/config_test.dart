// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/fake_secret_manager.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:github/github.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  useTestLoggerPerTest();

  late CacheService cacheService;
  late Config config;
  late FakeSecretManager secrets;

  setUp(() async {
    cacheService = CacheService.inMemory();
    secrets = FakeSecretManager();
    config = Config(
      cacheService,
      secrets,
      initialConfig: DynamicConfig.fromJson({}),
    );
  });

  test('generateGithubToken pulls from cache', () async {
    const configValue = 'githubToken';
    final cachedValue = Uint8List.fromList(configValue.codeUnits);
    await cacheService.set(
      Config.configCacheName,
      'githubToken-${Config.flutterSlug}',
      cachedValue,
    );

    final githubToken = await config.generateGithubToken(Config.flutterSlug);
    expect(githubToken, 'githubToken');
  });

  test(
    'generateGithubToken resolves installation ID from dynamic config',
    () async {
      secrets.putString('APP_DART_GITHUBAPP_PRIVATE_PEM', _testKeyPem);
      secrets.putString('APP_DART_GITHUBAPP_ID', '99999');

      Uri? requestedUri;
      final mockClient = MockClient((request) async {
        requestedUri = request.url;
        return http.Response(jsonEncode({'token': 'minted-token'}), 201);
      });
      final dynamicConfig = Config(
        cacheService,
        secrets,
        httpClient: mockClient,
        initialConfig: DynamicConfig(
          githubAppInstallations: {'flutter/rfc': 10381585},
        ),
      );

      final token = await dynamicConfig.generateGithubToken(
        RepositorySlug('Flutter', 'RFC'),
      );
      expect(token, 'minted-token');
      expect(
        requestedUri,
        Uri.https('api.github.com', 'app/installations/10381585/access_tokens'),
      );
    },
  );

  test(
    'generateGithubToken throws StateError when repo is missing from config',
    () async {
      await expectLater(
        config.generateGithubToken(RepositorySlug('flutter', 'unknown')),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('flutter/unknown'),
              contains('githubAppInstallations'),
            ),
          ),
        ),
      );
    },
  );

  test('geminiLogAnalyzerKey pulls from cache', () async {
    const secretValue = 'my-gemini-key';
    final cachedValue = Uint8List.fromList(secretValue.codeUnits);
    await cacheService.set(
      Config.configCacheName,
      'APP_DART_GEMINI_LOG_ANALYZER_KEY',
      cachedValue,
    );

    final key = await config.geminiLogAnalyzerKey;
    expect(key, equals('my-gemini-key'));
  });

  test('Returns the right flutter gold alert', () {
    expect(
      config.flutterGoldAlertConstant(RepositorySlug.full('flutter/flutter')),
      contains('package:flutter'),
    );
    expect(
      config.flutterGoldAlertConstant(RepositorySlug.full('flutter/engine')),
      isNot(contains('package:flutter')),
    );
  });

  group('dynamic config', () {
    test(
      'current config.yaml is parsable and satisfies schema invariants',
      () async {
        final rawConfigText = await File('config.yaml').readAsString();
        expect(
          rawConfigText.startsWith(
            '# yaml-language-server: \$schema=./config.schema.json\n',
          ),
          isTrue,
          reason:
              'config.yaml must keep its yaml-language-server schema header',
        );

        final yaml = loadYaml(rawConfigText) as YamlMap;
        final parsed = DynamicConfig.fromYaml(yaml);
        expect(
          DynamicConfig.fromLocalFileSystem().toJson(),
          equals(parsed.toJson()),
          reason: 'generated_config.dart must stay in sync with config.yaml',
        );
        expect(parsed.ciEnabledRepos, isNotEmpty);
        expect(
          parsed.ciEnabledRepos.toSet().length,
          parsed.ciEnabledRepos.length,
          reason: 'ciEnabledRepos must not contain duplicate entries',
        );
        expect(parsed.githubAppInstallations, isNotEmpty);
        expect(
          parsed.wantLgtm.enabledRepos.toSet().length,
          parsed.wantLgtm.enabledRepos.length,
          reason: 'wantLgtm.enabledRepos must not contain duplicate entries',
        );
        expect(
          parsed.omitDashboardChecks.useForUsers.toSet().length,
          parsed.omitDashboardChecks.useForUsers.length,
          reason:
              'omitDashboardChecks.useForUsers must not contain duplicate entries',
        );
        expect(
          parsed.omitDashboardChecks.useForUsers,
          everyElement(isNotEmpty),
          reason: 'omitDashboardChecks.useForUsers entries must be non-empty',
        );

        // Every repo referenced in ciEnabledRepos or wantLgtm.enabledRepos must
        // have a valid positive GitHub App installation ID.
        for (final entry in parsed.githubAppInstallations.entries) {
          expect(entry.key, matches(_repoSlugPattern));
          expect(entry.value, greaterThan(0));
        }
        for (final repo in parsed.ciEnabledRepos) {
          expect(repo, matches(_repoSlugPattern));
          expect(
            parsed.githubAppInstallations.containsKey(repo),
            isTrue,
            reason:
                'ciEnabledRepos entry "$repo" must have an entry in '
                'githubAppInstallations',
          );
        }
        for (final repo in parsed.wantLgtm.enabledRepos) {
          expect(repo, matches(_repoSlugPattern));
          expect(
            parsed.githubAppInstallations.containsKey(repo),
            isTrue,
            reason:
                'wantLgtm.enabledRepos entry "$repo" must have an entry in '
                'githubAppInstallations',
          );
        }
        _expectValidWantLgtmRequiredRepos(parsed, _repoSlugPattern);

        // Guard against typos in config.yaml and keep config.schema.json synced
        // with DynamicConfig.
        const legacyConfigKeys = {'allowManualTreeClosures'};
        final expectedJson = DynamicConfig.defaultInstance.toJson();
        final allowedTopLevelKeys = {...expectedJson.keys, ...legacyConfigKeys};

        final yamlKeys = yaml.keys.cast<String>().toSet();
        expect(
          yamlKeys.difference(allowedTopLevelKeys),
          isEmpty,
          reason: 'Unknown top-level key(s) in config.yaml',
        );

        final schema =
            jsonDecode(await File('config.schema.json').readAsString())
                as Map<String, Object?>;
        final schemaProperties = schema['properties']! as Map<String, Object?>;
        expect(
          schemaProperties.keys.toSet(),
          equals(allowedTopLevelKeys),
          reason:
              'config.schema.json top-level properties must match DynamicConfig',
        );

        for (final MapEntry(:key, :value) in expectedJson.entries) {
          if (value is! Map<String, Object?> ||
              key == 'githubAppInstallations') {
            continue;
          }
          final expectedSubKeys = value.keys.toSet();
          final yamlSubMap = yaml[key];
          if (yamlSubMap is YamlMap) {
            expect(
              yamlSubMap.keys.cast<String>().toSet().difference(
                expectedSubKeys,
              ),
              isEmpty,
              reason: 'Unknown nested key(s) under "$key" in config.yaml',
            );
          }
          final schemaSub = schemaProperties[key]! as Map<String, Object?>;
          final schemaSubProps =
              (schemaSub['properties'] as Map<String, Object?>?) ?? const {};
          expect(
            schemaSubProps.keys.toSet(),
            equals(expectedSubKeys),
            reason:
                'config.schema.json properties under "$key" must match DynamicConfig',
          );
        }
      },
    );

    test('supportedRepos defaults to CI repos and reflects ciEnabledRepos', () {
      expect(config.supportedRepos, {
        Config.cocoonSlug,
        Config.flutterSlug,
        Config.packagesSlug,
      });

      final customConfig = Config(
        cacheService,
        secrets,
        initialConfig: DynamicConfig(
          ciEnabledRepos: ['flutter/flutter', 'flutter/core-packages'],
        ),
      );
      expect(customConfig.supportedRepos, {
        Config.flutterSlug,
        RepositorySlug('flutter', 'core-packages'),
      });
    });

    test(
      'parses githubAppInstallations from YAML and defaults when omitted',
      () {
        final yaml =
            loadYaml('''
githubAppInstallations:
  flutter/cocoon: 10381585
  flutter/rfc: 10381585
''')
                as YamlMap;
        final parsed = DynamicConfig.fromYaml(yaml);
        expect(parsed.githubAppInstallations, {
          'flutter/cocoon': 10381585,
          'flutter/rfc': 10381585,
        });

        expect(DynamicConfig.fromJson({}).githubAppInstallations, isEmpty);
        expect(
          DynamicConfig.fromJson({
            'githubAppInstallations': null,
          }).githubAppInstallations,
          isEmpty,
        );
        expect(
          () => parsed.githubAppInstallations['flutter/other'] = 1,
          throwsUnsupportedError,
        );
      },
    );

    test('ciEnabledRepos and githubAppInstallations are unmodifiable', () {
      final dynamicConfig = DynamicConfig(
        ciEnabledRepos: ['flutter/flutter'],
        githubAppInstallations: {'flutter/flutter': 10381585},
      );
      expect(
        () => dynamicConfig.ciEnabledRepos.add('flutter/other'),
        throwsUnsupportedError,
      );
      expect(
        () => dynamicConfig.githubAppInstallations['flutter/other'] = 1,
        throwsUnsupportedError,
      );
    });

    test('isOmitDashboardChecksEnabledForUser when useForAll is true', () {
      final config = DynamicConfig(
        omitDashboardChecks: OmitDashboardChecks(useForAll: true),
      );
      expect(config.isOmitDashboardChecksEnabledForUser('testuser'), isTrue);
    });

    test('isOmitDashboardChecksEnabledForUser when user is listed', () {
      final config = DynamicConfig(
        omitDashboardChecks: OmitDashboardChecks(
          useForAll: false,
          useForUsers: ['testUser'],
        ),
      );
      expect(config.isOmitDashboardChecksEnabledForUser('testuser'), isTrue);
      expect(config.isOmitDashboardChecksEnabledForUser('TESTUSER'), isTrue);
      expect(config.isOmitDashboardChecksEnabledForUser('otheruser'), isFalse);
    });

    test('isOrderedPresubmitEnabledForUser when useForAll is true', () {
      final config = DynamicConfig(
        orderedPresubmit: OrderedPresubmit(useForAll: true),
      );
      expect(config.isOrderedPresubmitEnabledForUser('testuser'), isTrue);
    });

    test('isOrderedPresubmitEnabledForUser when user is listed', () {
      final config = DynamicConfig(
        orderedPresubmit: OrderedPresubmit(
          useForAll: false,
          useForUsers: ['testuser'],
        ),
      );
      expect(config.isOrderedPresubmitEnabledForUser('testuser'), isTrue);
      expect(config.isOrderedPresubmitEnabledForUser('otheruser'), isFalse);
    });

    test(
      'jwksKmsKeyName defaults to null, validates, round-trips, and matches generated config',
      () async {
        expect(DynamicConfig.defaultInstance.jwksKmsKeyName, isNull);
        expect(FakeConfig().flags.jwksKmsKeyName, isNull);
        expect(DynamicConfig().toJson()['jwksKmsKeyName'], isNull);
        expect(DynamicConfig.fromJson(const {}).jwksKmsKeyName, isNull);

        const keyName =
            'projects/flutter-dashboard/locations/global/keyRings/cocoon-jwks/cryptoKeys/pluggable-ci';
        expect(
          DynamicConfig(jwksKmsKeyName: keyName).toJson()['jwksKmsKeyName'],
          keyName,
        );
        final parsed = DynamicConfig.fromJson(const <String, Object?>{
          'jwksKmsKeyName': keyName,
        });
        expect(parsed.jwksKmsKeyName, keyName);
        expect(parsed.toJson()['jwksKmsKeyName'], keyName);

        expect(
          () => DynamicConfig(jwksKmsKeyName: 'not-a-valid-kms-key'),
          throwsFormatException,
        );
        expect(
          () => DynamicConfig.fromJson(const <String, Object?>{
            'jwksKmsKeyName': 'not-a-valid-kms-key',
          }),
          throwsFormatException,
        );

        final yaml =
            loadYaml(await File('config.yaml').readAsString()) as YamlMap;
        expect(
          DynamicConfig.fromLocalFileSystem().jwksKmsKeyName,
          DynamicConfig.fromYaml(yaml).jwksKmsKeyName,
        );
      },
    );

    test(
      'wantLgtm.requiredRepos validation allows kill switch and rejects invalid entries',
      () {
        final killSwitched = DynamicConfig(
          githubAppInstallations: const <String, int>{'flutter/cocoon': 12345},
          wantLgtm: WantLgtmFlags(
            enabled: false,
            useForAllRepos: false,
            enabledRepos: const <String>['flutter/cocoon'],
            requiredRepos: const <String>['flutter/cocoon'],
          ),
        );
        _expectValidWantLgtmRequiredRepos(killSwitched, _repoSlugPattern);

        final killSwitchedAllRepos = DynamicConfig(
          githubAppInstallations: const <String, int>{'flutter/cocoon': 12345},
          wantLgtm: WantLgtmFlags(
            enabled: false,
            useForAllRepos: true,
            enabledRepos: const <String>[],
            requiredRepos: const <String>['flutter/cocoon'],
          ),
        );
        _expectValidWantLgtmRequiredRepos(
          killSwitchedAllRepos,
          _repoSlugPattern,
        );

        final invalidConfigs = <String, DynamicConfig>{
          'duplicate entries': DynamicConfig(
            githubAppInstallations: const <String, int>{
              'flutter/cocoon': 12345,
            },
            wantLgtm: WantLgtmFlags(
              enabled: true,
              enabledRepos: const <String>['flutter/cocoon'],
              requiredRepos: const <String>['flutter/cocoon', 'flutter/cocoon'],
            ),
          ),
          'malformed slug': DynamicConfig(
            githubAppInstallations: const <String, int>{'Flutter/Cocoon': 123},
            wantLgtm: WantLgtmFlags(
              enabled: true,
              enabledRepos: const <String>['Flutter/Cocoon'],
              requiredRepos: const <String>['Flutter/Cocoon'],
            ),
          ),
          'missing githubAppInstallations entry': DynamicConfig(
            githubAppInstallations: const <String, int>{},
            wantLgtm: WantLgtmFlags(
              enabled: true,
              enabledRepos: const <String>['flutter/cocoon'],
              requiredRepos: const <String>['flutter/cocoon'],
            ),
          ),
          'not enrolled in enabledRepos': DynamicConfig(
            githubAppInstallations: const <String, int>{
              'flutter/cocoon': 12345,
            },
            wantLgtm: WantLgtmFlags(
              enabled: true,
              useForAllRepos: false,
              enabledRepos: const <String>['flutter/flutter'],
              requiredRepos: const <String>['flutter/cocoon'],
            ),
          ),
        };
        for (final MapEntry(:key, :value) in invalidConfigs.entries) {
          expect(
            () => _expectValidWantLgtmRequiredRepos(value, _repoSlugPattern),
            throwsA(isA<TestFailure>()),
            reason: 'Expected validation failure for $key',
          );
        }
      },
    );
  });

  group('JWKS Cloud KMS config', () {
    test('builds and validates Cloud KMS CryptoKey resource name', () {
      expect(
        Config.jwksKmsCryptoKeyName(),
        'projects/flutter-dashboard/locations/global/keyRings/cocoon-jwks/cryptoKeys/pluggable-ci',
      );
      expect(
        Config.jwksKmsCryptoKeyName(
          projectId: 'flutter-dashboard-dev',
          location: 'us-central1',
          keyRing: 'custom-ring',
          cryptoKey: 'custom-key',
        ),
        'projects/flutter-dashboard-dev/locations/us-central1/keyRings/custom-ring/cryptoKeys/custom-key',
      );
      expect(
        () => Config.jwksKmsCryptoKeyName(projectId: '../evil'),
        throwsFormatException,
      );
    });
  });
}

final _repoSlugPattern = RegExp(r'^[a-z0-9._-]+/[a-z0-9._-]+$');

void _expectValidWantLgtmRequiredRepos(
  DynamicConfig parsed,
  RegExp repoSlugPattern,
) {
  expect(
    parsed.wantLgtm.requiredRepos.toSet().length,
    parsed.wantLgtm.requiredRepos.length,
    reason: 'wantLgtm.requiredRepos must not contain duplicate entries',
  );
  for (final repo in parsed.wantLgtm.requiredRepos) {
    expect(repo, matches(repoSlugPattern));
    expect(
      parsed.githubAppInstallations.containsKey(repo),
      isTrue,
      reason:
          'wantLgtm.requiredRepos entry "$repo" must have an entry in '
          'githubAppInstallations',
    );
    expect(
      parsed.wantLgtm.useForAllRepos ||
          parsed.wantLgtm.enabledRepos.contains(repo),
      isTrue,
      reason:
          'wantLgtm.requiredRepos entry "$repo" must be listed in '
          'wantLgtm.enabledRepos or have wantLgtm.useForAllRepos enabled',
    );
  }
}

/// Random RSA 2048 test key for exercising JWT signing in unit tests.
const _testKeyPem = '''
-----BEGIN PRIVATE KEY-----
MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQC309JyNJthKTto
Bk18X3ECr4jQoQvZu9c3/B4plTU+a3eGX3sYvDG4V91HZmFdW+boHoK539dvvGhq
Ox8TTbqY3AnxVCyheokao/+2PUXKNlc65TlpWqr8hhC3wuBuZWPxuekJzZrV7QoB
UuZM7eAhgZF2s//sX/YGpDIRNiTdPel8r7N2WejEZxW4mWG3O8LfUiXLHhNdSe01
/z+/Ka40waqQGwoOEdrELC5CyZIdI7NRHFJ4cqvtJ9rEtgzO0PU6mmTXx1PwPqq3
MftXmiDZhwcvDU1gv8Xzo5eZ17W2ftnfTmjIc7mYpovF5drv0BgSg9vnPOpXAcPE
n7PoQ1V5AgMBAAECggEAArAdmzHRpaaZpxGe24SAlZMYF2yKwhwqVK1HynXzXXvA
N4t+SawtzMXhzHqZePOgMUZ0mk/E5GNp7PIQnXgFCZlqaU2WFKXjAEFZOr1TtQtd
SZU4D9DwNV6nUFfl2iNle4TrXLX1j27RVxfdhM7eeJWeuTCUW6ItvybdPGMb6qK9
KG6wxuj6YZFQnhfhZP5r7PnilVrT70z11ucxkUwIpwoKe9gKBc8xBBqc+2Qw8D3P
ObtwGv9PTIlLx1jc9KXl+bg1kOWRVMS1fpShivFbvm0lz7XXx68IwSxg2fhQabgg
K+zoYnqrtmkKsaQEmjMoBXXmXv5OQtP/gs3PfwqPYQKBgQD9oDqRMYoKZ3Eca0JQ
bDAgVz8ONDlOimPHG+r/M3JS28LEH/sI//vSRVbxwLYTjFAkKxDaSaYbcaXmyNGq
1boXQu9g0wAL8733Hh3UUvuLiSMTgvMW3CiW/tQDL0yCOeLWPPZNV6o08CV1kw55
0oGDq7xnq5Hf04mGpYpb/6KGoQKBgQC5jFVJvAL7XoW/OSYvDrK+G571YCzrhmyb
Np7+6MQSGQqajk5SdmdKgDNvxqE21XXP8RLZHfVYyoMD8NtdGxa5BpyuQpBYStqM
AX9r6Os0AmcdxiE6X41N9MOkCj1FfNgPr7l/cAP1v7u63X0Nxla5XpMM1UWo04VT
wkm+167X2QKBgQDueZhYKVJ4kecDJ79Ey1U9M4vwmR5BQVKsRw3hQ8h9LHGn48Ix
JjDr95LW4bLSEp7QQ0YnWhS7vVKW+8BZd3jwollem0dx9Y9rKoA1wokPHLVEhV54
4i2wPI+xJuozkKY/dzbIZmN+P0eZk9qKpWpuGi6e8+3Hnam0VzcPZgC1wQKBgHOM
tixl/oFmOup7/5B8mcmUT+jFTRQbsZTzbg6XDEus9pKLnrDx9Z9KuT2ZuBn60xR9
L9ywMHNsIi0ZGLMhxIPTX02SPGwPqYxY/m5ILflEqcy770N37/qlPBTzH3cfqToT
l/SJ4J1xGsrjVhZ29tkX0YHDa08Y8sXXj69eiA75AoGBAMZi3u/gsNULJcoXkRSu
jmAhOGj5YThvLIL7RdZQZQ3R76BTKHXg8Us8RjIaAG7xpHrf3vDWMzn4O/ByvJ09
xdoQ3VGeZRfMZcdoip3i9at1KSUAIq1HuDiEZR4G5+jMExFJBCEAeN3WV9wx+QUJ
XkwJjkpDPRiZILdY2vkk4Dqw
-----END PRIVATE KEY-----
''';

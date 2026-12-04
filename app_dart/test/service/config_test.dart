// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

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

  test('githubAppInstallations when builder config does not exist', () async {
    const configValue = '{"godofredoc/cocoon":{"installation_id":"123"}}';
    final cachedValue = Uint8List.fromList(configValue.codeUnits);

    await cacheService.set(
      Config.configCacheName,
      'APP_DART_GITHUBAPP_INSTALLATIONS',
      cachedValue,
    );
    final installation = await config.githubAppInstallations;
    expect(installation['godofredoc/cocoon']['installation_id'], equals('123'));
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
    'generateGithubToken throws StateError when repo installation missing',
    () async {
      const configValue = '{"flutter/cocoon":{"installation_id":"123"}}';
      await cacheService.set(
        Config.configCacheName,
        'APP_DART_GITHUBAPP_INSTALLATIONS',
        Uint8List.fromList(configValue.codeUnits),
      );

      await expectLater(
        config.generateGithubToken(RepositorySlug('flutter', 'rfc')),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('flutter/rfc'),
              contains('APP_DART_GITHUBAPP_INSTALLATIONS'),
            ),
          ),
        ),
      );
    },
  );

  test(
    'generateGithubToken matches installation key case-insensitively',
    () async {
      Uri? requestedUri;
      var requestCount = 0;
      final mockClient = MockClient((http.Request request) async {
        requestCount++;
        requestedUri = request.url;
        return http.Response('{"token":"ghs_test_token"}', 201);
      });
      final testConfig = Config(
        cacheService,
        secrets,
        initialConfig: DynamicConfig.fromJson({}),
        httpClient: mockClient,
      );
      const configValue = '{"flutter/cocoon":{"installation_id":"123"}}';
      await cacheService.set(
        Config.configCacheName,
        'APP_DART_GITHUBAPP_INSTALLATIONS',
        Uint8List.fromList(configValue.codeUnits),
      );
      await cacheService.set(
        Config.configCacheName,
        'APP_DART_GITHUBAPP_PRIVATE_PEM',
        Uint8List.fromList(_testRsaPrivateKeyPem.codeUnits),
      );
      await cacheService.set(
        Config.configCacheName,
        'APP_DART_GITHUBAPP_ID',
        Uint8List.fromList('42'.codeUnits),
      );

      final token = await testConfig.generateGithubToken(
        RepositorySlug('Flutter', 'Cocoon'),
      );
      final cachedToken = await testConfig.generateGithubToken(
        RepositorySlug('flutter', 'cocoon'),
      );
      expect(token, 'ghs_test_token');
      expect(cachedToken, 'ghs_test_token');
      expect(requestCount, 1);
      expect(
        requestedUri,
        Uri.https('api.github.com', 'app/installations/123/access_tokens'),
      );
    },
  );

  test('supportedRepos reflects dynamic ciEnabledRepos', () {
    final dynamicConfig = Config(
      cacheService,
      secrets,
      initialConfig: DynamicConfig(
        ciEnabledRepos: const ['flutter/cocoon', 'flutter/flutter'],
      ),
    );
    expect(dynamicConfig.supportedRepos, {
      Config.cocoonSlug,
      Config.flutterSlug,
    });
  });

  test('defaultBranch matches slugs case-insensitively', () {
    expect(Config.defaultBranch(RepositorySlug('Flutter', 'Cocoon')), 'main');
    expect(
      Config.defaultBranch(RepositorySlug('FLUTTER', 'FLUTTER')),
      'master',
    );
  });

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
    test('current config.yaml is parsable', () async {
      final yaml =
          loadYaml(await File('config.yaml').readAsString()) as YamlMap;
      DynamicConfig.fromYaml(yaml);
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
  });
}

/// Random RSA-2048 test key used only for unit testing GitHub App JWT signing.
const _testRsaPrivateKeyPem = '''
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

// Copyright 2025 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math' show Random;

import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_server/logging.dart' show log;
import 'package:cocoon_server_test/fake_secret_manager.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config_updater.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:mockito/mockito.dart';
import 'package:retry/retry.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  late DynamicConfigUpdater updater;
  late MockClient mockHttp;
  String? mockHttpFile;
  late _FakeRandom random;
  late Config config;
  late List<Uri> requestUris;

  setUp(() {
    requestUris = <Uri>[];
    mockHttpFile = goodConfigYaml;
    random = _FakeRandom();
    mockHttp = MockClient((req) async {
      requestUris.add(req.url);
      if (mockHttpFile != null) {
        return http.Response(mockHttpFile!, 200);
      }
      return http.Response('Not found', 404);
    });
    final cacheService = CacheService.inMemory();
    final secrets = FakeSecretManager();
    config = Config(
      cacheService,
      secrets,
      initialConfig: DynamicConfig.fromJson({}),
    );
    updater = DynamicConfigUpdater(
      random: random,
      httpClientProvider: () => mockHttp,
      delay: const Duration(milliseconds: 1),
      retryOptions: const RetryOptions(
        maxAttempts: 1,
        delayFactor: Duration.zero,
        maxDelay: Duration(milliseconds: 1),
        randomizationFactor: 0,
      ),
    );
  });

  tearDown(() async {
    updater.stopUpdateLoop();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  });

  test('can only be started/stopped once', () async {
    updater.startUpdateLoop(config);
    updater.startUpdateLoop(config);
    updater.startUpdateLoop(config);
    updater.stopUpdateLoop();
    updater.stopUpdateLoop();
    updater.stopUpdateLoop();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(
      log,
      bufferedLoggerOf(
        containsOnce(
          logThat(
            message: equals('ConfigUpdater: Starting config update loop...'),
            severity: atMostInfo,
          ),
        ),
      ),
    );
    expect(
      log,
      bufferedLoggerOf(
        containsOnce(
          logThat(
            message: equals('ConfigUpdater: Stopping config update loop...'),
            severity: atMostInfo,
          ),
        ),
      ),
    );
    expect(
      log,
      bufferedLoggerOf(
        containsOnce(
          logThat(
            message: equals('ConfigUpdater: Stopped config update loop'),
            severity: atMostInfo,
          ),
        ),
      ),
    );
  });

  test('handles format errors', () async {
    mockHttpFile = 'BLAH BLAH BLAH';
    updater.startUpdateLoop(config);

    // Wait for at least 2 requests to verify the loop continues after error
    await pollUntil(
      () => requestUris.length >= 2,
      interval: const Duration(milliseconds: 10),
    );

    updater.stopUpdateLoop();
    expect(requestUris.length, greaterThan(1));
  });

  test('handles fetch errors', () async {
    mockHttpFile = null;
    updater.startUpdateLoop(config);

    // Wait for at least 2 requests to verify the loop continues after error
    await pollUntil(
      () => requestUris.length >= 2,
      interval: const Duration(milliseconds: 10),
    );

    updater.stopUpdateLoop();
    expect(requestUris.length, greaterThan(1));
  });

  test('works...', () async {
    updater.startUpdateLoop(config);

    // Wait for config to be updated (default is 50, goodConfigYaml is 100)
    await pollUntil(
      () => config.flags.backfillerCommitLimit == 100,
      interval: const Duration(milliseconds: 10),
    );

    updater.stopUpdateLoop();
    expect(
      '${requestUris.last}',
      'https://raw.githubusercontent.com/flutter/cocoon/main/app_dart/config.yaml',
    );
    expect(config.flags.backfillerCommitLimit, 100);
  });

  test('handles updating values', () async {
    updater.startUpdateLoop(config);

    // Wait for initial update (100)
    await pollUntil(
      () => config.flags.backfillerCommitLimit == 100,
      interval: const Duration(milliseconds: 10),
    );

    mockHttpFile = updatedConfigYaml;

    // Wait for second update (200)
    await pollUntil(
      () => config.flags.backfillerCommitLimit == 200,
      interval: const Duration(milliseconds: 10),
    );

    updater.stopUpdateLoop();

    expect(config.flags.backfillerCommitLimit, 200);
    expect(
      log,
      bufferedLoggerOf(
        containsOnce(
          logThat(
            message: equals(
              'ConfigUpdater: flags.backfillerCommitLimit 100 -> 200',
            ),
            severity: atMostInfo,
          ),
        ),
      ),
    );
  });

  test(
    'detects added and removed map keys and list updates without noise',
    () async {
      mockHttpFile = '''
ciEnabledRepos:
  - flutter/flutter
githubAppInstallations:
  flutter/flutter: 10381585
''';
      updater.startUpdateLoop(config);

      await pollUntil(
        () =>
            config.flags.githubAppInstallations.containsKey('flutter/flutter'),
        interval: const Duration(milliseconds: 10),
      );

      clearTestLogger();
      final requestsAfterFirstUpdate = requestUris.length;
      await pollUntil(
        () => requestUris.length >= requestsAfterFirstUpdate + 2,
        interval: const Duration(milliseconds: 10),
      );
      expect(
        log,
        bufferedLoggerOf(
          isNot(contains(logThat(message: startsWith('ConfigUpdater:')))),
        ),
      );

      // Add a new installation key and a CI repo.
      mockHttpFile = '''
ciEnabledRepos:
  - flutter/flutter
  - flutter/packages
githubAppInstallations:
  flutter/flutter: 10381585
  flutter/rfc: 10381585
''';
      await pollUntil(
        () => config.flags.githubAppInstallations['flutter/rfc'] == 10381585,
        interval: const Duration(milliseconds: 10),
      );
      expect(config.flags.ciEnabledRepos, [
        'flutter/flutter',
        'flutter/packages',
      ]);

      // Remove the installation key.
      mockHttpFile = '''
ciEnabledRepos:
  - flutter/flutter
  - flutter/packages
githubAppInstallations:
  flutter/flutter: 10381585
''';
      await pollUntil(
        () => !config.flags.githubAppInstallations.containsKey('flutter/rfc'),
        interval: const Duration(milliseconds: 10),
      );

      updater.stopUpdateLoop();

      expect(
        log,
        bufferedLoggerOf(
          containsOnce(
            logThat(
              message: equals(
                'ConfigUpdater: flags.ciEnabledRepos [flutter/flutter] -> [flutter/flutter, flutter/packages],'
                'flags.githubAppInstallations.flutter/rfc null -> 10381585',
              ),
              severity: atMostInfo,
            ),
          ),
        ),
      );
      expect(
        log,
        bufferedLoggerOf(
          containsOnce(
            logThat(
              message: equals(
                'ConfigUpdater: flags.githubAppInstallations.flutter/rfc 10381585 -> null',
              ),
              severity: atMostInfo,
            ),
          ),
        ),
      );
    },
  );

  test(
    'refuses to overwrite non-empty githubAppInstallations with empty map',
    () async {
      mockHttpFile = '''
githubAppInstallations:
  flutter/flutter: 10381585
''';
      updater.startUpdateLoop(config);

      await pollUntil(
        () =>
            config.flags.githubAppInstallations['flutter/flutter'] == 10381585,
        interval: const Duration(milliseconds: 10),
      );

      clearTestLogger();
      mockHttpFile = '''
backfillerCommitLimit: 75
''';
      final requestsBeforeEmpty = requestUris.length;
      await pollUntil(
        () => requestUris.length >= requestsBeforeEmpty + 2,
        interval: const Duration(milliseconds: 10),
      );

      updater.stopUpdateLoop();

      expect(config.flags.githubAppInstallations, {
        'flutter/flutter': 10381585,
      });
      expect(config.flags.backfillerCommitLimit, 50);
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              message: equals(
                'ConfigUpdater: Refusing to apply DynamicConfig with empty '
                'githubAppInstallations; keeping previous config.',
              ),
              severity: atLeastError,
            ),
          ),
        ),
      );
    },
  );

  test('toggles omitDashboardChecks.useForAll from true back to false', () async {
    mockHttpFile = '''
githubAppInstallations:
  flutter/flutter: 10381585
omitDashboardChecks:
  useForAll: true
  useForUsers:
    - ievdokdm
''';
    updater.startUpdateLoop(config);

    await pollUntil(
      () => config.flags.omitDashboardChecks.useForAll,
      interval: const Duration(milliseconds: 10),
    );
    expect(
      config.flags.isOmitDashboardChecksEnabledForUser('otheruser'),
      isTrue,
    );
    expect(
      config.flags.isOmitDashboardChecksEnabledForUser('ievdokdm'),
      isTrue,
    );

    clearTestLogger();
    mockHttpFile = '''
githubAppInstallations:
  flutter/flutter: 10381585
omitDashboardChecks:
  useForAll: false
  useForUsers:
    - ievdokdm
''';
    await pollUntil(
      () => !config.flags.omitDashboardChecks.useForAll,
      interval: const Duration(milliseconds: 10),
    );
    expect(
      config.flags.isOmitDashboardChecksEnabledForUser('otheruser'),
      isFalse,
    );
    expect(
      config.flags.isOmitDashboardChecksEnabledForUser('ievdokdm'),
      isTrue,
    );
    expect(
      log,
      bufferedLoggerOf(
        containsOnce(
          logThat(
            message: equals(
              'ConfigUpdater: flags.omitDashboardChecks.useForAll true -> false',
            ),
            severity: atMostInfo,
          ),
        ),
      ),
    );

    clearTestLogger();
    mockHttpFile = '''
githubAppInstallations:
  flutter/flutter: 10381585
omitDashboardChecks:
  useForAll: false
  useForUsers: []
''';
    await pollUntil(
      () => config.flags.omitDashboardChecks.useForUsers.isEmpty,
      interval: const Duration(milliseconds: 10),
    );
    updater.stopUpdateLoop();

    expect(
      config.flags.isOmitDashboardChecksEnabledForUser('ievdokdm'),
      isFalse,
    );
  });
}

final class _FakeRandom extends Fake implements Random {
  int next = 0;
  @override
  int nextInt(_) {
    return next;
  }
}

const goodConfigYaml = '''
# Defines the config options for Flutter CI (Cocoon)
#
# The schema for this file is defined in DynamicConfig of
# app_dart/lib/src/service/flags/dynamic_config.dart

backfillerCommitLimit: 100
''';

const updatedConfigYaml = '''
# Defines the config options for Flutter CI (Cocoon)
#
# The schema for this file is defined in DynamicConfig of
# app_dart/lib/src/service/flags/dynamic_config.dart

backfillerCommitLimit: 200
''';

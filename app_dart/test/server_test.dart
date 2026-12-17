// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' show File;

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/server.dart';
import 'package:cocoon_service/src/request_handling/http_io.dart';
import 'package:cocoon_service/src/service/commit_service.dart';
import 'package:cocoon_service/src/service/log_analyzer.dart';
import 'package:cocoon_service/src/service/status_row_cache.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  useTestLoggerPerTest();

  Server buildServer({
    Config? config,
    FakeCloudKmsService? cloudKms,
    bool statusRows = false,
    bool fromScheduler = true,
    FakeFirestoreService? firestore,
  }) {
    final resolvedConfig = config ?? FakeConfig(webhookKeyValue: 'fake-secret');
    firestore ??= FakeFirestoreService();
    final cache = CacheService.inMemory();
    final bigQuery = MockBigQueryService();
    return createServer(
      config: resolvedConfig,
      cache: cache,
      cloudKms: cloudKms ?? FakeCloudKmsService(),
      dashboardAuthProvider: FakeDashboardAuthentication(),
      cronAuthProvider: FakeDashboardAuthentication(
        authenticated: fromScheduler,
      ),
      presubmitAuthProvider: FakeDashboardAuthentication(),
      swarmingAuthProvider: FakeDashboardAuthentication(),
      branchService: BranchService(
        config: FakeConfig(),
        gerritService: FakeGerritService(),
      ),
      buildBucketClient: FakeBuildBucketClient(),
      luciBuildService: FakeLuciBuildService(
        config: FakeConfig(),
        firestore: firestore,
      ),
      githubChecksService: GithubChecksService(FakeConfig()),
      commitService: CommitService(config: FakeConfig(), firestore: firestore),
      gerritService: FakeGerritService(),
      scheduler: FakeScheduler(
        config: FakeConfig(),
        firestore: firestore,
        bigQuery: bigQuery,
      ),
      ciYamlFetcher: FakeCiYamlFetcher(),
      buildStatusService: FakeBuildStatusService(),
      firestore: firestore,
      bigQuery: bigQuery,
      contentAwareHashService: FakeContentAwareHashService(
        config: FakeConfig(webhookKeyValue: 'fake-secret'),
      ),
      logAnalyzer: FakeLogAnalyzer(),
      statusRows: statusRows
          ? StatusRowCache(
              cache: cache,
              firestore: firestore,
              config: resolvedConfig,
            )
          : null,
    );
  }

  test('verify server can be created', buildServer);

  test('routes GET /api/v1/jwks to GetJwks', () async {
    const cryptoKeyName =
        'projects/flutter-dashboard/locations/global/keyRings/cocoon-jwks/cryptoKeys/pluggable-ci';
    const pem =
        '-----BEGIN PUBLIC KEY-----\n'
        'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
        '-----END PUBLIC KEY-----';
    final jwk = Ed25519PublicJwk.fromPublicKeyPem(pem);
    final cloudKms = FakeCloudKmsService()
      ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem);

    final server = buildServer(
      config: FakeConfig(
        webhookKeyValue: 'fake-secret',
        dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
      ),
      cloudKms: cloudKms,
    );

    final request = FakeHttpRequest(path: '/api/v1/jwks');
    await server(request.toRequest());

    expect(request.response.statusCode, HttpStatus.ok);
    expect(
      request.response.headers.value(HttpHeaders.cacheControlHeader),
      'public, max-age=300',
    );
    expect(jsonDecode(request.response.body), <String, Object?>{
      'keys': <Map<String, Object?>>[jwk.toJson()],
    });
  });

  group('GET /api/scheduler/refresh-status-rows', () {
    const path = '/api/scheduler/refresh-status-rows';

    Config configWith({required bool flag}) {
      return FakeConfig(
        webhookKeyValue: 'fake-secret',
        dynamicConfig: DynamicConfig(statusRowCache: flag),
      );
    }

    test('runs the job that keeps the status rows up to date', () async {
      final server = buildServer(
        config: configWith(flag: true),
        statusRows: true,
      );

      final request = FakeHttpRequest(path: path);
      await server(request.toRequest());

      expect(request.response.statusCode, HttpStatus.ok);
      expect(jsonDecode(request.response.body), {
        'NewGeneration': true,
        'TasksChanged': 0,
        'RowsRebuilt': 0,
      });
    });

    test('does nothing while the flag is off', () async {
      final server = buildServer(
        config: configWith(flag: false),
        statusRows: true,
      );

      final request = FakeHttpRequest(path: path);
      await server(request.toRequest());

      expect(request.response.statusCode, HttpStatus.ok);
      expect(request.response.body, isEmpty);
    });

    test('is for the scheduler only', () async {
      final server = buildServer(
        config: configWith(flag: true),
        statusRows: true,
        fromScheduler: false,
      );

      final request = FakeHttpRequest(path: path);
      await server(request.toRequest());

      expect(request.response.statusCode, HttpStatus.unauthorized);
    });

    test('keeps the rows that GET /api/public/get-status answers '
        'from', () async {
      final firestore = FakeFirestoreService()
        ..putDocuments([
          generateFirestoreCommit(1, sha: 'abc123'),
          generateFirestoreTask(1, commitSha: 'abc123'),
        ]);
      final server = buildServer(
        config: configWith(flag: true),
        statusRows: true,
        firestore: firestore,
      );
      await server(FakeHttpRequest(path: path).toRequest());

      Future<String> statusOf({required String page}) async {
        final request = FakeHttpRequest(
          path: '/api/public/get-status',
          // Each a request of its own to the cache of responses.
          queryParametersValue: {'page': page},
        );
        await server(request.toRequest());
        expect(request.response.statusCode, HttpStatus.ok);
        return request.response.body;
      }

      final before = await statusOf(page: 'first');
      expect(before, contains('"Sha":"abc123"'));
      expect(before, contains('"BuilderName":"task1"'));

      // Behind the back of the server: nothing but the task itself tells of
      // this write, so the row is as it was.
      firestore.putDocument(
        generateFirestoreTask(
          1,
          commitSha: 'abc123',
          status: TaskStatus.failed,
        ),
      );
      expect(await statusOf(page: 'second'), before);
    });

    test('is requested once a minute', () {
      final cron = loadYaml(File('../cron.yaml').readAsStringSync()) as YamlMap;
      final jobs = [
        for (final job in cron['cron'] as YamlList)
          if ((job as YamlMap)['url'] == path) job,
      ];

      expect(jobs, hasLength(1));
      expect(jobs.single['schedule'], 'every 1 minutes');
      // To the service that this server is: the default one.
      expect(jobs.single['target'], isNull);
    });
  });
}

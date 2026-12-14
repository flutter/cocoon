// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/server.dart';
import 'package:cocoon_service/src/request_handling/http_io.dart';
import 'package:cocoon_service/src/service/commit_service.dart';
import 'package:cocoon_service/src/service/log_analyzer.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  Server buildServer({Config? config, FakeCloudKmsService? cloudKms}) {
    final resolvedConfig = config ?? FakeConfig(webhookKeyValue: 'fake-secret');
    final firestore = FakeFirestoreService();
    final bigQuery = MockBigQueryService();
    return createServer(
      config: resolvedConfig,
      cache: CacheService.inMemory(),
      cloudKms: cloudKms ?? FakeCloudKmsService(),
      dashboardAuthProvider: FakeDashboardAuthentication(),
      cronAuthProvider: FakeDashboardAuthentication(),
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
    );
  }

  test('verify server can be created', buildServer);

  test('permanently redirects /build.html to /#/build', () async {
    final server = buildServer();
    final request = FakeHttpRequest(path: '/build.html');

    await server(request.toRequest());

    expect(request.response.statusCode, HttpStatus.permanentRedirect);
    expect(request.response.headers.value('location'), '/#/build');
  });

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
}

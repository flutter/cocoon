// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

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

  Server createTestServer() {
    final firestore = FakeFirestoreService();
    final bigQuery = MockBigQueryService();
    return createServer(
      config: FakeConfig(webhookKeyValue: 'fake-secret'),
      cache: CacheService.inMemory(),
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

  test('verify server can be created', createTestServer);

  test('permanently redirects /build.html to /#/build', () async {
    final server = createTestServer();
    final request = FakeHttpRequest(path: '/build.html');

    await server(request.toRequest());

    expect(request.response.statusCode, HttpStatus.permanentRedirect);
    expect(request.response.headers.value('location'), '/#/build');
  });
}

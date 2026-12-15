// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:auto_submit/validations/empty_checks.dart';
import 'package:auto_submit/validations/validation.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:test/test.dart';

import '../requests/github_webhook_test_data.dart';
import '../src/service/fake_config.dart';
import '../src/service/fake_github_service.dart';
import '../src/service/fake_graphql_client.dart';
import '../utilities/utils.dart';

void main() {
  useTestLoggerPerTest();

  const expectedFailureMessage =
      '- This commit has no checks. Please check that ci.yaml validation has started'
      ' and there are multiple checks. If not, try uploading an empty commit.';

  late EmptyChecks emptyChecks;
  late FakeConfig config;
  late FakeGithubService githubService;
  late FakeGraphQLClient githubGraphQLClient;

  String encodeCheckRuns(List<Map<String, Object?>> checkRuns) {
    return jsonEncode(<String, Object?>{
      'total_count': checkRuns.length,
      'check_runs': checkRuns,
    });
  }

  Map<String, Object?> checkRunJson({
    required int id,
    required String name,
    String status = 'completed',
    String? conclusion = 'success',
  }) {
    return <String, Object?>{
      'id': id,
      'head_sha': oid,
      'external_id': '',
      'details_url': 'https://example.com',
      'status': status,
      'conclusion': ?conclusion,
      'started_at': '2026-01-01T00:00:00Z',
      'name': name,
      'check_suite': <String, Object?>{'id': 5},
    };
  }

  setUp(() {
    githubGraphQLClient = FakeGraphQLClient();
    githubService = FakeGithubService(client: MockGitHub());
    config = FakeConfig(
      githubService: githubService,
      githubGraphQLClient: githubGraphQLClient,
    );
    emptyChecks = EmptyChecks(config: config);
  });

  test('name returns EmptyChecks', () {
    expect(emptyChecks.name, 'EmptyChecks');
  });

  test('fails when commit has no check runs', () async {
    githubService.checkRunsData = emptyCheckRunsMock;

    final queryResult = createQueryResult(
      PullRequestHelper(lastCommitHash: oid),
    );
    final pullRequest = generatePullRequest();

    final validationResult = await emptyChecks.validate(
      queryResult,
      pullRequest,
    );
    expect(validationResult.result, isFalse);
    expect(validationResult.action, Action.REMOVE_LABEL);
    expect(validationResult.message, expectedFailureMessage);
  });

  test('fails when only neutral WANT_LGTM check run is present', () async {
    githubService.checkRunsData = encodeCheckRuns(<Map<String, Object?>>[
      checkRunJson(
        id: 1,
        name: 'WANT_LGTM',
        status: 'completed',
        conclusion: 'neutral',
      ),
    ]);

    final queryResult = createQueryResult(
      PullRequestHelper(lastCommitHash: oid),
    );
    final pullRequest = generatePullRequest();

    final validationResult = await emptyChecks.validate(
      queryResult,
      pullRequest,
    );
    expect(validationResult.result, isFalse);
    expect(validationResult.action, Action.REMOVE_LABEL);
    expect(validationResult.message, expectedFailureMessage);
  });

  test('fails when only in_progress WANT_LGTM check run is present', () async {
    githubService.checkRunsData = encodeCheckRuns(<Map<String, Object?>>[
      checkRunJson(
        id: 2,
        name: 'WANT_LGTM',
        status: 'in_progress',
        conclusion: null,
      ),
    ]);

    final queryResult = createQueryResult(
      PullRequestHelper(lastCommitHash: oid),
    );
    final pullRequest = generatePullRequest();

    final validationResult = await emptyChecks.validate(
      queryResult,
      pullRequest,
    );
    expect(validationResult.result, isFalse);
    expect(validationResult.action, Action.REMOVE_LABEL);
    expect(validationResult.message, expectedFailureMessage);
  });

  test('passes when WANT_LGTM and a CI check run are present', () async {
    githubService.checkRunsData = encodeCheckRuns(<Map<String, Object?>>[
      checkRunJson(
        id: 1,
        name: 'WANT_LGTM',
        status: 'completed',
        conclusion: 'neutral',
      ),
      checkRunJson(
        id: 2,
        name: 'ci.yaml validation',
        status: 'completed',
        conclusion: 'success',
      ),
    ]);

    final queryResult = createQueryResult(
      PullRequestHelper(lastCommitHash: oid),
    );
    final pullRequest = generatePullRequest();

    final validationResult = await emptyChecks.validate(
      queryResult,
      pullRequest,
    );
    expect(validationResult.result, isTrue);
  });
}

// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/cocoon_common.dart';
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/model/commit_ref.dart';
import 'package:cocoon_service/src/model/common/presubmit_completed_check.dart';
import 'package:cocoon_service/src/model/firestore/ci_staging.dart';
import 'package:cocoon_service/src/model/firestore/task.dart' as fs;
import 'package:cocoon_service/src/model/luci/pubsub_message.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/luci_build_service/build_tags.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart';
import 'package:mockito/mockito.dart';
import 'package:retry/retry.dart';
import 'package:test/test.dart';

import '../../src/request_handling/subscription_tester.dart';

void main() {
  useTestLoggerPerTest();

  final fixedNow = DateTime.utc(2026, 12, 10, 12, 30, 45, 123);

  late SchedulerRequestSubscription handler;
  late SubscriptionTester tester;
  late MockBuildBucketClient buildBucketClient;
  late MockPresubmitBuildCompletionService mockPresubmitBuildCompletionService;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late FakeConfig config;

  Map<String, Object?> scheduleBuildEntry({
    required String builder,
    List<int>? userDataBytes,
    List<Map<String, String>>? tags,
  }) {
    return {
      'scheduleBuild': {
        'builder': {'builder': builder},
        if (userDataBytes != null)
          'notify': {'userData': base64Encode(userDataBytes)},
        'tags': ?tags,
      },
    };
  }

  PushMessage scheduleBuildMessage(
    List<Map<String, Object?>> requests, {
    String messageId = '798274983',
  }) {
    return PushMessage(
      data: json.encode({'requests': requests}),
      messageId: messageId,
    );
  }

  bbv2.BatchResponse_Response makeBatchError(int code, String message) {
    final response = bbv2.BatchResponse_Response();
    response.error = response.error.createEmptyInstance()
      ..code = code
      ..message = message;
    return response;
  }

  setUp(() async {
    buildBucketClient = MockBuildBucketClient();
    mockPresubmitBuildCompletionService = MockPresubmitBuildCompletionService();
    mockGithubChecksUtil = MockGithubChecksUtil();
    config = FakeConfig(githubService: FakeGithubService());
    when(
      mockPresubmitBuildCompletionService.processBuildCompleted(any),
    ).thenAnswer((_) async => true);
    when(
      mockGithubChecksUtil.updateCheckRun(
        any,
        any,
        any,
        status: anyNamed('status'),
        conclusion: anyNamed('conclusion'),
        detailsUrl: anyNamed('detailsUrl'),
        output: anyNamed('output'),
        actions: anyNamed('actions'),
      ),
    ).thenAnswer((_) async {});
    handler = SchedulerRequestSubscription(
      cache: CacheService.inMemory(),
      config: config,
      authProvider: FakeDashboardAuthentication(),
      buildBucketClient: buildBucketClient,
      presubmitBuildCompletionService: mockPresubmitBuildCompletionService,
      githubChecksUtil: mockGithubChecksUtil,
      retryOptions: const RetryOptions(maxAttempts: 3, maxDelay: Duration.zero),
      utcNow: () => fixedNow,
    );

    tester = SubscriptionTester(request: FakeHttpRequest());
  });

  test('throws exception when the message has no data', () async {
    tester.message = const PushMessage();
    expect(() => tester.post(handler), throwsA(isA<BadRequestException>()));
  });

  test('schedules request to buildbucket using v2', () async {
    final responseBuilderID = bbv2.BuilderID()..builder = 'Linux A';
    final responseBuild = bbv2.Build()
      ..id = Int64(12345)
      ..builder = responseBuilderID;
    final batchResponse = bbv2.BatchResponse()
      ..responses.add(
        bbv2.BatchResponse_Response()..scheduleBuild = responseBuild,
      );

    when(buildBucketClient.batch(any)).thenAnswer((_) async => batchResponse);

    tester.message = scheduleBuildMessage([
      scheduleBuildEntry(builder: 'Linux A'),
    ]);
    final body = await tester.post(handler);
    expect(body, Response.emptyOk);
  });

  test('retries schedule build if no response comes back', () async {
    final responseBuilderID = bbv2.BuilderID()..builder = 'Linux A';
    final responseBuild = bbv2.Build()
      ..id = Int64(12345)
      ..builder = responseBuilderID;
    final batchResponse = bbv2.BatchResponse()
      ..responses.add(
        bbv2.BatchResponse_Response()..scheduleBuild = responseBuild,
      );

    var attempt = 0;
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      attempt += 1;
      if (attempt == 2) {
        return batchResponse;
      }
      return bbv2.BatchResponse().createEmptyInstance();
    });

    tester.message = scheduleBuildMessage([
      scheduleBuildEntry(builder: 'Linux A'),
    ]);
    final body = await tester.post(handler);

    expect(body, Response.emptyOk);
    expect(verify(buildBucketClient.batch(any)).callCount, 2);
    verifyZeroInteractions(mockGithubChecksUtil);
  });

  test(
    'acking message and failing individual check run for merge queue when no response comes back after retry limit',
    () async {
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        return bbv2.BatchResponse().createEmptyInstance();
      });

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 37571271176,
        checkSuiteId: 99,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userData.toBytes(),
          tags: [
            {'key': 'in_merge_queue', 'value': 'true'},
          ],
        ),
      ]);
      final body = await tester.post(handler);

      final bodyString = await utf8.decoder
          .bind(body.body.asyncMap((b) => b))
          .join();
      expect(bodyString, 'Failed to schedule builds: (builder: Linux A\n).');
      expect(verify(buildBucketClient.batch(any)).callCount, 3);

      final updateCaptured = verify(
        mockGithubChecksUtil.updateCheckRun(
          config,
          Config.flutterSlug,
          captureAny,
          status: CheckRunStatus.completed,
          conclusion: CheckRunConclusion.failure,
          output: captureAnyNamed('output'),
        ),
      ).captured;
      final checkRun = updateCaptured[0] as CheckRun;
      final output = updateCaptured[1] as CheckRunOutput;
      expect(checkRun.id, 37571271176);
      expect(checkRun.name, 'Linux A');
      expect(checkRun.status, CheckRunStatus.completed);
      expect(checkRun.startedAt, fixedNow);
      expect(output.title, 'Failed to schedule build');
      expect(output.summary, '''Failed to schedule `Linux A`:

```
unknown
```
''');

      final captured =
          verify(
                mockPresubmitBuildCompletionService.processBuildCompleted(
                  captureAny,
                ),
              ).captured.single
              as PresubmitCompletedJob;
      expect(captured.name, 'Linux A');
      expect(captured.sha, 'abc123');
      expect(captured.slug, Config.flutterSlug);
      expect(captured.status, TaskStatus.infraFailure);
      expect(captured.isMergeGroup, isTrue);
      expect(captured.checkRunId, 37571271176);
      expect(captured.checkSuiteId, 99);
      expect(captured.headBranch, 'gh-readonly-queue/master/pr-123-abc');
      expect(captured.endTime, fixedNow.millisecondsSinceEpoch);
      expect(captured.summary, output.summary);
    },
  );

  test(
    'records per-builder LUCI errors and updates github for merge queue',
    () async {
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        final response = bbv2.BatchResponse().createEmptyInstance();
        response.responses.add(
          makeBatchError(5, 'builder not found: "Linux A"'),
        );
        response.responses.add(
          makeBatchError(5, 'builder not found: "Linux B"'),
        );
        return response;
      });

      final userDataA = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 1234,
        checkSuiteId: 10,
      );
      final userDataB = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 4242,
        checkSuiteId: 10,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userDataA.toBytes(),
          tags: [
            {'key': 'in_merge_queue', 'value': 'true'},
          ],
        ),
        scheduleBuildEntry(
          builder: 'Linux B',
          userDataBytes: userDataB.toBytes(),
          tags: [
            {'key': 'in_merge_queue', 'value': 'true'},
          ],
        ),
      ]);
      await tester.post(handler);

      final updateCaptured = verify(
        mockGithubChecksUtil.updateCheckRun(
          config,
          Config.flutterSlug,
          captureAny,
          status: CheckRunStatus.completed,
          conclusion: CheckRunConclusion.failure,
          output: captureAnyNamed('output'),
        ),
      ).captured;
      expect(updateCaptured, hasLength(4));

      final checkRunA = updateCaptured[0] as CheckRun;
      final outputA = updateCaptured[1] as CheckRunOutput;
      expect(checkRunA.id, 1234);
      expect(outputA.summary, '''
Failed to schedule `Linux A`:

```
error: {
  code: 5
  message: builder not found: "Linux A"
}
```
''');

      final checkRunB = updateCaptured[2] as CheckRun;
      final outputB = updateCaptured[3] as CheckRunOutput;
      expect(checkRunB.id, 4242);
      expect(outputB.summary, '''
Failed to schedule `Linux B`:

```
error: {
  code: 5
  message: builder not found: "Linux B"
}
```
''');

      final captured = verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
      ).captured.cast<PresubmitCompletedJob>();
      expect(captured, hasLength(2));
      expect(captured[0].name, 'Linux A');
      expect(captured[0].checkRunId, 1234);
      expect(captured[0].isMergeGroup, isTrue);
      expect(captured[0].status, TaskStatus.infraFailure);
      expect(captured[0].summary, outputA.summary);
      expect(captured[1].name, 'Linux B');
      expect(captured[1].checkRunId, 4242);
      expect(captured[1].isMergeGroup, isTrue);
      expect(captured[1].status, TaskStatus.infraFailure);
      expect(captured[1].summary, outputB.summary);
    },
  );

  test(
    'truncates failure summary to stay within GitHub 65535-char limit',
    () async {
      final hugeMessage = 'x' * 70000;
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        final response = bbv2.BatchResponse().createEmptyInstance();
        response.responses.add(makeBatchError(5, hugeMessage));
        return response;
      });

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 1234,
        checkSuiteId: 10,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userData.toBytes(),
          tags: [
            {'key': 'in_merge_queue', 'value': 'true'},
          ],
        ),
      ]);
      await tester.post(handler);

      final output =
          verify(
                mockGithubChecksUtil.updateCheckRun(
                  config,
                  Config.flutterSlug,
                  any,
                  status: CheckRunStatus.completed,
                  conclusion: CheckRunConclusion.failure,
                  output: captureAnyNamed('output'),
                ),
              ).captured.single
              as CheckRunOutput;
      expect(output.summary.length, lessThanOrEqualTo(65535));
      expect(output.summary, contains('...[TRUNCATED]'));
    },
  );

  test(
    'retries transient BuildBucketException 503 and surfaces error message on exhaustion',
    () async {
      when(
        buildBucketClient.batch(any),
      ).thenThrow(const BuildBucketException(503, 'Service Unavailable'));

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        guardCheckRunId: 98765,
        checkSuiteId: 55,
        pullRequestNumber: 42,
        stage: CiStage.fusionTests,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userData.toBytes(),
        ),
      ]);

      final response = await tester.post(handler);
      expect(response.statusCode, HttpStatus.ok);
      expect(verify(buildBucketClient.batch(any)).callCount, 3);

      final captured =
          verify(
                mockPresubmitBuildCompletionService.processBuildCompleted(
                  captureAny,
                ),
              ).captured.single
              as PresubmitCompletedJob;
      expect(captured.status, TaskStatus.infraFailure);
      expect(captured.summary, contains('Service Unavailable'));
      expect(captured.summary, isNot(contains('unknown')));
    },
  );

  test(
    'retries transient BuildBucketException 429 and succeeds when later attempt recovers',
    () async {
      final responseBuild = bbv2.Build()
        ..id = Int64(12345)
        ..builder = (bbv2.BuilderID()..builder = 'Linux A');
      final batchResponse = bbv2.BatchResponse()
        ..responses.add(
          bbv2.BatchResponse_Response()..scheduleBuild = responseBuild,
        );

      var attempt = 0;
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        attempt += 1;
        if (attempt == 1) {
          throw const BuildBucketException(429, 'Too Many Requests');
        }
        return batchResponse;
      });

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        guardCheckRunId: 98765,
        checkSuiteId: 55,
        pullRequestNumber: 42,
        stage: CiStage.fusionTests,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userData.toBytes(),
        ),
      ]);

      final response = await tester.post(handler);
      expect(response, Response.emptyOk);
      expect(verify(buildBucketClient.batch(any)).callCount, 2);
      verifyZeroInteractions(mockGithubChecksUtil);
      verifyNever(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      );
    },
  );

  test('does not retry BatchRequestException and surfaces message', () async {
    when(
      buildBucketClient.batch(any),
    ).thenThrow(BatchRequestException('Failed to execute all requests'));

    final userData = PresubmitUserData(
      commit: CommitRef(
        slug: Config.flutterSlug,
        sha: 'abc123',
        branch: 'master',
      ),
      guardCheckRunId: 98765,
      checkSuiteId: 55,
      pullRequestNumber: 42,
      stage: CiStage.fusionTests,
    );

    tester.message = scheduleBuildMessage([
      scheduleBuildEntry(builder: 'Linux A', userDataBytes: userData.toBytes()),
    ]);

    final response = await tester.post(handler);
    expect(response.statusCode, HttpStatus.ok);
    expect(verify(buildBucketClient.batch(any)).callCount, 1);

    final captured =
        verify(
              mockPresubmitBuildCompletionService.processBuildCompleted(
                captureAny,
              ),
            ).captured.single
            as PresubmitCompletedJob;
    expect(captured.summary, contains('Failed to execute all requests'));
  });

  test(
    'does not retry permanent BuildBucketException 400 and surfaces error',
    () async {
      when(
        buildBucketClient.batch(any),
      ).thenThrow(const BuildBucketException(400, 'Invalid argument'));

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        guardCheckRunId: 98765,
        checkSuiteId: 55,
        pullRequestNumber: 42,
        stage: CiStage.fusionTests,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userData.toBytes(),
        ),
      ]);

      final response = await tester.post(handler);
      expect(response.statusCode, HttpStatus.ok);
      expect(verify(buildBucketClient.batch(any)).callCount, 1);

      final captured =
          verify(
                mockPresubmitBuildCompletionService.processBuildCompleted(
                  captureAny,
                ),
              ).captured.single
              as PresubmitCompletedJob;
      expect(captured.summary, contains('Invalid argument'));
    },
  );

  test('fails unified check run job for presubmit builds', () async {
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      final response = bbv2.BatchResponse().createEmptyInstance();
      response.responses.add(makeBatchError(5, 'builder not found: "Linux A"'));
      return response;
    });

    final userData = PresubmitUserData(
      commit: CommitRef(
        slug: Config.flutterSlug,
        sha: 'abc123',
        branch: 'master',
      ),
      guardCheckRunId: 98765,
      checkSuiteId: 55,
      pullRequestNumber: 42,
      stage: CiStage.fusionTests,
    );

    tester.message = scheduleBuildMessage([
      scheduleBuildEntry(
        builder: 'Linux A',
        userDataBytes: userData.toBytes(),
        tags: [
          {'key': 'author', 'value': 'dash'},
          {'key': 'current_attempt', 'value': '2'},
        ],
      ),
    ]);
    await tester.post(handler);

    verifyZeroInteractions(mockGithubChecksUtil);
    final captured =
        verify(
              mockPresubmitBuildCompletionService.processBuildCompleted(
                captureAny,
              ),
            ).captured.single
            as PresubmitCompletedJob;
    expect(captured.name, 'Linux A');
    expect(captured.sha, 'abc123');
    expect(captured.slug, Config.flutterSlug);
    expect(captured.status, TaskStatus.infraFailure);
    expect(captured.isMergeGroup, isFalse);
    expect(captured.checkRunId, 98765);
    expect(captured.checkSuiteId, 55);
    expect(captured.headBranch, 'master');
    expect(captured.stage, CiStage.fusionTests);
    expect(captured.prNum, 42);
    expect(captured.attempt, 2);
    expect(captured.author, 'dash');
    expect(captured.endTime, fixedNow.millisecondsSinceEpoch);
    expect(captured.summary, '''
Failed to schedule `Linux A`:

```
error: {
  code: 5
  message: builder not found: "Linux A"
}
```
''');
  });

  test(
    'falls back to github_link tag when userData.pullRequestNumber is null',
    () async {
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        return bbv2.BatchResponse().createEmptyInstance();
      });

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        guardCheckRunId: 98765,
        checkSuiteId: 55,
        pullRequestNumber: null,
        stage: CiStage.fusionTests,
      );

      final prTag = GitHubPullRequestBuildTag(
        slugOwner: 'flutter',
        slugName: 'flutter',
        pullRequestNumber: 42,
      ).toStringPair();

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userData.toBytes(),
          tags: [
            {'key': prTag.key, 'value': prTag.value},
          ],
        ),
      ]);
      await tester.post(handler);

      final captured =
          verify(
                mockPresubmitBuildCompletionService.processBuildCompleted(
                  captureAny,
                ),
              ).captured.single
              as PresubmitCompletedJob;
      expect(captured.prNum, 42);
      expect(captured.checkRunId, 98765);
      expect(captured.stage, CiStage.fusionTests);
    },
  );

  test(
    'routes tagless gh-readonly-queue branch builds to merge queue path',
    () async {
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        return bbv2.BatchResponse().createEmptyInstance();
      });

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 1234,
        checkSuiteId: 10,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userData.toBytes(),
        ),
      ]);
      await tester.post(handler);

      verify(
        mockGithubChecksUtil.updateCheckRun(
          config,
          Config.flutterSlug,
          argThat(isA<CheckRun>().having((c) => c.id, 'id', 1234)),
          status: CheckRunStatus.completed,
          conclusion: CheckRunConclusion.failure,
          output: anyNamed('output'),
        ),
      ).called(1);
      final captured =
          verify(
                mockPresubmitBuildCompletionService.processBuildCompleted(
                  captureAny,
                ),
              ).captured.single
              as PresubmitCompletedJob;
      expect(captured.isMergeGroup, isTrue);
      expect(captured.checkRunId, 1234);
    },
  );

  test('skips builds missing notify userData', () async {
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      return bbv2.BatchResponse().createEmptyInstance();
    });

    tester.message = scheduleBuildMessage([
      scheduleBuildEntry(builder: 'Linux A'),
    ]);
    await tester.post(handler);

    verifyZeroInteractions(mockGithubChecksUtil);
    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));
    expect(
      log,
      bufferedLoggerOf(
        contains(
          logThat(
            severity: equals(Severity.warning),
            message: contains('missing notify userData for Linux A'),
          ),
        ),
      ),
    );
  });

  test('skips postsubmit builds gracefully when scheduling fails', () async {
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      return bbv2.BatchResponse().createEmptyInstance();
    });

    final postsubmitUserData = PostsubmitUserData(
      checkRunId: 123,
      taskId: fs.TaskId(
        commitSha: 'abc123',
        taskName: 'Linux A',
        currentAttempt: 1,
      ),
    );

    tester.message = scheduleBuildMessage([
      scheduleBuildEntry(
        builder: 'Linux A',
        userDataBytes: postsubmitUserData.toBytes(),
      ),
    ]);
    await tester.post(handler);

    verifyZeroInteractions(mockGithubChecksUtil);
    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));
    expect(
      log,
      bufferedLoggerOf(
        contains(
          logThat(
            severity: equals(Severity.warning),
            message: contains('Unable to decode PresubmitUserData for Linux A'),
          ),
        ),
      ),
    );
  });

  test('skips non-object userData payloads gracefully', () async {
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      return bbv2.BatchResponse().createEmptyInstance();
    });

    tester.message = scheduleBuildMessage([
      scheduleBuildEntry(
        builder: 'Linux A',
        // Valid JSON array triggers a TypeError when cast to Map<String, Object?>.
        userDataBytes: utf8.encode('[]'),
      ),
    ]);
    await tester.post(handler);

    verifyZeroInteractions(mockGithubChecksUtil);
    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));
    expect(
      log,
      bufferedLoggerOf(
        contains(
          logThat(
            severity: equals(Severity.warning),
            message: contains('Unable to decode PresubmitUserData for Linux A'),
          ),
        ),
      ),
    );
  });

  test('skips merge queue builds missing checkRunId', () async {
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      return bbv2.BatchResponse().createEmptyInstance();
    });

    final userData = PresubmitUserData(
      commit: CommitRef(
        slug: Config.flutterSlug,
        sha: 'abc123',
        branch: 'gh-readonly-queue/master/pr-123-abc',
      ),
      checkRunId: null,
      checkSuiteId: 10,
    );

    tester.message = scheduleBuildMessage([
      scheduleBuildEntry(
        builder: 'Linux A',
        userDataBytes: userData.toBytes(),
        tags: [
          {'key': 'in_merge_queue', 'value': 'true'},
        ],
      ),
    ]);
    await tester.post(handler);

    verifyZeroInteractions(mockGithubChecksUtil);
    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));
    expect(
      log,
      bufferedLoggerOf(
        contains(
          logThat(
            severity: equals(Severity.warning),
            message: contains('missing check_run_id in userData for Linux A'),
          ),
        ),
      ),
    );
  });

  test(
    'skips unified presubmit builds missing guardCheckRunId, stage, or pullRequestNumber',
    () async {
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        return bbv2.BatchResponse().createEmptyInstance();
      });

      final missingStage = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        guardCheckRunId: 98765,
        checkSuiteId: 55,
        pullRequestNumber: 42,
        stage: null,
      );
      final missingPrNum = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        guardCheckRunId: 98765,
        checkSuiteId: 55,
        pullRequestNumber: null,
        stage: CiStage.fusionTests,
      );
      final missingGuard = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        checkRunId: 7777,
        checkSuiteId: 55,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: missingStage.toBytes(),
        ),
        scheduleBuildEntry(
          builder: 'Linux B',
          userDataBytes: missingPrNum.toBytes(),
        ),
        scheduleBuildEntry(
          builder: 'Linux C',
          userDataBytes: missingGuard.toBytes(),
        ),
      ]);
      await tester.post(handler);

      verifyZeroInteractions(mockGithubChecksUtil);
      verifyNever(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      );
      expect(
        log,
        bufferedLoggerOf(
          containsAll([
            logThat(
              severity: equals(Severity.warning),
              message: contains(
                'missing guard_check_run_id / stage / pull_request_number in userData for Linux A',
              ),
            ),
            logThat(
              severity: equals(Severity.warning),
              message: contains(
                'missing guard_check_run_id / stage / pull_request_number in userData for Linux B',
              ),
            ),
            logThat(
              severity: equals(Severity.warning),
              message: contains(
                'missing guard_check_run_id / stage / pull_request_number in userData for Linux C',
              ),
            ),
          ]),
        ),
      );
    },
  );

  test(
    'isolates updateCheckRun failures in merge queue batch so remaining items and ACK still succeed',
    () async {
      var updateCalls = 0;
      when(
        mockGithubChecksUtil.updateCheckRun(
          any,
          any,
          any,
          status: anyNamed('status'),
          conclusion: anyNamed('conclusion'),
          detailsUrl: anyNamed('detailsUrl'),
          output: anyNamed('output'),
          actions: anyNamed('actions'),
        ),
      ).thenAnswer((_) async {
        updateCalls += 1;
        if (updateCalls == 1) {
          throw Exception('github api error');
        }
      });

      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        return bbv2.BatchResponse().createEmptyInstance();
      });

      final userDataA = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 1234,
        checkSuiteId: 10,
      );
      final userDataB = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 4242,
        checkSuiteId: 10,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userDataA.toBytes(),
          tags: [
            {'key': 'in_merge_queue', 'value': 'true'},
          ],
        ),
        scheduleBuildEntry(
          builder: 'Linux B',
          userDataBytes: userDataB.toBytes(),
          tags: [
            {'key': 'in_merge_queue', 'value': 'true'},
          ],
        ),
      ]);
      final response = await tester.post(handler);
      expect(response.statusCode, HttpStatus.ok);

      final updatedIds = verify(
        mockGithubChecksUtil.updateCheckRun(
          config,
          Config.flutterSlug,
          captureAny,
          status: CheckRunStatus.completed,
          conclusion: CheckRunConclusion.failure,
          output: anyNamed('output'),
        ),
      ).captured.cast<CheckRun>().map((c) => c.id).toList();
      expect(updatedIds, [1234, 4242]);

      final captured = verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
      ).captured.cast<PresubmitCompletedJob>();
      expect(captured, hasLength(2));
      expect(captured[0].name, 'Linux A');
      expect(captured[1].name, 'Linux B');
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              severity: equals(Severity.error),
              message: contains(
                'Failed to update check run 1234 for unscheduled Linux A',
              ),
            ),
          ),
        ),
      );
    },
  );

  test(
    'isolates processBuildCompleted failures in merge queue batch and logs error',
    () async {
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        return bbv2.BatchResponse().createEmptyInstance();
      });

      var callCount = 0;
      when(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      ).thenAnswer((_) async {
        callCount += 1;
        if (callCount == 1) {
          throw Exception('transient firestore failure');
        }
        return true;
      });

      final userDataA = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 1234,
        checkSuiteId: 10,
      );
      final userDataB = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        checkRunId: 4242,
        checkSuiteId: 10,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userDataA.toBytes(),
          tags: [
            {'key': 'in_merge_queue', 'value': 'true'},
          ],
        ),
        scheduleBuildEntry(
          builder: 'Linux B',
          userDataBytes: userDataB.toBytes(),
          tags: [
            {'key': 'in_merge_queue', 'value': 'true'},
          ],
        ),
      ]);
      final response = await tester.post(handler);
      expect(response.statusCode, HttpStatus.ok);

      final captured = verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
      ).captured.cast<PresubmitCompletedJob>();
      expect(captured, hasLength(2));
      expect(captured[0].name, 'Linux A');
      expect(captured[1].name, 'Linux B');
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              severity: equals(Severity.error),
              message: contains(
                'Failed to process unscheduled merge queue build Linux A',
              ),
            ),
          ),
        ),
      );
    },
  );

  test(
    'isolates processBuildCompleted failures in presubmit batch so remaining items and ACK still succeed',
    () async {
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        return bbv2.BatchResponse().createEmptyInstance();
      });

      var callCount = 0;
      when(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      ).thenAnswer((_) async {
        callCount += 1;
        if (callCount == 1) {
          throw Exception('transient firestore failure');
        }
        return true;
      });

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        guardCheckRunId: 98765,
        checkSuiteId: 55,
        pullRequestNumber: 42,
        stage: CiStage.fusionTests,
      );

      tester.message = scheduleBuildMessage([
        scheduleBuildEntry(
          builder: 'Linux A',
          userDataBytes: userData.toBytes(),
        ),
        scheduleBuildEntry(
          builder: 'Linux B',
          userDataBytes: userData.toBytes(),
        ),
      ]);
      final response = await tester.post(handler);
      expect(response.statusCode, HttpStatus.ok);

      final captured = verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
      ).captured.cast<PresubmitCompletedJob>();
      expect(captured, hasLength(2));
      expect(captured[0].name, 'Linux A');
      expect(captured[1].name, 'Linux B');
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              severity: equals(Severity.error),
              message: contains(
                'Failed to process unscheduled presubmit build Linux A',
              ),
            ),
          ),
        ),
      );
    },
  );

  group('integration with real PresubmitBuildCompletionService', () {
    late FakeFirestoreService firestore;
    late FakeConfig integrationConfig;
    late SchedulerRequestSubscription realHandler;

    setUp(() {
      firestore = FakeFirestoreService();
      integrationConfig = FakeConfig(
        githubService: FakeGithubService(),
        dynamicConfig: DynamicConfig(),
      );
      final completionService = PresubmitBuildCompletionService(
        config: integrationConfig,
        firestore: firestore,
        githubChecksService: GithubChecksService(
          integrationConfig,
          githubChecksUtil: mockGithubChecksUtil,
        ),
        contentAwareHash: FakeContentAwareHashService(
          config: integrationConfig,
        ),
        scheduler: MockScheduler(),
      );
      realHandler = SchedulerRequestSubscription(
        cache: CacheService.inMemory(),
        config: integrationConfig,
        authProvider: FakeDashboardAuthentication(),
        buildBucketClient: buildBucketClient,
        presubmitBuildCompletionService: completionService,
        githubChecksUtil: mockGithubChecksUtil,
        retryOptions: const RetryOptions(
          maxAttempts: 1,
          maxDelay: Duration.zero,
        ),
        utcNow: () => fixedNow,
      );
    });

    test(
      'unscheduled unified presubmit build updates PresubmitGuard, PresubmitJob, and Presubmit',
      () async {
        when(buildBucketClient.batch(any)).thenAnswer((_) async {
          final response = bbv2.BatchResponse().createEmptyInstance();
          response.responses.add(
            makeBatchError(5, 'builder not found: "Linux A"'),
          );
          return response;
        });

        final dashboardCheck = generateCheckRun(
          98765,
          name: Config.kDashboardCheckName,
          checkSuite: 55,
        );
        final presubmitCheck = generateCheckRun(
          54321,
          name: Config.kPresubmitCheckName,
          checkSuite: 55,
        );
        when(
          mockGithubChecksUtil.allCheckRuns(any, Config.flutterSlug, 55),
        ).thenAnswer(
          (_) async => {
            Config.kDashboardCheckName: dashboardCheck,
            Config.kPresubmitCheckName: presubmitCheck,
          },
        );
        firestore.putDocument(
          PresubmitGuard(
            checkRun: dashboardCheck,
            headSha: 'abc123',
            slug: Config.flutterSlug,
            prNum: 42,
            stage: CiStage.fusionTests,
            author: 'dash',
            creationTime: 1000,
            jobs: {'Linux A': TaskStatus.waitingForBackfill},
          ),
        );
        firestore.putDocument(
          PresubmitJob.init(
            slug: Config.flutterSlug,
            jobName: 'Linux A',
            checkRunId: 98765,
            creationTime: 1000,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: Config.flutterSlug,
            sha: 'abc123',
            branch: 'master',
          ),
          guardCheckRunId: 98765,
          checkSuiteId: 55,
          pullRequestNumber: 42,
          stage: CiStage.fusionTests,
        );

        tester.message = scheduleBuildMessage([
          scheduleBuildEntry(
            builder: 'Linux A',
            userDataBytes: userData.toBytes(),
            tags: [
              {'key': 'author', 'value': 'dash'},
            ],
          ),
        ]);
        final response = await tester.post(realHandler);
        expect(response.statusCode, HttpStatus.ok);

        final guardDoc = await firestore.getDocument(
          PresubmitGuard.documentNameFor(
            slug: Config.flutterSlug,
            prNum: 42,
            checkRunId: 98765,
            stage: CiStage.fusionTests,
          ),
        );
        expect(
          PresubmitGuard.fromDocument(guardDoc).jobs['Linux A'],
          TaskStatus.infraFailure,
        );

        final jobDoc = await firestore.getDocument(
          PresubmitJob.documentNameFor(
            slug: Config.flutterSlug,
            checkRunId: 98765,
            jobName: 'Linux A',
            attemptNumber: 1,
          ),
        );
        final job = PresubmitJob.fromDocument(jobDoc);
        expect(job.status, TaskStatus.infraFailure);
        expect(job.endTime, fixedNow.millisecondsSinceEpoch);
        expect(job.summary, contains('builder not found: "Linux A"'));

        verify(
          mockGithubChecksUtil.updateCheckRun(
            integrationConfig,
            Config.flutterSlug,
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', 54321)
                  .having((c) => c.name, 'name', Config.kPresubmitCheckName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.actionRequired,
            output: anyNamed('output'),
            detailsUrl: anyNamed('detailsUrl'),
            actions: anyNamed('actions'),
          ),
        ).called(1);
      },
    );

    test(
      'unscheduled merge queue build updates CiStaging and fails Merge Queue Guard',
      () async {
        when(buildBucketClient.batch(any)).thenAnswer((_) async {
          final response = bbv2.BatchResponse().createEmptyInstance();
          response.responses.add(
            makeBatchError(5, 'builder not found: "Linux A"'),
          );
          return response;
        });

        final mergeQueueGuard = generateCheckRun(
          5678,
          name: Config.kMergeQueueLockName,
          checkSuite: 10,
        );
        await CiStaging.initializeDocument(
          firestoreService: firestore,
          slug: Config.flutterSlug,
          sha: 'abc123',
          stage: CiStage.fusionEngineBuild,
          tasks: [],
          checkRunGuard: '$mergeQueueGuard',
        );
        await CiStaging.initializeDocument(
          firestoreService: firestore,
          slug: Config.flutterSlug,
          sha: 'abc123',
          stage: CiStage.fusionTests,
          tasks: ['Linux A'],
          checkRunGuard: '$mergeQueueGuard',
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: Config.flutterSlug,
            sha: 'abc123',
            branch: 'gh-readonly-queue/master/pr-123-abc',
          ),
          checkRunId: 1234,
          checkSuiteId: 10,
        );

        tester.message = scheduleBuildMessage([
          scheduleBuildEntry(
            builder: 'Linux A',
            userDataBytes: userData.toBytes(),
            tags: [
              {'key': 'in_merge_queue', 'value': 'true'},
            ],
          ),
        ]);
        final response = await tester.post(realHandler);
        expect(response.statusCode, HttpStatus.ok);

        final stagingDoc = await firestore.getDocument(
          CiStaging.documentNameFor(
            slug: Config.flutterSlug,
            sha: 'abc123',
            stage: CiStage.fusionTests,
          ),
        );
        final staging = CiStaging.fromDocument(stagingDoc);
        expect(staging.failed, 1);

        verify(
          mockGithubChecksUtil.updateCheckRun(
            integrationConfig,
            Config.flutterSlug,
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', 1234)
                  .having((c) => c.name, 'name', 'Linux A'),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.failure,
            output: anyNamed('output'),
          ),
        ).called(1);
        verify(
          mockGithubChecksUtil.updateCheckRun(
            integrationConfig,
            Config.flutterSlug,
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', 5678)
                  .having((c) => c.name, 'name', Config.kMergeQueueLockName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.failure,
            output: anyNamed('output'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).called(1);
      },
    );
  });
}

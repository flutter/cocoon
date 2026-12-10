// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/model/commit_ref.dart';
import 'package:cocoon_service/src/model/common/presubmit_completed_check.dart';
import 'package:cocoon_service/src/model/firestore/task.dart' as fs;
import 'package:cocoon_service/src/model/luci/pubsub_message.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart';
import 'package:mockito/mockito.dart';
import 'package:retry/retry.dart';
import 'package:test/test.dart';

import '../../src/request_handling/subscription_tester.dart';

void main() {
  useTestLoggerPerTest();

  late SchedulerRequestSubscription handler;
  late SubscriptionTester tester;
  late MockBuildBucketClient buildBucketClient;
  late MockPresubmitBuildCompletionService mockPresubmitBuildCompletionService;
  late FakeGithubService githubService;

  setUp(() async {
    buildBucketClient = MockBuildBucketClient();
    mockPresubmitBuildCompletionService = MockPresubmitBuildCompletionService();
    githubService = FakeGithubService();
    when(
      mockPresubmitBuildCompletionService.processBuildCompleted(any),
    ).thenAnswer((_) async => true);
    handler = SchedulerRequestSubscription(
      cache: CacheService.inMemory(),
      config: FakeConfig()..githubService = githubService,
      authProvider: FakeDashboardAuthentication(),
      buildBucketClient: buildBucketClient,
      presubmitBuildCompletionService: mockPresubmitBuildCompletionService,
      retryOptions: const RetryOptions(maxAttempts: 3, maxDelay: Duration.zero),
    );

    tester = SubscriptionTester(request: FakeHttpRequest());
  });

  test('throws exception when BatchRequest cannot be decoded', () async {
    tester.message = const PushMessage();
    expect(() => tester.post(handler), throwsA(isA<BadRequestException>()));
  });

  test('schedules request to buildbucket using v2', () async {
    final responseBuilderID = bbv2.BuilderID();
    responseBuilderID.builder = 'Linux A';

    final responseBuild = bbv2.Build();
    responseBuild.id = Int64(12345);
    responseBuild.builder = responseBuilderID;

    // has a list of BatchResponse_Response
    final batchResponse = bbv2.BatchResponse();
    final batchResponseResponse = bbv2.BatchResponse_Response();
    batchResponseResponse.scheduleBuild = responseBuild;
    batchResponse.responses.add(batchResponseResponse);

    when(buildBucketClient.batch(any)).thenAnswer((_) async => batchResponse);

    // We cannot construct the object manually with the protos as we cannot write out
    // the json with all the required double quotes and testing fails.
    const messageData = '''
{
  "requests": [
    {
      "scheduleBuild": {
        "builder": {
          "builder": "Linux A"
        }
      }
    }
  ]
}
''';

    const pushMessage = PushMessage(data: messageData, messageId: '798274983');
    tester.message = pushMessage;
    final body = await tester.post(handler);
    expect(body, Response.emptyOk);
  });

  test('retries schedule build if no response comes back', () async {
    final responseBuilderID = bbv2.BuilderID();
    responseBuilderID.builder = 'Linux A';

    final responseBuild = bbv2.Build();
    responseBuild.id = Int64(12345);
    responseBuild.builder = responseBuilderID;

    // has a list of BatchResponse_Response
    final batchResponse = bbv2.BatchResponse();

    final batchResponseResponse = bbv2.BatchResponse_Response();
    batchResponseResponse.scheduleBuild = responseBuild;

    batchResponse.responses.add(batchResponseResponse);

    var attempt = 0;

    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      attempt += 1;
      if (attempt == 2) {
        return batchResponse;
      }

      return bbv2.BatchResponse().createEmptyInstance();
    });

    const messageData = '''
{
  "requests": [
    {
      "scheduleBuild": {
        "builder": {
          "builder": "Linux A"
        }
      }
    }
  ]
}
''';

    const pushMessage = PushMessage(data: messageData, messageId: '798274983');
    tester.message = pushMessage;
    final body = await tester.post(handler);

    expect(body, Response.emptyOk);
    expect(verify(buildBucketClient.batch(any)).callCount, 2);
    expect(githubService.checkRunUpdates, isEmpty);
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

      final data = {
        'requests': [
          {
            'scheduleBuild': {
              'builder': {'builder': 'Linux A'},
              'notify': {'userData': base64Encode(userData.toBytes())},
              'tags': [
                {'key': 'in_merge_queue', 'value': 'true'},
              ],
            },
          },
        ],
      };

      final pushMessage = PushMessage(
        data: json.encode(data),
        messageId: '798274983',
      );
      tester.message = pushMessage;
      final body = await tester.post(handler);

      final bodyString = await utf8.decoder
          .bind(body.body.asyncMap((b) => b))
          .join();
      expect(bodyString, 'Failed to schedule builds: (builder: Linux A\n).');
      expect(verify(buildBucketClient.batch(any)).callCount, 3);
      expect(githubService.checkRunUpdates, hasLength(1));
      final checkRun = githubService.checkRunUpdates.first;
      expect(checkRun.conclusion, CheckRunConclusion.failure);
      expect(checkRun.status, CheckRunStatus.completed);
      expect(checkRun.slug.fullName, 'flutter/flutter');
      expect(checkRun.output, isNotNull);
      expect(checkRun.output!.title, 'Failed to schedule build');
      expect(checkRun.output!.summary, '''Failed to schedule `Linux A`:

```
unknown
```
''');

      expect(checkRun.checkRun.id, 37571271176);
      expect(checkRun.checkRun.name, 'Linux A');
      expect(checkRun.checkRun.startedAt.isUtc, isTrue);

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
      expect(captured.endTime, isNotNull);
    },
  );

  test('records LUCI errors and updates github for merge queue', () async {
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      final response = bbv2.BatchResponse().createEmptyInstance();
      bbv2.BatchResponse_Response makeError(int code, String message) {
        final response = bbv2.BatchResponse_Response();
        response.error = response.error.createEmptyInstance()
          ..code = code
          ..message = message;

        return response;
      }

      response.responses.add(makeError(5, 'builder not found: "Linux A"'));
      response.responses.add(makeError(5, 'builder not found: "Linux B"'));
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

    final data = {
      'requests': [
        {
          'scheduleBuild': {
            'builder': {'builder': 'Linux A'},
            'notify': {'userData': base64Encode(userDataA.toBytes())},
            'tags': [
              {'key': 'in_merge_queue', 'value': 'true'},
            ],
          },
        },
        {
          'scheduleBuild': {
            'builder': {'builder': 'Linux B'},
            'notify': {'userData': base64Encode(userDataB.toBytes())},
            'tags': [
              {'key': 'in_merge_queue', 'value': 'true'},
            ],
          },
        },
      ],
    };

    final pushMessage = PushMessage(
      data: json.encode(data),
      messageId: '798274983',
    );
    tester.message = pushMessage;
    await tester.post(handler);

    expect(githubService.checkRunUpdates, hasLength(2));
    var checkRun = githubService.checkRunUpdates.first;
    expect(checkRun.checkRun.id, 1234);
    expect(checkRun.output, isNotNull);
    expect(checkRun.output!.summary, '''
Failed to schedule `Linux A`:

```
error: {
  code: 5
  message: builder not found: "Linux A"
}
error: {
  code: 5
  message: builder not found: "Linux B"
}
```
''');
    checkRun = githubService.checkRunUpdates.last;
    expect(checkRun.checkRun.id, 4242);
    expect(checkRun.output, isNotNull);
    expect(checkRun.output!.summary, '''
Failed to schedule `Linux B`:

```
error: {
  code: 5
  message: builder not found: "Linux A"
}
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
    expect(captured[1].name, 'Linux B');
    expect(captured[1].checkRunId, 4242);
    expect(captured[1].isMergeGroup, isTrue);
    expect(captured[1].status, TaskStatus.infraFailure);
  });

  test(
    'fails individual check run for non-merge-queue legacy presubmit build',
    () async {
      when(buildBucketClient.batch(any)).thenAnswer((_) async {
        final response = bbv2.BatchResponse().createEmptyInstance();
        final errorResponse = bbv2.BatchResponse_Response();
        errorResponse.error = errorResponse.error.createEmptyInstance()
          ..code = 5
          ..message = 'builder not found: "Linux A"';
        response.responses.add(errorResponse);
        return response;
      });

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: Config.flutterSlug,
          sha: 'abc123',
          branch: 'master',
        ),
        checkRunId: 7777,
        checkSuiteId: 55,
      );

      final data = {
        'requests': [
          {
            'scheduleBuild': {
              'builder': {'builder': 'Linux A'},
              'notify': {'userData': base64Encode(userData.toBytes())},
            },
          },
        ],
      };

      tester.message = PushMessage(
        data: json.encode(data),
        messageId: '798274983',
      );
      await tester.post(handler);

      expect(githubService.checkRunUpdates, hasLength(1));
      final checkRun = githubService.checkRunUpdates.single;
      expect(checkRun.checkRun.id, 7777);
      expect(checkRun.checkRun.name, 'Linux A');
      expect(checkRun.conclusion, CheckRunConclusion.failure);
      expect(checkRun.status, CheckRunStatus.completed);
      verifyNever(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      );
    },
  );

  test('fails unified check run job for presubmit builds', () async {
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      final response = bbv2.BatchResponse().createEmptyInstance();
      final errorResponse = bbv2.BatchResponse_Response();
      errorResponse.error = errorResponse.error.createEmptyInstance()
        ..code = 5
        ..message = 'builder not found: "Linux A"';
      response.responses.add(errorResponse);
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

    final data = {
      'requests': [
        {
          'scheduleBuild': {
            'builder': {'builder': 'Linux A'},
            'notify': {'userData': base64Encode(userData.toBytes())},
            'tags': [
              {'key': 'author', 'value': 'dash'},
              {'key': 'current_attempt', 'value': '2'},
            ],
          },
        },
      ],
    };

    tester.message = PushMessage(
      data: json.encode(data),
      messageId: '798274983',
    );
    await tester.post(handler);

    expect(githubService.checkRunUpdates, isEmpty);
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
    expect(captured.endTime, isNotNull);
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

    final data = {
      'requests': [
        {
          'scheduleBuild': {
            'builder': {'builder': 'Linux A'},
            'notify': {'userData': base64Encode(postsubmitUserData.toBytes())},
          },
        },
      ],
    };

    tester.message = PushMessage(
      data: json.encode(data),
      messageId: '798274983',
    );
    await tester.post(handler);

    expect(githubService.checkRunUpdates, isEmpty);
    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));
  });

  test('skips non-object userData payloads gracefully', () async {
    when(buildBucketClient.batch(any)).thenAnswer((_) async {
      return bbv2.BatchResponse().createEmptyInstance();
    });

    final data = {
      'requests': [
        {
          'scheduleBuild': {
            'builder': {'builder': 'Linux A'},
            // Valid JSON array triggers a TypeError when cast to Map<String, Object?>.
            'notify': {'userData': base64Encode(utf8.encode('[]'))},
          },
        },
      ],
    };

    tester.message = PushMessage(
      data: json.encode(data),
      messageId: '798274983',
    );
    await tester.post(handler);

    expect(githubService.checkRunUpdates, isEmpty);
    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));
  });

  test(
    'isolates updateCheckRun failures in merge queue batch so remaining items and ACK still succeed',
    () async {
      final throwingGithubService = _ThrowingOnFirstCheckRunGithubService();
      handler = SchedulerRequestSubscription(
        cache: CacheService.inMemory(),
        config: FakeConfig()..githubService = throwingGithubService,
        authProvider: FakeDashboardAuthentication(),
        buildBucketClient: buildBucketClient,
        presubmitBuildCompletionService: mockPresubmitBuildCompletionService,
        retryOptions: const RetryOptions(
          maxAttempts: 1,
          maxDelay: Duration.zero,
        ),
      );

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

      final data = {
        'requests': [
          {
            'scheduleBuild': {
              'builder': {'builder': 'Linux A'},
              'notify': {'userData': base64Encode(userDataA.toBytes())},
              'tags': [
                {'key': 'in_merge_queue', 'value': 'true'},
              ],
            },
          },
          {
            'scheduleBuild': {
              'builder': {'builder': 'Linux B'},
              'notify': {'userData': base64Encode(userDataB.toBytes())},
              'tags': [
                {'key': 'in_merge_queue', 'value': 'true'},
              ],
            },
          },
        ],
      };

      tester.message = PushMessage(
        data: json.encode(data),
        messageId: '798274983',
      );
      final response = await tester.post(handler);
      expect(response.statusCode, HttpStatus.ok);

      expect(throwingGithubService.checkRunUpdates, hasLength(1));
      expect(throwingGithubService.checkRunUpdates.single.checkRun.id, 4242);

      final captured = verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
      ).captured.cast<PresubmitCompletedJob>();
      expect(captured, hasLength(2));
      expect(captured[0].name, 'Linux A');
      expect(captured[1].name, 'Linux B');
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

      final data = {
        'requests': [
          {
            'scheduleBuild': {
              'builder': {'builder': 'Linux A'},
              'notify': {'userData': base64Encode(userData.toBytes())},
            },
          },
          {
            'scheduleBuild': {
              'builder': {'builder': 'Linux B'},
              'notify': {'userData': base64Encode(userData.toBytes())},
            },
          },
        ],
      };

      tester.message = PushMessage(
        data: json.encode(data),
        messageId: '798274983',
      );
      final response = await tester.post(handler);
      expect(response.statusCode, HttpStatus.ok);

      final captured = verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
      ).captured.cast<PresubmitCompletedJob>();
      expect(captured, hasLength(2));
      expect(captured[0].name, 'Linux A');
      expect(captured[1].name, 'Linux B');
    },
  );
}

final class _ThrowingOnFirstCheckRunGithubService extends FakeGithubService {
  var _failedOnce = false;

  @override
  Future<CheckRun> updateCheckRun({
    required RepositorySlug slug,
    required CheckRun checkRun,
    String? name,
    String? detailsUrl,
    String? externalId,
    DateTime? startedAt,
    CheckRunStatus status = CheckRunStatus.queued,
    CheckRunConclusion? conclusion,
    DateTime? completedAt,
    CheckRunOutput? output,
    List<CheckRunAction>? actions,
  }) async {
    if (!_failedOnce) {
      _failedOnce = true;
      throw Exception('github api error');
    }
    return super.updateCheckRun(
      slug: slug,
      checkRun: checkRun,
      name: name,
      detailsUrl: detailsUrl,
      externalId: externalId,
      startedAt: startedAt,
      status: status,
      conclusion: conclusion,
      completedAt: completedAt,
      output: output,
      actions: actions,
    );
  }
}

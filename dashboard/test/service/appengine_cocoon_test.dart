// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_common/rpc_model.dart';
import 'package:cocoon_common/task_status.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_dashboard/service/appengine_cocoon.dart';
import 'package:flutter_dashboard/service/cocoon.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show Request, Response;
import 'package:http/testing.dart';

import '../utils/appengine_cocoon_test_data.dart';
import '../utils/generate_task_for_tests.dart';

void main() {
  group('AppEngine CocoonService fetchCommitStatuses', () {
    late AppEngineCocoonService service;

    setUp(() async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response(luciJsonGetStatsResponse, 200);
        }),
      );
    });

    test('should return expected List<CommitStatus>', () async {
      final statuses = await service.fetchCommitStatuses(repo: 'flutter');

      final expectedStatus = CommitStatus(
        commit: Commit(
          timestamp: 123456789,
          sha: 'ShaShankHash',
          author: CommitAuthor(
            login: 'ShaSha',
            avatarUrl: 'https://flutter.dev',
          ),
          repository: 'flutter/cocoon',
          branch: 'master',
          message: 'This is a commit message',
        ),
        tasks: [
          Task(
            createTimestamp: 1569353940885,
            startTimestamp: 1569354594672,
            endTimestamp: 1569354700642,
            attempts: 1,
            isBringup: false,
            isFlaky: false,
            status: TaskStatus.succeeded,
            buildNumberList: [123],
            builderName: 'Linux',
            lastAttemptFailed: false,
            currentBuildNumber: 123,
          ),
        ],
      );

      expect(statuses.error, isNull);
      expect(statuses.data!.length, 1);
      expect(statuses.data!.first, expectedStatus);
    });

    test('should have error if given non-200 response', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async => Response('', 404)),
      );

      final response = await service.fetchCommitStatuses(repo: 'flutter');
      expect(response.error, isNotNull);
    });

    test('should have error if given bad response', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async => Response('bad', 200)),
      );

      final response = await service.fetchCommitStatuses(repo: 'flutter');
      expect(response.error, isNotNull);
    });
  });

  group('AppEngine CocoonService fetchTreeBuildStatus', () {
    late AppEngineCocoonService service;

    setUp(() async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response(jsonBuildStatusTrueResponse, 200);
        }),
      );
    });

    test('buildStatus should be success when given success', () async {
      final treeBuildStatus = await service.fetchTreeBuildStatus(
        repo: 'flutter',
      );

      expect(treeBuildStatus.data!.buildStatus, BuildStatus.success);
    });

    test('buildStatus should be failure when given failure', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response(jsonBuildStatusFalseResponse, 200);
        }),
      );
      final treeBuildStatus = await service.fetchTreeBuildStatus(
        repo: 'flutter',
      );

      expect(treeBuildStatus.data!.buildStatus, BuildStatus.failure);
    });

    test('should have error if given non-200 response', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async => Response('', 404)),
      );

      final response = await service.fetchTreeBuildStatus(repo: 'flutter');
      expect(response.error, isNotNull);
    });

    test('should have error if given bad response', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async => Response('bad', 200)),
      );

      final response = await service.fetchTreeBuildStatus(repo: 'flutter');
      expect(response.error, isNotNull);
    });
  });

  group('AppEngine CocoonService rerun task', () {
    late AppEngineCocoonService service;
    late Task task;

    setUp(() {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('', 200);
        }),
      );
      task = generateTaskForTest(status: TaskStatus.failed);
    });

    test('should return true if request succeeds', () async {
      final response = await service.rerunTask(
        taskName: task.builderName,
        idToken: 'fakeAccessToken',
        repo: 'flutter',
        commitSha: 'abc123',
        branch: 'master',
      );
      expect(response.error, isNull);
    });

    test('should set error in response if ID token is null', () async {
      final response = await service.rerunTask(
        taskName: task.builderName,
        idToken: null,
        repo: 'flutter',
        commitSha: 'abc123',
        branch: 'master',
      );
      expect(
        response.error,
        allOf(<Matcher>[isNotNull, contains('Sign in to trigger reruns')]),
      );
    });

    test('should treat rerunCommit as task=all', () async {
      service = AppEngineCocoonService(
        client: MockClient((request) async {
          return Response('${request.url.toString()}|${request.body}', 500);
        }),
      );

      final response = await service.rerunCommit(
        idToken: 'fakeAccessToken',
        repo: 'flutter',
        commitSha: 'abc123',
        branch: 'master',
      );
      expect(
        response.error,
        endsWith(
          'api/rerun-prod-task|{"branch":"master","repo":"flutter","commit":"abc123","task":"all"}',
        ),
      );
    });

    test('should include statuses with rerunCommit', () async {
      service = AppEngineCocoonService(
        client: MockClient((request) async {
          return Response('${request.url.toString()}|${request.body}', 500);
        }),
      );

      final response = await service.rerunCommit(
        idToken: 'fakeAccessToken',
        repo: 'flutter',
        commitSha: 'abc123',
        branch: 'master',
        include: [TaskStatus.cancelled, TaskStatus.skipped],
      );
      expect(
        response.error,
        endsWith(
          'api/rerun-prod-task|{"branch":"master","repo":"flutter","commit":"abc123","task":"all","include":"Cancelled,Skipped"}',
        ),
      );
    });

    test(
      'should set error in response if bad status code is returned',
      () async {
        service = AppEngineCocoonService(
          client: MockClient((Request request) async {
            return Response('internal server error', 500);
          }),
        );

        final response = await service.rerunTask(
          taskName: task.builderName,
          idToken: 'fakeAccessToken',
          repo: 'flutter',
          commitSha: 'abc123',
          branch: 'master',
        );
        expect(
          response.error,
          allOf(<Matcher>[
            isNotNull,
            contains('HTTP Code: 500, internal server error'),
          ]),
        );
      },
    );

    test('rerunFailedJob should post correct parameters', () async {
      var capturedBody = '';
      var capturedUrl = '';
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          capturedBody = request.body;
          capturedUrl = request.url.toString();
          return Response('', 200);
        }),
      );

      final response = await service.rerunFailedJob(
        idToken: 'token',
        repo: 'flutter',
        pr: 123,
        jobName: 'linux_bot',
      );

      expect(response.error, isNull);
      expect(capturedUrl, contains('/api/rerun-failed-job'));
      expect(
        capturedBody,
        '{"owner":"flutter","repo":"flutter","pr":123,"job_name":"linux_bot"}',
      );
    });

    test('rerunAllFailedJobs should post correct parameters', () async {
      var capturedBody = '';
      var capturedUrl = '';
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          capturedBody = request.body;
          capturedUrl = request.url.toString();
          return Response('', 200);
        }),
      );

      final response = await service.rerunAllFailedJobs(
        idToken: 'token',
        repo: 'flutter',
        pr: 123,
      );

      expect(response.error, isNull);
      expect(capturedUrl, contains('/api/rerun-all-failed-jobs'));
      expect(capturedBody, '{"owner":"flutter","repo":"flutter","pr":123}');
    });
  });

  group('AppEngine CocoonService refresh github commits', () {
    late AppEngineCocoonService service;

    setUp(() {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('', 200);
        }),
      );
    });

    test('should return true if request succeeds', () async {
      await expectLater(
        service.vacuumGitHubCommits(
          'fakeIdToken',
          repo: 'flutter',
          branch: 'master',
        ),
        completion(
          isA<CocoonResponse<bool>>().having((r) => r.data, 'data', isTrue),
        ),
      );
    });

    test('should have error if request failed', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('', 500);
        }),
      );
      await expectLater(
        service.vacuumGitHubCommits(
          'fakeIdToken',
          repo: 'flutter',
          branch: 'master',
        ),
        completion(
          isA<CocoonResponse<bool>>().having(
            (r) => r.error,
            'error',
            isNotNull,
          ),
        ),
      );
    });
  });

  group('AppEngine CocoonService fetchFlutterBranches', () {
    late AppEngineCocoonService service;

    setUp(() async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response(jsonGetBranchesResponse, 200);
        }),
      );
    });

    test('data should be expected list of branches', () async {
      final branches = await service.fetchFlutterBranches();

      expect(branches.error, isNull);
      expect(
        branches.data,
        unorderedEquals([
          Branch(channel: 'stable', reference: 'flutter-3.13-candidate.0'),
          Branch(channel: 'beta', reference: 'flutter-3.14-candidate.0'),
          Branch(channel: 'dev', reference: 'flutter-3.15-candidate.5'),
          Branch(channel: 'master', reference: 'master'),
        ]),
      );
    });

    test('should have error if given non-200 response', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async => Response('', 404)),
      );

      final response = await service.fetchFlutterBranches();
      expect(response.error, isNotNull);
    });

    test('should have error if given bad response', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async => Response('bad', 200)),
      );

      final response = await service.fetchFlutterBranches();
      expect(response.error, isNotNull);
    });
  });

  group('AppEngine CocoonService fetchRepos', () {
    late AppEngineCocoonService service;

    setUp(() async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response(jsonGetReposResponse, 200);
        }),
      );
    });

    test('data should be expected list of repos', () async {
      final repos = await service.fetchRepos();

      expect(repos.data, <String>['flutter', 'cocoon', 'packages']);
    });

    test('should have error if given non-200 response', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async => Response('', 404)),
      );

      final response = await service.fetchRepos();
      expect(response.error, isNotNull);
    });

    test('should have error if given bad response', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async => Response('bad', 200)),
      );

      final response = await service.fetchRepos();
      expect(response.error, isNotNull);
    });
  });

  group('AppEngine CocoonService fetchSuppressedTests', () {
    late AppEngineCocoonService service;

    test('should return list of SuppressedTest', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response(
            '[{"name":"linux_android","repository":"flutter/flutter","issueLink":"link","createTimestamp":123,"updates":[]}]',
            200,
          );
        }),
      );

      final response = await service.fetchSuppressedTests(
        repo: 'flutter/flutter',
      );

      expect(response.error, isNull);
      expect(response.data!.length, 1);
      final test = response.data!.first;
      expect(test.name, 'linux_android');
      expect(test.issueLink, 'link');
    });

    test('should return error on failure', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('Internal Server Error', 500);
        }),
      );

      final response = await service.fetchSuppressedTests(
        repo: 'flutter/flutter',
      );
      expect(response.error, isNotNull);
    });
  });

  group('AppEngine CocoonService updateTestSuppression', () {
    late AppEngineCocoonService service;

    test('should post correct parameters', () async {
      var capturedBody = '';
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          capturedBody = request.body;
          return Response('', 200);
        }),
      );

      final response = await service.updateTestSuppression(
        idToken: 'token',
        repo: 'flutter/flutter',
        testName: 'linux_android',
        suppress: true,
        issueLink: 'link',
        note: 'note',
      );

      expect(response.error, isNull);
      expect(
        capturedBody,
        '{"repository":"flutter/flutter","testName":"linux_android","action":"SUPPRESS","issueLink":"link","note":"note"}',
      );
    });

    test('should post correct parameters for unsuppress', () async {
      var capturedBody = '';
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          capturedBody = request.body;
          return Response('', 200);
        }),
      );

      final response = await service.updateTestSuppression(
        idToken: 'token',
        repo: 'flutter/flutter',
        testName: 'linux_android',
        suppress: false,
        issueLink: 'link',
        note: 'note',
      );

      expect(response.error, isNull);
      expect(
        capturedBody,
        '{"repository":"flutter/flutter","testName":"linux_android","action":"UNSUPPRESS","issueLink":"link","note":"note"}',
      );
    });

    test('should return error on failure', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('Bad Request', 400);
        }),
      );

      final response = await service.updateTestSuppression(
        idToken: 'token',
        repo: 'flutter/flutter',
        testName: 'linux_android',
        suppress: true,
        issueLink: 'link',
      );

      expect(response.error, isNotNull);
    });

    test('should return error on exception', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          throw Exception('network error');
        }),
      );

      final response = await service.updateTestSuppression(
        idToken: 'token',
        repo: 'flutter/flutter',
        testName: 'linux_android',
        suppress: true,
        issueLink: 'link',
      );

      expect(response.error, contains('Error: Exception: network error'));
    });
  });

  group('AppEngine CocoonService apiEndpoint', () {
    final service = AppEngineCocoonService(
      client: MockClient((Request request) async {
        return Response('{"Token": "abc123"}', 200);
      }),
    );

    test('handles url suffix', () {
      expect(service.apiEndpoint('/test').toString(), '$baseApiUrl/test');
    });

    test('single query parameter', () {
      expect(
        service
            .apiEndpoint(
              '/test',
              queryParameters: <String, String>{'key': 'value'},
            )
            .toString(),
        '$baseApiUrl/test?key=value',
      );
    });

    test('multiple query parameters', () {
      expect(
        service
            .apiEndpoint(
              '/test',
              queryParameters: <String, String>{
                'key': 'value',
                'another': 'test',
              },
            )
            .toString(),
        '$baseApiUrl/test?key=value&another=test',
      );
    });

    test('query parameter with null value', () {
      expect(
        service
            .apiEndpoint(
              '/test',
              queryParameters: <String, String?>{'key': null},
            )
            .toString(),
        '$baseApiUrl/test?key',
      );
    });

    /// This test requires runs on different platforms.
    test('should query correct endpoint whether web or mobile', () {
      final uri = service
          .apiEndpoint('/test', queryParameters: <String, String?>{'key': null})
          .toString();
      if (kIsWeb) {
        expect(uri, '/test?key');
      } else {
        expect(uri, '$baseApiUrl/test?key');
      }
    });
  });

  group('AppEngine CocoonService fetchMergeQueueHooks', () {
    late AppEngineCocoonService service;

    test('should return list of MergeGroupHook', () async {
      final expectedHooks = MergeGroupHooks(
        hooks: [
          MergeGroupHook(
            id: '1',
            timestamp: 123,
            action: 'dequeued',
            headRef: 'refs/heads/main',
            headCommitId: 'sha',
            headCommitMessage: 'msg',
          ),
        ],
      );

      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response(jsonEncode(expectedHooks.toJson()), 200);
        }),
      );

      final response = await service.fetchMergeQueueHooks(idToken: 'token');
      expect(response.error, isNull);
      expect(response.data!.length, 1);
      expect(response.data!.first.id, '1');
    });

    test('should return error on failure', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('Internal Server Error', 500);
        }),
      );

      final response = await service.fetchMergeQueueHooks(idToken: 'token');
      expect(response.error, isNotNull);
    });
  });

  group('AppEngine CocoonService replayGitHubWebhook', () {
    late AppEngineCocoonService service;

    test('should return true if request succeeds', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('', 200);
        }),
      );

      final response = await service.replayGitHubWebhook(
        idToken: 'token',
        id: '1',
      );
      expect(response.error, isNull);
    });

    test('should set error in response if ID token is empty', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('', 200);
        }),
      );
      final response = await service.replayGitHubWebhook(idToken: '', id: '1');
      expect(
        response.error,
        allOf(<Matcher>[isNotNull, contains('Sign in to replay events')]),
      );
    });

    test('should return error on failure', () async {
      service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('Internal Server Error', 500);
        }),
      );

      final response = await service.replayGitHubWebhook(
        idToken: 'token',
        id: '1',
      );
      expect(response.error, isNotNull);
    });
  });

  group('AppEngine CocoonService fetchLedJob', () {
    test('returns decoded led job definition and sends query params', () async {
      late Uri requestedUri;
      final expected = <String, Object?>{
        'buildbucket': <String, Object?>{
          'name': 'get-builder flutter:try:Linux analyze',
          'real_build': true,
        },
      };

      final service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          requestedUri = request.url;
          return Response(jsonEncode(expected), 200);
        }),
      );

      final response = await service.fetchLedJob(
        repo: 'flutter',
        branch: 'master',
        builder: 'Linux analyze',
        bucket: 'try',
      );

      expect(requestedUri.path, '/api/public/get-led-job');
      expect(requestedUri.queryParameters, {
        'repo': 'flutter',
        'branch': 'master',
        'builder': 'Linux analyze',
        'bucket': 'try',
      });
      expect(response.error, isNull);
      expect(response.data, expected);
    });

    test('surfaces server JSON error message on non-200 response', () async {
      final service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response(
            jsonEncode({'error': 'Not found: Builder not in bucket "try"'}),
            404,
          );
        }),
      );

      final response = await service.fetchLedJob(
        repo: 'flutter',
        branch: 'master',
        builder: 'Linux analyze',
        bucket: 'try',
      );

      expect(response.statusCode, 404);
      expect(response.error, 'Not found: Builder not in bucket "try"');
      expect(response.data, isNull);
    });

    test('falls back to status code message on non-JSON error body', () async {
      final service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('Bad Gateway', 502);
        }),
      );

      final response = await service.fetchLedJob(
        repo: 'flutter',
        branch: 'master',
        builder: 'Linux analyze',
        bucket: 'prod',
      );

      expect(response.statusCode, 502);
      expect(response.error, '/api/public/get-led-job returned 502');
    });

    test('returns error on malformed JSON 200 response', () async {
      final service = AppEngineCocoonService(
        client: MockClient((Request request) async {
          return Response('not json', 200);
        }),
      );

      final response = await service.fetchLedJob(
        repo: 'flutter',
        branch: 'master',
        builder: 'Linux analyze',
        bucket: 'prod',
      );

      expect(response.error, isNotNull);
      expect(response.data, isNull);
    });
  });
}

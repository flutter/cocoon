// Copyright 2024 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:cocoon_common/cocoon_common.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/content_aware_hash_builds.dart';
import 'package:cocoon_service/src/model/github/workflow_job.dart';
import 'package:cocoon_service/src/service/content_aware_hash_service.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:fake_async/fake_async.dart';
import 'package:googleapis/firestore/v1.dart' show FirestoreApi;
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:mockito/mockito.dart';
import 'package:retry/retry.dart';
import 'package:test/test.dart';

import '../model/github/workflow_job_data.dart';

void main() {
  useTestLoggerPerTest();

  late FakeConfig config;
  late MockGitHub github;
  late FakeGithubService githubService;
  late ContentAwareHashService cahs;
  late FakeFirestoreService firestoreService;

  setUp(() {
    github = MockGitHub();
    githubService = FakeGithubService(client: github);
    config = FakeConfig(githubClient: github, githubService: githubService);
    firestoreService = FakeFirestoreService();
    cahs = ContentAwareHashService(
      config: config,
      firestore: firestoreService,
      annotationRetry: const RetryOptions(
        delayFactor: Duration.zero,
        maxAttempts: 3,
      ),
    );
  });

  group('processWorkflowJob validation', () {
    const ignored = (contentHash: '', status: MergeQueueHashStatus.ignoreJob);

    test('returns hashUnavailable for invalid annotations', () async {
      when(
        github.request(
          'GET',
          'https://api.github.com/repos/flutter/flutter/check-runs/40533761873/annotations',
        ),
      ).thenAnswer((_) async => Response(nonsesnseAnnotation, 200));

      final result = await cahs.processWorkflowJob(
        workflowJobTemplate().toWorkflowJob(),
      );
      expect(result, (
        contentHash: '',
        status: MergeQueueHashStatus.hashUnavailable,
      ));
    });

    final invalidJobs = <String, String>{
      'action is not completed': workflowJobTemplate(action: 'in_progress'),
      'repository is not flutter/flutter': workflowJobTemplate(
        repositoryFullName: 'flutter/fubar',
      ),
      'job name is not generate-engine-content-hash': workflowJobTemplate(
        name: 'issue-tracker',
      ),
      'workflow status is not completed': workflowJobTemplate(
        workflowStatus: 'queued',
      ),
      'workflow conclusion is not success': workflowJobTemplate(
        workflowConclusion: 'failure',
      ),
      'workflowName does not match': workflowJobTemplate(
        workflowName: 'Codefu Workflow',
      ),
      'head_branch is not merge queue': workflowJobTemplate(
        headBranch: 'master',
      ),
      'head_sha is not valid': workflowJobTemplate(headSha: 'Z' * 40),
      'check_run_url is empty': workflowJobTemplate(checkRunUrl: ''),
      'check_run_url is relative path': workflowJobTemplate(
        checkRunUrl: 'relative/path',
      ),
      'check_run_url uses http scheme': workflowJobTemplate(
        checkRunUrl: 'http://api.github.com/repos/flutter/flutter/check-runs/1',
      ),
      'check_run_url has unexpected host': workflowJobTemplate(
        checkRunUrl: 'https://evil.example/repos/flutter/flutter/check-runs/1',
      ),
      'check_run_url has query string': workflowJobTemplate(
        checkRunUrl:
            'https://api.github.com/repos/flutter/flutter/check-runs/1?foo=bar',
      ),
      'sender is not fluttergithubbot': workflowJobTemplate(
        senderLogin: 'totallyfluttergithubbot',
      ),
    };

    for (final MapEntry(key: reason, value: payload) in invalidJobs.entries) {
      test('ignores job without calling GitHub when $reason', () async {
        expect(await cahs.processWorkflowJob(payload.toWorkflowJob()), ignored);
        verifyNever(github.request(any, any));
      });
    }
  });

  group('processWorkflowJob', () {
    test('creates tracking document and returns build status.', () async {
      when(github.request('GET', any)).thenAnswer(
        (_) async => Response(goodAnnotation(contentHash: '1' * 40), 200),
      );

      final job = workflowJobTemplate(headSha: 'a' * 40).toWorkflowJob();
      final result = await cahs.processWorkflowJob(job);
      expect(result, (
        status: MergeQueueHashStatus.build,
        contentHash: '1111111111111111111111111111111111111111',
      ));
      expect(
        firestoreService,
        existsInStorage(ContentAwareHashBuilds.metadata, [
          isContentAwareHashBuilds
              .hasCommitSha('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
              .hasContentHash('1' * 40)
              .hasStatus(BuildStatus.inProgress)
              .hasWaitingShas([]),
        ]),
      );
    });

    test('returns `complete` if artifacts exist', () async {
      when(github.request('GET', any)).thenAnswer(
        (_) async => Response(goodAnnotation(contentHash: '1' * 40), 200),
      );

      firestoreService.putDocument(
        ContentAwareHashBuilds(
          createdOn: DateTime.now(),
          contentHash: '1' * 40,
          commitSha: 'a' * 40,
          buildStatus: BuildStatus.success,
          waitingShas: [],
        ),
      );

      final job = workflowJobTemplate(headSha: 'b' * 40).toWorkflowJob();
      final result = await cahs.processWorkflowJob(job);
      expect(result, (
        contentHash: '1111111111111111111111111111111111111111',
        status: MergeQueueHashStatus.complete,
      ));
      expect(firestoreService.rollbacks, hasLength(1));
    });

    test('stacks multiple builds in one doc', () async {
      when(github.request('GET', any)).thenAnswer(
        (_) async => Response(goodAnnotation(contentHash: '1' * 40), 200),
      );

      var job = workflowJobTemplate(headSha: 'a' * 40).toWorkflowJob();
      await cahs.processWorkflowJob(job);

      job = workflowJobTemplate(headSha: 'b' * 40).toWorkflowJob();
      final result = await cahs.processWorkflowJob(job);
      expect(result, (
        contentHash: '1111111111111111111111111111111111111111',
        status: MergeQueueHashStatus.wait,
      ));

      expect(
        firestoreService,
        existsInStorage(ContentAwareHashBuilds.metadata, [
          isContentAwareHashBuilds
              .hasCommitSha('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
              .hasContentHash('1' * 40)
              .hasStatus(BuildStatus.inProgress)
              .hasWaitingShas(['b' * 40]),
        ]),
      );
    });

    test('reads the tracking document in the transaction it commits', () async {
      when(github.request('GET', any)).thenAnswer(
        (_) async => Response(goodAnnotation(contentHash: '1' * 40), 200),
      );

      // FakeFirestoreService ignores the transaction a document is read in, so
      // inspect the requests sent to the Firestore API instead.
      const transaction = 'transaction-1';
      final requests = <String, Map<String, Object?>>{};
      final client = MockClient((request) async {
        final method = request.url.path.split(':').last;
        requests[method] = json.decode(request.body) as Map<String, Object?>;
        final body = switch (method) {
          'beginTransaction' => {'transaction': transaction},
          'batchGet' => [
            {
              'found': ContentAwareHashBuilds(
                createdOn: DateTime.now(),
                contentHash: '1' * 40,
                commitSha: 'a' * 40,
                buildStatus: BuildStatus.inProgress,
                waitingShas: [],
              ),
            },
          ],
          _ => const <String, Object?>{},
        };
        return Response(
          json.encode(body),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      cahs = ContentAwareHashService(
        config: config,
        firestore: FirestoreService.forTesting(FirestoreApi(client)),
      );

      final job = workflowJobTemplate(headSha: 'b' * 40).toWorkflowJob();
      final result = await cahs.processWorkflowJob(job);
      expect(result, (
        contentHash: '1' * 40,
        status: MergeQueueHashStatus.wait,
      ));
      expect(requests['batchGet'], containsPair('transaction', transaction));
      expect(requests['commit'], containsPair('transaction', transaction));
    });

    test(
      'resumes build without self-waiting on redelivery for same commitSha',
      () async {
        when(github.request('GET', any)).thenAnswer(
          (_) async => Response(goodAnnotation(contentHash: '1' * 40), 200),
        );

        final job = workflowJobTemplate(headSha: 'a' * 40).toWorkflowJob();
        expect(await cahs.processWorkflowJob(job), (
          contentHash: '1' * 40,
          status: MergeQueueHashStatus.build,
        ));

        final redeliveryResult = await cahs.processWorkflowJob(job);
        expect(redeliveryResult, (
          contentHash: '1' * 40,
          status: MergeQueueHashStatus.build,
        ));
        expect(firestoreService.rollbacks, hasLength(1));
        expect(
          firestoreService,
          existsInStorage(ContentAwareHashBuilds.metadata, [
            isContentAwareHashBuilds
                .hasCommitSha('a' * 40)
                .hasContentHash('1' * 40)
                .hasStatus(BuildStatus.inProgress)
                .hasWaitingShas([]),
          ]),
        );
      },
    );

    test('replaces failed attempts with new ones', () async {
      when(github.request('GET', any)).thenAnswer(
        (_) async => Response(goodAnnotation(contentHash: '1' * 40), 200),
      );

      firestoreService.putDocument(
        ContentAwareHashBuilds(
          createdOn: DateTime.now(),
          contentHash: '1' * 40,
          commitSha: 'a' * 40,
          buildStatus: BuildStatus.failure,
          waitingShas: ['b' * 40],
        ),
      );

      /// A new job is created
      final job = workflowJobTemplate(headSha: 'c' * 40).toWorkflowJob();
      final result = await cahs.processWorkflowJob(job);
      expect(result, (
        contentHash: '1111111111111111111111111111111111111111',
        status: MergeQueueHashStatus.build,
      ));

      expect(
        firestoreService,
        existsInStorage(ContentAwareHashBuilds.metadata, [
          isContentAwareHashBuilds
              .hasCommitSha('c' * 40)
              .hasContentHash('1' * 40)
              .hasStatus(BuildStatus.inProgress)
              .hasWaitingShas(['b' * 40])
              .hasFailedCommitShas(['a' * 40]),
        ]),
      );
    });

    test('handles rollbacks', () async {
      firestoreService.failOnTransactionCommit(clearAfter: true);
      when(github.request('GET', any)).thenAnswer((_) async {
        return Response(goodAnnotation(contentHash: '1' * 40), 200);
      });

      var job = workflowJobTemplate(headSha: 'a' * 40).toWorkflowJob();
      await cahs.processWorkflowJob(job);

      job = workflowJobTemplate(headSha: 'b' * 40).toWorkflowJob();
      final result = await cahs.processWorkflowJob(job);
      expect(result, (
        contentHash: '1111111111111111111111111111111111111111',
        status: MergeQueueHashStatus.wait,
      ));

      expect(
        firestoreService,
        existsInStorage(ContentAwareHashBuilds.metadata, [
          isContentAwareHashBuilds
              .hasCommitSha('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
              .hasContentHash('1' * 40)
              .hasStatus(BuildStatus.inProgress)
              .hasWaitingShas(['b' * 40]),
        ]),
      );
    });

    test('handles abject failures', () async {
      firestoreService.failOnTransactionCommit(clearAfter: false);
      when(github.request('GET', any)).thenAnswer((_) async {
        return Response(goodAnnotation(contentHash: '1' * 40), 200);
      });

      var job = workflowJobTemplate(headSha: 'a' * 40).toWorkflowJob();
      await cahs.processWorkflowJob(
        job,
        retry: const RetryOptions(maxAttempts: 1, delayFactor: Duration.zero),
      );

      job = workflowJobTemplate(headSha: 'b' * 40).toWorkflowJob();
      final result = await cahs.processWorkflowJob(
        job,
        retry: const RetryOptions(maxAttempts: 5, maxDelay: Duration.zero),
      );
      expect(result, (contentHash: '', status: MergeQueueHashStatus.error));
    });

    void expectWarning(String substring, {Matcher? error}) {
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              message: contains(substring),
              severity: equals(Severity.warning),
              error: error,
            ),
          ),
        ),
      );
    }

    test('retries in-process and recovers without warning', () async {
      var calls = 0;
      when(github.request('GET', any)).thenAnswer((_) async {
        calls++;
        if (calls == 1) return Response('[]', 200);
        if (calls == 2) return Response('Service Unavailable', 503);
        return Response(goodAnnotation(contentHash: '1' * 40), 200);
      });

      final result = await cahs.processWorkflowJob(
        workflowJobTemplate(headSha: 'a' * 40).toWorkflowJob(),
      );

      expect(result, (
        contentHash: '1' * 40,
        status: MergeQueueHashStatus.build,
      ));
      verify(github.request('GET', any)).called(3);
      expect(
        log,
        bufferedLoggerOf(
          isNot(
            contains(
              logThat(
                message: anything,
                severity: anyOf(Severity.warning, Severity.error),
              ),
            ),
          ),
        ),
      );
    });

    test('validates annotationRetry configuration and positive delay', () {
      const defaults = ContentAwareHashService.defaultAnnotationRetry;
      expect(defaults.maxAttempts, 3);
      expect(defaults.delayFactor, const Duration(milliseconds: 500));
      expect(defaults.maxDelay, const Duration(seconds: 2));
      expect(
        () => ContentAwareHashService(
          config: config,
          firestore: firestoreService,
          annotationRetry: const RetryOptions(maxAttempts: 0),
        ),
        throwsA(isA<ArgumentError>()),
      );

      fakeAsync((async) {
        final delayedCahs = ContentAwareHashService(
          config: config,
          firestore: firestoreService,
          annotationRetry: const RetryOptions(
            delayFactor: Duration(milliseconds: 1),
            maxDelay: Duration(milliseconds: 2),
            maxAttempts: 2,
          ),
        );
        var calls = 0;
        when(github.request('GET', any)).thenAnswer(
          (_) async => (++calls == 1)
              ? Response('[]', 200)
              : Response(goodAnnotation(contentHash: '1' * 40), 200),
        );

        ContentAwareHashStatus? result;
        unawaited(
          delayedCahs
              .processWorkflowJob(
                workflowJobTemplate(headSha: 'a' * 40).toWorkflowJob(),
              )
              .then((value) => result = value),
        );

        async.flushMicrotasks();
        expect(calls, 1);
        expect(result, isNull);

        async.elapse(const Duration(milliseconds: 2));
        expect(calls, 2);
        expect(result?.status, MergeQueueHashStatus.build);
        verify(github.request('GET', any)).called(2);
      });
    });

    final unavailableCases =
        <({String name, void Function() stub, String warning, Matcher? error})>[
          (
            name: 'empty annotations',
            stub: () => when(
              github.request('GET', any),
            ).thenAnswer((_) async => Response('[]', 200)),
            warning: 'no valid engine_content_hash found in 0 annotations',
            error: null,
          ),
          (
            name: 'non-200 HTTP response',
            stub: () => when(
              github.request('GET', any),
            ).thenAnswer((_) async => Response('Service Unavailable', 503)),
            warning: 'failed to fetch annotations',
            error: null,
          ),
          (
            name: 'thrown request exception',
            stub: () => when(
              github.request('GET', any),
            ).thenThrow(Exception('Transient network error')),
            warning: 'exception fetching annotations',
            error: null,
          ),
          (
            name: 'non-list JSON response',
            stub: () => when(
              github.request('GET', any),
            ).thenAnswer((_) async => Response('{"message": "bad"}', 200)),
            warning: 'decoded annotation JSON',
            error: isNull,
          ),
          (
            name: 'malformed annotation element fields',
            stub: () => when(github.request('GET', any)).thenAnswer(
              (_) async =>
                  Response('[{"annotation_level": 123, "message": 456}]', 200),
            ),
            warning: 'error decoding annotation json',
            error: null,
          ),
        ];

    for (final c in unavailableCases) {
      test('returns hashUnavailable and warns on ${c.name}', () async {
        c.stub();
        final result = await cahs.processWorkflowJob(
          workflowJobTemplate(headSha: 'a' * 40).toWorkflowJob(),
        );
        expect(result, (
          contentHash: '',
          status: MergeQueueHashStatus.hashUnavailable,
        ));
        verify(github.request('GET', any)).called(3);
        expectWarning(c.warning, error: c.error);
      });
    }
  });

  group('completeArtifacts', () {
    setUp(() {
      firestoreService.putDocument(
        ContentAwareHashBuilds(
          createdOn: DateTime.now(),
          contentHash: '1' * 40,
          commitSha: 'a' * 40,
          buildStatus: BuildStatus.inProgress,
          waitingShas: ['b' * 40, 'c' * 40, 'd' * 40],
        ),
      );
    });

    test('does what it says on the tin', () async {
      final shas = await cahs.completeArtifacts(
        commitSha: 'a' * 40,
        successful: true,
      );
      expect(shas, ['b' * 40, 'c' * 40, 'd' * 40]);
      expect(
        firestoreService,
        existsInStorage(ContentAwareHashBuilds.metadata, [
          isContentAwareHashBuilds
              .hasCommitSha('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
              .hasContentHash('1' * 40)
              .hasStatus(BuildStatus.success),
        ]),
      );
    });

    test('does not complete already completed', () async {
      firestoreService.putDocument(
        ContentAwareHashBuilds(
          createdOn: DateTime.now(),
          contentHash: '1' * 40,
          commitSha: 'a' * 40,
          buildStatus: BuildStatus.success,
          waitingShas: ['b' * 40, 'c' * 40, 'd' * 40],
        ),
      );
      final shas = await cahs.completeArtifacts(
        commitSha: 'a' * 40,
        successful: true,
        maxAttempts: 1,
      );
      expect(shas, isEmpty);
      expect(firestoreService.rollbacks, hasLength(1));
      expect(
        firestoreService,
        existsInStorage(ContentAwareHashBuilds.metadata, [
          isContentAwareHashBuilds
              .hasCommitSha('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
              .hasContentHash('1' * 40)
              .hasStatus(BuildStatus.success),
        ]),
      );
    });

    test('handles abject failures', () async {
      firestoreService.failOnTransactionCommit(clearAfter: false);
      final shas = await cahs.completeArtifacts(
        commitSha: 'a' * 40,
        successful: true,
        maxAttempts: 1,
      );
      expect(shas, isEmpty);
      expect(
        firestoreService,
        existsInStorage(ContentAwareHashBuilds.metadata, [
          isContentAwareHashBuilds
              .hasCommitSha('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
              .hasContentHash('1' * 40)
              .hasStatus(BuildStatus.inProgress),
        ]),
      );
    });

    test('TEMP: ignores unmatched shas (dual-builds)', () async {
      final shas = await cahs.completeArtifacts(
        commitSha: 'b' * 40,
        successful: true,
      );
      expect(shas, isEmpty);
      expect(
        firestoreService,
        existsInStorage(ContentAwareHashBuilds.metadata, [
          isContentAwareHashBuilds
              .hasCommitSha('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
              .hasContentHash('1' * 40)
              .hasStatus(BuildStatus.inProgress),
        ]),
      );

      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              message: equals(
                'CAHS(commitSha: ${'b' * 40}): no matching hash found',
              ),
              severity: atMostInfo,
            ),
          ),
        ),
      );
    });
  });

  group('getHashByCommitSha', () {
    test('returns the hash when the document is found', () async {
      firestoreService.putDocument(
        ContentAwareHashBuilds(
          createdOn: DateTime.now(),
          contentHash: '1' * 40,
          commitSha: 'a' * 40,
          buildStatus: BuildStatus.inProgress,
          waitingShas: [],
        ),
      );
      final hash = await cahs.getHashByCommitSha('a' * 40);
      expect(hash, '1' * 40);
    });

    test('returns null when the document is not found', () async {
      final hash = await cahs.getHashByCommitSha('a' * 40);
      expect(hash, isNull);
    });
  });

  group('getBuildsByHash', () {
    setUp(() {
      firestoreService.putDocument(
        ContentAwareHashBuilds(
          createdOn: DateTime.now(),
          contentHash: '1' * 40,
          commitSha: 'a' * 40,
          buildStatus: BuildStatus.inProgress,
          waitingShas: ['b' * 40, 'c' * 40],
        ),
      );
    });

    test('returns git hashes', () async {
      final hash = await cahs.getBuildsByHash('a' * 40);
      expect(hash, isNotEmpty);
      expect(hash.first.commitSha, 'a' * 40);
      expect(hash.first.contentHash, '1' * 40);
    });

    test('returns content hashes', () async {
      final hash = await cahs.getBuildsByHash('1' * 40);
      expect(hash, isNotEmpty);
      expect(hash.first.commitSha, 'a' * 40);
      expect(hash.first.contentHash, '1' * 40);
    });

    test('returns waiting git hashes', () async {
      final hash = await cahs.getBuildsByHash('c' * 40);
      expect(hash, isNotEmpty);
      expect(hash.first.commitSha, 'a' * 40);
      expect(hash.first.contentHash, '1' * 40);
    });

    test('returns empty for not found', () async {
      final hash = await cahs.getBuildsByHash('d' * 40);
      expect(hash, isEmpty);
    });
  });
}

extension on String {
  WorkflowJobEvent toWorkflowJob() =>
      WorkflowJobEvent.fromJson(json.decode(this) as Map<String, Object?>);
}

String goodAnnotation({
  String contentHash = '65038ef4984b927fd1762ef01d35c5ecc34ff5f7',
}) => json.encode([
  {
    'message':
        '{"not_content_hash": "65038ef4984b927fd1762ef01d35c5ecc34ff5f7"}',
  },
  {
    'annotation_level': 'notice',
    'blob_href':
        'https://github.com/flutter/flutter/blob/ddb811621061c5ad2767ff4ac84b2be70b8e84bf/.github',
    'end_column': null,
    'end_line': 18,
    'message': '{"engine_content_hash": "$contentHash"}',
    'path': '.github',
    'raw_details': '',
    'start_column': null,
    'start_line': 18,
    'title': '',
  },
]);

const nonsesnseAnnotation = r'''[
   {},
   {
      "message" : "random string"
   },
   {
      "message" : "{\"some_other_content_hash\": \"65038ef4984b927fd1762ef01d35c5ecc34ff5f7\"}"
   },
]''';

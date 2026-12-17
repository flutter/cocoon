// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart' show log;
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/task.dart';
import 'package:cocoon_service/src/model/firestore/tree_status_change.dart';
import 'package:cocoon_service/src/service/build_status_service.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart' show Document;
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  final newerCommit = generateFirestoreCommit(
    1,
    sha: 'abc123',
    createTimestamp: DateTime(2025, 1, 1, 1, 1).millisecondsSinceEpoch,
  );
  final olderCommit = generateFirestoreCommit(
    2,
    sha: 'def456',
    createTimestamp: DateTime(2025, 1, 1, 1, 0).millisecondsSinceEpoch,
  );

  late BuildStatusService buildStatusService;
  late FakeFirestoreService firestore;

  final slug = RepositorySlug('flutter', 'flutter');

  setUp(() {
    firestore = FakeFirestoreService();
    buildStatusService = BuildStatusService(
      firestore: firestore,
      config: FakeConfig(),
    );
  });

  group('calculateCumulativeStatus', () {
    test('returns failure if there are no commits', () async {
      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.failure(const []));
    });

    test('returns success if top commit is all green', () async {
      firestore.putDocuments([
        newerCommit,
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
        ),
      ]);
      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.success());
    });

    test(
      'returns success if top commit is all green followed by red commit',
      () async {
        firestore.putDocuments([
          newerCommit,
          olderCommit,
          generateFirestoreTask(
            1,
            status: TaskStatus.succeeded,
            commitSha: newerCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.succeeded,
            commitSha: newerCommit.sha,
          ),
          generateFirestoreTask(
            1,
            status: TaskStatus.succeeded,
            commitSha: olderCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.failed,
            commitSha: olderCommit.sha,
          ),
        ]);
        firestore.putDocument(
          generateFirestoreTask(1, status: TaskStatus.succeeded),
        );
        final status = await buildStatusService.calculateCumulativeStatus(
          slug,
          branch: 'master',
        );
        expect(status, BuildStatus.success());
      },
    );

    test('returns failure if last commit contains any red tasks', () async {
      firestore.putDocuments([
        newerCommit,
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.failed,
          commitSha: newerCommit.sha,
        ),
      ]);
      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.failure(const ['task2']));
    });

    test(
      'returns failure if last commit contains any canceled tasks',
      () async {
        firestore.putDocuments([
          newerCommit,
          olderCommit,
          generateFirestoreTask(
            1,
            status: TaskStatus.succeeded,
            commitSha: newerCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.cancelled,
            commitSha: newerCommit.sha,
          ),
          generateFirestoreTask(
            1,
            status: TaskStatus.succeeded,
            commitSha: olderCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.failed,
            commitSha: olderCommit.sha,
          ),
        ]);

        final status = await buildStatusService.calculateCumulativeStatus(
          slug,
          branch: 'master',
        );
        expect(status, BuildStatus.failure(const ['task2']));
      },
    );

    test(
      'ensure failed task do not have duplicates when last consecutive commits contains red tasks',
      () async {
        firestore.putDocuments([
          newerCommit,
          olderCommit,
          generateFirestoreTask(
            2,
            status: TaskStatus.failed,
            commitSha: olderCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.failed,
            commitSha: newerCommit.sha,
          ),
        ]);

        final status = await buildStatusService.calculateCumulativeStatus(
          slug,
          branch: 'master',
        );
        expect(status, BuildStatus.failure(const ['task2']));
      },
    );

    test('ignores failures on bringup tasks', () async {
      firestore.putDocuments([
        newerCommit,
        olderCommit,
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.failed,
          commitSha: newerCommit.sha,
          bringup: true,
        ),
      ]);

      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.success());
    });

    test(
      'returns success if partial green, and all unfinished tasks were last green',
      () async {
        firestore.putDocuments([
          newerCommit,
          olderCommit,
          generateFirestoreTask(
            1,
            status: TaskStatus.inProgress,
            commitSha: newerCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.succeeded,
            commitSha: newerCommit.sha,
          ),
          generateFirestoreTask(
            1,
            status: TaskStatus.succeeded,
            commitSha: olderCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.succeeded,
            commitSha: olderCommit.sha,
          ),
        ]);

        final status = await buildStatusService.calculateCumulativeStatus(
          slug,
          branch: 'master',
        );
        expect(status, BuildStatus.success());
      },
    );

    test(
      'returns failure if partial green, and any unfinished task was last red',
      () async {
        firestore.putDocuments([
          newerCommit,
          olderCommit,
          generateFirestoreTask(
            1,
            status: TaskStatus.succeeded,
            commitSha: newerCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.inProgress,
            commitSha: newerCommit.sha,
          ),
          generateFirestoreTask(
            1,
            status: TaskStatus.succeeded,
            commitSha: olderCommit.sha,
          ),
          generateFirestoreTask(
            2,
            status: TaskStatus.failed,
            commitSha: olderCommit.sha,
          ),
        ]);

        final status = await buildStatusService.calculateCumulativeStatus(
          slug,
          branch: 'master',
        );
        expect(status, BuildStatus.failure(const ['task2']));
      },
    );

    test('returns passing when green but a task is rerunning', () async {
      firestore.putDocuments([
        newerCommit,
        olderCommit,
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.inProgress,
          attempts: 2,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: olderCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.succeeded,
          commitSha: olderCommit.sha,
        ),
      ]);
      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.success());
    });

    test('returns failure when a task has an infra failure', () async {
      firestore.putDocuments([
        newerCommit,
        olderCommit,
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.infraFailure,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: olderCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.succeeded,
          commitSha: olderCommit.sha,
        ),
      ]);
      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.failure(const ['task2']));
    });

    test('returns success when all green with a successful rerun', () async {
      firestore.putDocuments([
        newerCommit,
        olderCommit,
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
          attempts: 2,
        ),
        generateFirestoreTask(
          1,
          status: TaskStatus.succeeded,
          commitSha: olderCommit.sha,
        ),
        generateFirestoreTask(
          2,
          status: TaskStatus.failed,
          commitSha: olderCommit.sha,
        ),
      ]);
      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.success());
    });

    test('supports a non-default branch', () async {
      firestore.putDocuments([
        generateFirestoreCommit(1, branch: 'flutter-0.42-candidate.0'),
        generateFirestoreTask(1, commitSha: '1', status: TaskStatus.succeeded),
      ]);
      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'flutter-0.42-candidate.0',
      );
      expect(status, BuildStatus.success());
    });

    test('returns failure if manually closed', () async {
      firestore.putDocuments([
        generateFirestoreCommit(1),
        generateFirestoreTask(1, commitSha: '1', status: TaskStatus.succeeded),
      ]);

      await TreeStatusChange.create(
        firestore,
        createdOn: DateTime.now().subtract(const Duration(minutes: 2)),
        status: TreeStatus.failure,
        authoredBy: 'user@google.com',
        repository: slug,
        reason: 'Break it',
      );

      await TreeStatusChange.create(
        firestore,
        createdOn: DateTime.now().subtract(const Duration(minutes: 1)),
        status: TreeStatus.success,
        authoredBy: 'user@google.com',
        repository: slug,
        reason: 'Fix it',
      );

      await TreeStatusChange.create(
        firestore,
        createdOn: DateTime.now(),
        status: TreeStatus.failure,
        authoredBy: 'user@google.com',
        repository: slug,
        reason: 'I said so',
      );

      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.failure(['Manual Closure: I said so']));
    });

    // Regression test for https://github.com/flutter/flutter/issues/171104.
    test('ignores a breakage on another branch', () async {
      firestore.putDocuments([
        generateFirestoreCommit(1, branch: 'master'),
        generateFirestoreTask(1, commitSha: '1', status: TaskStatus.succeeded),
        generateFirestoreCommit(2, branch: 'flutter-0.42-candidate.0'),
        generateFirestoreTask(2, commitSha: '2', status: TaskStatus.failed),
      ]);
      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.success());
    });

    test('returns success if failing task is suppressed', () async {
      buildStatusService = BuildStatusService(
        firestore: firestore,
        config: FakeConfig(
          dynamicConfig: DynamicConfig.fromJson({
            'dynamicTestSuppression': true,
          }),
        ),
      );

      firestore.putDocuments([
        newerCommit,
        generateFirestoreTask(
          1,
          name: 'task1',
          status: TaskStatus.succeeded,
          commitSha: newerCommit.sha,
        ),
        generateFirestoreTask(
          2,
          name: 'task2',
          status: TaskStatus.failed,
          commitSha: newerCommit.sha,
        ),
        generateSuppressedTest(
          name: 'task2',
          repository: slug.fullName,
          isSuppressed: true,
          issueLink: 'link',
          createTimestamp: DateTime.fromMillisecondsSinceEpoch(1234),
        ),
      ]);

      final status = await buildStatusService.calculateCumulativeStatus(
        slug,
        branch: 'master',
      );
      expect(status, BuildStatus.success());
    });
  });

  group('retrieveCommitStatusFirestore', () {
    test('returns each commit with its own tasks, newest first', () async {
      firestore.putDocuments([
        olderCommit,
        generateFirestoreTask(1, commitSha: olderCommit.sha),
        newerCommit,
        generateFirestoreTask(2, commitSha: newerCommit.sha),
        generateFirestoreTask(3, commitSha: newerCommit.sha),
      ]);

      final statuses = await buildStatusService.retrieveCommitStatusFirestore(
        slug: slug,
        limit: 10,
        branch: 'master',
      );

      expect(
        [for (final status in statuses) status.commit.sha],
        [newerCommit.sha, olderCommit.sha],
      );
      expect(
        [
          for (final status in statuses)
            {for (final task in status.tasks) task.taskName},
        ],
        [
          {'task2', 'task3'},
          {'task1'},
        ],
      );
    });

    test('logs how much it read and how long that took', () async {
      firestore.putDocuments([
        olderCommit,
        generateFirestoreTask(1, commitSha: olderCommit.sha),
        newerCommit,
        generateFirestoreTask(2, commitSha: newerCommit.sha),
        generateFirestoreTask(3, commitSha: newerCommit.sha),
      ]);

      await buildStatusService.retrieveCommitStatusFirestore(
        slug: slug,
        limit: 10,
        branch: 'master',
      );

      expect(
        log,
        bufferedLoggerOf(
          containsOnce(
            logThat(
              message: matches(
                RegExp(
                  r'^Read the statuses of flutter/flutter/master: '
                  r'2 commits in \d+ ms, 3 tasks in \d+ ms$',
                ),
              ),
              severity: atMostInfo,
            ),
          ),
        ),
      );
    });

    test('queries the tasks of all of the commits at once', () async {
      final commits = [
        for (var i = 1; i <= 5; i++)
          generateFirestoreCommit(
            i,
            sha: 'sha$i',
            createTimestamp: DateTime(2025, 1, 1, 1, i).millisecondsSinceEpoch,
          ),
      ];
      firestore.putDocuments([
        for (final commit in commits) ...[
          commit,
          generateFirestoreTask(
            1,
            name: 'for ${commit.sha}',
            commitSha: commit.sha,
          ),
        ],
      ]);
      final gated = _GatedTaskQueries(firestore);
      buildStatusService = BuildStatusService(
        firestore: gated,
        config: FakeConfig(),
      );

      final result = buildStatusService.retrieveCommitStatusFirestore(
        slug: slug,
        limit: 10,
        branch: 'master',
      );
      await pumpEventQueue();

      // Nothing has been answered yet, and every commit's tasks have already
      // been asked for: the time this takes is that of the slowest query,
      // not of all of them added up.
      expect(gated.pending, hasLength(commits.length));

      // The answers do not have to come back in the order of the questions.
      for (final answer in gated.pending.reversed.toList()) {
        answer.complete();
        await pumpEventQueue();
      }
      final statuses = await result;
      expect(
        [for (final status in statuses) status.commit.sha],
        ['sha5', 'sha4', 'sha3', 'sha2', 'sha1'],
      );
      expect(
        [
          for (final status in statuses)
            [for (final task in status.tasks) task.taskName],
        ],
        [
          ['for sha5'],
          ['for sha4'],
          ['for sha3'],
          ['for sha2'],
          ['for sha1'],
        ],
      );
    });

    test('fails with the cause when the tasks cannot be read', () async {
      firestore.putDocuments([olderCommit, newerCommit]);
      final gated = _GatedTaskQueries(firestore);
      buildStatusService = BuildStatusService(
        firestore: gated,
        config: FakeConfig(),
      );

      final result = buildStatusService.retrieveCommitStatusFirestore(
        slug: slug,
        limit: 10,
        branch: 'master',
      );
      // The cause has to be in what is thrown: that is all the log and the
      // error response have to go on.
      final failed = expectLater(
        result,
        throwsA(
          predicate<Object>(
            (error) => '$error'.contains('Firestore is down'),
            'names the cause',
          ),
        ),
      );
      await pumpEventQueue();
      final [first, second] = gated.pending.toList();
      first.completeError(StateError('Firestore is down'));
      second.complete();

      await failed;
      expect(gated.pending, isEmpty);
    });
  });
}

/// A [FirestoreService] that answers from [_delegate], but holds back the
/// answer to each query for tasks until the corresponding entry of [pending]
/// is completed. Completing the entry with an error makes that query fail.
final class _GatedTaskQueries
    with FirestoreQueries
    implements FirestoreService {
  _GatedTaskQueries(this._delegate);

  final FakeFirestoreService _delegate;

  /// One entry for each query for tasks that is waiting for its answer.
  final List<Completer<void>> pending = [];

  @override
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    Transaction? transaction,
  }) async {
    if (collectionId == kTaskCollectionId) {
      final gate = Completer<void>();
      pending.add(gate);
      try {
        await gate.future;
      } finally {
        pending.remove(gate);
      }
    }
    return _delegate.query(
      collectionId,
      filterMap,
      limit: limit,
      orderMap: orderMap,
      compositeFilterOp: compositeFilterOp,
      transaction: transaction,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

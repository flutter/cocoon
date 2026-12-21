// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:math';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart' show log;
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/commit.dart';
import 'package:cocoon_service/src/model/firestore/task.dart';
import 'package:cocoon_service/src/model/firestore/tree_status_change.dart';
import 'package:cocoon_service/src/service/build_status_service.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/status_row_cache.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart' show BatchWriteRequest, Document;
import 'package:test/test.dart';

/// The Firestore of each test, and the repository whose tree status is
/// calculated.
late FakeFirestoreService firestore;
final slug = RepositorySlug('flutter', 'flutter');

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

  _statusRowTests();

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

// The state and the helpers of the tests of the tree status with rows.

late DateTime now;
late CacheService cache;
late CountedTaskQueries counted;

/// The service as the server sets it up. With [rows] false it is given
/// no row cache, and reads every task from Firestore. [flag] is the
/// `statusRowCache` flag.
BuildStatusService service({
  required bool rows,
  bool suppression = false,
  bool flag = true,
}) {
  return BuildStatusService(
    firestore: counted,
    config: FakeConfig(
      dynamicConfig: DynamicConfig(
        dynamicTestSuppression: suppression,
        statusRowCache: flag,
      ),
    ),
    statusRows: rows
        ? StatusRowCache(cache: cache, firestore: counted, now: () => now)
        : null,
  );
}

/// A run of the job that keeps the rows up to date.
Future<void> runJob() async {
  final rows = StatusRowCache(cache: cache, firestore: counted, now: () => now);
  expect(await rows.refresh(), isNotNull);
}

/// Lets [count] minutes pass, with the job running once in each.
Future<void> minutes(int count) async {
  for (var i = 0; i < count; i++) {
    now = now.add(const Duration(minutes: 1));
    await runJob();
  }
}

Future<BuildStatus> statusFrom(BuildStatusService service) {
  return service.calculateCumulativeStatus(slug, branch: 'master');
}

/// The tree status as it was calculated before there were rows.
Future<BuildStatus> statusAsBefore({Set<String> suppressed = const {}}) async {
  final commits = await service(rows: false).retrieveCommitStatusFirestore(
    limit: BuildStatusService.numberOfCommitsToReferenceForTreeStatus,
    slug: slug,
    branch: 'master',
  );
  if (commits.isEmpty) {
    return BuildStatus.failure();
  }
  final toBePassing = {
    for (final t in commits.first.tasks)
      if (!t.bringup) t.taskName,
  };
  final failingTasks = <String>{};
  for (final commit in commits) {
    for (final collatedTask in commit.collateTasksByTaskName()) {
      if (!toBePassing.contains(collatedTask.task.taskName)) {
        continue;
      }
      if (collatedTask.lastCompletedAttemptWasFailure) {
        if (suppressed.contains(collatedTask.task.taskName)) {
          continue;
        }
        failingTasks.add(collatedTask.task.taskName);
      } else if (collatedTask.task.status == TaskStatus.succeeded) {
        toBePassing.remove(collatedTask.task.taskName);
      }
    }
  }
  return failingTasks.isEmpty
      ? BuildStatus.success()
      : BuildStatus.failure([...failingTasks]);
}

/// Expects [expected] from the service without rows, and with them at
/// each stage: before the job has run, with rows that are made for the
/// request, and with rows that are there.
Future<void> expectStatus(
  BuildStatus expected, {
  bool suppression = false,
}) async {
  expect(
    await statusFrom(service(rows: false, suppression: suppression)),
    expected,
    reason: 'without rows',
  );
  final withRows = service(rows: true, suppression: suppression);
  expect(await statusFrom(withRows), expected, reason: 'before the job');
  await runJob();
  expect(await statusFrom(withRows), expected, reason: 'rows made');
  counted.read.clear();
  expect(await statusFrom(withRows), expected, reason: 'rows there');
  expect(counted.read, isEmpty, reason: 'tasks read with rows there');
}

Commit commit(int i, {String branch = 'master'}) {
  return generateFirestoreCommit(
    i,
    sha: 'sha$i',
    branch: branch,
    // The higher the number, the newer the commit.
    createTimestamp: DateTime(2025, 1, 1, 1, i).millisecondsSinceEpoch,
  );
}

Task task(
  int commit,
  int i,
  TaskStatus status, {
  int attempts = 1,
  bool bringup = false,
}) {
  return generateFirestoreTask(
    i,
    commitSha: 'sha$commit',
    status: status,
    attempts: attempts,
    bringup: bringup,
  );
}

void _statusRowTests() {
  group('calculateCumulativeStatus with status rows', () {
    setUp(() {
      now = DateTime.utc(2026, 12, 17, 12);
      cache = CacheService.inMemory();
      firestore.now = () => now;
      counted = CountedTaskQueries(firestore);
    });

    _statusMatchesTests();
    _statusIsCurrentTests();
  });
}

void _statusMatchesTests() {
  test('fails when there are no commits', () async {
    await expectStatus(BuildStatus.failure(const []));
  });

  test('succeeds when the newest commit has no tasks', () async {
    firestore.putDocuments([
      commit(2),
      commit(1),
      task(1, 1, TaskStatus.failed),
    ]);
    await expectStatus(BuildStatus.success());
  });

  test('succeeds when the newest commit is green', () async {
    firestore.putDocuments([
      commit(2),
      task(2, 1, TaskStatus.succeeded),
      task(2, 2, TaskStatus.succeeded),
      commit(1),
      task(1, 1, TaskStatus.succeeded),
      task(1, 2, TaskStatus.failed),
    ]);
    await expectStatus(BuildStatus.success());
  });

  test('names the tasks that fail, in the order it meets them', () async {
    firestore.putDocuments([
      commit(3),
      task(3, 1, TaskStatus.inProgress),
      task(3, 2, TaskStatus.succeeded),
      task(3, 3, TaskStatus.infraFailure),
      task(3, 4, TaskStatus.waitingForBackfill),
      commit(2),
      task(2, 1, TaskStatus.inProgress),
      task(2, 2, TaskStatus.failed),
      task(2, 4, TaskStatus.cancelled),
      commit(1),
      task(1, 1, TaskStatus.failed),
      task(1, 4, TaskStatus.succeeded),
    ]);
    await expectStatus(BuildStatus.failure(const ['task3', 'task4', 'task1']));
  });

  test('goes by the last attempt that completed', () async {
    firestore.putDocuments([
      commit(1),
      // Failed, and is being run again.
      task(1, 1, TaskStatus.failed),
      task(1, 1, TaskStatus.inProgress, attempts: 2),
      // Failed, and passed when it was run again.
      task(1, 2, TaskStatus.failed),
      task(1, 2, TaskStatus.succeeded, attempts: 2),
      // Passed, and failed when it was run again.
      task(1, 3, TaskStatus.succeeded),
      task(1, 3, TaskStatus.failed, attempts: 2),
    ]);
    await expectStatus(BuildStatus.failure(const ['task1', 'task3']));
  });

  test('ignores the tasks that the newest commit does not have, or has '
      'as bringup only', () async {
    firestore.putDocuments([
      commit(2),
      task(2, 1, TaskStatus.succeeded),
      task(2, 2, TaskStatus.failed, bringup: true),
      // Not all of its attempts are marked as bringup, so it counts.
      task(2, 3, TaskStatus.inProgress),
      task(2, 3, TaskStatus.inProgress, attempts: 2, bringup: true),
      commit(1),
      task(1, 2, TaskStatus.failed),
      task(1, 3, TaskStatus.failed),
      task(1, 4, TaskStatus.failed),
    ]);
    await expectStatus(BuildStatus.failure(const ['task3']));
  });

  test('ignores the commits of other branches', () async {
    firestore.putDocuments([
      commit(2, branch: 'flutter-0.42-candidate.0'),
      task(2, 1, TaskStatus.failed),
      commit(1),
      task(1, 1, TaskStatus.succeeded),
    ]);
    await expectStatus(BuildStatus.success());
  });

  test('fails when the tree is closed by hand', () async {
    firestore.putDocuments([commit(1), task(1, 1, TaskStatus.succeeded)]);
    await TreeStatusChange.create(
      firestore,
      createdOn: DateTime.now(),
      status: TreeStatus.failure,
      authoredBy: 'user@google.com',
      repository: slug,
      reason: 'I said so',
    );
    await expectStatus(BuildStatus.failure(['Manual Closure: I said so']));
  });

  test('ignores a failing task that is suppressed', () async {
    firestore.putDocuments([
      commit(1),
      task(1, 1, TaskStatus.failed),
      task(1, 2, TaskStatus.failed),
      generateSuppressedTest(
        name: 'task2',
        repository: slug.fullName,
        isSuppressed: true,
        issueLink: 'link',
        createTimestamp: DateTime.fromMillisecondsSinceEpoch(1234),
      ),
    ]);
    await expectStatus(BuildStatus.failure(const ['task1']), suppression: true);
    await expectStatus(BuildStatus.failure(const ['task1', 'task2']));
  });

  test('is what it was before there were rows, whatever the tasks', () async {
    const statuses = TaskStatus.values;
    for (var seed = 0; seed < 150; seed++) {
      final random = Random(seed);
      firestore.reset();
      firestore.now = () => now;
      cache = CacheService.inMemory();
      // More commits than the tree status looks at.
      for (var c = 1; c <= 23; c++) {
        firestore.putDocument(commit(c));
        for (var t = 1; t <= 6; t++) {
          if (random.nextInt(4) == 0) {
            continue;
          }
          final attempts = 1 + random.nextInt(3);
          for (var attempt = 1; attempt <= attempts; attempt++) {
            firestore.putDocument(
              task(
                c,
                t,
                // Mostly passing, as the tree is.
                random.nextBool()
                    ? TaskStatus.succeeded
                    : statuses[random.nextInt(statuses.length)],
                attempts: attempt,
                bringup: random.nextInt(8) == 0,
              ),
            );
          }
        }
      }

      final expected = await statusAsBefore();
      final reason = 'seed $seed';
      expect(await statusFrom(service(rows: false)), expected, reason: reason);
      final withRows = service(rows: true);
      expect(await statusFrom(withRows), expected, reason: reason);
      await runJob();
      expect(await statusFrom(withRows), expected, reason: reason);
      expect(await statusFrom(withRows), expected, reason: reason);
    }
  });
}

void _statusIsCurrentTests() {
  test('reads the tasks of the commits it looks at once, and then has '
      'their rows', () async {
    firestore.putDocuments([
      for (var c = 1; c <= 25; c++) ...[
        commit(c),
        task(c, 1, TaskStatus.succeeded),
      ],
    ]);
    await runJob();

    await statusFrom(service(rows: true));
    expect(
      counted.read,
      unorderedEquals([for (var c = 6; c <= 25; c++) 'sha$c']),
    );

    await statusFrom(service(rows: true));
    expect(counted.read, hasLength(20));

    // Without rows it reads them every time.
    await statusFrom(service(rows: false));
    expect(counted.read, hasLength(40));
  });

  test('has a write to a task once the job has run', () async {
    firestore.putDocuments([commit(1), task(1, 1, TaskStatus.succeeded)]);
    await runJob();
    expect(await statusFrom(service(rows: true)), BuildStatus.success());

    now = now.add(const Duration(seconds: 1));
    await firestore.batchWriteDocuments(
      BatchWriteRequest(
        writes: documentsToWrites([task(1, 1, TaskStatus.failed)]),
      ),
      kDatabase,
    );
    expect(await statusFrom(service(rows: true)), BuildStatus.success());

    await minutes(1);
    expect(
      await statusFrom(service(rows: true)),
      BuildStatus.failure(const ['task1']),
    );
  });

  test('has a commit as soon as it is there', () async {
    firestore.putDocuments([commit(1), task(1, 1, TaskStatus.succeeded)]);
    await runJob();
    expect(await statusFrom(service(rows: true)), BuildStatus.success());

    firestore.putDocuments([commit(2), task(2, 1, TaskStatus.failed)]);

    expect(
      await statusFrom(service(rows: true)),
      BuildStatus.failure(const ['task1']),
    );
  });

  test('checks every row against Firestore every 15 minutes', () async {
    firestore.putDocuments([commit(1), task(1, 1, TaskStatus.succeeded)]);
    await runJob();
    expect(await statusFrom(service(rows: true)), BuildStatus.success());

    // Behind the back of the server: nothing but the task itself tells of
    // this write.
    firestore.putDocument(task(1, 1, TaskStatus.failed));

    // Not in the first two thirds of that time.
    await minutes(StatusRowCache.recheckAfter.inMinutes * 2 ~/ 3);
    expect(await statusFrom(service(rows: true)), BuildStatus.success());
    await minutes(StatusRowCache.recheckAfter.inMinutes ~/ 3 + 1);
    expect(
      await statusFrom(service(rows: true)),
      BuildStatus.failure(const ['task1']),
    );
  });

  test('reads Firestore while the statusRowCache flag is off, and uses '
      'the rows again when it is back on', () async {
    firestore.putDocuments([commit(1), task(1, 1, TaskStatus.succeeded)]);
    await runJob();
    await statusFrom(service(rows: true));
    // A change that the job cannot see: the row does not have it.
    firestore.putDocument(task(1, 1, TaskStatus.failed));
    expect(await statusFrom(service(rows: true)), BuildStatus.success());

    expect(
      await statusFrom(service(rows: true, flag: false)),
      BuildStatus.failure(const ['task1']),
    );
    // The row is not changed by that.
    expect(await statusFrom(service(rows: true)), BuildStatus.success());
  });

  test('does not use or change the rows when it is given no row '
      'cache', () async {
    firestore.putDocuments([commit(1), task(1, 1, TaskStatus.succeeded)]);
    await runJob();
    await statusFrom(service(rows: true));
    firestore.putDocument(task(1, 1, TaskStatus.failed));

    expect(
      await statusFrom(service(rows: false)),
      BuildStatus.failure(const ['task1']),
    );
    // And the row is as it was.
    expect(await statusFrom(service(rows: true)), BuildStatus.success());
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

/// A [FirestoreService] that answers from [_delegate], and keeps the commits
/// whose tasks it was asked for.
final class CountedTaskQueries
    with FirestoreQueries
    implements FirestoreService {
  CountedTaskQueries(this._delegate);

  final FakeFirestoreService _delegate;

  /// The commits whose tasks were read, in that order.
  final List<String> read = [];

  @override
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    Transaction? transaction,
  }) {
    if (filterMap['${Task.fieldCommitSha} ='] case final String commit
        when collectionId == kTaskCollectionId) {
      read.add(commit);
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

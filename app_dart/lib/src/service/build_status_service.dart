// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_common/core_extensions.dart';
import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart';
import 'package:meta/meta.dart';

import '../../cocoon_service.dart';
import '../model/firestore/github_build_status.dart';
import 'build_status_provider/commit_tasks_status.dart';
import 'status_row_cache.dart';

/// Class that calculates the current build status.
interface class BuildStatusService {
  const BuildStatusService({
    required FirestoreService firestore,
    required Config config,
    StatusRowCache? statusRows,
  }) : _firestore = firestore,
       _config = config,
       _statusRows = statusRows;

  final FirestoreService _firestore;
  final Config _config;

  /// If set, and unless the `statusRowCache` flag is turned off,
  /// [calculateCumulativeStatus] reads the tasks of each commit from this
  /// cache instead of from Firestore.
  final StatusRowCache? _statusRows;

  @visibleForTesting
  static const int numberOfCommitsToReferenceForTreeStatus = 20;

  /// Calculates and returns the "overall" status of the Flutter build.
  ///
  /// This calculation operates by looking for the most recent success or
  /// failure for every (non-flaky) task in the manifest.
  ///
  /// Take the example build dashboard below:
  /// ```txt
  ///    A   B  C   D
  /// 🧑‍💼 🟩  ⬜  🟨
  /// 🧑‍💼 🟩  🟨  🟩  🟥
  /// 🧑‍💼 🟩  🟥  🟩  🟩
  /// ```
  ///
  /// This build will fail because of Task `B` only:
  ///
  /// - Task `D` is not included in tip of tree (removed or marked `bringup`);
  /// - Task `B` fails because its last known _completed_ status was failing
  Future<BuildStatus> calculateCumulativeStatus(
    RepositorySlug slug, {
    required String branch,
  }) async {
    final commits = await _outcomesOfRecentCommits(slug, branch: branch);
    if (commits.isEmpty) {
      log.info('Tree status of failure for $slug: no commits found');
      return BuildStatus.failure();
    }

    // First, create a list of every ToT task we want to see non-failing.
    final toBePassing = {
      for (final task in commits.first)
        if (task.counts) task.name,
    };

    final failingTasks = <String>{};
    final latestManualChange = await TreeStatusChange.getLatest(
      _firestore,
      repository: slug,
    );
    log.debug('Latest manual closure on $slug: $latestManualChange');
    if (latestManualChange?.status == TreeStatus.failure) {
      failingTasks.add(
        'Manual Closure: ${latestManualChange?.reason ?? 'Unspecified'}',
      );
    }

    final suppressedTasks = await _getSuppressedTasks(slug);
    if (suppressedTasks.isNotEmpty) {
      log.info('Suppressed tasks for $slug: $suppressedTasks');
    }

    // Then, iterate through commit by commit.
    // If we see a task fail, mark as failing.
    // If we see a task pass, mark as passing and no longer look for it.
    for (final commit in commits) {
      for (final task in commit) {
        if (!toBePassing.contains(task.name)) {
          continue;
        }
        if (task.lastCompletedAttemptWasFailure) {
          if (suppressedTasks.contains(task.name)) {
            continue;
          }
          failingTasks.add(task.name);
        } else if (task.succeeded) {
          toBePassing.remove(task.name);
        }
      }
    }

    if (failingTasks.isEmpty) {
      return BuildStatus.success();
    } else {
      return BuildStatus.failure([...failingTasks]);
    }
  }

  /// Returns the per-task summaries that the tree status is calculated
  /// from, one list per commit, newest commit first.
  ///
  /// With a status row cache they come from the cached rows, so
  /// the tasks of a commit that has not changed are not read from
  /// Firestore again on every call.
  Future<List<List<TaskOutcome>>> _outcomesOfRecentCommits(
    RepositorySlug slug, {
    required String branch,
  }) async {
    if (_statusRows case final rows? when _config.flags.statusRowCache) {
      final commits = await _firestore.queryRecentCommits(
        limit: numberOfCommitsToReferenceForTreeStatus,
        slug: slug,
        branch: branch,
      );
      return rows.outcomesOf(
        [for (final commit in commits) commit.sha],
        // The tree status gates merges, so never use a row older than this.
        maxAge: StatusRowCache.recheckAfter,
      );
    }
    final commits = await retrieveCommitStatusFirestore(
      limit: numberOfCommitsToReferenceForTreeStatus,
      slug: slug,
      branch: branch,
    );
    return [for (final commit in commits) TaskOutcome.listOf(commit.tasks)];
  }

  Future<Set<String>> _getSuppressedTasks(RepositorySlug slug) async {
    if (!_config.flags.dynamicTestSuppression) {
      return const <String>{};
    }

    final docs = await SuppressedTest.getSuppressedTests(
      _firestore,
      slug.fullName,
    );
    return {for (final doc in docs) doc.testName};
  }

  /// Retrieves the comprehensive status of every task that runs per commit.
  ///
  /// The returned list will be ordered by most recent commit first, then
  /// the next newest, and so on.
  Future<List<CommitTasksStatus>> retrieveCommitStatusFirestore({
    required RepositorySlug slug,
    required int limit,
    required String branch,
    TimeRange? created,
  }) async {
    final timer = Stopwatch()..start();
    final commits = await _firestore.queryRecentCommits(
      limit: limit,
      created: created,
      branch: branch,
      slug: slug,
    );
    final commitsTime = timer.elapsed;
    // The tasks of each commit are a separate query. They are independent of
    // each other, so issue them together instead of waiting for one commit's
    // tasks before asking for the next commit's: a page of the dashboard is
    // 30 commits, which would be 30 round trips one after the other.
    final tasks = await [
      for (final commit in commits)
        // It's not obvious, but this is ordered by task creation time, descending.
        _firestore.queryAllTasksForCommit(commitSha: commit.sha),
    ].wait;
    // This is most of the time of a request for the build status or for a
    // page of the dashboard that is not answered from the cache. With it in
    // the log, next to the time of the whole request, it can be told how much
    // of a slow request went into reading from Firestore.
    log.debug(
      'Read the statuses of $slug/$branch: '
      '${commits.length} commits in ${commitsTime.inMilliseconds} ms, '
      '${tasks.fold(0, (count, of) => count + of.length)} tasks in '
      '${(timer.elapsed - commitsTime).inMilliseconds} ms',
    );
    return [
      for (final (index, commit) in commits.indexed)
        CommitTasksStatus(commit, tasks[index]),
    ];
  }
}

@immutable
final class BuildStatus {
  const BuildStatus._(this.value, [this.failedTasks = const <String>[]])
    : assert(
        value == GithubBuildStatus.statusSuccess ||
            value == GithubBuildStatus.statusFailure,
      );
  factory BuildStatus.success() =>
      const BuildStatus._(GithubBuildStatus.statusSuccess);
  factory BuildStatus.failure([List<String> failedTasks = const <String>[]]) =>
      BuildStatus._(GithubBuildStatus.statusFailure, failedTasks);

  final String value;
  final List<String> failedTasks;

  bool get succeeded {
    return value == GithubBuildStatus.statusSuccess;
  }

  String get githubStatus => value;

  @override
  int get hashCode {
    var hash = 17;
    hash = hash * 31 + value.hashCode;
    hash = hash * 31 + failedTasks.hashCode;
    return hash;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is BuildStatus) {
      if (value != other.value) {
        return false;
      }
      if (other.failedTasks.length != failedTasks.length) {
        return false;
      }
      for (var i = 0; i < failedTasks.length; ++i) {
        if (failedTasks[i] != other.failedTasks[i]) {
          return false;
        }
      }
      return true;
    }
    return false;
  }

  @override
  String toString() => '$value $failedTasks';
}

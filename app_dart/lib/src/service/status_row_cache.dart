// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cocoon_common/rpc_model.dart' as rpc_model;
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_server/logging.dart';
import 'package:meta/meta.dart';

import '../model/firestore/task.dart';
import 'build_status_provider/commit_tasks_status.dart';
import 'cache_service.dart';
import 'config.dart';
import 'firestore.dart';

/// Keeps the row of each commit: what the build dashboard shows of its
/// tasks, and what the tree status needs to know of them.
///
/// Making a page of the dashboard, or the tree status, from Firestore means
/// reading every task of 30 or 20 commits, about 500 documents each, nearly
/// all of them of commits whose tasks have not changed since the last time.
/// With the rows kept here, in the cache, it means reading the rows.
///
/// ## How the rows are kept up to date
///
/// A job, [refresh], runs once a minute. It asks Firestore which tasks were
/// written since its last run, and makes the rows of their commits again.
/// Firestore can be asked that because it records the time of every write to
/// a task that the server makes ([Task.fieldUpdateTimestamp]), as part of
/// the write.
///
/// So a row is up to a minute or so behind Firestore. The responses made
/// from rows were already kept for that long.
///
/// A row that is not there is made by whoever asks for it.
///
/// ## Why the job has the last word
///
/// Whoever makes a row keeps it only within [keptWithin] of reading its
/// tasks. And the job looks at every write again in each run that starts
/// less than [overlap] after the write, so its last look at a write starts
/// at least that long after it. [overlap] is the longer of the two: by then,
/// every row that was made from tasks as they were before the write has been
/// kept or given up, and the row that the job makes replaces it.
///
/// ## When rows are used
///
/// Only while the job is seen to run: when it last ran more than [silence]
/// ago, rows are not used, and tasks are read from Firestore as they are
/// without rows. When it runs again after that, it begins again, and the
/// rows from before are not used any more.
///
/// ## What the job does not see
///
/// A write that does not go through this server: one made by hand, by a
/// script, or by an instance of a version that does not record the time. A
/// row stays as it is after such a write until its commit is written to
/// again, or until the row is made again for another reason: after [kept],
/// or, for a commit that the tree status or the first page of the dashboard
/// asks for, once it is older than [checkedEvery].
final class StatusRowCache {
  StatusRowCache({
    required CacheService cache,
    required FirestoreService firestore,
    required Config config,
    @visibleForTesting DateTime Function() now = DateTime.now,
  }) : _cache = cache,
       _firestore = firestore,
       _config = config,
       _now = now;

  final CacheService _cache;
  final FirestoreService _firestore;
  final Config _config;
  final DateTime Function() _now;

  /// What a row holds. To be raised whenever that changes, so that no
  /// server takes a row that another one made differently.
  ///
  /// The rows outlive the versions of the server that made them: they are
  /// not made again when a new version is deployed.
  @visibleForTesting
  static const int format = 1;

  /// How long a row is kept.
  static const Duration kept = Duration(days: 30);

  /// How old a row may be when it is one of the newest commits that is
  /// asked for: by the tree status, or by the first page of the dashboard.
  /// An older one is made again, and so is one in the last third of this, from
  /// a moment that differs from row to row.
  ///
  /// This is what mends a row after a write that the job did not see, where
  /// it matters most. It is also all the work that rows leave for a commit
  /// that nobody writes to: its tasks are read once in about this time.
  static const Duration checkedEvery = Duration(minutes: 15);

  /// How far back before its previous run the job looks again.
  ///
  /// Longer than [keptWithin] by more than any of these can be: the time
  /// between Firestore setting the time of a write and a query seeing it,
  /// and the difference between the clock of an instance and Firestore's.
  /// Making the row of a commit twice does no harm.
  @visibleForTesting
  static const Duration overlap = Duration(seconds: 30);

  /// How long after reading the tasks of a commit the row that was made of
  /// them may still be kept.
  @visibleForTesting
  static const Duration keptWithin = Duration(seconds: 20);

  /// How long ago the job may have run for rows to be used.
  @visibleForTesting
  static const Duration silence = Duration(minutes: 5);

  /// How long one run of the job keeps others from starting. Two runs at
  /// once would do no harm, only the same work twice.
  static const Duration _runLock = Duration(minutes: 2);

  /// The subcache that everything here is in.
  @visibleForTesting
  static const String subcacheName = 'status_rows';

  static const String _positionKey = '$format/position';
  static String _rowKey(String epoch, String commit) =>
      '$format/row/$epoch/$commit';

  /// Whether rows are to be used, and kept up to date, at all.
  bool get enabled => _config.flags.statusRowCache;

  /// Returns, for each of [commits] in their order, the JSON of its tasks as
  /// `/api/public/get-status` sends them.
  ///
  /// With [noOlderThan], a row older than that is made again. With [remake],
  /// every row is: for when somebody asks for what Firestore has now.
  Future<List<Uint8List>> tasksJsonOf(
    List<String> commits, {
    Duration? noOlderThan,
    bool remake = false,
  }) {
    return _rowsOf(
      commits,
      (row) => row.tasksJson,
      noOlderThan: noOlderThan,
      remake: remake,
    );
  }

  /// Returns, for each of [commits] in their order, what the tree status
  /// needs to know of its tasks.
  ///
  /// With [noOlderThan], a row older than that is made again.
  Future<List<List<TaskOutcome>>> outcomesOf(
    List<String> commits, {
    Duration? noOlderThan,
  }) {
    return _rowsOf(commits, (row) => row.outcomes, noOlderThan: noOlderThan);
  }

  /// Returns [take] of the row of each of [commits], in their order.
  ///
  /// A row that is in the cache is taken from there. Any other is made from
  /// the tasks that Firestore has, and kept.
  Future<List<T>> _rowsOf<T>(
    List<String> commits,
    T Function(StatusRow row) take, {
    Duration? noOlderThan,
    bool remake = false,
  }) async {
    final position = await _position();
    final now = _now();
    if (position == null || now.difference(position.since) > silence) {
      // The job is not seen to run, so nothing says that the rows are up to
      // date. As without rows: read the tasks, and keep nothing.
      return [for (final commit in commits) _make(commit).then(take)].wait;
    }

    final keys = [
      for (final commit in commits) _rowKey(position.epoch, commit),
    ];
    var found = List<Uint8List?>.filled(commits.length, null);
    try {
      // One round trip for all of them.
      found = await _cache.getAll(subcacheName, keys);
    } catch (e) {
      // Rows are there to save work. A request is not to fail for want of
      // them.
      log.warn('Could not look for ${commits.length} status rows', e);
    }

    var used = 0;
    Future<T> rowOf(int index) async {
      final entry = found[index];
      if (entry != null && !remake) {
        try {
          final row = StatusRow.fromEntry(entry);
          if (noOlderThan == null ||
              now.difference(row.builtAt) <=
                  _ageAllowed(noOlderThan, commits[index], row)) {
            final taken = take(row);
            used++;
            return taken;
          }
        } on FormatException catch (e) {
          log.warn('A status row that cannot be read is in the cache', e);
        }
      }

      final row = await _make(commits[index]);
      // Where there was none, the job may have made this row meanwhile, from
      // tasks that it read later than these: then its row stays.
      await _keep(keys[index], row, replace: entry != null);
      return take(row);
    }

    final rows = await [
      for (var index = 0; index < commits.length; index++) rowOf(index),
    ].wait;
    log.debug(
      'Status rows of ${commits.length} commits: $used from the cache, '
      '${commits.length - used} read',
    );
    return rows;
  }

  /// How old the [row] of [commit] may be for a request that takes no row
  /// older than [noOlderThan]: that, or up to a third less.
  ///
  /// How much less differs from row to row. Rows that were made together, as
  /// those of a page are when it is first asked for, would otherwise all be
  /// too old together, and one request would read the tasks of them all.
  static Duration _ageAllowed(
    Duration noOlderThan,
    String commit,
    StatusRow row,
  ) {
    final spread = noOlderThan.inMilliseconds ~/ 3;
    if (spread == 0) {
      return noOlderThan;
    }
    // A hash of the time and the commit (Jenkins's one-at-a-time), so that
    // what one row gets says nothing about what another one gets.
    var hash = row.builtAt.millisecondsSinceEpoch & 0x1fffffff;
    for (final unit in commit.codeUnits) {
      hash = 0x1fffffff & (hash + unit);
      hash = 0x1fffffff & (hash + ((0x0007ffff & hash) << 10));
      hash ^= hash >> 6;
    }
    hash = 0x1fffffff & (hash + ((0x03ffffff & hash) << 3));
    hash ^= hash >> 11;
    hash = 0x1fffffff & (hash + ((0x00003fff & hash) << 15));
    return noOlderThan - Duration(milliseconds: hash % spread);
  }

  /// Makes the row of [commit] from the tasks that Firestore has.
  Future<StatusRow> _make(String commit) async {
    final builtAt = _now();
    return StatusRow.of(
      await _firestore.queryAllTasksForCommit(commitSha: commit),
      builtAt: builtAt,
    );
  }

  /// Keeps [row] under [key], and returns whether it did. With [replace] it
  /// takes the place of a row that is there, and without, it does not.
  ///
  /// Only within [keptWithin] of when the tasks of [row] were read: see the
  /// documentation of this class for why.
  Future<bool> _keep(String key, StatusRow row, {required bool replace}) async {
    try {
      final entry = row.toEntry(_cache);
      if (_now().difference(row.builtAt) > keptWithin) {
        log.warn('A status row was not made in time to be kept');
        return false;
      }
      if (replace) {
        return await _cache.set(subcacheName, key, entry, ttl: kept) != null;
      }
      await _cache.setIfNotExists(subcacheName, key, entry, ttl: kept);
      return true;
    } catch (e) {
      log.warn('Could not keep a status row', e);
      return false;
    }
  }

  /// Makes again the rows of the commits whose tasks were written since
  /// this last ran.
  ///
  /// To be run about once a minute. Returns what it did, or `null` if it did
  /// nothing: because rows are not [enabled], or because another run is
  /// under way.
  ///
  /// When this fails, nothing is lost: where the job has got to is recorded
  /// last, so the next run looks at the same writes again.
  Future<StatusRowRefresh?> refresh() async {
    if (!enabled) {
      return null;
    }
    StatusRowRefresh? done;
    final ran = await _cache.tryLock(
      '$subcacheName/$format/refresh',
      () async => done = await _refresh(),
      _runLock,
      0,
    );
    if (!ran) {
      log.info('Status rows: another run is under way');
    }
    return done;
  }

  Future<StatusRowRefresh> _refresh() async {
    final timer = Stopwatch()..start();
    final start = _now();
    final previous = await _position();
    // After a silence nobody has used rows, and there may be more writes to
    // catch up on than it is worth: begin again, with no rows.
    final began =
        previous == null || start.difference(previous.since) > silence;
    final epoch = began ? _newEpoch(start) : previous.epoch;
    final since = began ? start : previous.since;

    final written = await _firestore.queryTasksWrittenAfter(
      since.subtract(overlap),
    );
    final commits = {for (final task in written) task.commitSha};
    final made = await [
      for (final commit in commits)
        _make(
          commit,
        ).then((row) => _keep(_rowKey(epoch, commit), row, replace: true)),
    ].wait;

    // Last, and only if all of the above worked.
    if (made.contains(false)) {
      throw StateError('Could not keep every status row that was made again');
    }
    final recorded = await _cache.set(
      subcacheName,
      _positionKey,
      utf8.encode(
        json.encode({'epoch': epoch, 'since': start.millisecondsSinceEpoch}),
      ),
      ttl: kept,
    );
    if (recorded == null) {
      throw StateError('Could not record where the status row job has got to');
    }
    log.info(
      'Status rows: ${written.length} tasks written since '
      '${since.toUtc().toIso8601String()}, ${commits.length} commits made '
      'again in ${timer.elapsedMilliseconds} ms'
      '${began ? ' (began again)' : ''}',
    );
    return (
      began: began,
      tasksWritten: written.length,
      commitsMade: commits.length,
    );
  }

  /// Where the job has got to: the rows it vouches for are those of [epoch],
  /// and it has seen the writes up to [overlap] before [since], which is when
  /// its last run started.
  Future<({String epoch, DateTime since})?> _position() async {
    try {
      final bytes = await _cache.get(subcacheName, _positionKey);
      if (bytes == null) {
        return null;
      }
      return switch (json.decode(utf8.decode(bytes))) {
        {'epoch': final String epoch, 'since': final int since} => (
          epoch: epoch,
          since: DateTime.fromMillisecondsSinceEpoch(since),
        ),
        _ => throw const FormatException('Not where a job has got to'),
      };
    } catch (e) {
      log.warn('Could not read where the status row job has got to', e);
      return null;
    }
  }

  static final _random = Random();

  /// A name for the rows that are made from [start] on, that no rows from
  /// before have.
  static String _newEpoch(DateTime start) {
    return '${start.millisecondsSinceEpoch.toRadixString(36)}-'
        '${_random.nextInt(0x7fffffff).toRadixString(36)}';
  }
}

/// What a run of [StatusRowCache.refresh] did: whether it [began] again
/// with no rows, how many writes to tasks it found, and of how many commits
/// it made the row again.
typedef StatusRowRefresh = ({bool began, int tasksWritten, int commitsMade});

/// The row of a commit: what is kept of its tasks.
final class StatusRow {
  StatusRow._(this.builtAt, this._tasksJson, this._outcomes, this._entry);

  /// Makes the row of a commit from its [tasks], which were read from
  /// Firestore at [builtAt].
  factory StatusRow.of(List<Task> tasks, {required DateTime builtAt}) {
    final collated = CommitTasksStatus.collate(tasks);
    return StatusRow._(
      builtAt,
      _jsonEncoder.convert(tasksOf(collated)) as Uint8List,
      TaskOutcome.listOf(tasks, collated: collated),
      null,
    );
  }

  /// Reads a row as [toEntry] wrote it.
  ///
  /// Throws a [FormatException] if [entry] is not that. Its two parts are
  /// only read when they are asked for, and that can throw one as well.
  factory StatusRow.fromEntry(Uint8List entry) {
    // The time the row was made and the length of the first part, each on a
    // line, and then the two parts.
    final timeEnd = entry.indexOf(_lineFeed);
    final lengthEnd = timeEnd < 0 ? -1 : entry.indexOf(_lineFeed, timeEnd + 1);
    if (lengthEnd < 0) {
      throw const FormatException('Not a status row');
    }
    final builtAt = int.parse(ascii.decode(entry.sublist(0, timeEnd)));
    final length = int.parse(
      ascii.decode(entry.sublist(timeEnd + 1, lengthEnd)),
    );
    if (length < 0 || lengthEnd + 1 + length > entry.length) {
      throw const FormatException('A status row that is cut short');
    }
    return StatusRow._(
      DateTime.fromMillisecondsSinceEpoch(builtAt),
      null,
      null,
      (entry, lengthEnd + 1, lengthEnd + 1 + length),
    );
  }

  /// When the tasks that this was made from were read.
  final DateTime builtAt;

  Uint8List? _tasksJson;
  List<TaskOutcome>? _outcomes;

  /// What this was read from, with where its two parts start: the outcomes,
  /// and after them the JSON of the tasks.
  final (Uint8List, int, int)? _entry;

  /// The JSON of the tasks, as `/api/public/get-status` sends them.
  Uint8List get tasksJson {
    return _tasksJson ??= switch (_entry!) {
      (final entry, _, final start) => CacheService.decompress(
        Uint8List.sublistView(entry, start),
      ),
    };
  }

  /// What the tree status needs to know of each task, in the order of
  /// [tasksJson].
  List<TaskOutcome> get outcomes {
    return _outcomes ??= switch (_entry!) {
      (final entry, final start, final end) => [
        for (final item in _listOf(
          json.decode(
            utf8.decode(
              CacheService.decompress(Uint8List.sublistView(entry, start, end)),
            ),
          ),
        ))
          switch (item) {
            [final String name, final int flags] => TaskOutcome(
              name,
              counts: flags & _counts != 0,
              lastCompletedAttemptWasFailure: flags & _failedLast != 0,
              succeeded: flags & _succeeded != 0,
            ),
            _ => throw const FormatException('Not the outcome of a task'),
          },
      ],
    };
  }

  static List<Object?> _listOf(Object? decoded) {
    return switch (decoded) {
      final List<Object?> list => list,
      _ => throw const FormatException('Not the outcomes of tasks'),
    };
  }

  /// Returns this row as it is kept in [cache].
  Uint8List toEntry(CacheService cache) {
    final outcomes = cache.compress(
      utf8.encode(
        json.encode([
          for (final outcome in this.outcomes)
            [
              outcome.name,
              (outcome.counts ? _counts : 0) |
                  (outcome.lastCompletedAttemptWasFailure ? _failedLast : 0) |
                  (outcome.succeeded ? _succeeded : 0),
            ],
        ]),
      ),
    );
    final entry = BytesBuilder(copy: false)
      ..add(ascii.encode('${builtAt.millisecondsSinceEpoch}\n'))
      ..add(ascii.encode('${outcomes.length}\n'))
      ..add(outcomes)
      ..add(cache.compress(tasksJson));
    return entry.takeBytes();
  }

  /// The tasks of a commit as `/api/public/get-status` sends them.
  ///
  /// What a row holds is the JSON of this: when this changes, so does
  /// [StatusRowCache.format].
  static List<rpc_model.Task> tasksOf(List<FullTask> collated) {
    return [
      for (final fullTask in collated)
        rpc_model.Task(
          attempts: fullTask.task.currentAttempt,
          buildNumberList: fullTask.buildList,
          builderName: fullTask.task.taskName,
          createTimestamp: fullTask.task.createTimestamp,
          startTimestamp: fullTask.task.startTimestamp,
          endTimestamp: fullTask.task.endTimestamp,
          isBringup: fullTask.task.bringup,
          isFlaky:
              fullTask.didAtLeastOneFailureOccur && fullTask.totalSubTasks > 1,
          status: fullTask.task.status,
          lastAttemptFailed: fullTask.lastCompletedAttemptWasFailure,
          currentBuildNumber: fullTask.task.buildNumber,
        ),
    ];
  }

  static final _jsonEncoder = JsonUtf8Encoder();
  static const int _lineFeed = 0x0A;
  static const int _counts = 1;
  static const int _failedLast = 2;
  static const int _succeeded = 4;
}

/// What the tree status needs to know of a task of a commit, all of its
/// attempts taken together.
@immutable
final class TaskOutcome {
  const TaskOutcome(
    this.name, {
    required this.counts,
    required this.lastCompletedAttemptWasFailure,
    required this.succeeded,
  });

  /// What the tree status needs to know of the [tasks] of a commit: one of
  /// these for each name, in the order of [CommitTasksStatus.collate], which
  /// [collated] is the result of if it is given.
  static List<TaskOutcome> listOf(
    List<Task> tasks, {
    List<FullTask>? collated,
  }) {
    // Whether a task counts is asked of every attempt, not of the latest.
    final counted = {
      for (final task in tasks)
        if (!task.bringup) task.taskName,
    };
    return [
      for (final FullTask(:task, :lastCompletedAttemptWasFailure)
          in collated ?? CommitTasksStatus.collate(tasks))
        TaskOutcome(
          task.taskName,
          counts: counted.contains(task.taskName),
          lastCompletedAttemptWasFailure: lastCompletedAttemptWasFailure,
          succeeded: task.status == TaskStatus.succeeded,
        ),
    ];
  }

  /// The name of the task.
  final String name;

  /// Whether the task counts towards the tree status: whether any of its
  /// attempts is not marked as bringup.
  final bool counts;

  /// Whether the last attempt that completed failed.
  final bool lastCompletedAttemptWasFailure;

  /// Whether the latest attempt succeeded.
  final bool succeeded;
}

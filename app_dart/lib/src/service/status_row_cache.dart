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
import 'firestore.dart';

/// Caches one "row" per commit in Redis: the task data of that commit that
/// the build dashboard and the tree status need.
///
/// Without this cache, building a dashboard page or the tree status reads
/// every task of 30 or 20 commits from Firestore (about 500 documents per
/// commit), even though almost none of them changed since the previous read.
/// With it, they read the rows.
///
/// ## How rows stay up to date
///
/// A refresh job ([refresh]) runs once a minute. It asks Firestore which
/// tasks were written since its previous run, and rebuilds the rows of the
/// commits that those tasks belong to. Firestore can answer that because
/// every task write made by this server sets [Task.fieldUpdateTimestamp] to
/// the server time, as part of the write.
///
/// A row therefore lags Firestore by up to about a minute. Responses built
/// from rows were already cached for that long.
///
/// A request that finds no row for a commit builds the row from Firestore
/// and stores it.
///
/// ## Why a stale row cannot survive
///
/// The race to rule out: a request reads a commit's tasks; then a task is
/// written; the job rebuilds the row with the new data; and then the slow
/// request stores the row that it built from the old data.
///
/// Two time limits prevent such a row from staying in the cache:
///
///  * A row is stored only within [storeDeadline] of the time its tasks were
///    read from Firestore.
///  * The job reprocesses each write in every run that starts less than
///    [overlap] after the write.
///
/// [overlap] is longer than [storeDeadline]. So the last job run that
/// processes a write starts after every row built from older data has been
/// stored or discarded, and the row that this run stores, which includes the
/// write, overwrites it.
///
/// ## When rows are not used
///
/// If the job has not completed a run within [jobTimeout], nothing
/// guarantees that the rows are current. Requests then read Firestore
/// directly, as they do without this cache, and store nothing. When the job
/// runs again it starts a new generation of rows; rows of earlier
/// generations are never read again.
///
/// This is also the state right after a version with this cache is first
/// deployed: rows are not used until the job has completed a run. There is
/// no flag that turns the cache off; that takes deploying a version without
/// it. Once such a version has run for longer than [jobTimeout], the rows
/// that exist are never read again.
///
/// ## Limitations
///
/// The job cannot see a write that bypasses this server: one made manually
/// (for example in the Firebase console), by a script, or by an instance
/// running a version that does not set the timestamp. After such a write the
/// row stays stale until the commit is written again, until the row expires
/// ([rowTtl]), or, for the commits that the tree status and the first
/// dashboard page use, until the row is older than [recheckAfter].
///
/// For the same reason, a version of the server that has this cache must be
/// deployed only after every instance that writes tasks runs a version that
/// sets the timestamp.
final class StatusRowCache {
  StatusRowCache({
    required CacheService cache,
    required FirestoreService firestore,
    @visibleForTesting DateTime Function() now = DateTime.now,
  }) : _cache = cache,
       _firestore = firestore,
       _now = now;

  final CacheService _cache;
  final FirestoreService _firestore;
  final DateTime Function() _now;

  /// Version of the row encoding. Increment it whenever the contents of a row
  /// change, so that a server never reads rows written in another format.
  ///
  /// Rows outlive deployments: they are not rebuilt when a new version of the
  /// server is deployed.
  @visibleForTesting
  static const int format = 1;

  /// TTL of a row in the cache.
  static const Duration rowTtl = Duration(days: 30);

  /// Maximum age of a row of one of the newest commits, as used by the tree
  /// status and by the first page of the dashboard. An older row is rebuilt
  /// from Firestore.
  ///
  /// This bounds how long a row can stay stale after a write that the job
  /// could not see, where staleness matters most. It is also the only
  /// Firestore read that remains for a commit that nobody writes to: about
  /// one per this period. The exact threshold varies per row, see
  /// [_maxAgeOf].
  static const Duration recheckAfter = Duration(minutes: 15);

  /// How far before the start of its previous run the job looks for writes.
  ///
  /// It must exceed [storeDeadline] by more than the sum of two things: the
  /// delay between Firestore assigning a write its timestamp and the write
  /// becoming visible to queries, and the clock difference between an
  /// instance and Firestore. Rebuilding a row twice is harmless.
  @visibleForTesting
  static const Duration overlap = Duration(seconds: 30);

  /// A row may be stored only within this long of reading its tasks from
  /// Firestore.
  @visibleForTesting
  static const Duration storeDeadline = Duration(seconds: 20);

  /// If the job has not completed a run for this long, rows are not used.
  @visibleForTesting
  static const Duration jobTimeout = Duration(minutes: 5);

  /// TTL of the lock that stops two runs of the job from overlapping.
  /// Overlapping runs would be harmless, only redundant.
  static const Duration _jobLockTtl = Duration(minutes: 2);

  /// The subcache that holds the rows and the job's checkpoint.
  @visibleForTesting
  static const String subcacheName = 'status_rows';

  static const String _checkpointKey = '$format/checkpoint';
  static String _rowKey(String generation, String commit) =>
      '$format/row/$generation/$commit';

  /// Returns, for each of [commits] in order, the JSON of its tasks exactly
  /// as `/api/public/get-status` returns them.
  ///
  /// With [maxAge], a row older than that is rebuilt from Firestore. With
  /// [rebuild], every row is rebuilt: this is for a request that asks for
  /// what Firestore has right now.
  Future<List<Uint8List>> tasksJsonOf(
    List<String> commits, {
    Duration? maxAge,
    bool rebuild = false,
  }) {
    return _rowsOf(
      commits,
      (row) => row.tasksJson,
      maxAge: maxAge,
      rebuild: rebuild,
    );
  }

  /// Returns, for each of [commits] in order, the per-task summary that the
  /// tree status is calculated from.
  ///
  /// With [maxAge], a row older than that is rebuilt from Firestore.
  Future<List<List<TaskOutcome>>> outcomesOf(
    List<String> commits, {
    Duration? maxAge,
  }) {
    return _rowsOf(commits, (row) => row.outcomes, maxAge: maxAge);
  }

  /// Returns [take] applied to the row of each of [commits], in order.
  ///
  /// A row that is in the cache is read from there. Any other row is built
  /// from the tasks in Firestore and stored.
  Future<List<T>> _rowsOf<T>(
    List<String> commits,
    T Function(StatusRow row) take, {
    Duration? maxAge,
    bool rebuild = false,
  }) async {
    final timer = Stopwatch()..start();
    final checkpoint = await _checkpoint();
    final now = _now();
    if (checkpoint == null || now.difference(checkpoint.since) > jobTimeout) {
      // The job is not running, so nothing guarantees that the rows are
      // current. Behave as without the cache: read the tasks from Firestore
      // and store nothing.
      log.debug(
        'Status rows not used for ${commits.length} commits: the refresh job '
        'has not completed a run in the last ${jobTimeout.inMinutes} minutes',
      );
      return [for (final commit in commits) _buildRow(commit).then(take)].wait;
    }

    final keys = [
      for (final commit in commits) _rowKey(checkpoint.generation, commit),
    ];
    var found = List<Uint8List?>.filled(commits.length, null);
    try {
      // One round trip for all rows.
      found = await _cache.getAll(subcacheName, keys);
    } catch (e) {
      // The cache is an optimization. A request must not fail because the
      // cache does.
      log.warn(
        'Failed to read ${commits.length} status rows from the cache',
        e,
      );
    }
    final lookupTime = timer.elapsed;

    var hits = 0;
    Future<T> rowOf(int index) async {
      final entry = found[index];
      if (entry != null && !rebuild) {
        try {
          final row = StatusRow.fromEntry(entry);
          if (maxAge == null ||
              now.difference(row.builtAt) <=
                  _maxAgeOf(maxAge, commits[index], row)) {
            final taken = take(row);
            hits++;
            return taken;
          }
        } on FormatException catch (e) {
          log.warn('Ignoring an unreadable status row in the cache', e);
        }
      }

      final row = await _buildRow(commits[index]);
      // On a cache miss, do not overwrite: the job may have stored this row
      // in the meantime, from tasks that it read later than this request did.
      await _store(keys[index], row, overwrite: entry != null);
      return take(row);
    }

    final rows = await [
      for (var index = 0; index < commits.length; index++) rowOf(index),
    ].wait;
    log.debug(
      'Status rows for ${commits.length} commits: $hits from the cache, '
      '${commits.length - hits} rebuilt from Firestore, in '
      '${timer.elapsedMilliseconds} ms (cache lookup '
      '${lookupTime.inMilliseconds} ms)',
    );
    return rows;
  }

  /// Returns the maximum age that applies to the [row] of [commit] for a
  /// request that accepts no row older than [maxAge]: [maxAge] itself, or up
  /// to a third less.
  ///
  /// The reduction differs from row to row. Rows that were built together, as
  /// the rows of a page are when it is first requested, would otherwise all
  /// reach [maxAge] together, and a single request would rebuild all of them.
  static Duration _maxAgeOf(Duration maxAge, String commit, StatusRow row) {
    final spread = maxAge.inMilliseconds ~/ 3;
    if (spread == 0) {
      return maxAge;
    }
    // Jenkins's one-at-a-time hash of the build time and the commit, so that
    // the reductions of different rows are unrelated.
    var hash = row.builtAt.millisecondsSinceEpoch & 0x1fffffff;
    for (final unit in commit.codeUnits) {
      hash = 0x1fffffff & (hash + unit);
      hash = 0x1fffffff & (hash + ((0x0007ffff & hash) << 10));
      hash ^= hash >> 6;
    }
    hash = 0x1fffffff & (hash + ((0x03ffffff & hash) << 3));
    hash ^= hash >> 11;
    hash = 0x1fffffff & (hash + ((0x00003fff & hash) << 15));
    return maxAge - Duration(milliseconds: hash % spread);
  }

  /// Builds the row of [commit] from the tasks in Firestore.
  Future<StatusRow> _buildRow(String commit) async {
    final builtAt = _now();
    return StatusRow.of(
      await _firestore.queryAllTasksForCommit(commitSha: commit),
      builtAt: builtAt,
    );
  }

  /// Stores [row] under [key] and returns whether that succeeded. With
  /// [overwrite] it replaces an existing row; without, it is stored only if
  /// there is none.
  ///
  /// The row is stored only within [storeDeadline] of the time its tasks were
  /// read; the class documentation explains why.
  Future<bool> _store(
    String key,
    StatusRow row, {
    required bool overwrite,
  }) async {
    try {
      final entry = row.toEntry(_cache);
      if (_now().difference(row.builtAt) > storeDeadline) {
        log.warn(
          'Status row not stored: building it took longer than '
          '${storeDeadline.inSeconds} s',
        );
        return false;
      }
      if (overwrite) {
        return await _cache.set(subcacheName, key, entry, ttl: rowTtl) != null;
      }
      await _cache.setIfNotExists(subcacheName, key, entry, ttl: rowTtl);
      return true;
    } catch (e) {
      log.warn('Failed to store a status row', e);
      return false;
    }
  }

  /// Rebuilds the rows of the commits whose tasks were written since the
  /// previous run.
  ///
  /// Meant to be called about once a minute. Returns what the run did, or
  /// `null` if it did nothing because another run is in progress.
  ///
  /// A failed run loses nothing: the checkpoint is stored last, so the next
  /// run covers the same writes again.
  Future<StatusRowRefresh?> refresh() async {
    StatusRowRefresh? result;
    final ran = await _cache.tryLock(
      '$subcacheName/$format/refresh',
      () async => result = await _refresh(),
      _jobLockTtl,
      0,
    );
    if (!ran) {
      log.info('Status row refresh skipped: another run holds the lock');
    }
    return result;
  }

  Future<StatusRowRefresh> _refresh() async {
    final timer = Stopwatch()..start();
    final start = _now();
    final previous = await _checkpoint();
    // After a gap longer than [jobTimeout], requests have stopped using the
    // rows, and catching up on every write since could be a lot of work.
    // Start a new generation instead, with no rows.
    final newGeneration =
        previous == null || start.difference(previous.since) > jobTimeout;
    final generation = newGeneration
        ? _newGeneration(start)
        : previous.generation;
    final since = newGeneration ? start : previous.since;

    final changed = await _firestore.queryTasksWrittenAfter(
      since.subtract(overlap),
    );
    final commits = {for (final task in changed) task.commitSha};
    final stored = await [
      for (final commit in commits)
        _buildRow(commit).then(
          (row) => _store(_rowKey(generation, commit), row, overwrite: true),
        ),
    ].wait;

    // Advance the checkpoint last, and only if every row was stored.
    if (stored.contains(false)) {
      throw StateError(
        'Failed to store every rebuilt status row; the checkpoint was not '
        'advanced',
      );
    }
    final checkpoint = await _cache.set(
      subcacheName,
      _checkpointKey,
      utf8.encode(
        json.encode({
          'generation': generation,
          'since': start.millisecondsSinceEpoch,
        }),
      ),
      ttl: rowTtl,
    );
    if (checkpoint == null) {
      throw StateError('Failed to store the status row refresh checkpoint');
    }
    log.info(
      'Status row refresh: ${changed.length} tasks written since '
      '${since.toUtc().toIso8601String()}, rebuilt ${commits.length} rows in '
      '${timer.elapsedMilliseconds} ms'
      '${newGeneration ? ' (started a new generation)' : ''}',
    );
    return (
      newGeneration: newGeneration,
      tasksChanged: changed.length,
      rowsRebuilt: commits.length,
    );
  }

  /// Reads the job's checkpoint: the generation of rows that is current, and
  /// the start time of the last completed run. That run covered every write
  /// up to [overlap] before its start.
  ///
  /// Returns `null` if there is none or it cannot be read.
  Future<({String generation, DateTime since})?> _checkpoint() async {
    try {
      final bytes = await _cache.get(subcacheName, _checkpointKey);
      if (bytes == null) {
        return null;
      }
      return switch (json.decode(utf8.decode(bytes))) {
        {'generation': final String generation, 'since': final int since} => (
          generation: generation,
          since: DateTime.fromMillisecondsSinceEpoch(since),
        ),
        _ => throw const FormatException('Malformed refresh checkpoint'),
      };
    } catch (e) {
      log.warn('Failed to read the status row refresh checkpoint', e);
      return null;
    }
  }

  static final _random = Random();

  /// Returns a new, unique generation id for the rows built from [start] on.
  static String _newGeneration(DateTime start) {
    return '${start.millisecondsSinceEpoch.toRadixString(36)}-'
        '${_random.nextInt(0x7fffffff).toRadixString(36)}';
  }
}

/// The result of one run of [StatusRowCache.refresh]: whether it started a
/// new generation of rows, how many written tasks it found, and how many rows
/// it rebuilt.
typedef StatusRowRefresh = ({
  bool newGeneration,
  int tasksChanged,
  int rowsRebuilt,
});

/// The cached data of one commit's tasks.
final class StatusRow {
  StatusRow._(this.builtAt, this._tasksJson, this._outcomes, this._entry);

  /// Builds the row of a commit from its [tasks], which were read from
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

  /// Decodes a row that was encoded by [toEntry].
  ///
  /// Throws a [FormatException] if [entry] is not a valid row. The two parts
  /// of the row are decoded lazily, when [tasksJson] or [outcomes] is first
  /// read, and that can throw a [FormatException] too.
  factory StatusRow.fromEntry(Uint8List entry) {
    // Layout: the build time and the length of the first part, each on its
    // own line, followed by the two parts.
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
      throw const FormatException('Truncated status row');
    }
    return StatusRow._(
      DateTime.fromMillisecondsSinceEpoch(builtAt),
      null,
      null,
      (entry, lengthEnd + 1, lengthEnd + 1 + length),
    );
  }

  /// When the tasks that this row was built from were read from Firestore.
  final DateTime builtAt;

  Uint8List? _tasksJson;
  List<TaskOutcome>? _outcomes;

  /// The encoded row this was decoded from, with the offsets of its two
  /// parts: the outcomes run from the first offset to the second, and the
  /// tasks JSON from the second offset to the end.
  final (Uint8List, int, int)? _entry;

  /// The JSON of the tasks, exactly as `/api/public/get-status` returns them.
  Uint8List get tasksJson {
    return _tasksJson ??= switch (_entry!) {
      (final entry, _, final start) => CacheService.decompress(
        Uint8List.sublistView(entry, start),
      ),
    };
  }

  /// The per-task summary that the tree status is calculated from, in the
  /// same order as the tasks in [tasksJson].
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
            _ => throw const FormatException('Malformed task outcome'),
          },
      ],
    };
  }

  static List<Object?> _listOf(Object? decoded) {
    return switch (decoded) {
      final List<Object?> list => list,
      _ => throw const FormatException('Malformed task outcomes'),
    };
  }

  /// Encodes this row for storing in [cache].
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

  /// Converts the collated tasks of a commit to the form in which
  /// `/api/public/get-status` returns them.
  ///
  /// A row stores the JSON of this. If this changes, increment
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

/// What the tree status calculation needs to know about one task of a commit,
/// across all of the task's attempts.
@immutable
final class TaskOutcome {
  const TaskOutcome(
    this.name, {
    required this.counts,
    required this.lastCompletedAttemptWasFailure,
    required this.succeeded,
  });

  /// Returns one [TaskOutcome] per task name for the [tasks] of a commit, in
  /// the order of [CommitTasksStatus.collate].
  ///
  /// Pass [collated] if the tasks have already been collated.
  static List<TaskOutcome> listOf(
    List<Task> tasks, {
    List<FullTask>? collated,
  }) {
    // A task counts if any of its attempts is not bringup, not only the
    // latest attempt.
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

  /// Whether the task counts towards the tree status: true if at least one
  /// of its attempts is not marked as bringup.
  final bool counts;

  /// Whether the last completed attempt failed.
  final bool lastCompletedAttemptWasFailure;

  /// Whether the latest attempt succeeded.
  final bool succeeded;
}

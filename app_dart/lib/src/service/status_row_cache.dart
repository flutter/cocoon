// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_server/logging.dart';
import 'package:googleapis/firestore/v1.dart' show Write;
import 'package:meta/meta.dart';

import '../model/firestore/task.dart' show kTaskCollectionId;
import 'cache_service.dart';

/// Keeps the row of each commit on the build dashboard: the JSON of its
/// tasks, as `/api/public/get-status` sends it.
///
/// Making a page of the dashboard means reading every task of 30 commits from
/// Firestore, about 15,000 documents, nearly all of them of commits whose
/// tasks have not changed since the last time. With the rows kept here, only
/// the tasks of commits that were written to are read again.
///
/// ## When a row is used
///
/// There is one rule:
///
/// > A row is used only if its tasks were read more than [settle] after the
/// > last write to the tasks of its commit began.
///
/// The two times that the rule compares are all that is recorded:
///
///  * every write that the server makes to the tasks of a commit records the
///    time, just before it is sent ([beforeWrite]);
///  * a row is kept with the time just before its tasks were read.
///
/// That is enough, because:
///
///  * a row from before a write stops being used when the write is recorded,
///    which is before Firestore hears of it;
///  * a row that was read while a write was under way, and may or may not
///    have it, was read less than [settle] after the write began, and is
///    never used;
///  * a row that was read later than that has the write, as long as the write
///    reached Firestore within [settle] of being recorded.
///
/// The price is that for [settle] after a write to a commit, the tasks of
/// that commit are read from Firestore every time, as they are without rows.
///
/// ## When a row can be out of date
///
/// For no longer than it is [kept], and only after a write that
///
///  * did not go through this server: one made by hand, by a script, or by an
///    instance of a version from before this class;
///  * could not be recorded, because the cache could not be reached at that
///    moment (the write is sent all the same);
///  * took longer than [settle] to reach Firestore after it was recorded.
///
/// The times are taken from the clocks of the instances, which have to agree
/// to well within [settle].
final class StatusRowCache {
  /// Creates a cache of status rows that keeps them in [cache].
  ///
  /// Rows are kept apart by [version], which is to be that of the deployed
  /// server: an instance does not use the rows of a version that may put
  /// something else in them. The times of writes are shared by all versions.
  StatusRowCache(
    CacheService cache, {
    String version = '',
    @visibleForTesting DateTime Function() now = DateTime.now,
  }) : _cache = cache,
       _version = version,
       _now = now;

  final CacheService _cache;
  final String _version;
  final DateTime Function() _now;

  /// How long after a write to the tasks of a commit began the tasks have to
  /// have been read for a row of them to be used.
  static const Duration settle = Duration(minutes: 1);

  /// How long a row is kept, counted from when its tasks were read.
  static const Duration kept = Duration(minutes: 15);

  /// How long the time of a write is kept.
  ///
  /// A row that the write rules out was read no later than [settle] after
  /// it, and is gone [kept] after that. The time of the write has to be
  /// there for as long, and is for another [settle], for clocks that differ.
  @visibleForTesting
  static final Duration writeKept = kept + settle * 2;

  /// How long [beforeWrite] waits for the cache.
  static const Duration _patience = Duration(seconds: 2);

  /// The subcache that the rows and the times of writes are in.
  @visibleForTesting
  static const String subcacheName = 'status_rows';

  String _rowKey(String commit) => 'row/$_version/$commit';
  static String _writeKey(String commit) => 'write/$commit';

  /// Whether a row of tasks that were read at [readAt] may be used, when
  /// [lastWrite] is what is recorded of the last write to those tasks.
  ///
  /// This is the rule.
  static bool _mayBeUsed(int readAt, Uint8List? lastWrite) {
    if (lastWrite == null) {
      // No write in the last [writeKept], which is longer than a row lives.
      return true;
    }
    final began = int.tryParse(ascii.decode(lastWrite, allowInvalid: true));
    return began != null && readAt > began + settle.inMilliseconds;
  }

  /// Records that the tasks among the documents named [documentNames] are
  /// about to be written.
  ///
  /// To be called, and waited for, before a write is sent to Firestore.
  ///
  /// This is here for those who read. It does not fail and does not hang:
  /// when the cache cannot be reached, that is logged and the write goes on.
  Future<void> beforeWrite(Iterable<String?> documentNames) async {
    final commits = commitsOfTasks(documentNames);
    if (commits.isEmpty) {
      return;
    }
    final time = ascii.encode('${_now().millisecondsSinceEpoch}');
    Object? problem;
    try {
      final recorded = await [
        for (final commit in commits)
          _cache.set(subcacheName, _writeKey(commit), time, ttl: writeKept),
      ].wait.timeout(_patience);
      if (recorded.contains(null)) {
        problem = 'the cache did not take it';
      }
    } catch (e) {
      problem = e;
    }
    if (problem != null) {
      log.warn(
        'Could not record a write to the tasks of ${commits.join(', ')}. '
        'Their status rows may be out of date for up to $kept.',
        problem,
      );
    }
  }

  /// The commits of the tasks among the documents named [documentNames].
  ///
  /// A task is named `tasks/{commit}_{task name}_{attempt}`, with whatever
  /// path in front, and a commit has no `_` in it.
  @visibleForTesting
  static Set<String> commitsOfTasks(Iterable<String?> documentNames) {
    final commits = <String>{};
    for (final name in documentNames) {
      if (name?.split('/') case [..., kTaskCollectionId, final id]) {
        final end = id.indexOf('_');
        if (end > 0) {
          commits.add(id.substring(0, end));
        }
      }
    }
    return commits;
  }

  /// The names of the documents that [writes] change.
  static Iterable<String?> documentNamesOf(Iterable<Write>? writes) {
    return [
      for (final write in writes ?? const <Write>[])
        write.update?.name ?? write.delete ?? write.transform?.document,
    ];
  }

  /// Returns the row of each of [commits], in their order.
  ///
  /// A row that is in the cache and may be used is returned as it is. Any
  /// other is made by [read], which is to read the tasks of that commit from
  /// Firestore, and is then kept.
  Future<List<Uint8List>> rowsOf(
    List<String> commits, {
    required Future<Uint8List> Function(String commit) read,
  }) async {
    // One round trip for all there is to know. If the cache fails, that is
    // as if it held nothing: rows are there to save work, and a request is
    // not to fail for want of them.
    List<Uint8List?> found;
    try {
      found = await _cache.getAll(subcacheName, [
        for (final commit in commits) _rowKey(commit),
        for (final commit in commits) _writeKey(commit),
      ]);
    } catch (e) {
      log.warn('Could not look for the status rows of a page', e);
      found = List.filled(commits.length * 2, null);
    }

    var used = 0;
    Future<Uint8List> rowOf(int index) async {
      final commit = commits[index];
      final lastWrite = found[commits.length + index];
      if (_usable(found[index], lastWrite) case final row?) {
        used++;
        return row;
      }

      final readAt = _now();
      final row = await read(commit);
      // What may not be used need not be kept. It would do no harm: the rule
      // is applied to every row when it is taken out, not when it is put in.
      if (_mayBeUsed(readAt.millisecondsSinceEpoch, lastWrite)) {
        await _keep(commit, row, readAt);
      }
      return row;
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

  /// Returns the row in [entry], if that is one and it may be used given
  /// [lastWrite].
  static Uint8List? _usable(Uint8List? entry, Uint8List? lastWrite) {
    if (entry == null) {
      return null;
    }
    // An entry is the time its tasks were read, a line feed, and the row.
    final timeEnd = entry.indexOf(_lineFeed);
    final readAt = timeEnd < 0
        ? null
        : int.tryParse(
            ascii.decode(
              Uint8List.sublistView(entry, 0, timeEnd),
              allowInvalid: true,
            ),
          );
    if (readAt == null || !_mayBeUsed(readAt, lastWrite)) {
      return null;
    }
    try {
      return CacheService.decompress(Uint8List.sublistView(entry, timeEnd + 1));
    } on FormatException catch (e) {
      log.warn('A status row that cannot be read is in the cache', e);
      return null;
    }
  }

  Future<void> _keep(String commit, Uint8List row, DateTime readAt) async {
    final left = kept - _now().difference(readAt);
    if (left <= Duration.zero) {
      return;
    }
    final entry = BytesBuilder(copy: false)
      ..add(ascii.encode('${readAt.millisecondsSinceEpoch}'))
      ..addByte(_lineFeed)
      ..add(_cache.compress(row));
    try {
      await _cache.set(
        subcacheName,
        _rowKey(commit),
        entry.takeBytes(),
        ttl: left,
      );
    } catch (e) {
      log.warn('Could not keep the status row of $commit', e);
    }
  }

  static const int _lineFeed = 0x0A;
}

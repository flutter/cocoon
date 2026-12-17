// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_server/logging.dart' show log;
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/status_row_cache.dart';
import 'package:fake_async/fake_async.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  const settle = StatusRowCache.settle;
  const oneMs = Duration(milliseconds: 1);

  /// The name of a task of [commit], as Firestore has it.
  String task(String commit, [String name = 'Linux analyze']) {
    return '$kDocumentParent/tasks/${commit}_${name}_1';
  }

  late DateTime now;
  late _RecordingCache cache;
  late StatusRowCache rows;

  /// What Firestore has: the tasks of each commit.
  late Map<String, String> firestore;

  /// The commits whose tasks were read from Firestore, in that order.
  late List<String> read;

  Future<List<String>> rowsOf(List<String> commits, {StatusRowCache? from}) {
    return (from ?? rows)
        .rowsOf(
          commits,
          read: (commit) async {
            read.add(commit);
            return utf8.encode(firestore[commit]!);
          },
        )
        .then((rows) => [...rows.map(utf8.decode)]);
  }

  /// A write, made through the server, that changes the tasks of [commit] to
  /// [tasks].
  Future<void> write(String commit, String tasks) async {
    await rows.beforeWrite([task(commit)]);
    firestore[commit] = tasks;
  }

  setUp(() {
    now = DateTime.utc(2026, 12, 16, 12);
    cache = _RecordingCache();
    rows = StatusRowCache(cache, now: () => now);
    firestore = {'a': 'tasks of a', 'b': 'tasks of b', 'c': 'tasks of c'};
    read = [];
  });

  group('rowsOf', () {
    test('reads the tasks of a commit once, and then has its row', () async {
      expect(await rowsOf(['a', 'b']), ['tasks of a', 'tasks of b']);
      expect(read, unorderedEquals(['a', 'b']));

      now = now.add(const Duration(minutes: 5));
      expect(await rowsOf(['b', 'a']), ['tasks of b', 'tasks of a']);
      expect(read, hasLength(2));
    });

    test('reads only the tasks of the commits it has no row of', () async {
      await rowsOf(['a']);
      read.clear();

      expect(await rowsOf(['a', 'b', 'c']), [
        'tasks of a',
        'tasks of b',
        'tasks of c',
      ]);
      expect(read, unorderedEquals(['b', 'c']));
    });

    test('asks the cache once, however many commits there are', () async {
      await rowsOf(['a', 'b', 'c']);
      await rowsOf(['a', 'b', 'c']);
      expect(cache.lookups, 2);
    });

    test('reads the tasks of all the commits at the same time', () async {
      final started = <String>[];
      final finish = Completer<void>();
      final result = rows.rowsOf(
        ['a', 'b', 'c'],
        read: (commit) async {
          started.add(commit);
          await finish.future;
          return utf8.encode(firestore[commit]!);
        },
      );
      await pumpEventQueue();
      expect(started, ['a', 'b', 'c']);

      finish.complete();
      expect(await result, hasLength(3));
    });

    test('fails when the tasks of a commit cannot be read', () async {
      await expectLater(
        rows.rowsOf(['a'], read: (_) async => throw StateError('No Firestore')),
        throwsA(anything),
      );
      // And has kept nothing for it.
      expect(await rowsOf(['a']), ['tasks of a']);
      expect(read, ['a']);
    });

    test('reads the tasks again when the row cannot be read', () async {
      await rowsOf(['a']);
      final (key, _) = cache.kept.single;
      await cache.set(
        StatusRowCache.subcacheName,
        key,
        Uint8List.fromList([
          ...ascii.encode('${now.millisecondsSinceEpoch}\n'),
          250,
          1,
          2,
        ]),
      );
      read.clear();

      expect(await rowsOf(['a']), ['tasks of a']);
      expect(read, ['a']);
      expect(
        log,
        bufferedLoggerOf(
          contains(logThat(message: anything, severity: atLeastWarning)),
        ),
      );
    });

    test('reads the tasks again when the row has no time', () async {
      await rowsOf(['a']);
      final (key, _) = cache.kept.single;
      await cache.set(
        StatusRowCache.subcacheName,
        key,
        utf8.encode('not a row'),
      );
      read.clear();

      expect(await rowsOf(['a']), ['tasks of a']);
      expect(read, ['a']);
    });

    test('reads the tasks when the cache fails, rather than fail', () async {
      await rowsOf(['a']);
      read.clear();

      // To be asked for the rows, and to be given one to keep.
      cache.throwsOnGetAll = true;
      cache.throwsOnSet = true;
      expect(await rowsOf(['a', 'b']), ['tasks of a', 'tasks of b']);
      expect(read, unorderedEquals(['a', 'b']));
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              message: contains('Could not look for the status rows'),
              severity: atLeastWarning,
            ),
          ),
        ),
      );
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              message: contains('Could not keep the status row of b'),
              severity: atLeastWarning,
            ),
          ),
        ),
      );

      // And it uses the rows again when the cache is back.
      cache.throwsOnGetAll = false;
      cache.throwsOnSet = false;
      read.clear();
      expect(await rowsOf(['a']), ['tasks of a']);
      expect(read, isEmpty);
    });

    test('does not use the rows of another version of the server', () async {
      final older = StatusRowCache(cache, version: '1', now: () => now);
      final newer = StatusRowCache(cache, version: '2', now: () => now);
      await rowsOf(['a'], from: older);
      read.clear();

      expect(await rowsOf(['a'], from: newer), ['tasks of a']);
      expect(read, ['a']);
      expect(await rowsOf(['a'], from: older), ['tasks of a']);
      expect(read, ['a']);
    });
  });

  group('the rule', () {
    test('a row from before a write is not used', () async {
      await rowsOf(['a', 'b']);
      read.clear();
      now = now.add(const Duration(minutes: 5));

      await write('a', 'new tasks of a');

      expect(await rowsOf(['a', 'b']), ['new tasks of a', 'tasks of b']);
      expect(read, ['a']);
    });

    test('a row stops being used before the write is made', () async {
      await rowsOf(['a']);
      read.clear();
      now = now.add(const Duration(minutes: 5));

      // Recorded, and Firestore has not heard of it yet.
      await rows.beforeWrite([task('a')]);

      expect(await rowsOf(['a']), ['tasks of a']);
      expect(read, ['a']);
    });

    test('tasks that are read less than a minute after a write began are '
        'read again the next time', () async {
      await write('a', 'new tasks of a');

      for (final later in [
        Duration.zero,
        const Duration(seconds: 30),
        settle,
        // The ones before were read again. This one makes a row.
        settle + oneMs,
      ]) {
        now = DateTime.utc(2026, 12, 16, 12).add(later);
        read.clear();
        expect(await rowsOf(['a']), ['new tasks of a'], reason: '$later');
        expect(read, ['a'], reason: '$later');
      }
    });

    test('tasks that are read more than a minute after a write began make '
        'a row', () async {
      await write('a', 'new tasks of a');

      now = now.add(settle + oneMs);
      expect(await rowsOf(['a']), ['new tasks of a']);
      read.clear();

      now = now.add(const Duration(minutes: 5));
      expect(await rowsOf(['a']), ['new tasks of a']);
      expect(read, isEmpty);
    });

    test('a row that was read while a write was under way is never '
        'used', () async {
      // A request starts to read the tasks of a commit...
      final finishRead = Completer<void>();
      final slow = rows.rowsOf(
        ['a'],
        read: (commit) async {
          final tasks = firestore[commit]!;
          await finishRead.future;
          return utf8.encode(tasks);
        },
      );
      await pumpEventQueue();

      // ...a write changes them, on another instance...
      now = now.add(const Duration(seconds: 1));
      await write('a', 'new tasks of a');

      // ...and the request gets the tasks as they were before it.
      now = now.add(const Duration(seconds: 1));
      finishRead.complete();
      expect((await slow).map(utf8.decode), ['tasks of a']);

      // Whether or not that was kept, nobody is given it, however much later.
      for (final later in [oneMs, settle, const Duration(minutes: 5)]) {
        now = now.add(later);
        read.clear();
        expect(await rowsOf(['a']), ['new tasks of a'], reason: '$later');
      }
    });

    test('a write that began after the tasks were read rules the row out, '
        'even if the row is kept after it', () async {
      // The tasks are read, and it takes a while.
      final finishRead = Completer<void>();
      final slow = rows.rowsOf(
        ['a'],
        read: (commit) async {
          final tasks = firestore[commit]!;
          await finishRead.future;
          return utf8.encode(tasks);
        },
      );
      await pumpEventQueue();

      // More than a minute later a write is made, start to finish...
      now = now.add(settle * 2);
      await write('a', 'new tasks of a');

      // ...and only after that is the row of the old tasks kept.
      now = now.add(settle * 2);
      finishRead.complete();
      await slow;

      now = now.add(settle * 2);
      expect(await rowsOf(['a']), ['new tasks of a']);
    });

    test('a write to the tasks of one commit leaves the rows of the '
        'others', () async {
      await rowsOf(['a', 'b', 'c']);
      read.clear();

      await write('b', 'new tasks of b');
      now = now.add(const Duration(minutes: 5));

      expect(await rowsOf(['a', 'b', 'c']), [
        'tasks of a',
        'new tasks of b',
        'tasks of c',
      ]);
      expect(read, ['b']);
    });

    test('a write that was recorded by one version rules out the rows of '
        'every version', () async {
      final older = StatusRowCache(cache, version: '1', now: () => now);
      final newer = StatusRowCache(cache, version: '2', now: () => now);
      await rowsOf(['a'], from: older);
      await rowsOf(['a'], from: newer);
      read.clear();

      await newer.beforeWrite([task('a')]);
      firestore['a'] = 'new tasks of a';

      expect(await rowsOf(['a'], from: older), ['new tasks of a']);
      expect(await rowsOf(['a'], from: newer), ['new tasks of a']);
    });

    test('a row is not used when the time of the last write cannot be '
        'read', () async {
      await rowsOf(['a']);
      read.clear();
      await rows.beforeWrite([task('a')]);
      final key = cache.kept.last.$1;
      await cache.set(StatusRowCache.subcacheName, key, utf8.encode('?'));

      now = now.add(const Duration(minutes: 5));
      expect(await rowsOf(['a']), ['tasks of a']);
      expect(read, ['a']);
    });

    test('the time of a write is kept for longer than any row that it '
        'rules out', () async {
      await rowsOf(['a']);
      await rows.beforeWrite([task('a')]);

      final [(_, rowKept), (_, writeKept)] = cache.kept;
      expect(rowKept, StatusRowCache.kept);
      // The last row that it rules out is read a minute after it.
      expect(writeKept, greaterThan(settle + StatusRowCache.kept));
    });

    test('a row is kept for 15 minutes from when its tasks were '
        'read', () async {
      final finishRead = Completer<void>();
      final slow = rows.rowsOf(
        ['a'],
        read: (commit) async {
          await finishRead.future;
          return utf8.encode(firestore[commit]!);
        },
      );
      await pumpEventQueue();
      now = now.add(const Duration(seconds: 40));
      finishRead.complete();
      await slow;

      expect(cache.kept.single.$2, const Duration(minutes: 14, seconds: 20));
    });

    // Whatever readers and writers on any number of instances do, and in
    // whatever order: a row that is taken from the cache is what Firestore
    // has at that moment. This tries many orders, with instances whose clocks
    // differ by a few seconds, and writes that take up to 50 seconds to reach
    // Firestore after they were recorded.
    test('holds in whatever order things happen', () async {
      var taken = 0;
      for (var seed = 0; seed < 200; seed++) {
        final random = Random(seed);
        const commits = ['a', 'b', 'c'];
        final versions = {for (final commit in commits) commit: 0};
        // Each time with a cache that has nothing in it.
        final cache = InMemoryCacheService();
        final instances = [
          for (final skew in [-3, 0, 3])
            StatusRowCache(cache, now: () => now.add(Duration(seconds: skew))),
        ];

        // Writes that were recorded and have not reached Firestore yet.
        final underWay = <({DateTime at, String commit})>[];
        // Reads of Firestore that have not come back yet.
        final reading = <Completer<void>>[];
        final requests = <Future<void>>[];

        void passTime(Duration time) {
          now = now.add(time);
          underWay.removeWhere((write) {
            if (write.at.isAfter(now)) {
              return false;
            }
            versions[write.commit] = versions[write.commit]! + 1;
            return true;
          });
        }

        for (var step = 0; step < 150; step++) {
          final instance = instances[random.nextInt(instances.length)];
          final commit = commits[random.nextInt(commits.length)];
          switch (random.nextInt(10)) {
            case 0 || 1 || 2:
              passTime(Duration(seconds: random.nextInt(40)));
            case 3:
              passTime(Duration(minutes: 1 + random.nextInt(3)));
            case 4 || 5:
              await instance.beforeWrite([task(commit)]);
              // Some never get there: the instance was stopped.
              if (random.nextInt(8) != 0) {
                underWay.add((
                  at: now.add(Duration(seconds: random.nextInt(50))),
                  commit: commit,
                ));
              }
            case 6 || 7 || 8:
              final atLookup = Map.of(versions);
              final wasRead = <String>{};
              requests.add(
                instance
                    .rowsOf(
                      commits,
                      read: (commit) async {
                        wasRead.add(commit);
                        // Firestore answers with what it has now, or with
                        // what it has when the answer is sent.
                        final early = '${versions[commit]}';
                        final wait = Completer<void>();
                        reading.add(wait);
                        await wait.future;
                        return utf8.encode(
                          random.nextBool() ? early : '${versions[commit]}',
                        );
                      },
                    )
                    .then((rows) {
                      for (final (index, commit) in commits.indexed) {
                        if (!wasRead.contains(commit)) {
                          taken++;
                          expect(
                            utf8.decode(rows[index]),
                            '${atLookup[commit]}',
                            reason: 'row of $commit at step $step, seed $seed',
                          );
                        }
                      }
                    }),
              );
            case _:
              if (reading.isNotEmpty) {
                reading.removeAt(random.nextInt(reading.length)).complete();
              }
          }
          await pumpEventQueue(times: 5);
        }

        for (final wait in reading) {
          wait.complete();
        }
        await requests.wait;
      }
      // Not vacuously: rows were taken from the cache, many times.
      expect(taken, greaterThan(1000));
    });
  });

  group('a write through FirestoreService', () {
    // The real service, over an HTTP client that notes, when a request is
    // sent, what has been recorded by then.
    late List<String> sent;
    late FirestoreService service;

    setUp(() {
      sent = [];
      final client = MockClient((request) async {
        final recorded = [for (final (key, _) in cache.kept) key];
        sent.add('${request.url.path.split(RegExp('[:/]')).last} $recorded');
        return http.Response(
          request.url.path.endsWith(':beginTransaction')
              ? '{"transaction": "dHg="}'
              : '{}',
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      service = FirestoreService.forTesting(
        FirestoreApi(client),
        statusRows: rows,
      );
    });

    final writes = [
      Write(update: Document(name: task('a'))),
      Write(delete: task('b')),
    ];

    test('is recorded before a batch write is sent', () async {
      await service.batchWriteDocuments(
        BatchWriteRequest(writes: writes),
        kDatabase,
      );
      expect(sent, ['batchWrite [write/a, write/b]']);
    });

    test('is recorded before a transaction is committed', () async {
      await service.commit(await service.beginTransaction(), writes);
      expect(sent, ['beginTransaction []', 'commit [write/a, write/b]']);
    });

    test('is recorded before a write in a transaction is committed', () async {
      await service.writeViaTransaction(writes);
      expect(sent, ['beginTransaction []', 'commit [write/a, write/b]']);
    });

    test('is recorded before a document is created', () async {
      await service.createDocument(
        Document(),
        collectionId: 'tasks',
        documentId: 'a_Linux analyze_1',
      );
      await service.createDocument(
        Document(name: task('b')),
        collectionId: 'tasks',
      );
      expect(sent, ['tasks [write/a]', 'tasks [write/a, write/b]']);
    });

    test('is not recorded when it is to no task', () async {
      await service.batchWriteDocuments(
        BatchWriteRequest(
          writes: [Write(update: Document(name: '$kDocumentParent/commits/a'))],
        ),
        kDatabase,
      );
      await service.createDocument(Document(), collectionId: 'commits');
      expect(sent, ['batchWrite []', 'commits []']);
    });

    test('is sent when it cannot be recorded', () async {
      cache.failsToSet = true;
      await service.batchWriteDocuments(
        BatchWriteRequest(writes: writes),
        kDatabase,
      );
      expect(sent, ['batchWrite []']);
    });

    test('is sent as it was when there are no rows', () async {
      service = FirestoreService.forTesting(
        FirestoreApi(
          MockClient((request) async {
            sent.add(request.url.path.split(':').last);
            return http.Response(
              '{}',
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        ),
      );
      await service.batchWriteDocuments(
        BatchWriteRequest(writes: writes),
        kDatabase,
      );
      expect(sent, ['batchWrite']);
      expect(cache.kept, isEmpty);
    });
  });

  group('beforeWrite', () {
    test('records nothing for documents that are not tasks', () async {
      await rows.beforeWrite([
        '$kDocumentParent/commits/abc123',
        '$kDocumentParent/github_build_status/abc123_1',
        '$kDocumentParent/tasks',
        'tasks/_no_commit_1',
        null,
      ]);
      expect(cache.kept, isEmpty);
    });

    test('records each commit once', () async {
      await rows.beforeWrite([
        task('a'),
        task('a', 'Mac build_tests_1_2'),
        task('b'),
        'tasks/c_Linux analyze_2',
      ]);
      expect(cache.kept, hasLength(3));
    });

    test('tells which documents writes change', () {
      expect(
        StatusRowCache.documentNamesOf([
          Write(update: Document(name: task('a'))),
          Write(delete: task('b')),
          Write(transform: DocumentTransform(document: task('c'))),
          Write(),
        ]),
        [task('a'), task('b'), task('c'), null],
      );
      expect(StatusRowCache.documentNamesOf(null), isEmpty);
    });

    test('tells the commits of tasks by their names', () {
      expect(
        StatusRowCache.commitsOfTasks([
          task('0123abc'),
          'tasks/4567def_Linux_android web_tests_3',
          '$kDocumentParent/tasks/89ab_Mac framework_tests_misc_12',
        ]),
        {'0123abc', '4567def', '89ab'},
      );
    });

    test('lets the write go on when the cache fails', () async {
      cache.failsToSet = true;
      await rows.beforeWrite([task('a')]);
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              message: contains('Could not record a write to the tasks of a'),
              severity: atLeastWarning,
            ),
          ),
        ),
      );
    });

    test('lets the write go on when the cache throws', () async {
      cache.throwsOnSet = true;
      await rows.beforeWrite([task('a')]);
      expect(
        log,
        bufferedLoggerOf(
          contains(logThat(message: anything, severity: atLeastWarning)),
        ),
      );
    });

    test('lets the write go on when the cache does not answer', () {
      FakeAsync().run((async) {
        cache.hangsOnSet = true;
        var done = false;
        unawaited(rows.beforeWrite([task('a')]).then((_) => done = true));

        async.elapse(const Duration(seconds: 1));
        expect(done, isFalse);
        async.elapse(const Duration(seconds: 2));
        expect(done, isTrue);
      });
      expect(
        log,
        bufferedLoggerOf(
          contains(logThat(message: anything, severity: atLeastWarning)),
        ),
      );
    });
  });
}

/// A cache that remembers what it was asked, and that can be made to fail.
final class _RecordingCache extends InMemoryCacheService {
  /// How many times it was asked for values.
  int lookups = 0;

  /// The key of each value it was given to keep, and for how long.
  final List<(String, Duration)> kept = [];

  bool failsToSet = false;
  bool throwsOnSet = false;
  bool hangsOnSet = false;
  bool throwsOnGetAll = false;

  @override
  Future<Uint8List?> get(String subcacheName, String key) {
    throw StateError('One value at a time is not how rows are to be read');
  }

  @override
  Future<List<Uint8List?>> getAll(String subcacheName, List<String> keys) {
    lookups++;
    if (throwsOnGetAll) {
      throw StateError('No cache');
    }
    return [for (final key in keys) super.get(subcacheName, key)].wait;
  }

  @override
  Future<Uint8List?> set(
    String subcacheName,
    String key,
    Uint8List? value, {
    Duration ttl = const Duration(minutes: 1),
  }) async {
    if (throwsOnSet) {
      throw StateError('No cache');
    }
    if (hangsOnSet) {
      return Completer<Uint8List?>().future;
    }
    if (failsToSet) {
      return null;
    }
    kept.add((key, ttl));
    return super.set(subcacheName, key, value, ttl: ttl);
  }
}

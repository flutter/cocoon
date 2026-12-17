// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart' show log;
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/task.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/status_row_cache.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  const overlap = StatusRowCache.overlap;
  const storeDeadline = StatusRowCache.storeDeadline;
  const jobTimeout = StatusRowCache.jobTimeout;
  const recheckAfter = StatusRowCache.recheckAfter;
  const oneMs = Duration(milliseconds: 1);
  const oneSecond = Duration(seconds: 1);
  const oneMinute = Duration(minutes: 1);

  late DateTime now;

  /// What Firestore has.
  late FakeFirestoreService stored;

  /// Firestore as the rows read it.
  late _WatchedFirestore firestore;
  late _RecordingCache cache;
  late FakeConfig config;
  late StatusRowCache rows;

  void tick(Duration time) => now = now.add(time);

  Task task(
    String commit,
    int i,
    TaskStatus status, {
    int attempts = 1,
    bool bringup = false,
  }) {
    return generateFirestoreTask(
      i,
      commitSha: commit,
      status: status,
      attempts: attempts,
      bringup: bringup,
    );
  }

  /// A write that the server makes: Firestore records its time.
  Future<void> write(Task task) async {
    await stored.batchWriteDocuments(
      BatchWriteRequest(writes: documentsToWrites([task])),
      kDatabase,
    );
  }

  /// A write behind the back of the server: no time is recorded, so nothing
  /// but the tasks themselves tells that they have changed.
  void writeUnseen(Task task) => stored.putDocument(task);

  /// What a row says of each task: its name and its status.
  List<String> shown(Uint8List tasksJson) {
    return [
      for (final task in json.decode(utf8.decode(tasksJson)) as List<Object?>)
        if (task case {
          'BuilderName': final String name,
          'Status': final String status,
        })
          '$name $status',
    ];
  }

  Future<List<List<String>>> tasksOf(
    List<String> commits, {
    Duration? maxAge,
    bool rebuild = false,
  }) async {
    final found = await rows.tasksJsonOf(
      commits,
      maxAge: maxAge,
      rebuild: rebuild,
    );
    return [...found.map(shown)];
  }

  /// The first run of the job, which finds nothing to do. From here on rows
  /// are used.
  Future<void> begin() async {
    expect(await rows.refresh(), (
      newGeneration: true,
      tasksChanged: 0,
      rowsRebuilt: 0,
    ));
    cache.log.clear();
  }

  /// Lets [count] minutes pass, with the job running once in each.
  Future<void> minutes(int count) async {
    for (var i = 0; i < count; i++) {
      tick(oneMinute);
      await rows.refresh();
    }
  }

  /// Where the job has got to, as it is in the cache.
  Future<({String generation, DateTime since})?> position() async {
    return _positionIn(cache);
  }

  /// The key of the row of [commit].
  Future<String> keyOf(String commit) async {
    return '${StatusRowCache.format}/row/${(await position())!.generation}/$commit';
  }

  const tasksOfA = ['task1 Succeeded', 'task2 Succeeded'];
  const tasksOfB = ['task1 In Progress'];
  const noTasks = <String>[];

  setUp(() async {
    now = DateTime.utc(2026, 12, 17, 12);
    stored = FakeFirestoreService()..now = () => now;
    firestore = _WatchedFirestore(stored);
    cache = _RecordingCache();
    config = FakeConfig(dynamicConfig: DynamicConfig(statusRowCache: true));
    rows = StatusRowCache(
      cache: cache,
      firestore: firestore,
      config: config,
      now: () => now,
    );

    await write(task('a', 1, TaskStatus.succeeded));
    // A task that failed and was run again.
    await write(task('a', 2, TaskStatus.failed));
    await write(task('a', 2, TaskStatus.succeeded, attempts: 2));
    await write(task('b', 1, TaskStatus.inProgress));
    // And a commit, c, that has no tasks.

    // Long enough ago for the job not to look at any of this.
    tick(oneMinute);
  });

  group('reading rows', () {
    test(
      'reads Firestore and stores nothing while the job has never run',
      () async {
        expect(await tasksOf(['a', 'b']), [tasksOfA, tasksOfB]);
        expect(await tasksOf(['a']), [tasksOfA]);

        expect(firestore.read, ['a', 'b', 'a']);
        expect(cache.written, isEmpty);
      },
    );

    test('builds a missing row from Firestore, stores it, and then serves '
        'it from the cache', () async {
      await begin();

      expect(await tasksOf(['a', 'b', 'c']), [tasksOfA, tasksOfB, noTasks]);
      expect(firestore.read, unorderedEquals(['a', 'b', 'c']));
      expect(
        cache.written,
        unorderedEquals([
          for (final commit in ['a', 'b', 'c'])
            'setIfNotExists ${await keyOf(commit)}',
        ]),
      );

      // So that nothing but the row says what the row says.
      writeUnseen(task('a', 1, TaskStatus.failed));

      expect(await tasksOf(['c', 'a']), [noTasks, tasksOfA]);
      expect(firestore.read, hasLength(3));
    });

    test('builds only the rows that are missing', () async {
      await begin();
      await tasksOf(['a']);

      expect(await tasksOf(['b', 'a']), [tasksOfB, tasksOfA]);
      expect(firestore.read, ['a', 'b']);
    });

    test('fetches all rows in one cache round trip', () async {
      await begin();

      await tasksOf(['a', 'b', 'c']);

      expect(cache.log.where((entry) => entry.startsWith('get')), [
        'get ${StatusRowCache.format}/checkpoint',
        'getAll 3',
      ]);
    });

    test('builds missing rows concurrently', () async {
      await begin();
      final answers = [
        for (final commit in 'abc'.split('')) firestore.hold(commit),
      ];

      final asked = tasksOf(['a', 'b', 'c']);
      await pumpEventQueue();

      // No answer has come yet, and every commit has been asked about.
      expect(firestore.read, unorderedEquals(['a', 'b', 'c']));
      for (final answer in answers.reversed) {
        answer.complete();
      }
      expect(await asked, [tasksOfA, tasksOfB, noTasks]);
    });

    test('returns the per-task summary for the tree status', () async {
      await write(task('b', 2, TaskStatus.failed, bringup: true));
      tick(oneMinute);
      await begin();

      for (final from in ['Firestore', 'the cache']) {
        final [a, b, c] = await rows.outcomesOf(['a', 'b', 'c']);
        expect(
          [for (final outcome in a) _describe(outcome)],
          ['task1 counts succeeded', 'task2 counts succeeded'],
          reason: 'from $from',
        );
        expect(
          [for (final outcome in b) _describe(outcome)],
          ['task1 counts', 'task2 failed last'],
          reason: 'from $from',
        );
        expect(c, isEmpty);
      }
      expect(firestore.read, hasLength(3));
    });

    test('fails when the tasks cannot be read from Firestore', () async {
      await begin();
      firestore.failure = StateError('Firestore is down');

      // With the cause in what is thrown: that is all the log and the error
      // response have to go on.
      await expectLater(
        tasksOf(['a', 'b']),
        throwsA(
          predicate<Object>(
            (error) => '$error'.contains('Firestore is down'),
            'names the cause',
          ),
        ),
      );
      expect(cache.written, isEmpty);
    });

    test('rebuilds a row that is older than maxAge', () async {
      await begin();
      await tasksOf(['a']);
      writeUnseen(task('a', 1, TaskStatus.failed));
      const changed = ['task1 Failed', 'task2 Succeeded'];

      // Not in the first two thirds of that time.
      await minutes(recheckAfter.inMinutes * 2 ~/ 3);
      expect(await tasksOf(['a'], maxAge: recheckAfter), [tasksOfA]);

      await minutes(recheckAfter.inMinutes ~/ 3);
      tick(oneMs);
      // Not for a request that does not ask.
      expect(await tasksOf(['a']), [tasksOfA]);
      expect(firestore.read, ['a']);

      cache.log.clear();
      expect(await tasksOf(['a'], maxAge: recheckAfter), [changed]);
      expect(firestore.read, ['a', 'a']);
      // In place of the one that was there.
      expect(cache.written, ['set ${await keyOf('a')}']);

      // And is as old as that from then on.
      expect(await tasksOf(['a']), [changed]);
      await minutes(recheckAfter.inMinutes * 2 ~/ 3);
      expect(await tasksOf(['a'], maxAge: recheckAfter), [changed]);
      expect(firestore.read, ['a', 'a']);
    });

    test('spreads the rebuilds of rows that were built together over '
        'several requests', () async {
      final commits = [for (var i = 0; i < 30; i++) 'commit$i'];
      for (final commit in commits) {
        await write(task(commit, 1, TaskStatus.succeeded));
      }
      tick(oneMinute);
      await begin();
      await tasksOf(commits);
      firestore.read.clear();

      // A request each minute, as for the first page of the dashboard.
      final madeAgain = <int>[];
      for (var minute = 1; minute <= recheckAfter.inMinutes + 1; minute++) {
        await minutes(1);
        await tasksOf(commits, maxAge: recheckAfter);
        madeAgain.add(firestore.read.length);
        firestore.read.clear();
      }

      final early = recheckAfter.inMinutes * 2 ~/ 3;
      expect(madeAgain.take(early), everyElement(0));
      // Every row once, by the time it may be no older; no request has many
      // of them.
      expect(madeAgain.skip(early).reduce((a, b) => a + b), commits.length);
      expect(madeAgain, everyElement(lessThanOrEqualTo(commits.length ~/ 3)));
    });

    test('rebuilds every row when rebuild is set', () async {
      await begin();
      await tasksOf(['a', 'b']);
      writeUnseen(task('a', 1, TaskStatus.failed));
      cache.log.clear();

      expect(await tasksOf(['a', 'b'], rebuild: true), [
        ['task1 Failed', 'task2 Succeeded'],
        tasksOfB,
      ]);
      expect(
        cache.written,
        unorderedEquals(['set ${await keyOf('a')}', 'set ${await keyOf('b')}']),
      );
      expect(await tasksOf(['a']), [
        ['task1 Failed', 'task2 Succeeded'],
      ]);
    });

    test(
      'does not store a row that was built after the store deadline',
      () async {
        await begin();

        final late = firestore.hold('a');
        final askedLate = tasksOf(['a']);
        await pumpEventQueue();
        tick(storeDeadline + oneMs);
        late.complete();
        // The request is answered all the same.
        expect(await askedLate, [tasksOfA]);
        expect(cache.written, isEmpty);

        final inTime = firestore.hold('a');
        final askedInTime = tasksOf(['a']);
        await pumpEventQueue();
        tick(storeDeadline);
        inTime.complete();
        expect(await askedInTime, [tasksOfA]);
        expect(cache.written, ['setIfNotExists ${await keyOf('a')}']);
      },
    );

    test(
      'does not overwrite a row that the job stored in the meantime',
      () async {
        await begin();

        // A request reads the tasks as they are, and its answer is on its way.
        final answer = firestore.hold('a');
        final asked = tasksOf(['a']);
        await pumpEventQueue();

        tick(oneSecond);
        await write(task('a', 1, TaskStatus.failed));
        tick(oneSecond);
        expect(await rows.refresh(), (
          newGeneration: false,
          tasksChanged: 1,
          rowsRebuilt: 1,
        ));

        answer.complete();
        expect(await asked, [tasksOfA]);
        expect(await tasksOf(['a']), [
          ['task1 Failed', 'task2 Succeeded'],
        ]);
      },
    );

    test('has a stale row, stored by a slow request over the row of the job, '
        'rebuilt by the next job run', () async {
      await begin();
      await tasksOf(['a']);
      await minutes(recheckAfter.inMinutes + 1);

      // A request finds the row too old, and reads the tasks as they are.
      final answer = firestore.hold('a');
      final asked = tasksOf(['a'], maxAge: recheckAfter);
      await pumpEventQueue();

      tick(oneSecond);
      await write(task('a', 1, TaskStatus.failed));
      tick(oneSecond);
      await rows.refresh();

      // The request keeps what it read, the last moment that it may.
      tick(storeDeadline - const Duration(seconds: 2));
      answer.complete();
      expect(await asked, [tasksOfA]);

      // The job looks at the write again.
      tick(overlap - storeDeadline - oneSecond);
      expect(await rows.refresh(), (
        newGeneration: false,
        tasksChanged: 1,
        rowsRebuilt: 1,
      ));
      expect(await tasksOf(['a']), [
        ['task1 Failed', 'task2 Succeeded'],
      ]);
    });

    test(
      'logs how many rows came from the cache and how long it took',
      () async {
        await begin();
        await tasksOf(['a']);

        await tasksOf(['a', 'b', 'c']);

        expect(
          log,
          bufferedLoggerOf(
            containsOnce(
              logThat(
                message: matches(
                  RegExp(
                    r'^Status rows for 3 commits: 1 from the cache, 2 rebuilt '
                    r'from Firestore, in \d+ ms \(cache lookup \d+ ms\)$',
                  ),
                ),
                severity: atMostInfo,
              ),
            ),
          ),
        );
      },
    );

    test('logs that rows are not used while the job is not running', () async {
      await tasksOf(['a']);

      expect(
        log,
        bufferedLoggerOf(
          containsOnce(
            logThat(
              message: equals(
                'Status rows not used for 1 commits: the refresh job has not '
                'completed a run in the last 5 minutes',
              ),
              severity: atMostInfo,
            ),
          ),
        ),
      );
    });

    test(
      'ignores the rows once the job has not run within the job timeout',
      () async {
        await begin();
        await tasksOf(['a']);
        writeUnseen(task('a', 1, TaskStatus.failed));
        cache.log.clear();

        tick(jobTimeout);
        expect(await tasksOf(['a']), [tasksOfA]);

        tick(oneMs);
        expect(await tasksOf(['a']), [
          ['task1 Failed', 'task2 Succeeded'],
        ]);
        expect(await tasksOf(['a']), [
          ['task1 Failed', 'task2 Succeeded'],
        ]);
        // As without rows: read each time, and nothing kept.
        expect(firestore.read, ['a', 'a', 'a']);
        expect(cache.written, isEmpty);
      },
    );

    group('an unreadable row', () {
      final good = StatusRow.of([
        task('a', 1, TaskStatus.succeeded),
      ], builtAt: DateTime.utc(2026, 12, 17, 12));

      Uint8List entryWith({String? time, String? length, List<int>? parts}) {
        final entry = good.toEntry(CacheService.inMemory());
        final timeEnd = entry.indexOf(0x0A);
        final lengthEnd = entry.indexOf(0x0A, timeEnd + 1);
        return Uint8List.fromList([
          ...utf8.encode(time ?? utf8.decode(entry.sublist(0, timeEnd))),
          0x0A,
          ...utf8.encode(
            length ?? utf8.decode(entry.sublist(timeEnd + 1, lengthEnd)),
          ),
          0x0A,
          ...parts ?? entry.sublist(lengthEnd + 1),
        ]);
      }

      final unreadable = <String, Uint8List>{
        'nothing': Uint8List(0),
        'not a row': utf8.encode('tasks of a'),
        'no length': utf8.encode('1797508800000\n'),
        'a time that is no number': entryWith(time: 'noon'),
        'a length that is no number': entryWith(length: 'long'),
        'a length below zero': entryWith(length: '-1'),
        'cut short': entryWith(length: '100000'),
        'compressed in an unknown way': entryWith(
          length: '3',
          parts: [9, 0x5B, 0x5D, 0, 0x5B, 0x5D],
        ),
        'outcomes that are not JSON': entryWith(
          length: '3',
          parts: [0, 0x5B, 0x5B, 0, 0x5B, 0x5D],
        ),
        'outcomes that are no list': entryWith(
          length: '3',
          parts: [0, 0x7B, 0x7D, 0, 0x5B, 0x5D],
        ),
        'an outcome that is no pair': entryWith(
          length: '4',
          parts: [0, 0x5B, 0x31, 0x5D, 0, 0x5B, 0x5D],
        ),
      };

      for (final MapEntry(key: what, value: entry) in unreadable.entries) {
        test('is rebuilt: $what', () async {
          await begin();
          await cache.set(
            StatusRowCache.subcacheName,
            await keyOf('a'),
            entry,
            ttl: StatusRowCache.rowTtl,
          );
          cache.log.clear();

          final [a] = await rows.outcomesOf(['a']);
          expect(a.map(_describe), [
            'task1 counts succeeded',
            'task2 counts succeeded',
          ]);
          expect(await tasksOf(['a']), [tasksOfA]);

          expect(firestore.read, ['a']);
          expect(cache.written, ['set ${await keyOf('a')}']);
        });
      }

      test('throws a FormatException, and a valid row does not', () {
        expect(
          () => StatusRow.fromEntry(unreadable['not a row']!),
          throwsFormatException,
        );
        final readable = StatusRow.fromEntry(entryWith());
        expect(shown(readable.tasksJson), ['task1 Succeeded']);
        expect(readable.outcomes.map(_describe), ['task1 counts succeeded']);
      });
    });

    group('when the cache fails', () {
      setUp(begin);

      test('to return rows, builds them from Firestore', () async {
        await tasksOf(['a']);
        cache.failure = (operation, _) => operation == 'getAll';

        expect(await tasksOf(['a', 'b']), [tasksOfA, tasksOfB]);
        expect(firestore.read, ['a', 'a', 'b']);
      });

      test('to store a row, still returns the row', () async {
        cache.failure = (operation, _) => operation.startsWith('set');

        expect(await tasksOf(['a', 'b']), [tasksOfA, tasksOfB]);
        expect(await tasksOf(['a', 'b']), [tasksOfA, tasksOfB]);
        expect(firestore.read, hasLength(4));
      });

      test('to return the checkpoint, reads Firestore', () async {
        await tasksOf(['a']);
        cache.failure = (operation, _) => operation == 'get';

        expect(await tasksOf(['a']), [tasksOfA]);
        expect(firestore.read, ['a', 'a']);
      });

      test('by throwing, still answers from Firestore', () async {
        await tasksOf(['a']);
        cache.throws = true;

        cache.failure = (operation, _) => operation == 'getAll';
        expect(await tasksOf(['a', 'b']), [tasksOfA, tasksOfB]);
        expect(firestore.read, ['a', 'a', 'b']);

        cache.failure = (operation, _) => operation.startsWith('set');
        expect(await tasksOf(['c'], rebuild: true), [noTasks]);
        expect(await tasksOf(['a'], rebuild: true), [tasksOfA]);

        cache.failure = (operation, _) => operation == 'get';
        expect(await tasksOf(['a']), [tasksOfA]);
        expect(firestore.read, ['a', 'a', 'b', 'c', 'a', 'a']);
      });

      test('and the checkpoint is malformed, reads Firestore', () async {
        await tasksOf(['a']);
        await cache.set(
          StatusRowCache.subcacheName,
          '${StatusRowCache.format}/checkpoint',
          utf8.encode('{"generation": 1}'),
        );

        expect(await tasksOf(['a']), [tasksOfA]);
        expect(firestore.read, ['a', 'a']);
      });
    });
  });

  group('the refresh job', () {
    const changedA = ['task1 Failed', 'task2 Succeeded'];

    test('logs what each run did and how long it took', () async {
      await begin();
      tick(oneSecond);
      await write(task('a', 1, TaskStatus.failed));
      tick(oneMinute);
      await rows.refresh();

      expect(
        log,
        bufferedLoggerOf(
          containsAllInOrder([
            logThat(
              message: matches(
                RegExp(
                  r'^Status row refresh: 0 tasks written since \S+, rebuilt 0 '
                  r'rows in \d+ ms \(started a new generation\)$',
                ),
              ),
            ),
            logThat(
              message: matches(
                RegExp(
                  r'^Status row refresh: 1 tasks written since '
                  r'2026-12-17T12:01:00\.000Z, rebuilt 1 rows in \d+ ms$',
                ),
              ),
            ),
          ]),
        ),
      );
    });

    test('does nothing while the flag is off', () async {
      config.dynamicConfig = DynamicConfig(statusRowCache: false);

      expect(rows.enabled, isFalse);
      expect(await rows.refresh(), isNull);
      expect(cache.log, isEmpty);
      expect(firestore.asked, 0);
    });

    test(
      'processes the writes of the last overlap period on its first run',
      () async {
        tick(-oneMinute);
        tick(overlap - oneMs);

        expect(await rows.refresh(), (
          newGeneration: true,
          tasksChanged: 4,
          rowsRebuilt: 2,
        ));
        expect(firestore.read, unorderedEquals(['a', 'b']));
        expect((await position())!.since, now);

        // And those rows are there.
        expect(await tasksOf(['a', 'b']), [tasksOfA, tasksOfB]);
        expect(firestore.read, hasLength(2));
      },
    );

    test('rebuilds the row of a commit whose task was written', () async {
      await begin();
      await tasksOf(['a', 'b']);
      firestore.read.clear();
      cache.log.clear();

      tick(oneSecond);
      await write(task('a', 1, TaskStatus.failed));
      // Before the job has run, the row is what it was.
      expect(await tasksOf(['a']), [tasksOfA]);

      tick(oneMinute);
      expect(await rows.refresh(), (
        newGeneration: false,
        tasksChanged: 1,
        rowsRebuilt: 1,
      ));
      expect(firestore.read, ['a']);
      expect(cache.written, [
        'set ${await keyOf('a')}',
        'set ${StatusRowCache.format}/checkpoint',
      ]);

      expect(await tasksOf(['a', 'b']), [changedA, tasksOfB]);
      expect(firestore.read, ['a']);
    });

    test(
      'rebuilds a row once even if several of its tasks were written',
      () async {
        await begin();
        tick(oneSecond);
        await write(task('a', 1, TaskStatus.failed));
        await write(task('a', 2, TaskStatus.failed, attempts: 3));
        await write(task('b', 1, TaskStatus.succeeded));
        await write(task('c', 1, TaskStatus.inProgress));

        tick(oneMinute);
        expect(await rows.refresh(), (
          newGeneration: false,
          tasksChanged: 4,
          rowsRebuilt: 3,
        ));
        expect(firestore.read, unorderedEquals(['a', 'b', 'c']));
        expect(firestore.asked, 2);
      },
    );

    test('reprocesses a write in every run that starts less than the '
        'overlap after it', () async {
      await begin();
      tick(oneSecond);
      await write(task('a', 1, TaskStatus.failed));

      // Each of these runs is told when the one before it started.
      Future<int> writesFound() async => (await rows.refresh())!.tasksChanged;

      tick(oneSecond);
      expect(await writesFound(), 1);
      tick(overlap - const Duration(seconds: 1, milliseconds: 1));
      expect(await writesFound(), 1);
      // The run before this one started just less than the overlap after
      // the write.
      tick(oneMinute);
      expect(await writesFound(), 1);
      tick(oneMinute);
      expect(await writesFound(), 0);
    });

    test('does not reprocess a write made at least the overlap before the '
        'previous run', () async {
      await begin();
      tick(oneSecond);
      await write(task('a', 1, TaskStatus.failed));
      tick(overlap);
      expect((await rows.refresh())!.tasksChanged, 1);

      tick(oneMinute);
      expect((await rows.refresh())!.tasksChanged, 0);
    });

    test(
      'resumes from the start of the previous run, not from its end',
      () async {
        await begin();
        tick(oneMinute);

        // The answer to what was written is a long time on its way.
        final answer = firestore.holdAsked();
        final run = rows.refresh();
        await pumpEventQueue();
        tick(oneSecond);
        await write(task('a', 1, TaskStatus.failed));
        tick(overlap);
        answer.complete();
        expect((await run)!.tasksChanged, 0);

        tick(oneMinute);
        expect((await rows.refresh())!.tasksChanged, 1);
      },
    );

    test('catches up after missed runs', () async {
      await begin();
      await tasksOf(['a', 'b']);
      for (final status in [TaskStatus.inProgress, TaskStatus.failed]) {
        tick(const Duration(minutes: 2));
        await write(task('a', 1, status));
      }
      await write(task('b', 1, TaskStatus.succeeded));

      tick(jobTimeout - const Duration(minutes: 4));
      expect(await rows.refresh(), (
        newGeneration: false,
        tasksChanged: 2,
        rowsRebuilt: 2,
      ));
      expect(await tasksOf(['a', 'b']), [
        changedA,
        ['task1 Succeeded'],
      ]);
    });

    test('starts a new generation after the job timeout', () async {
      await begin();
      await tasksOf(['a', 'b']);
      final before = await position();
      tick(oneSecond);
      await write(task('a', 1, TaskStatus.failed));
      writeUnseen(task('b', 1, TaskStatus.succeeded));
      firestore.read.clear();

      tick(jobTimeout + oneMs);
      expect(await rows.refresh(), (
        newGeneration: true,
        tasksChanged: 0,
        rowsRebuilt: 0,
      ));
      expect((await position())!.generation, isNot(before!.generation));
      expect((await position())!.since, now);

      // The rows from before are not used: not the one that a write was
      // missed for, and not any other.
      expect(await tasksOf(['a', 'b']), [
        changedA,
        ['task1 Succeeded'],
      ]);
      expect(firestore.read, unorderedEquals(['a', 'b']));
    });

    test('does not find a write that set no updateTimestamp', () async {
      await begin();
      await tasksOf(['a']);
      tick(oneSecond);
      writeUnseen(task('a', 1, TaskStatus.failed));
      writeUnseen(task('d', 1, TaskStatus.failed));

      tick(oneMinute);
      expect(await rows.refresh(), (
        newGeneration: false,
        tasksChanged: 0,
        rowsRebuilt: 0,
      ));
      expect(await tasksOf(['a']), [tasksOfA]);
    });

    test('does not run concurrently with itself', () async {
      await begin();
      tick(oneSecond);
      await write(task('a', 1, TaskStatus.failed));
      tick(oneSecond);

      final answer = firestore.hold('a');
      final first = rows.refresh();
      await pumpEventQueue();
      expect(await rows.refresh(), isNull);
      expect(firestore.asked, 2);

      answer.complete();
      expect((await first)!.rowsRebuilt, 1);
      expect(cache.locked.toSet(), {'status_rows/1/refresh'});

      // And the next one runs.
      tick(oneMinute);
      expect(await rows.refresh(), isNotNull);
    });

    group('a run that fails', () {
      late ({String generation, DateTime since}) before;

      setUp(() async {
        await begin();
        await tasksOf(['a']);
        before = (await position())!;
        tick(oneSecond);
        await write(task('a', 1, TaskStatus.failed));
        tick(oneMinute);
      });

      /// The next run looks at the same writes again, and the row is made.
      Future<void> expectMadeByNextRun() async {
        expect(await position(), before);
        firestore.failure = null;
        cache.failure = null;

        tick(oneMinute);
        expect(await rows.refresh(), (
          newGeneration: false,
          tasksChanged: 1,
          rowsRebuilt: 1,
        ));
        expect(await tasksOf(['a']), [changedA]);
      }

      test('to query Firestore is retried by the next run', () async {
        firestore.failure = StateError('Firestore is down');

        await expectLater(rows.refresh(), throwsStateError);
        await expectMadeByNextRun();
      });

      test('to store a row is retried by the next run', () async {
        cache.failure = (operation, key) =>
            operation == 'set' && key.contains('/row/');

        await expectLater(rows.refresh(), throwsStateError);
        await expectMadeByNextRun();
      });

      test(
        'to store a row before the deadline is retried by the next run',
        () async {
          final answer = firestore.hold('a');
          final run = rows.refresh();
          await pumpEventQueue();
          tick(storeDeadline + oneMs);
          answer.complete();

          await expectLater(run, throwsStateError);
          expect(await tasksOf(['a']), [tasksOfA]);
          await expectMadeByNextRun();
        },
      );

      test('to store the checkpoint is retried by the next run', () async {
        cache.failure = (operation, key) =>
            operation == 'set' && key.endsWith('/checkpoint');

        await expectLater(rows.refresh(), throwsStateError);
        // The row was made all the same.
        expect(await tasksOf(['a']), [changedA]);
        await expectMadeByNextRun();
      });

      test('releases the lock', () async {
        firestore.failure = StateError('Firestore is down');
        await expectLater(rows.refresh(), throwsStateError);
        firestore.failure = null;

        expect(await rows.refresh(), isNotNull);
      });
    });

    test('stores rows and the checkpoint with a 30-day TTL, under keys '
        'that include the format', () async {
      tick(-oneMinute);
      await rows.refresh();
      await tasksOf(['a', 'c']);
      tick(oneSecond);
      await write(task('c', 1, TaskStatus.failed));
      await minutes(recheckAfter.inMinutes + 1);
      await tasksOf(['a'], maxAge: recheckAfter);

      final generation = (await position())!.generation;
      expect(generation, matches(RegExp(r'^[0-9a-z]+-[0-9a-z]+$')));
      expect(StatusRowCache.subcacheName, 'status_rows');
      expect(
        {for (final (key, _) in cache.ttls) key},
        unorderedEquals([
          '1/checkpoint',
          '1/row/$generation/a',
          '1/row/$generation/b',
          '1/row/$generation/c',
        ]),
      );
      // Whoever wrote them, and whether or not there was one before.
      expect(
        {for (final (_, ttl) in cache.ttls) ttl},
        {const Duration(days: 30)},
      );
    });
  });

  group('randomized sequences of events', () {
    test('every cached row contains every write older than the overlap '
        'before the last job run', () async {
      for (var seed = 0; seed < 300; seed++) {
        await _World(seed).run();
      }
    });
  });

  group('StatusRow', () {
    final builtAt = DateTime.utc(2026, 12, 17, 12, 0, 0, 123);
    final tasks = [
      generateFirestoreTask(3, name: 'Windows build', commitSha: 'abc123'),
      // A task that failed and is being run again, the newest first, as
      // Firestore returns them.
      generateFirestoreTask(
        2,
        name: 'Mac "tool" tests \u00fc',
        commitSha: 'abc123',
        status: TaskStatus.inProgress,
        attempts: 2,
        buildNumber: 13,
        bringup: true,
        created: DateTime.utc(2026, 12, 17, 9),
        started: DateTime.utc(2026, 12, 17, 9, 1),
      ),
      generateFirestoreTask(
        2,
        name: 'Mac "tool" tests \u00fc',
        commitSha: 'abc123',
        status: TaskStatus.failed,
        buildNumber: 12,
        created: DateTime.utc(2026, 12, 17, 8),
        started: DateTime.utc(2026, 12, 17, 8, 1),
        ended: DateTime.utc(2026, 12, 17, 8, 30),
      ),
      generateFirestoreTask(
        1,
        name: 'Linux analyze',
        commitSha: 'abc123',
        status: TaskStatus.succeeded,
        buildNumber: 11,
        bringup: true,
        created: DateTime.utc(2026, 12, 17, 8),
        started: DateTime.utc(2026, 12, 17, 8, 1),
        ended: DateTime.utc(2026, 12, 17, 8, 5),
      ),
    ];

    test('encodes tasks exactly as get-status returns them. If this '
        'changes, increment StatusRowCache.format: rows already in the '
        'cache use the old encoding for up to 30 days', () {
      expect(StatusRowCache.format, 1);
      expect(
        utf8.decode(StatusRow.of(tasks, builtAt: builtAt).tasksJson),
        '['
        '{"CreateTimestamp":0,"StartTimestamp":0,"EndTimestamp":0,'
        '"Attempts":1,"IsBringup":false,"IsFlaky":false,"Status":"New",'
        '"BuildNumberList":[],"BuilderName":"Windows build",'
        '"LastAttemptFailed":false,"CurrentBuildNumber":null},'
        '{"CreateTimestamp":1797498000000,"StartTimestamp":1797498060000,'
        '"EndTimestamp":0,"Attempts":2,"IsBringup":true,"IsFlaky":true,'
        '"Status":"In Progress","BuildNumberList":[12,13],'
        '"BuilderName":"Mac \\"tool\\" tests \u00fc",'
        '"LastAttemptFailed":true,"CurrentBuildNumber":13},'
        '{"CreateTimestamp":1797494400000,"StartTimestamp":1797494460000,'
        '"EndTimestamp":1797494700000,"Attempts":1,"IsBringup":true,'
        '"IsFlaky":false,"Status":"Succeeded","BuildNumberList":[11],'
        '"BuilderName":"Linux analyze","LastAttemptFailed":false,'
        '"CurrentBuildNumber":11}'
        ']',
      );
    });

    test('includes the per-task summary for the tree status', () {
      expect(StatusRow.of(tasks, builtAt: builtAt).outcomes.map(_describe), [
        'Windows build counts',
        // It counts although its latest attempt is marked as bringup: not
        // every one of them is.
        'Mac "tool" tests \u00fc counts failed last',
        'Linux analyze succeeded',
      ]);
      expect(
        TaskOutcome.listOf(tasks).map(_describe),
        StatusRow.of(tasks, builtAt: builtAt).outcomes.map(_describe),
      );
    });

    for (final (how, cache) in [
      ('as it is', CacheService.inMemory()),
      ('compressed', RedisCacheService()),
    ]) {
      test('round-trips through toEntry and fromEntry, $how', () {
        final row = StatusRow.of(tasks, builtAt: builtAt);
        final entry = row.toEntry(cache);

        final read = StatusRow.fromEntry(entry);
        expect(read.builtAt.isAtSameMomentAs(builtAt), isTrue);
        expect(read.tasksJson, row.tasksJson);
        expect(read.outcomes.map(_describe), row.outcomes.map(_describe));
        // And written as it was read.
        expect(read.toEntry(cache), entry);
      });
    }

    test('is encoded as the build time, the length of the outcomes, the '
        'outcomes, then the tasks', () {
      final entry = StatusRow.of(
        tasks,
        builtAt: builtAt,
      ).toEntry(CacheService.inMemory());
      final outcomes = utf8.encode(
        '[["Windows build",1],'
        '["Mac \\"tool\\" tests \u00fc",3],'
        '["Linux analyze",4]]',
      );

      final front = [
        ...utf8.encode('${builtAt.millisecondsSinceEpoch}\n'),
        ...utf8.encode('${outcomes.length + 1}\n'),
        // A value that was not compressed starts with a zero.
        0,
        ...outcomes,
      ];

      expect(entry.sublist(0, front.length), front);
      // And after it the tasks, not compressed either.
      expect(entry.sublist(front.length, front.length + 3), [0, 0x5B, 0x7B]);
    });

    test('of a commit without tasks is empty', () {
      final row = StatusRow.fromEntry(
        StatusRow.of(const [], builtAt: builtAt).toEntry(RedisCacheService()),
      );
      expect(utf8.decode(row.tasksJson), '[]');
      expect(row.outcomes, isEmpty);
    });
  });
}

/// Where the job has got to, as it is in [cache]. The time is in UTC, as
/// the times of the tests are.
Future<({String generation, DateTime since})?> _positionIn(
  _RecordingCache cache,
) async {
  final bytes = await cache.peek('${StatusRowCache.format}/checkpoint');
  if (bytes == null) {
    return null;
  }
  return switch (json.decode(utf8.decode(bytes))) {
    {'generation': final String generation, 'since': final int since} => (
      generation: generation,
      since: DateTime.fromMillisecondsSinceEpoch(since, isUtc: true),
    ),
    final other => throw StateError('Not where the job has got to: $other'),
  };
}

String _describe(TaskOutcome outcome) {
  return [
    outcome.name,
    if (outcome.counts) 'counts',
    if (outcome.lastCompletedAttemptWasFailure) 'failed last',
    if (outcome.succeeded) 'succeeded',
  ].join(' ');
}

/// Firestore as the rows read it: what a [FakeFirestoreService] has, with
/// the queries for tasks recorded, and held up or failed when a test says so.
final class _WatchedFirestore
    with FirestoreQueries
    implements FirestoreService {
  _WatchedFirestore(this._stored);

  final FakeFirestoreService _stored;

  /// The commits whose tasks were read, in that order.
  final List<String> read = [];

  /// How many times was asked which tasks were written.
  int asked = 0;

  /// What every query for tasks fails with, if anything.
  Object? failure;

  final _held = <String, Completer<void>>{};

  /// Has the next answer about the tasks of [commit] wait, after the tasks
  /// were read, until the result is completed.
  Completer<void> hold(String commit) => _held[commit] = Completer<void>();

  /// Lets go of a [hold] that no query has met. Returns whether there was
  /// one.
  bool release(String commit) => _held.remove(commit) != null;

  Completer<void>? _heldAsked;

  /// Has the next answer about which tasks were written wait, after Firestore
  /// was asked, until the result is completed.
  Completer<void> holdAsked() => _heldAsked = Completer<void>();

  @override
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    Transaction? transaction,
  }) async {
    final answer = await _stored.query(
      collectionId,
      filterMap,
      limit: limit,
      orderMap: orderMap,
      compositeFilterOp: compositeFilterOp,
      transaction: transaction,
    );
    if (collectionId == kTaskCollectionId) {
      if (filterMap['${Task.fieldCommitSha} ='] case final String commit) {
        read.add(commit);
        await _held.remove(commit)?.future;
      } else {
        asked++;
        final held = _heldAsked;
        _heldAsked = null;
        await held?.future;
      }
      if (failure case final failure?) {
        throw failure;
      }
    }
    return answer;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A cache that records what it is asked, and fails when a test says so, in
/// the way that the cache of the server does: without throwing.
final class _RecordingCache extends InMemoryCacheService {
  _RecordingCache() : super(maxEntries: 100000);

  /// Every operation, with its key in the subcache of the rows.
  final List<String> log = [];

  /// The writes among [log].
  Iterable<String> get written => log.where((entry) => entry.startsWith('set'));

  /// Every key that was written, with how long it is kept.
  final List<(String, Duration)> ttls = [];

  /// The locks that were asked for.
  final List<String> locked = [];

  /// Whether an operation on a key is to fail.
  bool Function(String operation, String key)? failure;

  /// Whether an operation that fails throws, which the cache of the server
  /// does not do.
  bool throws = false;

  bool _fails(String operation, String key) {
    final fails = failure?.call(operation, key) ?? false;
    if (fails && throws) {
      throw StateError('The cache is down');
    }
    return fails;
  }

  /// What is under [key], without a trace in [log].
  Future<Uint8List?> peek(String key) {
    return super.get(StatusRowCache.subcacheName, key);
  }

  @override
  Future<Uint8List?> get(String subcacheName, String key) async {
    expect(subcacheName, StatusRowCache.subcacheName);
    log.add('get $key');
    return _fails('get', key) ? null : super.get(subcacheName, key);
  }

  @override
  Future<List<Uint8List?>> getAll(String subcacheName, List<String> keys) {
    expect(subcacheName, StatusRowCache.subcacheName);
    log.add('getAll ${keys.length}');
    if (_fails('getAll', keys.join(' '))) {
      return Future.value(List.filled(keys.length, null));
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
    expect(subcacheName, StatusRowCache.subcacheName);
    log.add('set $key');
    if (_fails('set', key)) {
      return null;
    }
    ttls.add((key, ttl));
    return super.set(subcacheName, key, value, ttl: ttl);
  }

  @override
  Future<bool> setIfNotExists(
    String subcacheName,
    String key,
    Uint8List value, {
    Duration ttl = const Duration(minutes: 1),
  }) async {
    expect(subcacheName, StatusRowCache.subcacheName);
    log.add('setIfNotExists $key');
    if (_fails('setIfNotExists', key)) {
      return false;
    }
    ttls.add((key, ttl));
    return super.setIfNotExists(subcacheName, key, value, ttl: ttl);
  }

  @override
  Future<void> purge(String subcacheName, String key) {
    log.add('purge $key');
    return super.purge(subcacheName, key);
  }

  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) {
    locked.add(key);
    expect(retries, 0, reason: 'a run does not wait for another');
    return super.tryLock(key, block, ttl, retries);
  }
}

/// Three instances of the server, a Firestore and a cache, and things that
/// happen to them in an order that is drawn at random: writes, runs of the
/// job, requests whose answers from Firestore take their time, and time
/// passing.
///
/// After each of them, every row that is in the cache has every write that
/// the job has had its last look at: every write that was made more than
/// the overlap before the last run of the job started.
final class _World {
  _World(this.seed) : random = Random(seed) {
    stored.now = () => now;
    instances = [
      // The clocks of the instances are not quite Firestore's.
      for (final ahead in const [-3, 0, 3])
        StatusRowCache(
          cache: cache,
          firestore: firestore,
          config: FakeConfig(
            dynamicConfig: DynamicConfig(statusRowCache: true),
          ),
          now: () => now.add(Duration(seconds: ahead)),
        ),
    ];
  }

  final int seed;
  final Random random;
  DateTime now = DateTime.utc(2026, 12, 17, 12);
  final stored = FakeFirestoreService();
  late final firestore = _WatchedFirestore(stored);
  final cache = _RecordingCache();
  late final List<StatusRowCache> instances;

  static const commits = ['a', 'b', 'c'];

  /// When each write to the task of a commit was made. The number of the
  /// build of the task is the number of writes so far, so that the tasks
  /// tell how many of the writes they have.
  final written = {for (final commit in commits) commit: <DateTime>[]};

  /// The requests that are waiting for Firestore.
  final waiting = <_Request>[];

  String get _where => 'seed $seed at $now';

  Future<void> run() async {
    for (var step = 0; step < 60; step++) {
      switch (random.nextInt(10)) {
        case 0 || 1 || 2:
          await _write();
        case 3 || 4:
          await _runJob();
        case 5 || 6:
          await _ask();
        case 7:
          await _answer();
        default:
          _pass();
      }
      await _check();
    }

    // In the end, when nothing is written any more, every row has every
    // write.
    while (waiting.isNotEmpty) {
      await _answer();
    }
    now = now.add(StatusRowCache.overlap + const Duration(seconds: 10));
    await _runJob();
    await _check(all: true);
  }

  void _pass() {
    // Now and then for longer than the job may be silent.
    now = now.add(
      random.nextInt(40) == 0
          ? StatusRowCache.jobTimeout + const Duration(seconds: 1)
          : Duration(milliseconds: random.nextInt(25000)),
    );
  }

  Future<void> _write() async {
    final commit = commits[random.nextInt(commits.length)];
    written[commit]!.add(now);
    await stored.batchWriteDocuments(
      BatchWriteRequest(
        writes: documentsToWrites([
          generateFirestoreTask(
            1,
            commitSha: commit,
            buildNumber: written[commit]!.length,
          ),
        ]),
      ),
      kDatabase,
    );
  }

  Future<void> _runJob() async {
    await instances[random.nextInt(instances.length)].refresh();
  }

  Future<void> _ask() async {
    final asked = [
      for (final commit in commits)
        if (random.nextBool()) commit,
    ];
    final atLeast = await _atLeast();
    final answers = {
      for (final commit in asked) commit: firestore.hold(commit),
    };
    final how = random.nextInt(3);
    final rows = instances[random.nextInt(instances.length)].tasksJsonOf(
      asked,
      maxAge: how == 1 ? StatusRowCache.recheckAfter : null,
      rebuild: how == 2,
    );
    await pumpEventQueue();
    // Not every commit was read from Firestore.
    answers.removeWhere((commit, _) => firestore.release(commit));
    waiting.add(_Request(asked, rows, answers.values.toList(), atLeast));
    if (answers.isEmpty) {
      await _answer(waiting.last);
    }
  }

  Future<void> _answer([_Request? request]) async {
    if (waiting.isEmpty) {
      return;
    }
    request ??= waiting[random.nextInt(waiting.length)];
    waiting.remove(request);
    for (final answer in request.answers) {
      answer.complete();
    }
    final rows = await request.rows;
    for (final (index, commit) in request.commits.indexed) {
      expect(
        _writesIn(rows[index]),
        inInclusiveRange(request.atLeast[commit]!, written[commit]!.length),
        reason: 'what a request was given of $commit, $_where',
      );
    }
  }

  /// How many of the writes to each commit a row must have: all, where rows
  /// are not used.
  Future<Map<String, int>> _atLeast({bool all = false}) async {
    final lastLook = (await _positionIn(
      cache,
    ))?.since.subtract(StatusRowCache.overlap);
    return {
      for (final commit in commits)
        commit: lastLook == null || all
            ? written[commit]!.length
            : written[commit]!.where((at) => !at.isAfter(lastLook)).length,
    };
  }

  Future<void> _check({bool all = false}) async {
    final position = await _positionIn(cache);
    if (position == null) {
      return;
    }
    final generation = position.generation;
    final atLeast = await _atLeast(all: all);
    for (final commit in commits) {
      final entry = await cache.peek(
        '${StatusRowCache.format}/row/$generation/$commit',
      );
      if (entry == null) {
        continue;
      }
      expect(
        _writesIn(StatusRow.fromEntry(entry).tasksJson),
        inInclusiveRange(atLeast[commit]!, written[commit]!.length),
        reason: 'the row of $commit, $_where',
      );
    }
  }

  /// How many of the writes to a commit the JSON of its tasks has.
  static int _writesIn(Uint8List tasksJson) {
    return switch (json.decode(utf8.decode(tasksJson))) {
      [] => 0,
      [{'CurrentBuildNumber': final int number}] => number,
      final other => throw StateError('Not the tasks of a commit: $other'),
    };
  }
}

final class _Request {
  _Request(this.commits, this.rows, this.answers, this.atLeast);

  final List<String> commits;
  final Future<List<Uint8List>> rows;
  final List<Completer<void>> answers;
  final Map<String, int> atLeast;
}

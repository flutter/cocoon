// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/task.dart';
import 'package:cocoon_service/src/request_handlers/get_status.dart';
import 'package:cocoon_service/src/request_handling/cache_request_handler.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/request_handling/http_io.dart';
import 'package:cocoon_service/src/request_handling/http_utils.dart'
    show kContentTypeJson;
import 'package:cocoon_service/src/service/build_status_provider/commit_tasks_status.dart';
import 'package:cocoon_service/src/service/build_status_service.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/status_row_cache.dart';
import 'package:googleapis/firestore/v1.dart' show BatchWriteRequest;
import 'package:test/test.dart';

import '../src/request_handling/request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late FakeBuildStatusService buildStatusService;
  late RequestHandlerTester tester;
  late GetStatus handler;
  late FakeFirestoreService firestore;

  final commit1 = generateFirestoreCommit(1);
  final commit2 = generateFirestoreCommit(2);

  Future<T?> decodeHandlerBody<T>() async {
    final body = await tester.get(handler);
    return await utf8.decoder
            .bind(body.body as Stream<List<int>>)
            .transform(json.decoder)
            .single
        as T?;
  }

  setUp(() {
    firestore = FakeFirestoreService();

    firestore.putDocument(commit1);
    firestore.putDocument(commit2);

    tester = RequestHandlerTester();
    buildStatusService = FakeBuildStatusService(commitTasksStatuses: []);
    handler = GetStatus(
      config: FakeConfig(),
      buildStatusService: buildStatusService,
      firestore: firestore,
    );
  });

  test('no statuses', () async {
    tester.request = FakeHttpRequest(
      queryParametersValue: {GetStatus.kLastCommitShaParam: commit1.sha},
    );

    final result = (await decodeHandlerBody<Map<String, Object?>>())!;
    expect(result, containsPair('Commits', isEmpty));
  });

  test('reports statuses without input commit SHA', () async {
    buildStatusService = FakeBuildStatusService(
      commitTasksStatuses: [
        CommitTasksStatus(generateFirestoreCommit(1, sha: commit1.sha), []),
        CommitTasksStatus(generateFirestoreCommit(2, sha: commit2.sha), []),
      ],
    );
    handler = GetStatus(
      config: FakeConfig(),
      buildStatusService: buildStatusService,
      firestore: firestore,
    );

    tester.request = FakeHttpRequest();
    final result = (await decodeHandlerBody<Map<String, Object?>>())!;
    expect(result, containsPair('Commits', hasLength(2)));
  });

  test('reports statuses with input commit SHA', () async {
    buildStatusService = FakeBuildStatusService(
      commitTasksStatuses: [
        // Newer
        CommitTasksStatus(
          generateFirestoreCommit(2, sha: commit2.sha, createTimestamp: 2),
          [],
        ),

        // Older
        CommitTasksStatus(
          generateFirestoreCommit(1, sha: commit1.sha, createTimestamp: 1),
          [],
        ),
      ],
    );
    handler = GetStatus(
      config: FakeConfig(),
      buildStatusService: buildStatusService,
      firestore: firestore,
    );

    tester.request = FakeHttpRequest(
      queryParametersValue: {GetStatus.kLastCommitShaParam: commit2.sha},
    );

    final result = (await decodeHandlerBody<Map<String, Object?>>())!;
    expect(
      result,
      containsPair('Commits', [
        {
          'Commit': {
            'FlutterRepositoryPath': 'flutter/flutter',
            'CreateTimestamp': 1,
            'Sha': commit1.sha,
            'Message': 'test message',
            'Author': {'Login': 'author', 'avatar_url': 'avatar'},
            'Branch': 'master',
          },
          'Tasks': <void>[],
        },
      ]),
    );
  });

  test('reports statuses with input branch', () async {
    buildStatusService = FakeBuildStatusService(
      commitTasksStatuses: [
        CommitTasksStatus(generateFirestoreCommit(1, sha: commit1.sha), [
          generateFirestoreTask(1),
        ]),
        CommitTasksStatus(generateFirestoreCommit(2, sha: commit2.sha), [
          generateFirestoreTask(1, bringup: true),
          generateFirestoreTask(
            2,
            bringup: true,
            status: TaskStatus.failed,
            attempts: 1,
            buildNumber: 123,
          ),
          generateFirestoreTask(
            2,
            bringup: true,
            status: TaskStatus.inProgress,
            attempts: 2,
            buildNumber: 456,
          ),
        ]),
      ],
    );
    handler = GetStatus(
      config: FakeConfig(),
      buildStatusService: buildStatusService,
      firestore: firestore,
    );

    tester.request = FakeHttpRequest(
      queryParametersValue: {GetStatus.kBranchParam: commit1.branch},
    );
    final result = (await decodeHandlerBody<Map<String, Object?>>())!;
    expect(
      result,
      containsPair('Commits', [
        {
          'Commit': {
            'FlutterRepositoryPath': 'flutter/flutter',
            'CreateTimestamp': 2,
            'Sha': '2',
            'Message': 'test message',
            'Author': {'Login': 'author', 'avatar_url': 'avatar'},
            'Branch': 'master',
          },
          'Tasks': [
            {
              'CreateTimestamp': 0,
              'StartTimestamp': 0,
              'EndTimestamp': 0,
              'Attempts': 1,
              'IsBringup': true,
              'IsFlaky': false,
              'Status': 'New',
              'BuildNumberList': <Object?>[],
              'BuilderName': 'task1',
              'LastAttemptFailed': false,
              'CurrentBuildNumber': null,
            },
            {
              'CreateTimestamp': 0,
              'StartTimestamp': 0,
              'EndTimestamp': 0,
              'Attempts': 2,
              'IsBringup': true,
              'IsFlaky': true,
              'Status': 'In Progress',
              'BuildNumberList': <Object?>[123, 456],
              'BuilderName': 'task2',
              'LastAttemptFailed': true,
              'CurrentBuildNumber': 456,
            },
          ],
        },
        {
          'Commit': {
            'FlutterRepositoryPath': 'flutter/flutter',
            'CreateTimestamp': 1,
            'Sha': '1',
            'Message': 'test message',
            'Author': {'Login': 'author', 'avatar_url': 'avatar'},
            'Branch': 'master',
          },
          'Tasks': [
            {
              'CreateTimestamp': 0,
              'StartTimestamp': 0,
              'EndTimestamp': 0,
              'Attempts': 1,
              'IsBringup': false,
              'IsFlaky': false,
              'Status': 'New',
              'BuildNumberList': <Object?>[],
              'BuilderName': 'task1',
              'LastAttemptFailed': false,
              'CurrentBuildNumber': null,
            },
          ],
        },
      ]),
    );
  });

  // Regression test for https://github.com/flutter/flutter/issues/171186.
  test('single failed attempt is not reported as flaky', () async {
    buildStatusService = FakeBuildStatusService(
      commitTasksStatuses: [
        CommitTasksStatus(generateFirestoreCommit(1, sha: commit1.sha), [
          generateFirestoreTask(1, status: TaskStatus.failed),
        ]),
      ],
    );
    handler = GetStatus(
      config: FakeConfig(),
      buildStatusService: buildStatusService,
      firestore: firestore,
    );

    tester.request = FakeHttpRequest(
      queryParametersValue: {GetStatus.kBranchParam: commit1.branch},
    );
    final result = (await decodeHandlerBody<Map<String, Object?>>())!;
    expect(
      result,
      containsPair('Commits', [
        {
          'Commit': {
            'FlutterRepositoryPath': 'flutter/flutter',
            'CreateTimestamp': 1,
            'Sha': '1',
            'Message': 'test message',
            'Author': {'Login': 'author', 'avatar_url': 'avatar'},
            'Branch': 'master',
          },
          'Tasks': [
            {
              'CreateTimestamp': 0,
              'StartTimestamp': 0,
              'EndTimestamp': 0,
              'Attempts': 1,
              'IsBringup': false,
              'IsFlaky': false,
              'Status': 'Failed',
              'BuildNumberList': <Object?>[],
              'BuilderName': 'task1',
              'LastAttemptFailed': true,
              'CurrentBuildNumber': null,
            },
          ],
        },
      ]),
    );
  });

  // Regression test for https://github.com/flutter/flutter/issues/198643.
  test('throws NotFoundException when lastCommitSha does not exist', () async {
    const missingSha = '9e8f8d0889ec04b54def0bf917321a27006623b0';
    tester.request = FakeHttpRequest(
      queryParametersValue: {GetStatus.kLastCommitShaParam: missingSha},
    );

    await expectLater(
      tester.get(handler),
      throwsA(
        isA<NotFoundException>().having(
          (e) => e.message,
          'message',
          'Not found: No commit "$missingSha" found',
        ),
      ),
    );
  });

  test(
    'returns 404 without logging errors when serviced with unknown lastCommitSha',
    () async {
      const missingSha = '9e8f8d0889ec04b54def0bf917321a27006623b0';
      final cachedHandler = CacheRequestHandler(
        cache: CacheService.inMemory(),
        config: FakeConfig(),
        delegate: handler,
      );
      final request = FakeHttpRequest(
        path: '/api/public/get-status',
        queryParametersValue: {GetStatus.kLastCommitShaParam: missingSha},
      );

      await cachedHandler.service(request.toRequest());

      expect(request.response.statusCode, HttpStatus.notFound);
      expect(log, hasNoWarningsOrHigher);
    },
  );

  test(
    'throws BadRequestException for empty or malformed lastCommitSha',
    () async {
      for (final invalidSha in [
        '',
        '../other/doc',
        'foo/bar',
        r'foo\bar',
        'not-hex!',
        'a' * 65,
      ]) {
        tester.request = FakeHttpRequest(
          queryParametersValue: {GetStatus.kLastCommitShaParam: invalidSha},
        );

        await expectLater(
          tester.get(handler),
          throwsA(isA<BadRequestException>()),
          reason: 'Expected "$invalidSha" to be rejected',
        );
      }
    },
  );

  group('with status rows', () {
    late DateTime now;
    late _CountingCache cache;

    final older = generateFirestoreCommit(1, sha: 'aaa111', createTimestamp: 1);
    final newer = generateFirestoreCommit(2, sha: 'bbb222', createTimestamp: 2);
    final newest = generateFirestoreCommit(
      3,
      sha: 'ccc333',
      createTimestamp: 3,
    );

    /// The row cache as an instance of the server has it.
    StatusRowCache statusRows() {
      return StatusRowCache(cache: cache, firestore: firestore, now: () => now);
    }

    /// As the server is set up: with the real service that reads statuses,
    /// and with the row cache. With [rows] false it is given no row cache,
    /// and reads every task from Firestore. [flag] is the `statusRowCache`
    /// flag.
    GetStatus getStatus({required bool rows, bool flag = true}) {
      return GetStatus(
        config: FakeConfig(dynamicConfig: DynamicConfig(statusRowCache: flag)),
        buildStatusService: BuildStatusService(
          firestore: firestore,
          config: FakeConfig(),
        ),
        firestore: firestore,
        statusRows: rows ? statusRows() : null,
        now: () => now,
      );
    }

    /// A run of the job that keeps the rows up to date.
    Future<void> runJob() async {
      expect(await statusRows().refresh(), isNotNull);
    }

    /// Lets [count] minutes pass, with the job running once in each.
    Future<void> minutes(int count) async {
      for (var i = 0; i < count; i++) {
        now = now.add(const Duration(minutes: 1));
        await runJob();
      }
    }

    Future<List<int>> bytesOf(GetStatus handler) async {
      final response = await tester.get(handler);
      expect(response.statusCode, HttpStatus.ok);
      expect('${response.contentType}', '$kContentTypeJson');
      return [...await response.body.expand((chunk) => chunk).toList()];
    }

    Future<String> answerOf(GetStatus handler) async {
      return utf8.decode(await bytesOf(handler));
    }

    /// The task of [older] that the tests change.
    Task changed(TaskStatus status) {
      return generateFirestoreTask(
        1,
        commitSha: older.sha,
        status: status,
        buildNumber: 7,
      );
    }

    /// A write that the server makes: Firestore records its time.
    Future<void> write(Task task) async {
      await firestore.batchWriteDocuments(
        BatchWriteRequest(writes: documentsToWrites([task], exists: true)),
        kDatabase,
      );
    }

    setUp(() async {
      now = DateTime.utc(2026, 12, 17, 12);
      cache = _CountingCache();
      firestore = FakeFirestoreService()
        ..now = (() => now)
        ..putDocuments([
          older,
          changed(TaskStatus.succeeded),
          // A task that failed and was run again.
          generateFirestoreTask(
            2,
            commitSha: older.sha,
            status: TaskStatus.failed,
            buildNumber: 8,
          ),
          generateFirestoreTask(
            2,
            commitSha: older.sha,
            status: TaskStatus.succeeded,
            attempts: 2,
            buildNumber: 9,
          ),
          newer,
          generateFirestoreTask(
            1,
            commitSha: newer.sha,
            status: TaskStatus.inProgress,
            bringup: true,
            name: 'Linux "quoted" \u00fc',
          ),
          // And a commit that has no tasks yet.
          newest,
        ]);
      tester.request = FakeHttpRequest();
    });

    test('answers byte for byte what it answers without them', () async {
      final without = await bytesOf(getStatus(rows: false));
      expect(utf8.decode(without), contains('"Tasks":[{'));
      expect(utf8.decode(without), contains('"Tasks":[]'));

      // While the job has not run: every row made from Firestore, none kept.
      expect(await bytesOf(getStatus(rows: true)), without);
      // Once it has: every row made from Firestore and kept, and then every
      // row taken from the cache.
      await runJob();
      expect(await bytesOf(getStatus(rows: true)), without);
      expect(await bytesOf(getStatus(rows: true)), without);
    });

    test('takes the tasks of a commit from its row', () async {
      await runJob();
      final before = await answerOf(getStatus(rows: true));

      // Behind the back of the server: nothing but the tasks themselves
      // tells of this write.
      firestore.putDocument(changed(TaskStatus.failed));
      now = now.add(const Duration(minutes: 1));

      expect(await answerOf(getStatus(rows: true)), before);
      expect(await answerOf(getStatus(rows: false)), isNot(before));
    });

    test('shows a write to a task once the job has run', () async {
      await runJob();
      final before = await answerOf(getStatus(rows: true));

      now = now.add(const Duration(seconds: 1));
      await write(changed(TaskStatus.failed));
      expect(await answerOf(getStatus(rows: true)), before);

      await minutes(1);
      expect(await answerOf(getStatus(rows: true)), contains('"Failed"'));
      expect(
        await answerOf(getStatus(rows: true)),
        await answerOf(getStatus(rows: false)),
      );
    });

    test('reads which commits there are every time', () async {
      await runJob();
      await answerOf(getStatus(rows: true));

      firestore.putDocument(
        generateFirestoreCommit(4, sha: 'ddd444', createTimestamp: 4),
      );

      expect(await answerOf(getStatus(rows: true)), contains('ddd444'));
      expect(
        await answerOf(getStatus(rows: true)),
        await answerOf(getStatus(rows: false)),
      );
    });

    test('answers for the branch and the repository that are asked '
        'for', () async {
      firestore.putDocuments([
        generateFirestoreCommit(
          5,
          sha: 'eee555',
          branch: 'flutter-0.42-candidate.0',
          createTimestamp: 5,
        ),
        generateFirestoreTask(
          1,
          commitSha: 'eee555',
          status: TaskStatus.failed,
        ),
        generateFirestoreCommit(
          6,
          sha: 'fff666',
          repo: 'packages',
          branch: 'main',
          createTimestamp: 6,
        ),
        generateFirestoreTask(
          1,
          commitSha: 'fff666',
          status: TaskStatus.succeeded,
        ),
      ]);
      await runJob();

      for (final (parameters, sha) in [
        ({GetStatus.kBranchParam: 'flutter-0.42-candidate.0'}, 'eee555'),
        ({GetStatus.kRepoParam: 'packages'}, 'fff666'),
      ]) {
        tester.request = FakeHttpRequest(queryParametersValue: parameters);
        final answer = await answerOf(getStatus(rows: true));

        expect('"Sha":'.allMatches(answer), hasLength(1), reason: sha);
        expect(answer, contains('"Sha":"$sha"'));
        expect(answer, await answerOf(getStatus(rows: false)));
      }
    });

    test('checks the rows of the first page every 15 minutes, and not '
        'those of the pages after it', () async {
      await runJob();
      final firstPage = await answerOf(getStatus(rows: true));
      tester.request = FakeHttpRequest(
        queryParametersValue: {GetStatus.kLastCommitShaParam: newest.sha},
      );
      final nextPage = await answerOf(getStatus(rows: true));
      expect(nextPage, isNot(contains(newest.sha)));
      expect(nextPage, contains(older.sha));

      firestore.putDocument(changed(TaskStatus.failed));
      await minutes(StatusRowCache.recheckAfter.inMinutes + 1);

      // The page after the first still has the row as it was.
      expect(await answerOf(getStatus(rows: true)), nextPage);

      tester.request = FakeHttpRequest();
      final checked = await answerOf(getStatus(rows: true));
      expect(checked, isNot(firstPage));
      expect(checked, await answerOf(getStatus(rows: false)));
    });

    test('does not build the rows again for flushCache=true', () async {
      await runJob();
      final before = await answerOf(getStatus(rows: true));
      // A change that the job cannot see: the row does not have it.
      firestore.putDocument(changed(TaskStatus.failed));

      // The parameter that has the cached response dropped, by the handler
      // that this one is served through. Anyone can send it.
      tester.request = FakeHttpRequest(
        queryParametersValue: {
          CacheRequestHandler.flushCacheQueryParam: 'true',
        },
      );
      expect(await answerOf(getStatus(rows: true)), before);
    });

    test('reads Firestore and does not use the cache when it is given no '
        'row cache', () async {
      await runJob();
      await answerOf(getStatus(rows: true));
      firestore.putDocument(changed(TaskStatus.failed));
      cache.calls = 0;

      expect(await answerOf(getStatus(rows: false)), contains('"Failed"'));
      expect(cache.calls, 0);
    });

    test('reads Firestore while the statusRowCache flag is off, and uses '
        'the rows again when it is back on', () async {
      await runJob();
      await answerOf(getStatus(rows: true));
      // A change that the job cannot see: the row does not have it.
      firestore.putDocument(changed(TaskStatus.failed));
      expect(
        await answerOf(getStatus(rows: true)),
        isNot(contains('"Failed"')),
      );

      // Off: the response is built from Firestore, and the cache is not
      // used at all.
      cache.calls = 0;
      expect(
        await answerOf(getStatus(rows: true, flag: false)),
        contains('"Failed"'),
      );
      expect(cache.calls, 0);

      // The job keeps running while the flag is off, so a write that it
      // can see is in the row when the flag is turned on again.
      now = now.add(const Duration(seconds: 1));
      await write(changed(TaskStatus.infraFailure));
      await minutes(1);
      expect(
        await answerOf(getStatus(rows: true)),
        await answerOf(getStatus(rows: false)),
      );
      expect(
        await answerOf(getStatus(rows: true)),
        contains('"Infra Failure"'),
      );
    });

    test('the statusRowCache flag is on unless the configuration turns it '
        'off', () {
      expect(DynamicConfig.defaultInstance.statusRowCache, isTrue);
      expect(DynamicConfig.fromJson(const {}).statusRowCache, isTrue);
      expect(
        DynamicConfig.fromJson(const {'statusRowCache': false}).statusRowCache,
        isFalse,
      );
      // config.yaml, as it is checked in.
      expect(DynamicConfig.fromLocalFileSystem().statusRowCache, isTrue);
    });

    test('after a deployment, reads Firestore until the refresh job has '
        'run once, then stores the rows and serves them', () async {
      final without = await bytesOf(getStatus(rows: false));

      // The job has not run yet. The response is built from Firestore
      // and nothing is stored.
      expect(await bytesOf(getStatus(rows: true)), without);
      expect(cache.writes, 0);

      // The first run of the job stores its checkpoint. The next request
      // builds the rows from Firestore and stores one per commit.
      await runJob();
      final afterJob = cache.writes;
      expect(afterJob, greaterThan(0));
      expect(await bytesOf(getStatus(rows: true)), without);
      expect(cache.writes, afterJob + 3);

      // From then on the rows come from the cache: a change that bypasses
      // the server does not show, and nothing more is stored.
      firestore.putDocument(changed(TaskStatus.failed));
      expect(await bytesOf(getStatus(rows: true)), without);
      expect(cache.writes, afterJob + 3);
    });
  });
}

/// A cache that counts how many times it is asked anything, and how many
/// of those calls store a value.
final class _CountingCache extends InMemoryCacheService {
  int calls = 0;
  int writes = 0;

  @override
  Future<Uint8List?> get(String subcacheName, String key) {
    calls++;
    return super.get(subcacheName, key);
  }

  @override
  Future<List<Uint8List?>> getAll(String subcacheName, List<String> keys) {
    calls++;
    return super.getAll(subcacheName, keys);
  }

  @override
  Future<Uint8List?> set(
    String subcacheName,
    String key,
    Uint8List? value, {
    Duration ttl = const Duration(minutes: 1),
  }) {
    calls++;
    writes++;
    return super.set(subcacheName, key, value, ttl: ttl);
  }

  @override
  Future<bool> setIfNotExists(
    String subcacheName,
    String key,
    Uint8List value, {
    Duration ttl = const Duration(minutes: 1),
  }) {
    calls++;
    writes++;
    return super.setIfNotExists(subcacheName, key, value, ttl: ttl);
  }
}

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
    late CacheService cache;

    final older = generateFirestoreCommit(1, sha: 'aaa111', createTimestamp: 1);
    final newer = generateFirestoreCommit(2, sha: 'bbb222', createTimestamp: 2);

    /// As the server is set up: with the real service that reads statuses,
    /// and a cache of rows that the Firestore service is given.
    GetStatus getStatus({required bool rows}) {
      return GetStatus(
        config: FakeConfig(dynamicConfig: DynamicConfig(statusRowCache: rows)),
        buildStatusService: BuildStatusService(
          firestore: firestore,
          config: FakeConfig(),
        ),
        firestore: firestore,
        now: () => now,
      );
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

    setUp(() {
      now = DateTime.utc(2026, 12, 16, 12);
      cache = CacheService.inMemory();
      firestore = FakeFirestoreService()
        ..statusRows = StatusRowCache(cache, now: () => now)
        ..putDocuments([
          older,
          generateFirestoreTask(
            1,
            commitSha: older.sha,
            status: TaskStatus.succeeded,
            buildNumber: 7,
          ),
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
          generateFirestoreCommit(3, sha: 'ccc333', createTimestamp: 3),
        ]);
      tester.request = FakeHttpRequest();
    });

    test('answers byte for byte what it answers without them', () async {
      final without = await bytesOf(getStatus(rows: false));
      expect(utf8.decode(without), contains('"Tasks":[{'));

      // Once with every row made from Firestore, once with every row taken
      // from the cache.
      expect(await bytesOf(getStatus(rows: true)), without);
      now = now.add(const Duration(minutes: 5));
      expect(await bytesOf(getStatus(rows: true)), without);
    });

    test('takes the tasks of a commit from its row', () async {
      final before = await answerOf(getStatus(rows: true));

      // Behind the back of the server, which is the one way for a row to be
      // out of date: nothing recorded this write.
      firestore.putDocument(
        generateFirestoreTask(
          1,
          commitSha: older.sha,
          status: TaskStatus.failed,
          buildNumber: 7,
        ),
      );
      now = now.add(const Duration(minutes: 5));

      expect(await answerOf(getStatus(rows: true)), before);
      expect(await answerOf(getStatus(rows: false)), isNot(before));
    });

    test('shows a write to a task at once, however it is made', () async {
      Future<void> expectShown(String what) async {
        expect(
          await answerOf(getStatus(rows: true)),
          await answerOf(getStatus(rows: false)),
          reason: what,
        );
      }

      Task changed(TaskStatus status) {
        return generateFirestoreTask(
          1,
          commitSha: older.sha,
          status: status,
          buildNumber: 7,
        );
      }

      await answerOf(getStatus(rows: true));
      now = now.add(const Duration(minutes: 5));

      await firestore.batchWriteDocuments(
        BatchWriteRequest(
          writes: documentsToWrites([changed(TaskStatus.failed)], exists: true),
        ),
        kDatabase,
      );
      await expectShown('a batch write');
      expect(await answerOf(getStatus(rows: true)), contains('"Failed"'));

      now = now.add(const Duration(minutes: 5));
      await answerOf(getStatus(rows: true));
      await firestore.writeViaTransaction(
        documentsToWrites([changed(TaskStatus.infraFailure)], exists: true),
      );
      await expectShown('a write in a transaction');

      now = now.add(const Duration(minutes: 5));
      await answerOf(getStatus(rows: true));
      await firestore.commit(
        await firestore.beginTransaction(),
        documentsToWrites([changed(TaskStatus.cancelled)], exists: true),
      );
      await expectShown('a commit of a transaction');

      now = now.add(const Duration(minutes: 5));
      await answerOf(getStatus(rows: true));
      final created = generateFirestoreTask(
        3,
        commitSha: older.sha,
        status: TaskStatus.inProgress,
      );
      await firestore.createDocument(
        created,
        collectionId: kTaskCollectionId,
        documentId: created.name!.split('/').last,
      );
      await expectShown('a new document');
      expect(await answerOf(getStatus(rows: true)), contains('"task3"'));
    });

    test('reads which commits there are every time', () async {
      await answerOf(getStatus(rows: true));

      firestore.putDocument(
        generateFirestoreCommit(4, sha: 'ddd444', createTimestamp: 4),
      );

      expect(
        await answerOf(getStatus(rows: true)),
        await answerOf(getStatus(rows: false)),
      );
      expect(await answerOf(getStatus(rows: true)), contains('ddd444'));
    });

    test('leaves the rows alone while the flag is off', () async {
      final counting = _CountingCache();
      firestore.statusRows = StatusRowCache(counting, now: () => now);

      await answerOf(getStatus(rows: false));
      expect(counting.calls, 0);

      // The writes are recorded all the same, for when it is turned on.
      await firestore.batchWriteDocuments(
        BatchWriteRequest(
          writes: documentsToWrites([
            generateFirestoreTask(1, commitSha: older.sha),
          ], exists: true),
        ),
        kDatabase,
      );
      expect(counting.calls, 1);
    });

    test('answers as it did when the service has no rows', () async {
      final without = await bytesOf(getStatus(rows: false));
      firestore.statusRows = null;
      expect(await bytesOf(getStatus(rows: true)), without);
    });
  });
}

/// A cache that counts how many times it is asked anything.
final class _CountingCache extends InMemoryCacheService {
  int calls = 0;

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
    return super.set(subcacheName, key, value, ttl: ttl);
  }
}

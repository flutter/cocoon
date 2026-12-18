// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/request_handlers/scheduler/refresh_status_rows.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/status_row_cache.dart';
import 'package:googleapis/firestore/v1.dart' show BatchWriteRequest;
import 'package:test/test.dart';

import '../../src/request_handling/api_request_handler_tester.dart';
import '../../src/service/fake_redis.dart';

void main() {
  useTestLoggerPerTest();

  late DateTime now;
  late FakeFirestoreService firestore;
  late CacheService cache;
  late ApiRequestHandlerTester tester;

  StatusRowCache statusRows({CacheService? cache_}) {
    return StatusRowCache(
      cache: cache_ ?? cache,
      firestore: firestore,
      now: () => now,
    );
  }

  RefreshStatusRows handler({CacheService? cache_}) {
    return RefreshStatusRows(
      config: FakeConfig(),
      authenticationProvider: FakeDashboardAuthentication(),
      statusRows: statusRows(cache_: cache_),
    );
  }

  /// What the handler answers with, as text.
  Future<String> answerOf(RefreshStatusRows handler) async {
    final response = await tester.get(handler);
    return utf8.decode([...await response.body.expand((e) => e).toList()]);
  }

  /// A write that the server makes: Firestore records its time.
  Future<void> write(String commit, TaskStatus status) async {
    await firestore.batchWriteDocuments(
      BatchWriteRequest(
        writes: documentsToWrites([
          generateFirestoreTask(1, commitSha: commit, status: status),
        ]),
      ),
      kDatabase,
    );
  }

  /// The status of the one task of [commit], as its row has it.
  Future<String> statusIn(String commit) async {
    final [row] = await statusRows().tasksJsonOf([commit]);
    return switch (json.decode(utf8.decode(row))) {
      [{'Status': final String status}] => status,
      final other => fail('Not the one task of $commit: $other'),
    };
  }

  setUp(() {
    now = DateTime.utc(2026, 12, 17, 12);
    firestore = FakeFirestoreService()..now = () => now;
    cache = CacheService.inMemory();
    tester = ApiRequestHandlerTester();
  });

  test('makes again the rows of the commits whose tasks were '
      'written', () async {
    await write('abc', TaskStatus.inProgress);
    now = now.add(const Duration(minutes: 1));
    expect(json.decode(await answerOf(handler())), {
      'NewGeneration': true,
      'TasksChanged': 0,
      'RowsRebuilt': 0,
    });
    expect(await statusIn('abc'), 'In Progress');

    await write('abc', TaskStatus.succeeded);
    await write('def', TaskStatus.failed);
    expect(await statusIn('abc'), 'In Progress');

    now = now.add(const Duration(minutes: 1));
    expect(json.decode(await answerOf(handler())), {
      'NewGeneration': false,
      'TasksChanged': 2,
      'RowsRebuilt': 2,
    });
    expect(await statusIn('abc'), 'Succeeded');
  });

  test('returns an empty response when another run holds the lock', () async {
    await write('abc', TaskStatus.inProgress);

    late String answer;
    final locked = await cache.tryLock(
      '${StatusRowCache.subcacheName}/${StatusRowCache.format}/refresh',
      () async => answer = await answerOf(handler()),
      const Duration(minutes: 1),
    );

    expect(locked, isTrue);
    expect(answer, isEmpty);
    expect(
      await cache.get(
        StatusRowCache.subcacheName,
        '${StatusRowCache.format}/checkpoint',
      ),
      isNull,
    );
  });

  test('fails when Redis cannot be reached, so that an outage shows', () async {
    final redis = await FakeRedis.start();
    final memorystoreUri = CacheService.memorystoreUri;
    CacheService.memorystoreUri = Uri.parse(
      'redis://${redis.host}:${redis.port}',
    );
    final unreachable = CacheService.redis();
    addTearDown(() async {
      CacheService.memorystoreUri = memorystoreUri;
      await unreachable.dispose();
    });

    // While Redis is there, the job runs.
    expect(json.decode(await answerOf(handler(cache_: unreachable))), {
      'NewGeneration': true,
      'TasksChanged': 0,
      'RowsRebuilt': 0,
    });

    await redis.stop();
    await expectLater(
      tester.get(handler(cache_: unreachable)),
      throwsA(isNot(isA<TestFailure>())),
    );
  });

  test('fails when the run does, so that it shows', () async {
    await expectLater(
      tester.get(handler(cache_: _ForgetfulCache())),
      throwsStateError,
    );
  });
}

/// A cache that keeps nothing, and says so, as the cache of the server does
/// when it cannot be reached.
final class _ForgetfulCache extends InMemoryCacheService {
  @override
  Future<Uint8List?> set(
    String subcacheName,
    String key,
    Uint8List? value, {
    Duration ttl = const Duration(minutes: 1),
  }) async {
    return null;
  }
}

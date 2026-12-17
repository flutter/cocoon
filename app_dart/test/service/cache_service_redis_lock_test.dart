// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:test/test.dart';

import '../src/service/fake_redis.dart';

/// [CacheService.getOrCreateLocked] with two servers that share one Redis,
/// which is where it matters: each server is a [RedisCacheService] of its
/// own, with a connection of its own.
void main() {
  useTestLoggerPerTest();

  late Uri memorystoreUri;

  setUp(() {
    memorystoreUri = CacheService.memorystoreUri;
  });

  tearDown(() {
    CacheService.memorystoreUri = memorystoreUri;
  });

  group('getOrCreateLocked on two servers', () {
    late FakeRedis redis;
    late CacheService one;
    late CacheService other;

    final value = Uint8List.fromList('value'.codeUnits);
    final otherValue = Uint8List.fromList('other'.codeUnits);

    setUp(() async {
      redis = await FakeRedis.start();
      CacheService.memorystoreUri = Uri.parse(
        'redis://${redis.host}:${redis.port}',
      );
      one = CacheService.redis();
      other = CacheService.redis();
    });

    tearDown(() async {
      await one.dispose();
      await other.dispose();
      await redis.stop();
    });

    test('the second waits for the value that the first is making', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var calls = 0;

      final first = one.getOrCreateLocked(
        'test',
        'slow',
        createFn: () async {
          calls++;
          entered.complete();
          await release.future;
          return value;
        },
      );
      await entered.future;

      // It gives up on the lock at once, long before the value is there.
      redis.commands.clear();
      final second = other.getOrCreateLocked(
        'test',
        'slow',
        retries: 0,
        createFn: () async {
          calls++;
          return otherValue;
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(calls, 1);
      // All it asks while it waits is whether the lock is still held.
      expect(redis.commands.take(2), ['GET test/slow', 'SET lock:test:slow']);
      expect(redis.commands.skip(2), isNotEmpty);
      expect(redis.commands.skip(2), everyElement('EXISTS lock:test:slow'));
      release.complete();

      expect(await first, value);
      expect(await second, value);
      expect(calls, 1);
    });

    test('the second makes the value when the first gives up', () async {
      final entered = Completer<void>();
      final release = Completer<void>();

      final first = one.getOrCreateLocked(
        'test',
        'abandoned',
        createFn: () async {
          entered.complete();
          await release.future;
          return null;
        },
      );
      await entered.future;

      var calls = 0;
      final second = other.getOrCreateLocked(
        'test',
        'abandoned',
        retries: 0,
        createFn: () async {
          calls++;
          return otherValue;
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(calls, 0);
      release.complete();

      expect(await first, isNull);
      expect(await second, otherValue);
      expect(calls, 1);
      expect(await one.get('test', 'abandoned'), otherValue);
    });

    test('the second makes the value when the lock of the first runs '
        'out', () async {
      // The first server was stopped while it made the value.
      const lock = Duration(milliseconds: 300);
      final taken = Completer<void>();
      final never = Completer<void>();
      unawaited(
        one.tryLock('test:stuck', () {
          taken.complete();
          return never.future;
        }, lock),
      );
      await taken.future;

      var calls = 0;
      final second = other.getOrCreateLocked(
        'test',
        'stuck',
        lockTtl: lock,
        retries: 0,
        createFn: () async {
          calls++;
          return otherValue;
        },
      );
      await Future<void>.delayed(lock ~/ 2);
      expect(calls, 0);

      expect(await second, otherValue);
      expect(calls, 1);
      never.complete();
    });

    test('leaves the lock free', () async {
      await one.getOrCreateLocked('test', 'key', createFn: () async => value);
      await other.purge('test', 'key');

      var calls = 0;
      expect(
        await other.getOrCreateLocked(
          'test',
          'key',
          retries: 0,
          createFn: () async {
            calls++;
            return otherValue;
          },
        ),
        otherValue,
      );
      expect(calls, 1);
      // And nobody had to wait to find that out.
      expect(redis.commands.where((c) => c.startsWith('EXISTS')), isEmpty);
    });
  });

  test('getOrCreateLocked does not wait for a lock when Redis cannot be '
      'reached', () async {
    // A port that nothing listens on.
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final nothingListens = Uri.parse(
      'redis://${socket.address.address}:${socket.port}',
    );
    await socket.close();
    CacheService.memorystoreUri = nothingListens;
    final value = Uint8List.fromList('made'.codeUnits);

    var calls = 0;
    final waited = Stopwatch()..start();
    final result = await CacheService.redis().getOrCreateLocked(
      'test',
      'unreachable',
      retries: 0,
      createFn: () async {
        calls++;
        return value;
      },
    );

    expect(result, value);
    expect(calls, 1);
    // Nowhere near as long as a lock can last, which is 15 seconds here.
    expect(waited.elapsed, lessThan(const Duration(seconds: 5)));
  });
}

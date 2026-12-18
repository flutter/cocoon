// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:test/test.dart';

import '../src/service/fake_redis.dart';

const _ttl = Duration(seconds: 30);

void main() {
  useTestLoggerPerTest();

  group('CacheService.tryLockOrThrow in memory', () {
    late CacheService cache;

    setUp(() {
      cache = CacheService.inMemory();
    });

    test('runs the block under the lock and releases it', () async {
      var ran = 0;
      expect(await cache.tryLockOrThrow('key', () => ran++, _ttl), isTrue);
      expect(await cache.tryLockOrThrow('key', () => ran++, _ttl), isTrue);
      expect(ran, 2);
    });

    test('returns false without running the block while the lock is '
        'held', () async {
      final release = Completer<void>();
      final entered = Completer<void>();
      final first = cache.tryLockOrThrow('key', () {
        entered.complete();
        return release.future;
      }, _ttl);
      await entered.future;

      var ran = false;
      expect(
        await cache.tryLockOrThrow('key', () => ran = true, _ttl),
        isFalse,
      );
      expect(ran, isFalse);
      // A lock on another key is not affected.
      expect(await cache.tryLockOrThrow('other', () {}, _ttl), isTrue);

      release.complete();
      expect(await first, isTrue);
      expect(await cache.tryLockOrThrow('key', () => ran = true, _ttl), isTrue);
      expect(ran, isTrue);
    });

    test('releases the lock when the block throws', () async {
      await expectLater(
        cache.tryLockOrThrow('key', () => throw StateError('failed'), _ttl),
        throwsStateError,
      );
      expect(await cache.tryLockOrThrow('key', () {}, _ttl), isTrue);
    });

    test('uses the same lock as tryLock', () async {
      final release = Completer<void>();
      final entered = Completer<void>();
      final first = cache.tryLock('key', () {
        entered.complete();
        return release.future;
      }, _ttl);
      await entered.future;

      expect(await cache.tryLockOrThrow('key', () {}, _ttl), isFalse);

      release.complete();
      expect(await first, isTrue);
    });
  });

  group('CacheService.tryLockOrThrow in Redis', () {
    late FakeRedis redis;
    late Uri memorystoreUri;
    late CacheService cache;
    late CacheService other;

    setUp(() async {
      redis = await FakeRedis.start();
      memorystoreUri = CacheService.memorystoreUri;
      CacheService.memorystoreUri = Uri.parse(
        'redis://${redis.host}:${redis.port}',
      );
      // Two instances of the server, each with its own connection.
      cache = CacheService.redis();
      other = CacheService.redis();
    });

    tearDown(() async {
      CacheService.memorystoreUri = memorystoreUri;
      await cache.dispose();
      await other.dispose();
      await redis.stop();
    });

    test('returns false while another instance holds the lock', () async {
      final release = Completer<void>();
      final entered = Completer<void>();
      final first = cache.tryLockOrThrow('key', () {
        entered.complete();
        return release.future;
      }, _ttl);
      await entered.future;

      var ran = false;
      expect(
        await other.tryLockOrThrow('key', () => ran = true, _ttl),
        isFalse,
      );
      expect(ran, isFalse);

      release.complete();
      expect(await first, isTrue);
      expect(await other.tryLockOrThrow('key', () => ran = true, _ttl), isTrue);
      expect(ran, isTrue);
    });

    test('throws when Redis cannot be reached, where tryLock returns '
        'false', () async {
      await redis.stop();

      var ran = false;
      await expectLater(
        cache.tryLockOrThrow('key', () => ran = true, _ttl),
        throwsA(isNot(isA<TestFailure>())),
      );
      expect(await cache.tryLock('key', () => ran = true, _ttl, 0), isFalse);
      expect(ran, isFalse);
    });
  });
}

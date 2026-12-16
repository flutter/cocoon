// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  group('CacheService', () {
    late CacheService cache;
    const testSubcacheName = 'test';

    setUp(() {
      cache = CacheService.inMemory(maxEntries: 2);
    });

    test('returns null when no value exists', () async {
      final value = await cache.get(testSubcacheName, 'abc');
      expect(value, isNull);
    });

    test('returns value when it exists', () async {
      const testKey = 'abc';
      final expectedValue = Uint8List.fromList('123'.codeUnits);

      await cache.set(testSubcacheName, testKey, expectedValue);
      final value = await cache.get(testSubcacheName, testKey);

      expect(value, expectedValue);
    });

    group('compress', () {
      // What a cached response looks like: long and repetitive.
      final value = utf8.encode(
        '{"Status":"Succeeded","BuilderName":"Linux analyze"},' * 2000,
      );
      final anyBytes = Uint8List.fromList([
        for (var i = 0; i < 1000; i++) (i * 7919) % 256,
      ]);

      // Neither method talks to Redis, so this needs no server.
      final redis = CacheService.redis();

      test('in-memory cache keeps values as they are', () {
        final kept = cache.compress(value);

        expect(kept, hasLength(value.length + 1));
        expect(kept.sublist(1), value);
        expect(CacheService.decompress(kept), value);
      });

      test('Redis cache makes values smaller', () {
        final compressed = redis.compress(value);

        expect(compressed.length, lessThan(value.length ~/ 10));
        expect(CacheService.decompress(compressed), value);
      });

      test('gets back any bytes, including none, from either cache', () {
        for (final service in [cache, redis]) {
          for (final bytes in [anyBytes, Uint8List(0)]) {
            expect(
              CacheService.decompress(service.compress(bytes)),
              bytes,
              reason: '${service.runtimeType}, ${bytes.length} bytes',
            );
          }
        }
      });

      test('what was compressed says how', () {
        // That is what lets one cache read what another one wrote.
        expect(
          cache.compress(anyBytes).first,
          isNot(redis.compress(anyBytes).first),
        );
      });

      test('refuses what compress did not make', () {
        for (final notCompressed in [
          Uint8List(0),
          // Says it was compressed in a way that does not exist.
          Uint8List.fromList([250, ...anyBytes]),
          // Says it is what the Redis cache makes, and is not.
          Uint8List.fromList([redis.compress(anyBytes).first, ...anyBytes]),
        ]) {
          expect(
            () => CacheService.decompress(notCompressed),
            throwsFormatException,
            reason: '${notCompressed.take(4)}',
          );
        }
      });
    });

    test('getOrCreate retrieves or creates value', () async {
      const testKey = 'abc';
      final cat = Uint8List.fromList('cat'.codeUnits);
      var createCount = 0;

      Future<Uint8List> createCat() async {
        createCount++;
        return cat;
      }

      // First call should invoke createFn
      final value1 = await cache.getOrCreate(
        testSubcacheName,
        testKey,
        createFn: createCat,
      );
      expect(value1, cat);
      expect(createCount, 1);

      // Second call should return cached value directly
      final value2 = await cache.getOrCreate(
        testSubcacheName,
        testKey,
        createFn: createCat,
      );
      expect(value2, cat);
      expect(createCount, 1);
    });

    test('rotation evicts oldest entry when cache is full', () async {
      const key1 = 'abc';
      const key2 = 'def';
      const key3 = 'ghi';
      final val1 = Uint8List.fromList('123'.codeUnits);
      final val2 = Uint8List.fromList('456'.codeUnits);
      final val3 = Uint8List.fromList('789'.codeUnits);

      // Cache size is 2 (configured in setUp)
      await cache.set(testSubcacheName, key1, val1);
      await cache.set(testSubcacheName, key2, val2);

      // Both should be in cache
      expect(await cache.get(testSubcacheName, key1), val1);
      expect(await cache.get(testSubcacheName, key2), val2);

      // Writing third entry should evict oldest (key1)
      await cache.set(testSubcacheName, key3, val3);

      expect(await cache.get(testSubcacheName, key1), isNull);
      expect(await cache.get(testSubcacheName, key2), val2);
      expect(await cache.get(testSubcacheName, key3), val3);
    });

    test('purge removes value', () async {
      const testKey = 'abc';
      final expectedValue = Uint8List.fromList('123'.codeUnits);

      await cache.set(testSubcacheName, testKey, expectedValue);
      expect(await cache.get(testSubcacheName, testKey), expectedValue);

      await cache.purge(testSubcacheName, testKey);
      expect(await cache.get(testSubcacheName, testKey), isNull);
    });

    test('setIfNotExists sets value only if it does not exist', () async {
      const testKey = 'abc';
      final val1 = Uint8List.fromList('123'.codeUnits);
      final val2 = Uint8List.fromList('456'.codeUnits);

      // First write should succeed and return true
      final res1 = await cache.setIfNotExists(testSubcacheName, testKey, val1);
      expect(res1, isTrue);
      expect(await cache.get(testSubcacheName, testKey), val1);

      // Second write should fail and return false, leaving original value intact
      final res2 = await cache.setIfNotExists(testSubcacheName, testKey, val2);
      expect(res2, isFalse);
      expect(await cache.get(testSubcacheName, testKey), val1);
    });

    group('tryLock distributed lock', () {
      test('successfully acquires lock and executes block', () async {
        var executed = false;
        final result = await cache.tryLock('lockKey', () async {
          executed = true;
        }, const Duration(seconds: 5));

        expect(result, isTrue);
        expect(executed, isTrue);
      });

      test('second lock attempt fails while first lock is active', () async {
        final lockAcquiredCompleter = Completer<void>();
        final releaseLockCompleter = Completer<void>();

        var secondAttemptResult = false;
        var secondAttemptExecuted = false;

        final firstLockFuture = cache.tryLock('lockKey', () async {
          lockAcquiredCompleter.complete();
          await releaseLockCompleter.future;
        }, const Duration(seconds: 5));

        // Wait for first lock to be acquired
        await lockAcquiredCompleter.future;

        // Try to acquire the same lock concurrently with 0 retries
        secondAttemptResult = await cache.tryLock(
          'lockKey',
          () async {
            secondAttemptExecuted = true;
          },
          const Duration(seconds: 5),
          0,
        );

        expect(secondAttemptResult, isFalse);
        expect(secondAttemptExecuted, isFalse);

        // Release first lock
        releaseLockCompleter.complete();
        await firstLockFuture;
      });

      test('lock is automatically released on completion', () async {
        final result1 = await cache.tryLock(
          'lockKey',
          () async {},
          const Duration(seconds: 5),
        );
        expect(result1, isTrue);

        // Immediately after, we should be able to acquire it again
        final result2 = await cache.tryLock(
          'lockKey',
          () async {},
          const Duration(seconds: 5),
        );
        expect(result2, isTrue);
      });

      test('lock is automatically released on exception', () async {
        try {
          await cache.tryLock('lockKey', () async {
            throw Exception('block failed');
          }, const Duration(seconds: 5));
        } catch (_) {}

        // Even after exception, we should be able to acquire it again immediately
        final result = await cache.tryLock(
          'lockKey',
          () async {},
          const Duration(seconds: 5),
        );
        expect(result, isTrue);
      });

      test('lock expires; its old holder cannot release the new one', () async {
        final lockAcquiredCompleter = Completer<void>();
        final releaseLockCompleter = Completer<void>();

        // Acquire lock with short TTL and keep holding it
        final firstLockFuture = cache.tryLock('lockKey', () async {
          lockAcquiredCompleter.complete();
          await releaseLockCompleter.future;
        }, const Duration(milliseconds: 50));

        // Wait for first lock to be acquired
        await lockAcquiredCompleter.future;

        // Wait longer than TTL
        await Future<void>.delayed(const Duration(milliseconds: 100));

        // After TTL expired, another instance can acquire it immediately,
        // with 0 retries, while the first block is still running. It keeps
        // holding the lock too.
        final secondAcquiredCompleter = Completer<void>();
        final releaseSecondCompleter = Completer<void>();
        var secondExecuted = false;
        final secondLockFuture = cache.tryLock(
          'lockKey',
          () async {
            secondExecuted = true;
            secondAcquiredCompleter.complete();
            await releaseSecondCompleter.future;
          },
          const Duration(seconds: 5),
          0,
        );
        // Do not wait forever if the second attempt fails to get the lock.
        await Future.any<void>([
          secondAcquiredCompleter.future,
          secondLockFuture,
        ]);
        expect(secondExecuted, isTrue);

        // The first holder finishes. Its lock has expired, so releasing it
        // must leave the second holder's lock in place.
        releaseLockCompleter.complete();
        expect(await firstLockFuture, isTrue);

        final result3 = await cache.tryLock(
          'lockKey',
          () async {},
          const Duration(seconds: 5),
          0,
        );
        expect(result3, isFalse);

        // Release second lock
        releaseSecondCompleter.complete();
        expect(await secondLockFuture, isTrue);
      });

      test(
        'tryLock retries with backoff and eventually succeeds when lock is released',
        () async {
          final lockAcquiredCompleter = Completer<void>();
          final releaseLockCompleter = Completer<void>();

          final firstLockFuture = cache.tryLock('lockKey', () async {
            lockAcquiredCompleter.complete();
            await releaseLockCompleter.future;
          }, const Duration(seconds: 5));

          await lockAcquiredCompleter.future;

          // Start a second tryLock that will retry up to 5 times.
          // It will wait for first lock to release.
          final secondLockFuture = cache.tryLock(
            'lockKey',
            () async {
              // Succeeds!
            },
            const Duration(seconds: 5),
            5,
          );

          // Wait a bit, then release the first lock
          await Future<void>.delayed(const Duration(milliseconds: 100));
          releaseLockCompleter.complete();

          await firstLockFuture;
          final secondResult = await secondLockFuture;

          expect(secondResult, isTrue);
        },
      );
    });

    group('getOrCreateLocked', () {
      test(
        'returns cached value without locking or invoking createFn',
        () async {
          final expected = Uint8List.fromList('cached'.codeUnits);
          await cache.set(testSubcacheName, 'k', expected);

          var createCalls = 0;
          final result = await cache.getOrCreateLocked(
            testSubcacheName,
            'k',
            createFn: () async {
              createCalls++;
              return Uint8List.fromList('fresh'.codeUnits);
            },
          );

          expect(result, expected);
          expect(createCalls, 0);
        },
      );

      test(
        'coalesces concurrent cold-cache misses into one createFn call',
        () async {
          final enteredCreate = Completer<void>();
          final releaseCreate = Completer<void>();
          var createCalls = 0;
          final expected = Uint8List.fromList('value'.codeUnits);

          Future<Uint8List?> createFn() async {
            createCalls++;
            if (!enteredCreate.isCompleted) {
              enteredCreate.complete();
            }
            await releaseCreate.future;
            return expected;
          }

          final first = cache.getOrCreateLocked(
            testSubcacheName,
            'coalesce',
            createFn: createFn,
          );
          await enteredCreate.future;

          final second = cache.getOrCreateLocked(
            testSubcacheName,
            'coalesce',
            createFn: createFn,
          );
          await Future<void>.delayed(const Duration(milliseconds: 10));
          releaseCreate.complete();

          final results = await [first, second].wait;
          expect(results, [expected, expected]);
          expect(createCalls, 1);
        },
      );

      test(
        'does not cache or retry createFn when createFn returns null',
        () async {
          var createCalls = 0;
          final result = await cache.getOrCreateLocked(
            testSubcacheName,
            'empty',
            createFn: () async {
              createCalls++;
              return null;
            },
          );

          expect(result, isNull);
          expect(createCalls, 1);
          expect(await cache.get(testSubcacheName, 'empty'), isNull);
        },
      );

      test(
        're-checks cache after tryLock contention timeout before invoking createFn',
        () async {
          final warm = Uint8List.fromList('warm'.codeUnits);
          final contendedCache = _ContendedCacheService(
            onTryLockContended: (c) async {
              await c.set(testSubcacheName, 'k', warm);
            },
          );

          var createCalls = 0;
          final result = await contendedCache.getOrCreateLocked(
            testSubcacheName,
            'k',
            createFn: () async {
              createCalls++;
              return Uint8List.fromList('fallback'.codeUnits);
            },
          );

          expect(result, warm);
          expect(createCalls, 0);
        },
      );

      test(
        'falls back to createFn after tryLock contention timeout when cache stays empty',
        () async {
          final contendedCache = _ContendedCacheService();
          final fallback = Uint8List.fromList('fallback'.codeUnits);

          var createCalls = 0;
          final result = await contendedCache.getOrCreateLocked(
            testSubcacheName,
            'k',
            createFn: () async {
              createCalls++;
              return fallback;
            },
          );

          expect(result, fallback);
          expect(createCalls, 1);
          expect(await contendedCache.get(testSubcacheName, 'k'), fallback);

          var nullCalls = 0;
          final nullResult = await contendedCache.getOrCreateLocked(
            testSubcacheName,
            'missing',
            createFn: () async {
              nullCalls++;
              return null;
            },
          );

          expect(nullResult, isNull);
          expect(nullCalls, 1);
          expect(await contendedCache.get(testSubcacheName, 'missing'), isNull);
        },
      );
    });
  });
}

final class _ContendedCacheService extends InMemoryCacheService {
  _ContendedCacheService({this.onTryLockContended});

  final Future<void> Function(CacheService cache)? onTryLockContended;

  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) async {
    await onTryLockContended?.call(this);
    return false;
  }
}

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:test/test.dart';

void main() {
  group('TtlValue', () {
    test('returns cached value within TTL and reloads after expiry', () async {
      var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      await withClock(Clock(() => now), () async {
        var loadCount = 0;
        final cache = TtlValue<String>(
          ttl: const Duration(seconds: 60),
          loader: () async => 'v${++loadCount}',
        );

        expect(cache.peek, isNull);
        expect(cache.remainingTtl, isNull);

        expect(await cache.getOrLoad(), 'v1');
        expect(cache.peek, 'v1');
        expect(cache.remainingTtl, const Duration(seconds: 60));

        now = now.add(const Duration(seconds: 59));
        expect(await cache.getOrLoad(), 'v1');
        expect(cache.remainingTtl, const Duration(seconds: 1));
        expect(loadCount, 1);

        now = now.add(const Duration(seconds: 1));
        expect(cache.peek, isNull);
        expect(cache.remainingTtl, isNull);
        expect(await cache.getOrLoad(), 'v2');
        expect(loadCount, 2);
      });
    });

    test('coalesces concurrent cache misses into one loader call', () async {
      final completer = Completer<String>();
      var loadCount = 0;
      final cache = TtlValue<String>(
        ttl: const Duration(minutes: 5),
        loader: () {
          loadCount++;
          return completer.future;
        },
      );

      final f1 = cache.getOrLoad();
      final f2 = cache.getOrLoad();
      final f3 = cache.getOrLoad(forceRefresh: true);

      expect(loadCount, 1);
      completer.complete('shared-value');

      expect(await [f1, f2, f3].wait, <String>[
        'shared-value',
        'shared-value',
        'shared-value',
      ]);
      expect(loadCount, 1);
    });

    test('does not cache values rejected by shouldCache', () async {
      var loadCount = 0;
      final cache = TtlValue<String?>(
        ttl: const Duration(minutes: 5),
        loader: () async => ++loadCount == 1 ? null : 'populated',
        shouldCache: (String? v) => v != null,
      );

      final first = await cache.getOrLoad();
      expect(first, isNull);
      expect(cache.peek, isNull);
      expect(cache.remainingTtl, isNull);

      final second = await cache.getOrLoad();
      expect(second, 'populated');
      expect(cache.peek, 'populated');
      expect(loadCount, 2);
    });

    test('handles Duration.zero TTL and caches null when allowed', () async {
      var shouldCacheCalls = 0;
      final zeroCache = TtlValue<String>(
        ttl: Duration.zero,
        loader: () async => 'v1',
        shouldCache: (_) {
          shouldCacheCalls++;
          return true;
        },
      );
      expect(await zeroCache.getOrLoad(), 'v1');
      expect(shouldCacheCalls, 0);
      expect(zeroCache.peek, isNull);
      expect(zeroCache.remainingTtl, isNull);

      var nullLoads = 0;
      final nullableCache = TtlValue<String?>(
        ttl: const Duration(minutes: 5),
        loader: () async {
          nullLoads++;
          return null;
        },
      );
      expect(await nullableCache.getOrLoad(), isNull);
      expect(await nullableCache.getOrLoad(), isNull);
      expect(nullLoads, 1);
      expect(nullableCache.remainingTtl, isNotNull);
    });

    test('does not cache async errors and allows subsequent retry', () async {
      final completer = Completer<String>();
      var loadCount = 0;
      final cache = TtlValue<String>(
        ttl: const Duration(minutes: 5),
        loader: () {
          loadCount++;
          if (loadCount == 1) {
            return completer.future;
          }
          return Future<String>.value('ok');
        },
      );

      final f1 = cache.getOrLoad();
      final f2 = cache.getOrLoad();

      completer.completeError(StateError('transient failure'));

      await expectLater(f1, throwsStateError);
      await expectLater(f2, throwsStateError);
      expect(loadCount, 1);
      expect(cache.peek, isNull);

      expect(await cache.getOrLoad(), 'ok');
      expect(loadCount, 2);
    });

    test('recovers when loader throws synchronously', () async {
      var shouldThrow = true;
      final cache = TtlValue<String>(
        ttl: const Duration(minutes: 5),
        loader: () {
          if (shouldThrow) {
            shouldThrow = false;
            throw StateError('sync boom');
          }
          return Future<String>.value('recovered');
        },
      );

      await expectLater(cache.getOrLoad(), throwsStateError);
      expect(await cache.getOrLoad(), 'recovered');
    });

    test('supports forceRefresh on a fresh cached entry', () async {
      var loadCount = 0;
      final cache = TtlValue<String>(
        ttl: const Duration(minutes: 5),
        loader: () async => 'v${++loadCount}',
      );

      expect(await cache.getOrLoad(), 'v1');
      expect(await cache.getOrLoad(forceRefresh: true), 'v2');
      expect(loadCount, 2);
    });

    test('invalidate clears cached value so next getOrLoad reloads', () async {
      var loadCount = 0;
      final cache = TtlValue<String>(
        ttl: const Duration(minutes: 5),
        loader: () async => 'v${++loadCount}',
      );

      expect(await cache.getOrLoad(), 'v1');
      expect(cache.peek, 'v1');
      expect(cache.remainingTtl, isNotNull);

      cache.invalidate();
      expect(cache.peek, isNull);
      expect(cache.remainingTtl, isNull);

      expect(await cache.getOrLoad(), 'v2');
      expect(loadCount, 2);
    });
  });
}

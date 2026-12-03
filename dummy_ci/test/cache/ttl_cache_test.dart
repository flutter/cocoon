// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:test/test.dart';

void main() {
  group('TtlCache', () {
    test('returns cached value within TTL and reloads after expiry', () async {
      var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      final cache = TtlCache<String>(
        ttl: const Duration(seconds: 60),
        clock: () => now,
      );

      var loadCount = 0;
      Future<String> loader() async => 'v${++loadCount}';

      expect(cache.peek, isNull);
      expect(await cache.getOrLoad(loader), 'v1');
      expect(cache.peek, 'v1');

      now = now.add(const Duration(seconds: 59));
      expect(await cache.getOrLoad(loader), 'v1');
      expect(loadCount, 1);

      now = now.add(const Duration(seconds: 1));
      expect(cache.peek, isNull);
      expect(await cache.getOrLoad(loader), 'v2');
      expect(loadCount, 2);
    });

    test('coalesces concurrent cache misses into one loader call', () async {
      final cache = TtlCache<String>(ttl: const Duration(minutes: 5));
      final completer = Completer<String>();
      var loadCount = 0;

      Future<String> loader() {
        loadCount++;
        return completer.future;
      }

      final f1 = cache.getOrLoad(loader);
      final f2 = cache.getOrLoad(loader);
      final f3 = cache.getOrLoad(loader);

      expect(loadCount, 1);
      completer.complete('shared-value');

      expect(await Future.wait(<Future<String>>[f1, f2, f3]), <String>[
        'shared-value',
        'shared-value',
        'shared-value',
      ]);
      expect(loadCount, 1);
    });

    test('does not cache values rejected by shouldCache', () async {
      final cache = TtlCache<String?>(ttl: const Duration(minutes: 5));
      var loadCount = 0;

      final first = await cache.getOrLoad(() async {
        loadCount++;
        return null;
      }, shouldCache: (String? v) => v != null);
      expect(first, isNull);
      expect(cache.peek, isNull);

      final second = await cache.getOrLoad(() async {
        loadCount++;
        return 'populated';
      }, shouldCache: (String? v) => v != null);
      expect(second, 'populated');
      expect(cache.peek, 'populated');
      expect(loadCount, 2);
    });

    test('does not cache errors and allows subsequent retry', () async {
      final cache = TtlCache<String>(ttl: const Duration(minutes: 5));
      final completer = Completer<String>();
      var loadCount = 0;

      final f1 = cache.getOrLoad(() {
        loadCount++;
        return completer.future;
      });
      final f2 = cache.getOrLoad(() {
        loadCount++;
        return completer.future;
      });

      completer.completeError(StateError('transient failure'));

      await expectLater(f1, throwsStateError);
      await expectLater(f2, throwsStateError);
      expect(loadCount, 1);
      expect(cache.peek, isNull);

      final recovered = await cache.getOrLoad(() async {
        loadCount++;
        return 'ok';
      });
      expect(recovered, 'ok');
      expect(loadCount, 2);
    });

    test('supports forceRefresh and invalidate', () async {
      final cache = TtlCache<String>(ttl: const Duration(minutes: 5));
      var loadCount = 0;
      Future<String> loader() async => 'v${++loadCount}';

      expect(await cache.getOrLoad(loader), 'v1');
      expect(await cache.getOrLoad(loader, forceRefresh: true), 'v2');
      expect(loadCount, 2);

      cache.invalidate();
      expect(cache.peek, isNull);
      expect(await cache.getOrLoad(loader), 'v3');
    });
  });
}

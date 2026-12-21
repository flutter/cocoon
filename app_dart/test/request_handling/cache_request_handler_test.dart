// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart' show log;
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/request_handling/cache_request_handler.dart';
import 'package:cocoon_service/src/request_handling/http_utils.dart';
import 'package:cocoon_service/src/request_handling/request_handler.dart';
import 'package:cocoon_service/src/request_handling/response.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:test/test.dart';

import '../src/request_handling/request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late FakeConfig config;
  late RequestHandlerTester tester;

  late CacheService cache;

  const testHttpPath = '/cache_request_handler_test';

  setUp(() async {
    config = FakeConfig();
    tester = RequestHandlerTester(request: FakeHttpRequest(path: testHttpPath));
    cache = CacheService.inMemory();
  });

  test('fails retrieving an unexpected cached value', () async {
    const responseKey = '$testHttpPath:';
    const expectedResponse = 'Hello, World!';
    final expectedBody = Response.string(expectedResponse);
    final fallbackHandler = FakeRequestHandler(
      body: expectedBody,
      config: FakeConfig(),
    );

    final serializedBody = await expectedBody.body.first;

    await cache.set(
      CacheRequestHandler.responseSubcacheName,
      responseKey,
      serializedBody,
    );

    final cacheRequestHandler = CacheRequestHandler(
      delegate: fallbackHandler,
      cache: cache,
      config: config,
    );

    await expectLater(tester.get(cacheRequestHandler), throwsStateError);
  });

  test('stores HTTP status, contentType, and headers in cache', () async {
    final fallbackHandler = FakeRequestHandler(
      body: Response.string(
        'hello!',
        statusCode: 400,
        contentType: kContentTypeJson,
        headers: const <String, String>{
          HttpHeaders.cacheControlHeader: 'public, max-age=60',
        },
      ),
      config: FakeConfig(),
    );

    final cacheRequestHandler = CacheRequestHandler(
      delegate: fallbackHandler,
      cache: cache,
      config: config,
    );

    final response = await tester.get(cacheRequestHandler);
    expect(response.statusCode, 400);
    expect(
      response.contentType,
      isA<MediaType>().having((c) => '$c', 'type', kContentTypeJson.toString()),
    );
    expect(response.headers, const <String, String>{
      HttpHeaders.cacheControlHeader: 'public, max-age=60',
    });

    // Verify cached response preserves headers on cache hit.
    final cachedResponse = await tester.get(cacheRequestHandler);
    expect(fallbackHandler.callCount, 1);
    expect(cachedResponse.statusCode, 400);
    expect('${cachedResponse.contentType}', '$kContentTypeJson');
    expect(cachedResponse.headers, const <String, String>{
      HttpHeaders.cacheControlHeader: 'public, max-age=60',
    });
  });

  test('fallback handler called when cache is empty', () async {
    final fallbackHandler = FakeRequestHandler(
      body: Response.string('hello!'),
      config: FakeConfig(),
    );

    final cacheRequestHandler = CacheRequestHandler(
      delegate: fallbackHandler,
      cache: cache,
      config: config,
    );

    expect(fallbackHandler.callCount, 0);
    await tester.get(cacheRequestHandler);
    expect(fallbackHandler.callCount, 1);
  });

  test('flush cache param calls purge', () async {
    tester = RequestHandlerTester(
      request: FakeHttpRequest(
        path: testHttpPath,
        queryParametersValue: <String, String>{
          CacheRequestHandler.flushCacheQueryParam: 'true',
        },
      ),
    );
    final fallbackHandler = FakeRequestHandler(
      body: Response.emptyOk,
      config: FakeConfig(),
    );

    const responseKey = '$testHttpPath:';
    const expectedResponse = 'Hello, World!';
    final expectedBody = Response.string(expectedResponse);

    final serializedBody = await expectedBody.body.first;

    // set an existing response for the request
    await cache.set(
      CacheRequestHandler.responseSubcacheName,
      responseKey,
      serializedBody,
    );

    final cacheRequestHandler = CacheRequestHandler(
      delegate: fallbackHandler,
      cache: cache,
      config: config,
    );

    expect(fallbackHandler.callCount, 0);

    final body = await tester.get(cacheRequestHandler);
    final response = await body.body.first;
    final strResponse = utf8.decode(response);

    // the mock should update the cache to have null -> empty string
    expect(strResponse, '');
    expect(fallbackHandler.callCount, 1);
  });

  Future<Uint8List> bodyOf(Response response) async {
    return Uint8List.fromList([
      for (final chunk in await response.body.toList()) ...chunk,
    ]);
  }

  test('serves the cached body byte for byte', () async {
    final bytes = Uint8List.fromList([
      for (var i = 0; i < 4096; i++) (i * 31) % 256,
    ]);
    final fallbackHandler = FakeRequestHandler(
      body: Response.stream(
        Stream.value(bytes),
        contentType: kContentTypeBinary,
      ),
      config: FakeConfig(),
    );
    final cacheRequestHandler = CacheRequestHandler(
      delegate: fallbackHandler,
      cache: cache,
      config: config,
    );

    expect(await bodyOf(await tester.get(cacheRequestHandler)), bytes);
    // And again, this time from the cache.
    expect(await bodyOf(await tester.get(cacheRequestHandler)), bytes);
    expect(fallbackHandler.callCount, 1);
  });

  test('stores the body the way the cache wants large values', () async {
    final compressingCache = _SwitchableCache()..compresses = true;
    // Like the responses this is for: long and repetitive.
    final body = '{"Status":"Succeeded","BuilderName":"Linux analyze"},' * 2000;
    final fallbackHandler = FakeRequestHandler(
      body: Response.string(
        body,
        contentType: kContentTypeJson,
        headers: const {HttpHeaders.cacheControlHeader: 'no-store'},
      ),
      config: FakeConfig(),
    );
    final cacheRequestHandler = CacheRequestHandler(
      delegate: fallbackHandler,
      cache: compressingCache,
      config: config,
    );

    final created = await tester.get(cacheRequestHandler);
    expect(utf8.decode(await bodyOf(created)), body);

    final stored = await compressingCache.get(
      CacheRequestHandler.responseSubcacheName,
      '$testHttpPath:',
    );
    expect(stored!.length, lessThan(body.length ~/ 10));

    // A hit has everything the original response had.
    final hit = await tester.get(cacheRequestHandler);
    expect(fallbackHandler.callCount, 1);
    expect(utf8.decode(await bodyOf(hit)), body);
    expect(hit.statusCode, HttpStatus.ok);
    expect('${hit.contentType}', '$kContentTypeJson');
    expect(hit.headers, const {HttpHeaders.cacheControlHeader: 'no-store'});
  });

  test('reads an entry whether or not it was compressed', () async {
    // The instances of the server share the cache. While a new version is
    // being rolled out, they need not agree on what to compress.
    final sharedCache = _SwitchableCache();
    final body = '{"Status":"Succeeded","BuilderName":"Linux analyze"},' * 200;
    final cacheRequestHandler = CacheRequestHandler(
      delegate: FakeRequestHandler(
        body: Response.string(body, contentType: kContentTypeJson),
        config: FakeConfig(),
      ),
      cache: sharedCache,
      config: config,
    );
    Future<Uint8List?> stored() => sharedCache.get(
      CacheRequestHandler.responseSubcacheName,
      '$testHttpPath:',
    );

    final sizes = <bool, int>{};
    for (final writerCompresses in [false, true]) {
      await sharedCache.purge(
        CacheRequestHandler.responseSubcacheName,
        '$testHttpPath:',
      );
      sharedCache.compresses = writerCompresses;
      await tester.get(cacheRequestHandler);
      final entry = await stored();
      sizes[writerCompresses] = entry!.length;

      sharedCache.compresses = !writerCompresses;
      final hit = await tester.get(cacheRequestHandler);

      final reason = 'written with compresses=$writerCompresses';
      expect(await stored(), entry, reason: reason);
      expect(hit.statusCode, HttpStatus.ok, reason: reason);
      expect('${hit.contentType}', '$kContentTypeJson', reason: reason);
      expect(utf8.decode(await bodyOf(hit)), body, reason: reason);
    }
    expect(sizes[true], lessThan(sizes[false]! ~/ 10));
  });

  test('does not read back the entry it has just made', () async {
    // This cache gives entries a body that nothing can read. On a miss that
    // does not matter; a hit is what has to read it.
    final unreadable = _UnreadableCache();
    final fallbackHandler = FakeRequestHandler(
      body: Response.string(
        'hello!',
        statusCode: 400,
        contentType: kContentTypeJson,
        headers: const {HttpHeaders.cacheControlHeader: 'no-store'},
      ),
      config: FakeConfig(),
    );
    final cacheRequestHandler = CacheRequestHandler(
      delegate: fallbackHandler,
      cache: unreadable,
      config: config,
    );

    final miss = await tester.get(cacheRequestHandler);
    expect(utf8.decode(await bodyOf(miss)), 'hello!');
    expect(miss.statusCode, 400);
    expect('${miss.contentType}', '$kContentTypeJson');
    expect(miss.headers, const {HttpHeaders.cacheControlHeader: 'no-store'});
    expect(unreadable.compressed, 1);

    await expectLater(tester.get(cacheRequestHandler), throwsFormatException);
    expect(fallbackHandler.callCount, 1);
  });

  test('fails retrieving an entry that is cut short', () async {
    final fallbackHandler = FakeRequestHandler(
      body: Response.string('Hello, World!'),
      config: FakeConfig(),
    );
    final cacheRequestHandler = CacheRequestHandler(
      delegate: fallbackHandler,
      cache: cache,
      config: config,
    );
    await tester.get(cacheRequestHandler);
    const responseKey = '$testHttpPath:';
    final stored = await cache.get(
      CacheRequestHandler.responseSubcacheName,
      responseKey,
    );

    // Keep the start of the entry, which says how long the rest should be.
    await cache.set(
      CacheRequestHandler.responseSubcacheName,
      responseKey,
      Uint8List.sublistView(stored!, 0, 10),
    );

    await expectLater(tester.get(cacheRequestHandler), throwsStateError);
  });

  group('once the response is to be made again', () {
    const ttl = Duration(seconds: 60);
    late DateTime now;
    late _Numbered delegate;
    late _RecordingCache recording;
    late CacheRequestHandler handler;

    Future<String> ask() async {
      return utf8.decode(await bodyOf(await tester.get(handler)));
    }

    setUp(() {
      now = DateTime.utc(2026, 12, 16, 12);
      delegate = _Numbered(config: config);
      recording = _RecordingCache();
      handler = CacheRequestHandler(
        delegate: delegate,
        cache: recording,
        config: config,
        ttl: ttl,
        now: () => now,
      );
    });

    test('serves the same response until then', () async {
      expect(await ask(), 'response 1');
      now = now.add(ttl - const Duration(milliseconds: 1));
      expect(await ask(), 'response 1');
      expect(delegate.calls, 1);
    });

    test('the next request makes it and gets the new one', () async {
      expect(await ask(), 'response 1');
      now = now.add(ttl);

      expect(await ask(), 'response 2');
      expect(delegate.calls, 2);
      // And that is what the cache has from then on.
      expect(await ask(), 'response 2');
      expect(delegate.calls, 2);
    });

    test('requests that arrive meanwhile get the one that is there, '
        'without waiting', () async {
      expect(await ask(), 'response 1');
      now = now.add(ttl);

      delegate.hold = Completer<void>();
      final making = ask();
      await delegate.entered.future;

      // Nothing has been made yet, and these are answered all the same.
      expect(await [ask(), ask(), ask()].wait, [
        'response 1',
        'response 1',
        'response 1',
      ]);
      expect(delegate.calls, 2);
      // Nor did any of them stay to try again for the lock that is taken.
      expect(recording.lockRetries.skip(1), [0, 0, 0, 0]);

      delegate.hold!.complete();
      expect(await making, 'response 2');
      expect(await ask(), 'response 2');
      expect(delegate.calls, 2);
    });

    test('counts the time from when a response was made', () async {
      delegate.hold = Completer<void>();
      final first = ask();
      await delegate.entered.future;
      // Making it took ten seconds.
      now = now.add(const Duration(seconds: 10));
      delegate.hold!.complete();
      expect(await first, 'response 1');
      delegate.hold = null;

      now = now.add(ttl - const Duration(seconds: 1));
      expect(await ask(), 'response 1');
      now = now.add(const Duration(seconds: 1));
      expect(await ask(), 'response 2');
    });

    test('keeps it in the cache for a while longer than that', () async {
      await ask();
      expect(recording.ttls, [ttl + CacheRequestHandler.staleWhileRevalidate]);

      now = now.add(ttl);
      await ask();
      expect(recording.ttls, [
        ttl + CacheRequestHandler.staleWhileRevalidate,
        ttl + CacheRequestHandler.staleWhileRevalidate,
      ]);
    });

    test(
      'does not make it twice when another request has just made it',
      () async {
        expect(await ask(), 'response 1');
        now = now.add(ttl);

        // This request finds response 1 past its time. Before it gets the
        // lock, another one has made response 2 and let go of the lock.
        recording.beforeNextLock = () async {
          recording.beforeNextLock = null;
          expect(await ask(), 'response 2');
        };

        expect(await ask(), 'response 2');
        expect(delegate.calls, 2);
      },
    );

    test('a request that fails to make it does not take the one that is '
        'there away', () async {
      expect(await ask(), 'response 1');
      now = now.add(ttl);

      delegate.fail = true;
      await expectLater(ask(), throwsStateError);
      delegate.fail = false;

      // The next one tries again, and until it is done the old one is there.
      delegate.hold = Completer<void>();
      final making = ask();
      await delegate.entered.future;
      expect(await ask(), 'response 1');
      delegate.hold!.complete();
      expect(await making, 'response 3');
    });

    test('a request that finds nothing while it is being made again waits '
        'for that', () async {
      expect(await ask(), 'response 1');
      now = now.add(ttl);

      delegate.hold = Completer<void>();
      final making = ask();
      await delegate.entered.future;

      // Making it takes so long that the old one is gone from the cache.
      await recording.purge(
        CacheRequestHandler.responseSubcacheName,
        '$testHttpPath:',
      );
      final other = ask();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(delegate.calls, 2);

      delegate.hold!.complete();
      expect(await making, 'response 2');
      expect(await other, 'response 2');
      expect(delegate.calls, 2);
    });

    test('flushCache makes it again there and then', () async {
      expect(await ask(), 'response 1');

      tester.request = FakeHttpRequest(
        path: testHttpPath,
        queryParametersValue: {
          CacheRequestHandler.flushCacheQueryParam: 'true',
        },
      );
      expect(await ask(), 'response 2');
    });

    test('serves an entry that does not say when to make it again for as '
        'long as it is there', () async {
      // What the entries looked like before they said so.
      final metadata = utf8.encode(json.encode({'statusCode': 200}));
      final entry = BytesBuilder()
        ..add(
          (ByteData(8)
                ..setUint32(0, 0xFACEFEEE)
                ..setUint32(4, metadata.length))
              .buffer
              .asUint8List(),
        )
        ..add(metadata)
        ..add(recording.compress(utf8.encode('from before')));
      await recording.set(
        CacheRequestHandler.responseSubcacheName,
        '$testHttpPath:',
        entry.takeBytes(),
      );

      now = now.add(const Duration(days: 1));
      expect(await ask(), 'from before');
      expect(delegate.calls, 0);
    });

    group('logging', () {
      /// Matches a log with exactly one line about the response cache, of
      /// the form `Response cache: <pattern> for <request URI>`.
      Matcher loggedOnce(String pattern) {
        return bufferedLoggerOf(
          containsOnce(
            logThat(
              message: matches(
                RegExp(
                  '^Response cache: $pattern for '
                  '${RegExp.escape(testHttpPath)}\$',
                ),
              ),
              severity: atMostInfo,
            ),
          ),
        );
      }

      const steps = r'\(handler \d+ ms, compression \d+ ms\)';

      test('a cache miss is logged with the time of each step', () async {
        await ask();

        expect(log, loggedOnce('miss, computed in \\d+ ms $steps'));
      });

      test('a fast cache hit is not logged', () async {
        await ask();
        await ask();

        expect(
          log,
          bufferedLoggerOf(
            isNot(contains(logThat(message: contains(': hit')))),
          ),
        );
      });

      test('recomputing a stale response is logged with the time of each '
          'step', () async {
        await ask();
        now = now.add(ttl);
        await ask();

        expect(log, loggedOnce('stale, recomputed in \\d+ ms $steps'));
      });

      test('serving a stale response while another request recomputes it '
          'is logged', () async {
        await ask();
        now = now.add(ttl);
        delegate.hold = Completer<void>();
        final recomputing = ask();
        await delegate.entered.future;

        await ask();
        expect(
          log,
          loggedOnce(
            r'stale, served while another request recomputes it in \d+ ms',
          ),
        );

        delegate.hold!.complete();
        await recomputing;
      });

      test('finding the response already recomputed by another request is '
          'logged', () async {
        await ask();
        now = now.add(ttl);
        recording.beforeNextLock = () async {
          recording.beforeNextLock = null;
          await ask();
        };
        await ask();

        expect(
          log,
          loggedOnce(
            r'hit, recomputed by another request just before in \d+ ms',
          ),
        );
      });

      test('a cache hit that had to wait is logged', () async {
        // The response is being computed for another request, which holds
        // the lock. This request waits for it.
        delegate.hold = Completer<void>();
        final computing = ask();
        await delegate.entered.future;
        final waiting = ask();
        await Future<void>.delayed(const Duration(milliseconds: 150));
        delegate.hold!.complete();

        expect(await computing, 'response 1');
        expect(await waiting, 'response 1');
        expect(delegate.calls, 1);
        expect(log, loggedOnce(r'hit in \d+ ms'));
      });
    });
  });
}

/// Answers `response 1`, `response 2` and so on, and can be held back or
/// made to fail.
// ignore: must_be_immutable
final class _Numbered extends RequestHandler {
  _Numbered({required super.config});

  /// How many times it was asked.
  int calls = 0;

  /// While this is set and not completed, a response is not finished.
  Completer<void>? hold;

  /// Completes when a response that is being held back has been started.
  Completer<void> entered = Completer<void>();

  /// Whether making a response fails.
  bool fail = false;

  @override
  Future<Response> get(Request request) async {
    final number = ++calls;
    if (hold case final hold?) {
      entered.complete();
      await hold.future;
      entered = Completer<void>();
    }
    if (fail) {
      throw StateError('Firestore is down');
    }
    return Response.string('response $number');
  }
}

/// A cache that remembers how long it was asked to keep each value and how
/// it was asked for each lock, and lets a test do something just before a
/// lock is taken.
final class _RecordingCache extends InMemoryCacheService {
  final List<Duration> ttls = [];

  /// For each time a lock was asked for, how many times it was to be tried
  /// again if it was taken.
  final List<int> lockRetries = [];

  Future<void> Function()? beforeNextLock;

  @override
  Future<Uint8List?> set(
    String subcacheName,
    String key,
    Uint8List? value, {
    Duration ttl = const Duration(minutes: 1),
  }) {
    if (value != null) {
      ttls.add(ttl);
    }
    return super.set(subcacheName, key, value, ttl: ttl);
  }

  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) async {
    await beforeNextLock?.call();
    lockRetries.add(retries);
    return super.tryLock(key, block, ttl, retries);
  }
}

/// A cache that compresses large values the way the one backed by Redis does,
/// when it is told to.
final class _SwitchableCache extends InMemoryCacheService {
  bool compresses = false;

  // Neither of these talks to Redis.
  final CacheService _redis = CacheService.redis();

  @override
  Uint8List compress(Uint8List value) =>
      compresses ? _redis.compress(value) : super.compress(value);
}

/// A cache that compresses large values in a way that nothing can undo.
final class _UnreadableCache extends InMemoryCacheService {
  /// How many values it has been given to compress.
  int compressed = 0;

  @override
  Uint8List compress(Uint8List value) {
    compressed++;
    return Uint8List.fromList([250, ...value]);
  }
}

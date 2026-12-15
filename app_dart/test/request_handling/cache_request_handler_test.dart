// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:typed_data';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/request_handling/cache_request_handler.dart';
import 'package:cocoon_service/src/request_handling/http_utils.dart';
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
    final compressingCache = _CompressingCache();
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
}

/// A cache that, like the one backed by Redis, compresses large values.
final class _CompressingCache extends InMemoryCacheService {
  @override
  Uint8List compress(Uint8List value) => Uint8List.fromList(gzip.encode(value));

  @override
  Uint8List decompress(Uint8List compressed) =>
      Uint8List.fromList(gzip.decode(compressed));
}

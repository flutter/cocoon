// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_common/core_extensions.dart';
import 'package:meta/meta.dart';

import '../request_handling/request_handler.dart';
import '../service/cache_service.dart';
import 'http_utils.dart';
import 'response.dart';

/// A [RequestHandler] for serving cached responses.
///
/// High traffic endpoints that have responses that do not change
/// based on request are good for caching. Additionally, saves
/// reading from Firestore which is expensive both timewise and monetarily.
final class CacheRequestHandler extends RequestHandler {
  /// Creates a new [CacheRequestHandler].
  const CacheRequestHandler({
    required RequestHandler delegate,
    required super.config,
    required CacheService cache,
    Duration ttl = const Duration(minutes: 1),
  }) : _ttl = ttl,
       _cache = cache,
       _delegate = delegate;

  final RequestHandler _delegate;
  final CacheService _cache;
  final Duration _ttl;

  /// The subcache that holds the responses.
  ///
  /// The name carries the version of the encoding of the entries (see
  /// [_CachedHttpResponse]). Instances of the server running different
  /// versions share one cache while a new version is being rolled out, and
  /// neither can read the other's entries; keeping the entries of each
  /// encoding under their own name means they never try to.
  @visibleForTesting
  static const String responseSubcacheName = 'response-v2';

  @visibleForTesting
  static const String flushCacheQueryParam = 'flushCache';

  /// Services a cached request.
  ///
  /// Given the query param [flushCacheQueryParam]=true, it will purge the
  /// response from the cache before getting it to set the cached response
  /// to the latest information.
  @override
  Future<Response> get(Request request) async {
    final responseKey = '${request.uri.path}:${request.uri.query}';

    if (request.uri.queryParameters[flushCacheQueryParam] == 'true') {
      await _cache.purge(responseSubcacheName, responseKey);
    }

    // On a miss, what is made for this request is what is sent. It is not
    // read back out of the entry that was just made of it: that would decode
    // the metadata and decompress the body only to arrive at this again.
    _CachedHttpResponse? created;
    final cachedBytes = await _cache.getOrCreateLocked(
      responseSubcacheName,
      responseKey,
      lockKey: 'cache_request:$responseKey',
      ttl: _ttl,
      createFn: () async {
        final response = await _createCachedResponse(request, _delegate);
        final bytes = response.toBytes(_cache);
        created = response;
        return bytes;
      },
    );

    final cachedResponse =
        created ?? _CachedHttpResponse.fromBytes(cachedBytes!);

    return Response.stream(
      Stream.value(cachedResponse.body),
      statusCode: cachedResponse.statusCode,
      contentType: cachedResponse.contentType,
      headers: cachedResponse.headers,
    );
  }

  /// Invokes [delegate.get], and returns the result as a [_CachedHttpResponse].
  Future<_CachedHttpResponse> _createCachedResponse(
    Request request,
    RequestHandler delegate,
  ) async {
    final response = await delegate.get(request);
    return _CachedHttpResponse._(
      response.statusCode,
      await response.body.collectBytes(),
      response.contentType,
      response.headers,
    );
  }
}

/// An HTTP response as it is stored in the cache.
///
/// The encoding is:
///
///  * 4 bytes: [_magic], which identifies this encoding;
///  * 4 bytes: the length of the metadata, big-endian;
///  * the metadata: a JSON object, in UTF-8, with the `statusCode` and, when
///    there are any, the `contentType` and the `headers`;
///  * the body, as returned by [CacheService.compress].
///
/// The body is kept out of the JSON, and is handed to the cache to compress,
/// because the responses worth caching are large (a page of the build
/// dashboard's statuses is over 4 MB of JSON) and what reading an entry costs
/// is proportional to its size in the cache.
///
/// Whether the body is compressed is up to the cache, and not the same
/// everywhere: the request handlers also run in the browser, as the
/// dashboard's fake backend, where there is no gzip. What
/// [CacheService.compress] returns says how it was made, so an entry can be
/// read whichever cache it was written through.
@immutable
final class _CachedHttpResponse {
  static const _magic = 0xFA_CE_FE_EE;
  static const _headerLength = 8;

  factory _CachedHttpResponse.fromBytes(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    if (bytes.length < _headerLength || data.getUint32(0) != _magic) {
      throw StateError('Unexpected cached HTTP response: ${_describe(bytes)}');
    }
    final bodyStart = _headerLength + data.getUint32(4);
    if (bodyStart > bytes.length) {
      throw StateError('Truncated cached HTTP response: ${_describe(bytes)}');
    }

    final metadata =
        json.decode(
              utf8.decode(
                Uint8List.sublistView(bytes, _headerLength, bodyStart),
              ),
            )
            as Map<String, Object?>;
    final contentType = metadata['contentType'] as String?;
    final rawHeaders = metadata['headers'] as Map<String, Object?>?;
    final headers = rawHeaders == null
        ? const <String, String>{}
        : <String, String>{
            for (final MapEntry(:key, :value) in rawHeaders.entries)
              key: value as String,
          };
    return _CachedHttpResponse._(
      metadata['statusCode'] as int,
      CacheService.decompress(Uint8List.sublistView(bytes, bodyStart)),
      contentType != null ? MediaType.parse(contentType) : null,
      headers,
    );
  }

  _CachedHttpResponse._(
    this.statusCode,
    this.body,
    this.contentType,
    this.headers,
  );

  final int statusCode;
  final Uint8List body;
  final MediaType? contentType;
  final Map<String, String> headers;

  /// Returns a binary encoding of the HTTP response, for storing in [cache].
  Uint8List toBytes(CacheService cache) {
    final metadata = utf8.encode(
      json.encode({
        'statusCode': statusCode,
        if (contentType case final contentType?) 'contentType': '$contentType',
        if (headers.isNotEmpty) 'headers': headers,
      }),
    );
    final header = ByteData(_headerLength)
      ..setUint32(0, _magic)
      ..setUint32(4, metadata.length);

    final output = BytesBuilder(copy: false);
    output.add(header.buffer.asUint8List());
    output.add(metadata);
    output.add(cache.compress(body));
    return output.takeBytes();
  }

  /// Describes [bytes] for an error message, without repeating all of them.
  static String _describe(Uint8List bytes) {
    const limit = 64;
    final start = base64.encode(
      Uint8List.sublistView(
        bytes,
        0,
        bytes.length < limit ? bytes.length : limit,
      ),
    );
    return '${bytes.length} bytes starting with "$start"';
  }
}

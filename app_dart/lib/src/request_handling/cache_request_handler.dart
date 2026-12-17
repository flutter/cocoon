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
///
/// A response is served from the cache for [ttl]. After that, the next
/// request has the delegate make it again, and the requests that arrive while
/// it does are given the response that is there, rather than made to wait:
/// making one can take seconds.
final class CacheRequestHandler extends RequestHandler {
  /// Creates a new [CacheRequestHandler].
  const CacheRequestHandler({
    required RequestHandler delegate,
    required super.config,
    required CacheService cache,
    Duration ttl = const Duration(minutes: 1),
    @visibleForTesting DateTime Function() now = DateTime.now,
  }) : _ttl = ttl,
       _cache = cache,
       _delegate = delegate,
       _now = now;

  final RequestHandler _delegate;
  final CacheService _cache;
  final Duration _ttl;
  final DateTime Function() _now;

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

  /// How long a response stays in the cache after its [_ttl] has passed.
  ///
  /// This is what the requests that arrive while it is being made again are
  /// given. It has to outlast the time from the end of the [_ttl] to the
  /// next request, plus the time making a response takes. A response that
  /// nobody asks for in that time is gone, and the next request waits for a
  /// new one.
  @visibleForTesting
  static const Duration keptWhileMadeAgain = Duration(seconds: 30);

  /// How long the request that makes a response keeps the others from making
  /// it too.
  static const Duration _lockTtl = Duration(seconds: 15);

  /// Services a cached request.
  ///
  /// Given the query param [flushCacheQueryParam]=true, it will purge the
  /// response from the cache before getting it to set the cached response
  /// to the latest information.
  @override
  Future<Response> get(Request request) async {
    final responseKey = '${request.uri.path}:${request.uri.query}';
    final lockKey = 'cache_request:$responseKey';

    if (request.uri.queryParameters[flushCacheQueryParam] == 'true') {
      await _cache.purge(responseSubcacheName, responseKey);
    }

    // What is made for this request is what is sent. It is not read back out
    // of the entry that was just made of it: that would decode the metadata
    // and decompress the body only to arrive at this again.
    _CachedHttpResponse? made;
    Future<Uint8List> make() async {
      final response = await _createCachedResponse(request, _delegate);
      final bytes = response.toBytes(_cache);
      made = response;
      return bytes;
    }

    final cachedBytes = await _cache.getOrCreateLocked(
      responseSubcacheName,
      responseKey,
      lockKey: lockKey,
      lockTtl: _lockTtl,
      ttl: _ttl + keptWhileMadeAgain,
      createFn: make,
    );
    var response = made ?? _CachedHttpResponse.fromBytes(cachedBytes!);

    if (made == null && response.isPastItsTime(_now())) {
      // The response is to be made again. Whoever gets the lock does that,
      // and sends the new one. A request that does not get it sends the one
      // it found: somebody is already at work on the next.
      await _cache.tryLock(
        lockKey,
        () async {
          // It may have been made between the look above and getting the lock.
          final bytes = await _cache.get(responseSubcacheName, responseKey);
          if (bytes != null) {
            final current = _CachedHttpResponse.fromBytes(bytes);
            if (!current.isPastItsTime(_now())) {
              response = current;
              return;
            }
          }
          await _cache.set(
            responseSubcacheName,
            responseKey,
            await make(),
            ttl: _ttl + keptWhileMadeAgain,
          );
          response = made!;
        },
        _lockTtl,
        0,
      );
    }

    return Response.stream(
      Stream.value(response.body),
      statusCode: response.statusCode,
      contentType: response.contentType,
      headers: response.headers,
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
      _now().add(_ttl),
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
///    there are any, the `contentType` and the `headers`, and with
///    `madeAgainAfter`, the time (in milliseconds since the epoch) from which
///    the response is to be made again;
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
    final madeAgainAfter = metadata['madeAgainAfter'] as int?;
    return _CachedHttpResponse._(
      metadata['statusCode'] as int,
      CacheService.decompress(Uint8List.sublistView(bytes, bodyStart)),
      contentType != null ? MediaType.parse(contentType) : null,
      headers,
      madeAgainAfter == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(madeAgainAfter),
    );
  }

  _CachedHttpResponse._(
    this.statusCode,
    this.body,
    this.contentType,
    this.headers,
    this.madeAgainAfter,
  );

  final int statusCode;
  final Uint8List body;
  final MediaType? contentType;
  final Map<String, String> headers;

  /// The time from which this response is to be made again.
  ///
  /// An entry written before there was such a time has none: it is served
  /// for as long as it is in the cache, as it always was.
  final DateTime? madeAgainAfter;

  /// Whether, at [now], this response is to be made again.
  bool isPastItsTime(DateTime now) {
    return madeAgainAfter != null && !now.isBefore(madeAgainAfter!);
  }

  /// Returns a binary encoding of the HTTP response, for storing in [cache].
  Uint8List toBytes(CacheService cache) {
    final metadata = utf8.encode(
      json.encode({
        'statusCode': statusCode,
        if (contentType case final contentType?) 'contentType': '$contentType',
        if (headers.isNotEmpty) 'headers': headers,
        if (madeAgainAfter case final madeAgainAfter?)
          'madeAgainAfter': madeAgainAfter.millisecondsSinceEpoch,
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

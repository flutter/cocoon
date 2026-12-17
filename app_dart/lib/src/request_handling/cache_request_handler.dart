// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_common/core_extensions.dart';
import 'package:cocoon_server/logging.dart';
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
/// A cached response is fresh for [ttl]. After that it is stale: the next
/// request has the delegate recompute it, and requests that arrive while that
/// is in progress are served the stale response instead of waiting
/// (stale-while-revalidate). Recomputing a response can take seconds.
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

  /// How long a stale response stays in the cache after its [_ttl], so that
  /// it can be served while a new one is being computed.
  ///
  /// It has to cover the time from the end of the [_ttl] until the next
  /// request arrives, plus the time it takes to compute a response. If no
  /// request arrives in that window, the entry expires and the next request
  /// waits for a new response.
  @visibleForTesting
  static const Duration staleWhileRevalidate = Duration(seconds: 30);

  /// How long the request that computes a response holds the lock that stops
  /// other requests from computing it too.
  static const Duration _lockTtl = Duration(seconds: 15);

  /// A cache hit that takes at least this long is logged: the request most
  /// likely waited for another request that was computing the response.
  static const Duration _slowHit = Duration(milliseconds: 100);

  /// Services a cached request.
  ///
  /// Given the query param [flushCacheQueryParam]=true, it will purge the
  /// response from the cache before getting it to set the cached response
  /// to the latest information.
  @override
  Future<Response> get(Request request) async {
    final responseKey = '${request.uri.path}:${request.uri.query}';
    final lockKey = 'cache_request:$responseKey';
    final total = Stopwatch()..start();

    if (request.uri.queryParameters[flushCacheQueryParam] == 'true') {
      await _cache.purge(responseSubcacheName, responseKey);
    }

    // The response computed for this request is the one that is sent. It is
    // not read back from the cache entry that was just written: that would
    // decode the metadata and decompress the body to get the same thing.
    _CachedHttpResponse? computed;
    var handlerTime = Duration.zero;
    var compressTime = Duration.zero;
    Future<Uint8List> compute() async {
      final timer = Stopwatch()..start();
      final response = await _createCachedResponse(request, _delegate);
      handlerTime = timer.elapsed;
      final bytes = response.toBytes(_cache);
      compressTime = timer.elapsed - handlerTime;
      computed = response;
      return bytes;
    }

    final cachedBytes = await _cache.getOrCreateLocked(
      responseSubcacheName,
      responseKey,
      lockKey: lockKey,
      lockTtl: _lockTtl,
      ttl: _ttl + staleWhileRevalidate,
      createFn: compute,
    );
    var response = computed ?? _CachedHttpResponse.fromBytes(cachedBytes!);
    var outcome = computed == null ? 'hit' : 'miss, computed';

    if (computed == null && response.isStale(_now())) {
      // The response is stale. The request that gets the lock recomputes it
      // and returns the new one. A request that does not get the lock returns
      // the stale response: another request is already recomputing it.
      outcome = 'stale, served while another request recomputes it';
      await _cache.tryLock(
        lockKey,
        () async {
          // Another request may have finished recomputing it between the
          // read above and this request taking the lock.
          final bytes = await _cache.get(responseSubcacheName, responseKey);
          if (bytes != null) {
            final current = _CachedHttpResponse.fromBytes(bytes);
            if (!current.isStale(_now())) {
              response = current;
              outcome = 'hit, recomputed by another request just before';
              return;
            }
          }
          await _cache.set(
            responseSubcacheName,
            responseKey,
            await compute(),
            ttl: _ttl + staleWhileRevalidate,
          );
          response = computed!;
          outcome = 'stale, recomputed';
        },
        _lockTtl,
        0,
      );
    }

    // One line for every request that was not a fast cache hit, so that a
    // slow request can be explained from the log: it computed the response
    // (and where the time went), or it waited for another request that did.
    // The time that is not the handler's or the compression's went into the
    // cache: looking the entry up, taking the lock, and storing the entry.
    if (outcome != 'hit' || total.elapsed >= _slowHit) {
      final steps = computed == null
          ? ''
          : ' (handler ${handlerTime.inMilliseconds} ms, '
                'compression ${compressTime.inMilliseconds} ms)';
      log.debug(
        'Response cache: $outcome in ${total.elapsedMilliseconds} ms$steps '
        'for ${request.uri}',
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
///    `staleAfter`, the time (in milliseconds since the epoch) from which the
///    response is stale and should be recomputed;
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
    final staleAfter = metadata['staleAfter'] as int?;
    return _CachedHttpResponse._(
      metadata['statusCode'] as int,
      CacheService.decompress(Uint8List.sublistView(bytes, bodyStart)),
      contentType != null ? MediaType.parse(contentType) : null,
      headers,
      staleAfter == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(staleAfter),
    );
  }

  _CachedHttpResponse._(
    this.statusCode,
    this.body,
    this.contentType,
    this.headers,
    this.staleAfter,
  );

  final int statusCode;
  final Uint8List body;
  final MediaType? contentType;
  final Map<String, String> headers;

  /// The time from which this response is stale and should be recomputed.
  ///
  /// An entry written by a version of the server that did not record this has
  /// none: it is served for as long as it is in the cache, as before.
  final DateTime? staleAfter;

  /// Whether this response is stale at [now].
  bool isStale(DateTime now) {
    return staleAfter != null && !now.isBefore(staleAfter!);
  }

  /// Returns a binary encoding of the HTTP response, for storing in [cache].
  Uint8List toBytes(CacheService cache) {
    final metadata = utf8.encode(
      json.encode({
        'statusCode': statusCode,
        if (contentType case final contentType?) 'contentType': '$contentType',
        if (headers.isNotEmpty) 'headers': headers,
        if (staleAfter case final staleAfter?)
          'staleAfter': staleAfter.millisecondsSinceEpoch,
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

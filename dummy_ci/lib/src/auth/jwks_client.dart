// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;
import 'package:jose_plus/jose.dart';
import 'package:logging/logging.dart';

import '../cache/ttl_value.dart';

final Logger _log = Logger('JwksClient');

/// Default maximum JWKS HTTP response size (64 KB).
const int kDefaultJwksMaxResponseBytes = 64 * 1024;

/// Default HTTP timeout when fetching remote JWKS endpoints (3 seconds).
const Duration kDefaultJwksRequestTimeout = Duration(seconds: 3);

/// Exception thrown when fetching or parsing a remote JWKS document fails.
final class JwksFetchException implements Exception {
  /// Creates a [JwksFetchException].
  const JwksFetchException(this.message);

  /// Human-readable description of the fetch failure.
  final String message;

  @override
  String toString() => 'JwksFetchException: $message';
}

/// Fetches and caches public keys from a remote RFC 7517 JWKS endpoint.
///
/// Features:
/// - 64 KB response body cap enforced while streaming.
/// - Single total HTTP timeout across request and body read (default 3s).
/// - In-memory TTL cache with single-flight coalescing.
/// - Cooldown-protected forced refresh when an unknown `kid` is encountered,
///   with coalescing across concurrent rotation lookups.
final class JwksClient {
  /// Creates a [JwksClient] for [jwksUri].
  JwksClient({
    required this.jwksUri,
    http.Client? httpClient,
    Duration cacheTtl = const Duration(seconds: 300),
    this.refreshCooldown = const Duration(seconds: 30),
    this.requestTimeout = kDefaultJwksRequestTimeout,
    this.maxResponseBytes = kDefaultJwksMaxResponseBytes,
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsClient = httpClient == null {
    _cache = TtlValue<Map<String, JsonWebKey>>(
      ttl: cacheTtl,
      loader: _fetchKeys,
    );
  }

  /// Remote JWKS endpoint URI.
  final Uri jwksUri;

  /// Minimum duration between successful forced JWKS refreshes on unknown
  /// `kid`.
  final Duration refreshCooldown;

  /// Total timeout for a single HTTP fetch (request + body read).
  final Duration requestTimeout;

  /// Maximum allowed response body size in bytes.
  final int maxResponseBytes;

  final http.Client _httpClient;
  final bool _ownsClient;
  late final TtlValue<Map<String, JsonWebKey>> _cache;

  DateTime? _lastForcedRefreshAt;
  Future<Map<String, JsonWebKey>>? _inFlightForcedRefresh;

  /// Looks up the [JsonWebKey] for [kid].
  ///
  /// If [kid] is absent from a cached key set, joins any in-flight forced
  /// refresh or triggers a single-flight forced refresh when [refreshCooldown]
  /// has elapsed since the last successful forced refresh.
  Future<JsonWebKey?> getKeyById(String kid) async {
    final wasWarm = _cache.peek != null;
    final keys = await _cache.getOrLoad();
    final found = keys[kid];
    if (found != null) {
      return found;
    }

    // If the cache was cold, `_fetchKeys` just fetched fresh keys.
    if (!wasWarm) {
      return null;
    }

    final inFlightRefresh = _inFlightForcedRefresh;
    if (inFlightRefresh != null) {
      final refreshed = await inFlightRefresh;
      return refreshed[kid];
    }

    final now = clock.now().toUtc();
    final lastForced = _lastForcedRefreshAt;
    if (lastForced != null && now.isBefore(lastForced.add(refreshCooldown))) {
      return null;
    }

    late final Future<Map<String, JsonWebKey>> refreshFuture;
    refreshFuture = _cache
        .getOrLoad(forceRefresh: true)
        .then((Map<String, JsonWebKey> refreshed) {
          _lastForcedRefreshAt = clock.now().toUtc();
          return refreshed;
        })
        .whenComplete(() {
          if (identical(_inFlightForcedRefresh, refreshFuture)) {
            _inFlightForcedRefresh = null;
          }
        });
    _inFlightForcedRefresh = refreshFuture;
    final refreshed = await refreshFuture;
    return refreshed[kid];
  }

  Future<Map<String, JsonWebKey>> _fetchKeys() async {
    final request = http.Request('GET', jwksUri)
      ..headers['Accept'] = 'application/json';
    final stopwatch = Stopwatch()..start();

    final http.StreamedResponse response;
    try {
      response = await _httpClient.send(request).timeout(requestTimeout);
    } on TimeoutException {
      throw JwksFetchException(
        'Timed out fetching JWKS from $jwksUri after '
        '${requestTimeout.inMilliseconds}ms.',
      );
    } catch (error) {
      throw JwksFetchException('Failed to fetch JWKS from $jwksUri: $error');
    }

    if (response.statusCode != 200) {
      await _cancelResponseStream(response.stream);
      throw JwksFetchException(
        'JWKS endpoint $jwksUri returned HTTP ${response.statusCode}.',
      );
    }

    final contentLength = response.contentLength;
    if (contentLength != null && contentLength > maxResponseBytes) {
      await _cancelResponseStream(response.stream);
      throw JwksFetchException(
        'JWKS response Content-Length ($contentLength) exceeds '
        '$maxResponseBytes bytes.',
      );
    }

    final remaining = requestTimeout - stopwatch.elapsed;
    if (remaining <= Duration.zero) {
      await _cancelResponseStream(response.stream);
      throw JwksFetchException(
        'Timed out reading JWKS body from $jwksUri after '
        '${requestTimeout.inMilliseconds}ms.',
      );
    }

    final bytes = await _readBoundedBytes(response.stream, remaining);
    return _parseJwks(bytes);
  }

  Future<Uint8List> _readBoundedBytes(
    http.ByteStream stream,
    Duration timeout,
  ) {
    final builder = BytesBuilder(copy: false);
    final completer = Completer<Uint8List>();
    var finished = false;
    StreamSubscription<List<int>>? subscription;
    Timer? timer;

    Future<void> fail(JwksFetchException error) async {
      if (finished) {
        return;
      }
      finished = true;
      timer?.cancel();
      try {
        await subscription?.cancel();
      } catch (_) {}
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
    }

    timer = Timer(timeout, () {
      unawaited(
        fail(
          JwksFetchException(
            'Timed out reading JWKS body from $jwksUri after '
            '${requestTimeout.inMilliseconds}ms.',
          ),
        ),
      );
    });

    subscription = stream.listen(
      (List<int> chunk) {
        if (finished) {
          return;
        }
        if (builder.length + chunk.length > maxResponseBytes) {
          unawaited(
            fail(
              JwksFetchException(
                'JWKS response exceeds maximum size of '
                '$maxResponseBytes bytes.',
              ),
            ),
          );
          return;
        }
        builder.add(chunk);
      },
      onError: (Object error) {
        unawaited(
          fail(
            JwksFetchException(
              'Failed reading JWKS body from $jwksUri: $error',
            ),
          ),
        );
      },
      onDone: () {
        if (finished) {
          return;
        }
        finished = true;
        timer?.cancel();
        completer.complete(builder.takeBytes());
      },
      cancelOnError: true,
    );

    return completer.future;
  }

  Future<void> _cancelResponseStream(http.ByteStream stream) async {
    try {
      await stream.listen((_) {}, onError: (Object _) {}).cancel();
    } catch (_) {
      // Best-effort cleanup so underlying sockets are released back to pool.
    }
  }

  Map<String, JsonWebKey> _parseJwks(Uint8List bytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException catch (error) {
      throw JwksFetchException('Invalid JWKS JSON from $jwksUri: $error');
    }

    if (decoded is! Map<String, Object?>) {
      throw JwksFetchException(
        'Expected JSON object from JWKS endpoint $jwksUri.',
      );
    }

    final rawKeys = decoded['keys'];
    if (rawKeys is! List<Object?>) {
      throw JwksFetchException(
        'Expected "keys" array in JWKS response from $jwksUri.',
      );
    }

    final keysByKid = <String, JsonWebKey>{};
    for (final entry in rawKeys) {
      if (entry is! Map<Object?, Object?>) {
        continue;
      }
      final keyMap = <String, dynamic>{
        for (final pair in entry.entries) '${pair.key}': pair.value,
      };
      final kid = keyMap['kid'];
      if (kid is! String || kid.isEmpty) {
        continue;
      }
      try {
        final key = JsonWebKey.fromJson(keyMap);
        if (key != null) {
          keysByKid[kid] = key;
        }
      } catch (error) {
        _log.warning('Skipping unparseable JWK with kid "$kid": $error');
      }
    }
    if (keysByKid.isEmpty) {
      throw JwksFetchException(
        'JWKS endpoint $jwksUri returned no usable keys.',
      );
    }
    return keysByKid;
  }

  /// Releases owned HTTP resources.
  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

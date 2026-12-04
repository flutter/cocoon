// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:jose_plus/jose.dart';
import 'package:logging/logging.dart';

import '../cache/ttl_cache.dart';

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
/// - Configurable HTTP timeout (default 3 seconds).
/// - In-memory TTL cache with single-flight coalescing.
/// - Cooldown-protected forced refresh when an unknown `kid` is encountered.
final class JwksClient {
  /// Creates a [JwksClient] for [jwksUri].
  JwksClient({
    required this.jwksUri,
    http.Client? httpClient,
    Duration cacheTtl = const Duration(seconds: 300),
    this.refreshCooldown = const Duration(seconds: 30),
    this.requestTimeout = kDefaultJwksRequestTimeout,
    this.maxResponseBytes = kDefaultJwksMaxResponseBytes,
    Clock? clock,
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsClient = httpClient == null,
       _clock = clock ?? _defaultClock,
       _cache = TtlCache<Map<String, JsonWebKey>>(ttl: cacheTtl, clock: clock);

  /// Remote JWKS endpoint URI.
  final Uri jwksUri;

  /// Minimum duration between forced JWKS refreshes on unknown `kid`.
  final Duration refreshCooldown;

  /// Timeout for a single HTTP fetch.
  final Duration requestTimeout;

  /// Maximum allowed response body size in bytes.
  final int maxResponseBytes;

  final http.Client _httpClient;
  final bool _ownsClient;
  final Clock _clock;
  final TtlCache<Map<String, JsonWebKey>> _cache;

  DateTime? _lastForcedRefreshAt;

  /// Looks up the [JsonWebKey] for [kid].
  ///
  /// If [kid] is absent from a cached key set and [refreshCooldown] has elapsed
  /// since the last forced refresh, triggers a single-flight forced refresh.
  Future<JsonWebKey?> getKeyById(String kid) async {
    final wasWarm = _cache.peek != null;
    final keys = await _cache.getOrLoad(_fetchKeys);
    final found = keys[kid];
    if (found != null) {
      return found;
    }

    // If the cache was cold, `_fetchKeys` just fetched fresh keys.
    if (!wasWarm) {
      return null;
    }

    final now = _clock();
    final lastForced = _lastForcedRefreshAt;
    if (lastForced != null && now.isBefore(lastForced.add(refreshCooldown))) {
      return null;
    }

    _lastForcedRefreshAt = now;
    final refreshed = await _cache.getOrLoad(_fetchKeys, forceRefresh: true);
    return refreshed[kid];
  }

  Future<Map<String, JsonWebKey>> _fetchKeys() async {
    final request = http.Request('GET', jwksUri)
      ..headers['Accept'] = 'application/json';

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
      // Drain the response body to free sockets cleanly.
      try {
        await response.stream.drain<void>().timeout(requestTimeout);
      } catch (_) {}
      throw JwksFetchException(
        'JWKS endpoint $jwksUri returned HTTP ${response.statusCode}.',
      );
    }

    final contentLength = response.contentLength;
    if (contentLength != null && contentLength > maxResponseBytes) {
      throw JwksFetchException(
        'JWKS response Content-Length ($contentLength) exceeds '
        '$maxResponseBytes bytes.',
      );
    }

    final bytes = await _readBoundedBytes(response.stream);
    return _parseJwks(bytes);
  }

  Future<Uint8List> _readBoundedBytes(http.ByteStream stream) async {
    final builder = BytesBuilder(copy: false);
    final deadline = _clock().add(requestTimeout);

    try {
      await for (final chunk in stream.timeout(requestTimeout)) {
        if (builder.length + chunk.length > maxResponseBytes) {
          throw JwksFetchException(
            'JWKS response exceeds maximum size of $maxResponseBytes bytes.',
          );
        }
        builder.add(chunk);
        if (_clock().isAfter(deadline)) {
          throw JwksFetchException(
            'Timed out reading JWKS body from $jwksUri.',
          );
        }
      }
    } on TimeoutException {
      throw JwksFetchException('Timed out reading JWKS body from $jwksUri.');
    }
    return builder.takeBytes();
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
    return keysByKid;
  }

  /// Releases owned HTTP resources.
  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

DateTime _defaultClock() => DateTime.now().toUtc();

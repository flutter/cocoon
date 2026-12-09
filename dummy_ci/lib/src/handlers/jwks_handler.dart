// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../cache/ttl_value.dart';
import '../config/dummy_ci_config.dart';
import '../model/ed25519_jwk.dart';
import '../service/cloud_kms_service.dart';

final Logger _log = Logger('JwksHandler');

typedef _JwksPayload = ({String json, bool isComplete});

/// Handles `GET /api/v1/jwks` by publishing all `ENABLED` Ed25519 public key
/// versions from Cloud KMS as an RFC 7517 / RFC 8037 JWK Set.
final class JwksHandler {
  /// Creates a [JwksHandler] backed by [config] and [cloudKms].
  JwksHandler({
    required DummyCiConfig config,
    required CloudKmsService cloudKms,
  }) : _config = config,
       _cloudKms = cloudKms {
    _cache = TtlValue<_JwksPayload?>(
      ttl: config.jwksCacheTtl,
      loader: _fetchJwks,
      shouldCache: (_JwksPayload? value) => value != null && value.isComplete,
    );
  }

  static const int _maxConcurrentKmsFetches = 8;

  final DummyCiConfig _config;
  final CloudKmsService _cloudKms;
  late final TtlValue<_JwksPayload?> _cache;

  /// Handles `GET /api/v1/jwks`.
  Future<Response> call(Request request) async {
    if (_config.jwksKmsKeyName.trim().isEmpty) {
      return _jsonError(
        HttpStatus.serviceUnavailable,
        'No active JWKS public keys configured.',
      );
    }

    try {
      final result = await _cache.getOrLoad();
      if (result == null) {
        return _jsonError(
          HttpStatus.serviceUnavailable,
          'No active JWKS public keys configured.',
        );
      }

      return Response.ok(
        result.json,
        headers: <String, String>{
          HttpHeaders.contentTypeHeader: 'application/json',
          HttpHeaders.cacheControlHeader: _cacheControlFor(result),
        },
      );
    } catch (error, stackTrace) {
      _log.severe(
        'Failed to load JWKS public keys from Cloud KMS',
        error,
        stackTrace,
      );
      return _jsonError(
        HttpStatus.internalServerError,
        'Failed to load JWKS public keys.',
      );
    }
  }

  String _cacheControlFor(_JwksPayload result) {
    if (!result.isComplete) {
      return 'no-store';
    }
    final remaining = _cache.remainingTtl;
    if (remaining == null) {
      return 'no-store';
    }
    final maxAgeSeconds =
        (remaining.inMicroseconds / Duration.microsecondsPerSecond).ceil();
    return 'public, max-age=$maxAgeSeconds';
  }

  Future<_JwksPayload?> _fetchJwks() async {
    final cryptoKeyName = _config.jwksKmsKeyName.trim();
    final versionNames = await _cloudKms.listEnabledEd25519KeyVersionNames(
      cryptoKeyName,
    );
    if (versionNames.isEmpty) {
      return null;
    }

    final seenKids = <String>{};
    final keys = <Map<String, Object>>[];
    var allSucceeded = true;
    for (final batch in versionNames.slices(_maxConcurrentKmsFetches)) {
      final batchResults = await [
        for (final versionName in batch) _loadPublicJwk(versionName),
      ].wait;
      for (final jwk in batchResults) {
        if (jwk == null) {
          allSucceeded = false;
          continue;
        }
        if (seenKids.add(jwk.kid)) {
          keys.add(jwk.toJson());
        }
      }
    }
    if (keys.isEmpty) {
      throw StateError(
        'Failed to load any valid Ed25519 JWKS keys for "$cryptoKeyName".',
      );
    }
    return (
      json: jsonEncode(<String, Object>{'keys': keys}),
      isComplete: allSucceeded,
    );
  }

  Future<Ed25519PublicJwk?> _loadPublicJwk(String versionName) async {
    try {
      final pem = await _cloudKms.getPublicKeyPem(versionName);
      return Ed25519PublicJwk.fromPublicKeyPem(pem);
    } catch (error, stackTrace) {
      _log.warning(
        'Failed to load JWKS public key version "$versionName"',
        error,
        stackTrace,
      );
      return null;
    }
  }
}

Response _jsonError(int statusCode, String message) {
  return Response(
    statusCode,
    body: jsonEncode(<String, Object?>{'message': message}),
    headers: const <String, String>{
      HttpHeaders.contentTypeHeader: 'application/json',
      HttpHeaders.cacheControlHeader: 'no-store',
    },
  );
}

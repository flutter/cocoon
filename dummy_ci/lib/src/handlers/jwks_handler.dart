// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../cache/ttl_cache.dart';
import '../config/dummy_ci_config.dart';
import '../model/ed25519_jwk.dart';
import '../service/cloud_kms_service.dart';

final Logger _log = Logger('JwksHandler');

/// Handles `GET /api/v1/jwks` by publishing all `ENABLED` Ed25519 public key
/// versions from Cloud KMS as an RFC 7517 / RFC 8037 JWK Set.
final class JwksHandler {
  /// Creates a [JwksHandler] backed by [config] and [cloudKms].
  JwksHandler({
    required DummyCiConfig config,
    required CloudKmsService cloudKms,
    Clock? clock,
  }) : _config = config,
       _cloudKms = cloudKms,
       _cache = TtlCache<String?>(ttl: config.jwksCacheTtl, clock: clock);

  final DummyCiConfig _config;
  final CloudKmsService _cloudKms;
  final TtlCache<String?> _cache;

  /// Handles `GET /api/v1/jwks`.
  Future<Response> call(Request request) async {
    final cryptoKeyName = _config.jwksKmsKeyName.trim();
    if (cryptoKeyName.isEmpty) {
      return _jsonError(
        HttpStatus.serviceUnavailable,
        'No active JWKS public keys configured.',
      );
    }

    try {
      final jwksJson = await _cache.getOrLoad(
        () => _fetchJwksJson(cryptoKeyName),
        shouldCache: (String? value) => value != null,
      );
      if (jwksJson == null) {
        return _jsonError(
          HttpStatus.serviceUnavailable,
          'No active JWKS public keys configured.',
        );
      }

      return Response.ok(
        jwksJson,
        headers: <String, String>{
          HttpHeaders.contentTypeHeader: 'application/json',
          HttpHeaders.cacheControlHeader:
              'public, max-age=${_config.jwksCacheTtlSeconds}',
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

  Future<String?> _fetchJwksJson(String cryptoKeyName) async {
    if (!CloudKmsService.isValidCryptoKeyName(cryptoKeyName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKey resource name: "$cryptoKeyName".',
      );
    }

    final versionNames = await _cloudKms.listEnabledEd25519KeyVersionNames(
      cryptoKeyName,
    );
    if (versionNames.isEmpty) {
      return null;
    }

    final results = await Future.wait(
      versionNames.map((String versionName) async {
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
      }),
    );

    final seenKids = <String>{};
    final keys = <Map<String, Object>>[];
    for (final jwk in results) {
      if (jwk != null && seenKids.add(jwk.kid)) {
        keys.add(jwk.toJson());
      }
    }
    if (keys.isEmpty) {
      throw StateError(
        'Failed to load any valid Ed25519 JWKS keys for "$cryptoKeyName".',
      );
    }
    return jsonEncode(<String, Object>{'keys': keys});
  }
}

Response _jsonError(int statusCode, String message) {
  return Response(
    statusCode,
    body: jsonEncode(<String, Object?>{'message': message}),
    headers: const <String, String>{
      HttpHeaders.contentTypeHeader: 'application/json',
    },
  );
}

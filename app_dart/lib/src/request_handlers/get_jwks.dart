// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:cocoon_server/logging.dart';
import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../request_handling/exceptions.dart';
import '../request_handling/http_utils.dart';
import '../request_handling/public_api_request_handler.dart';
import '../request_handling/request_handler.dart';
import '../request_handling/response.dart';
import '../service/cache_service.dart';
import '../service/config.dart';

/// Public JSON Web Key Set (JWKS) endpoint serving Cocoon's active ECDSA P-384
/// public keys.
///
/// Keys are retrieved from Google Cloud KMS (`ENABLED` `EC_SIGN_P384_SHA384`
/// versions of the configured CryptoKey) and used by Pluggable CI partners to
/// verify `ES384` JWT signatures on outbound webhook dispatches and manual
/// status queries from Cocoon (RFC 610.0002).
///
/// GET: `/api/v1/jwks`
///
/// Response (`200 OK`, `Cache-Control: public, max-age=300`):
/// ```json
/// {
///   "keys": [
///     {
///       "kty": "EC",
///       "crv": "P-384",
///       "use": "sig",
///       "alg": "ES384",
///       "kid": "<RFC 7638 JWK Thumbprint>",
///       "x": "<Base64url-encoded 48-byte P-384 x coordinate>",
///       "y": "<Base64url-encoded 48-byte P-384 y coordinate>"
///     }
///   ]
/// }
/// ```
final class GetJwks extends PublicApiRequestHandler {
  const GetJwks({
    required super.config,
    required CacheService cache,
    required CloudKmsService cloudKms,
  }) : _cache = cache,
       _cloudKms = cloudKms;

  final CacheService _cache;
  final CloudKmsService _cloudKms;

  static const int _maxConcurrentKmsFetches = 8;

  static final Map<String, String> _okHeaders =
      Map<String, String>.unmodifiable(<String, String>{
        HttpHeaders.cacheControlHeader:
            'public, max-age=${Config.jwksCacheTtl.inSeconds}',
      });

  static const Map<String, String> _noStoreHeaders = <String, String>{
    HttpHeaders.cacheControlHeader: 'no-store',
  };

  @visibleForTesting
  static const String subcacheName = 'jwks';

  @visibleForTesting
  static String cacheKeyForCryptoKey(String cryptoKeyName) =>
      'jwks_response:$cryptoKeyName';

  @override
  Response createErrorResponse(HttpStatusException error) =>
      _errorResponse(error.statusCode, error.message);

  Response _errorResponse(int statusCode, String message) => Response.json(
    <String, Object?>{'message': message},
    statusCode: statusCode,
    headers: _noStoreHeaders,
  );

  @override
  Future<Response> get(Request request) async {
    final cryptoKeyName = config.flags.jwksKmsKeyName;
    if (cryptoKeyName == null) {
      return _errorResponse(
        HttpStatus.serviceUnavailable,
        'No active JWKS public keys configured.',
      );
    }

    // Use a fixed cache key derived only from the configured KMS CryptoKey
    // (ignoring request query parameters) to prevent cache-busting DoS attacks.
    final cacheKey = cacheKeyForCryptoKey(cryptoKeyName);

    try {
      final cachedBytes = await _cache.getOrCreateLocked(
        subcacheName,
        cacheKey,
        lockKey: 'jwks_lock:$cacheKey',
        ttl: Config.jwksCacheTtl,
        createFn: () => _buildJwksBytes(cryptoKeyName),
      );
      if (cachedBytes == null) {
        return _errorResponse(
          HttpStatus.serviceUnavailable,
          'No active JWKS public keys configured.',
        );
      }

      return Response.stream(
        Stream<Uint8List>.value(cachedBytes),
        contentType: kContentTypeJson,
        headers: _okHeaders,
      );
    } catch (e, s) {
      log.error('Failed to load JWKS public keys from Cloud KMS', e, s);
      return _errorResponse(
        HttpStatus.internalServerError,
        'Failed to load JWKS public keys.',
      );
    }
  }

  /// Builds UTF-8 encoded JWKS JSON bytes from all `ENABLED` ECDSA P-384 key
  /// versions in Cloud KMS, or returns `null` if no enabled versions exist.
  Future<Uint8List?> _buildJwksBytes(String cryptoKeyName) async {
    final versionNames = await _cloudKms.listEnabledEcP384KeyVersionNames(
      cryptoKeyName,
    );
    if (versionNames.isEmpty) {
      return null;
    }

    final pems = <String>[
      for (final batch in versionNames.slices(_maxConcurrentKmsFetches))
        ...await [
          for (final name in batch) _cloudKms.getPublicKeyPem(name),
        ].wait,
    ];
    final seenKids = <String>{};
    final keys = <Map<String, Object>>[];
    for (final pem in pems) {
      final jwk = EcP384PublicJwk.fromPublicKeyPem(pem);
      if (seenKids.add(jwk.kid)) {
        keys.add(jwk.toJson());
      }
    }
    return utf8.encode(jsonEncode(<String, Object>{'keys': keys}));
  }
}

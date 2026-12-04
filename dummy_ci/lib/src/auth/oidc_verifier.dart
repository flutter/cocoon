// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:jose_plus/jose.dart';

import '../cache/ttl_cache.dart';
import '../model/ed25519_jwk.dart';
import 'jwks_client.dart';

/// Exception thrown when a Google OIDC bearer token fails verification.
final class OidcVerificationException implements Exception {
  /// Creates an [OidcVerificationException].
  const OidcVerificationException(this.message);

  /// Detailed diagnostic reason for server logs.
  final String message;

  @override
  String toString() => 'OidcVerificationException: $message';
}

/// Verifies inbound Google Cloud Tasks OIDC JWTs on `POST /complete-run`.
abstract interface class OidcVerifier {
  /// Verifies [compactJwt] against [expectedAudience] and [expectedEmail] and
  /// returns its decoded JSON claims map.
  ///
  /// Throws [OidcVerificationException] on any verification failure.
  Future<Map<String, Object?>> verify(
    String compactJwt, {
    required String expectedAudience,
    required String expectedEmail,
  });

  /// Releases any owned HTTP resources.
  void close();
}

/// Verifies Google-signed `RS256` OIDC ID tokens against Google's public JWKS
/// endpoint (`https://www.googleapis.com/oauth2/v3/certs`).
final class GoogleOidcVerifier implements OidcVerifier {
  /// Default Google OAuth2 v3 public certificates JWKS URI.
  static final Uri defaultGoogleCertsUri = Uri.parse(
    'https://www.googleapis.com/oauth2/v3/certs',
  );

  /// Accepted `iss` values for Google OIDC tokens.
  static const Set<String> acceptedIssuers = <String>{
    'https://accounts.google.com',
    'accounts.google.com',
  };

  /// Creates a [GoogleOidcVerifier].
  GoogleOidcVerifier({
    JwksClient? jwksClient,
    Uri? certsUri,
    http.Client? httpClient,
    Duration cacheTtl = const Duration(seconds: 300),
    Duration refreshCooldown = const Duration(seconds: 30),
    this.clockSkew = const Duration(seconds: 60),
    Clock? clock,
  }) : _jwksClient =
           jwksClient ??
           JwksClient(
             jwksUri: certsUri ?? defaultGoogleCertsUri,
             httpClient: httpClient,
             cacheTtl: cacheTtl,
             refreshCooldown: refreshCooldown,
             clock: clock,
           ),
       _ownsJwksClient = jwksClient == null,
       _clock = clock ?? _defaultClock;

  final JwksClient _jwksClient;
  final bool _ownsJwksClient;

  /// Allowed clock skew for `exp` and `iat` checks.
  final Duration clockSkew;

  final Clock _clock;

  @override
  Future<Map<String, Object?>> verify(
    String compactJwt, {
    required String expectedAudience,
    required String expectedEmail,
  }) async {
    final trimmed = compactJwt.trim();
    final parts = trimmed.split('.');
    if (parts.length != 3 || parts.any((String part) => part.isEmpty)) {
      throw const OidcVerificationException(
        'OIDC token must be a 3-part compact JWS serialization.',
      );
    }

    final header = _decodeJsonSegment(parts[0], 'protected header');
    if (header['alg'] != 'RS256') {
      throw OidcVerificationException(
        'Unsupported OIDC algorithm "${header['alg']}"; expected "RS256".',
      );
    }
    final typ = header['typ'];
    if (typ != null && typ != 'JWT') {
      throw OidcVerificationException(
        'Unsupported OIDC type "$typ"; expected "JWT".',
      );
    }
    final kid = header['kid'];
    if (kid is! String || !isValidJwksKeyId(kid)) {
      throw const OidcVerificationException(
        'Missing or invalid OIDC "kid" header.',
      );
    }

    final JsonWebKey? key;
    try {
      key = await _jwksClient.getKeyById(kid);
    } on JwksFetchException catch (error) {
      throw OidcVerificationException(
        'Failed to fetch Google OIDC certs for kid "$kid": ${error.message}',
      );
    }
    if (key == null) {
      throw OidcVerificationException('Unknown Google OIDC key ID: "$kid".');
    }
    if (key['kty'] != 'RSA') {
      throw OidcVerificationException(
        'Google OIDC key "$kid" is not an RSA key.',
      );
    }

    final JosePayload verifiedPayload;
    try {
      final jws = JsonWebSignature.fromCompactSerialization(trimmed);
      final keyStore = JsonWebKeyStore()..addKey(key);
      verifiedPayload = await jws.getPayload(
        keyStore,
        allowedAlgorithms: const <String>['RS256'],
      );
    } catch (error) {
      throw OidcVerificationException(
        'OIDC signature verification failed: $error',
      );
    }

    final Object? decodedClaims;
    try {
      decodedClaims = jsonDecode(verifiedPayload.stringContent);
    } on FormatException catch (error) {
      throw OidcVerificationException('OIDC payload is not valid JSON: $error');
    }
    if (decodedClaims is! Map<String, Object?>) {
      throw const OidcVerificationException(
        'OIDC payload must be a JSON object.',
      );
    }

    _validateClaims(
      decodedClaims,
      expectedAudience: expectedAudience,
      expectedEmail: expectedEmail,
    );
    return decodedClaims;
  }

  void _validateClaims(
    Map<String, Object?> claims, {
    required String expectedAudience,
    required String expectedEmail,
  }) {
    final iss = claims['iss'];
    if (iss is! String || !acceptedIssuers.contains(iss)) {
      throw OidcVerificationException('Invalid OIDC "iss" claim: "$iss".');
    }

    final aud = claims['aud'];
    if (aud != expectedAudience) {
      throw OidcVerificationException(
        'Invalid OIDC "aud" claim: expected "$expectedAudience", got "$aud".',
      );
    }

    final iat = claims['iat'];
    final exp = claims['exp'];
    if (iat is! num || !iat.isFinite) {
      throw const OidcVerificationException(
        'OIDC "iat" claim must be a finite number.',
      );
    }
    if (exp is! num || !exp.isFinite) {
      throw const OidcVerificationException(
        'OIDC "exp" claim must be a finite number.',
      );
    }
    if (exp < iat) {
      throw const OidcVerificationException('OIDC "exp" precedes "iat".');
    }

    final nowSeconds = _clock().toUtc().millisecondsSinceEpoch / 1000.0;
    final skewSeconds = clockSkew.inMilliseconds / 1000.0;
    if (nowSeconds > exp + skewSeconds) {
      throw const OidcVerificationException('OIDC token has expired.');
    }
    if (iat > nowSeconds + skewSeconds) {
      throw const OidcVerificationException(
        'OIDC "iat" claim is too far in the future.',
      );
    }

    final email = claims['email'];
    if (email != expectedEmail) {
      throw OidcVerificationException(
        'Invalid OIDC "email" claim: expected "$expectedEmail", got "$email".',
      );
    }

    if (claims['email_verified'] != true) {
      throw const OidcVerificationException(
        'OIDC "email_verified" claim must be true.',
      );
    }
  }

  @override
  void close() {
    if (_ownsJwksClient) {
      _jwksClient.close();
    }
  }
}

Map<String, Object?> _decodeJsonSegment(String segment, String label) {
  try {
    final bytes = base64Url.decode(base64Url.normalize(segment));
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, Object?>) {
      throw OidcVerificationException('OIDC $label must be a JSON object.');
    }
    return decoded;
  } on OidcVerificationException {
    rethrow;
  } catch (error) {
    throw OidcVerificationException('Malformed OIDC $label: $error');
  }
}

DateTime _defaultClock() => DateTime.now().toUtc();

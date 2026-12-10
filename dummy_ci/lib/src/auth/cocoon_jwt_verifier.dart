// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:jose_plus/jose.dart';

import '../model/ed25519_jwk.dart';
import 'jwks_client.dart';

/// Exception thrown when an inbound JWT fails verification.
final class JwtVerificationException implements Exception {
  /// Creates a [JwtVerificationException].
  const JwtVerificationException(this.message);

  /// Detailed diagnostic message for server logs.
  final String message;

  @override
  String toString() => 'JwtVerificationException: $message';
}

/// Verifies inbound EdDSA (`Ed25519`) JWTs signed by Cocoon against Cocoon's
/// JWKS endpoint (RFC 610.0002 §§ 4.1.3–4.1.8).
final class CocoonJwtVerifier {
  /// Creates a [CocoonJwtVerifier].
  CocoonJwtVerifier({
    required JwksClient jwksClient,
    required this.expectedIssuer,
    this.clockSkew = const Duration(seconds: 60),
  }) : _jwksClient = jwksClient;

  final JwksClient _jwksClient;

  /// Expected `iss` claim value on inbound Cocoon JWTs.
  final String expectedIssuer;

  /// Allowed clock skew for `exp`, `iat`, and `nbf` checks.
  final Duration clockSkew;

  /// Verifies [compactJwt] and returns its decoded JSON claims map.
  ///
  /// Throws [JwtVerificationException] on any structural, header, key
  /// validation, signature, or claim validation failure. Throws
  /// [JwksFetchException] when fetching or parsing the remote JWKS fails so
  /// callers can return a retryable `503 Service Unavailable`.
  Future<Map<String, Object?>> verify(
    String compactJwt, {
    required String expectedAudience,
  }) async {
    final trimmed = compactJwt.trim();
    final parts = trimmed.split('.');
    if (parts.length != 3 ||
        parts.any((String part) => part.isEmpty || part.contains('='))) {
      throw const JwtVerificationException(
        'JWT must be a 3-part unpadded compact JWS serialization.',
      );
    }

    final header = _decodeJsonSegment(parts[0], 'protected header');
    final alg = header['alg'];
    if (alg != 'EdDSA') {
      throw JwtVerificationException(
        'Unsupported JWT algorithm "$alg"; expected "EdDSA".',
      );
    }
    final typ = header['typ'];
    if (typ != 'JWT') {
      throw JwtVerificationException(
        'Unsupported JWT type "$typ"; expected "JWT".',
      );
    }
    final kid = header['kid'];
    if (kid is! String || !isValidJwksKeyId(kid)) {
      throw const JwtVerificationException(
        'Missing or invalid JWT "kid" header.',
      );
    }

    final key = await _jwksClient.getKeyById(kid);
    if (key == null) {
      throw JwtVerificationException('Unknown JWT key ID: "$kid".');
    }
    if (key['kty'] != 'OKP' || key['crv'] != 'Ed25519') {
      throw JwtVerificationException(
        'Key "$kid" is not an Ed25519 OKP public key.',
      );
    }
    final keyUse = key['use'];
    if (keyUse != null && keyUse != 'sig') {
      throw JwtVerificationException(
        'Key "$kid" has unsupported "use" value "$keyUse"; expected "sig".',
      );
    }
    final keyAlg = key['alg'];
    if (keyAlg != null && keyAlg != 'EdDSA') {
      throw JwtVerificationException(
        'Key "$kid" has unsupported "alg" value "$keyAlg"; expected "EdDSA".',
      );
    }
    final keyOps = key['key_ops'];
    if (keyOps != null &&
        (keyOps is! List<Object?> || !keyOps.contains('verify'))) {
      throw JwtVerificationException(
        'Key "$kid" does not permit signature verification in "key_ops".',
      );
    }

    final JosePayload verifiedPayload;
    try {
      final jws = JsonWebSignature.fromCompactSerialization(trimmed);
      final keyStore = JsonWebKeyStore()..addKey(key);
      verifiedPayload = await jws.getPayload(
        keyStore,
        allowedAlgorithms: const <String>['EdDSA'],
      );
    } catch (error) {
      throw JwtVerificationException(
        'JWT signature verification failed: $error',
      );
    }

    final Object? decodedClaims;
    try {
      decodedClaims = jsonDecode(verifiedPayload.stringContent);
    } on FormatException catch (error) {
      throw JwtVerificationException('JWT payload is not valid JSON: $error');
    }
    if (decodedClaims is! Map<String, Object?>) {
      throw const JwtVerificationException(
        'JWT payload must be a JSON object.',
      );
    }

    _validateAuthClaims(decodedClaims, expectedAudience: expectedAudience);
    return decodedClaims;
  }

  void _validateAuthClaims(
    Map<String, Object?> claims, {
    required String expectedAudience,
  }) {
    final iss = claims['iss'];
    if (iss != expectedIssuer) {
      throw JwtVerificationException(
        'Invalid JWT "iss" claim: expected "$expectedIssuer", got "$iss".',
      );
    }

    final aud = claims['aud'];
    if (aud != expectedAudience) {
      throw JwtVerificationException(
        'Invalid JWT "aud" claim: expected "$expectedAudience", got "$aud".',
      );
    }

    final iat = claims['iat'];
    final exp = claims['exp'];
    if (iat is! num || !iat.isFinite) {
      throw const JwtVerificationException(
        'JWT "iat" claim must be a finite number.',
      );
    }
    if (exp is! num || !exp.isFinite) {
      throw const JwtVerificationException(
        'JWT "exp" claim must be a finite number.',
      );
    }
    if (exp < iat) {
      throw const JwtVerificationException('JWT "exp" precedes "iat".');
    }

    final nowSeconds = clock.now().toUtc().millisecondsSinceEpoch / 1000.0;
    final skewSeconds = clockSkew.inMilliseconds / 1000.0;
    if (nowSeconds > exp + skewSeconds) {
      throw const JwtVerificationException('JWT has expired.');
    }
    if (iat > nowSeconds + skewSeconds) {
      throw const JwtVerificationException(
        'JWT "iat" claim is too far in the future.',
      );
    }
    if (claims.containsKey('nbf')) {
      final nbf = claims['nbf'];
      if (nbf is! num || !nbf.isFinite) {
        throw const JwtVerificationException(
          'JWT "nbf" claim must be a finite number.',
        );
      }
      if (nbf > nowSeconds + skewSeconds) {
        throw const JwtVerificationException('JWT is not yet valid ("nbf").');
      }
    }
  }
}

Map<String, Object?> _decodeJsonSegment(String segment, String label) {
  try {
    final bytes = base64Url.decode(base64Url.normalize(segment));
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, Object?>) {
      throw JwtVerificationException('JWT $label must be a JSON object.');
    }
    return decoded;
  } on JwtVerificationException {
    rethrow;
  } catch (error) {
    throw JwtVerificationException('Malformed JWT $label: $error');
  }
}

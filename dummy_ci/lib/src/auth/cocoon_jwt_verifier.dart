// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server/jwks_client.dart';
import 'package:cocoon_server/jwks_jwt_verifier.dart';
import 'package:jose_plus/jose.dart';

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
  }) : _verifier = JwksJwtVerifier<JwtVerificationException>(
         jwksClient: jwksClient,
         algorithm: 'EdDSA',
         tokenLabel: 'JWT',
         requireTypHeader: true,
         validateKey: _validateEd25519Key,
         createException: JwtVerificationException.new,
         clockSkew: clockSkew,
       );

  final JwksJwtVerifier<JwtVerificationException> _verifier;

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
    final claims = await _verifier.verifyAndDecodeClaims(compactJwt);
    _validateIssuerAndAudience(claims, expectedAudience: expectedAudience);
    return claims;
  }

  void _validateIssuerAndAudience(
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
  }
}

void _validateEd25519Key(String kid, JsonWebKey key) {
  if (key['kty'] != 'OKP' || key['crv'] != 'Ed25519') {
    throw JwtVerificationException(
      'Key "$kid" is not an Ed25519 OKP public key.',
    );
  }
}

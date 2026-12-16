// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:jose_plus/jose.dart';

import 'ec_p384_jwk.dart';
import 'jwks_client.dart';
import 'jwks_jwt_verifier.dart';

/// Exception thrown when an inbound JWT fails verification.
final class JwtVerificationException implements Exception {
  /// Creates a [JwtVerificationException].
  const JwtVerificationException(this.message);

  /// Detailed diagnostic message for server logs.
  final String message;

  @override
  String toString() => 'JwtVerificationException: $message';
}

/// Verifies inbound `ES384` (ECDSA P-384 / SHA-384) JWTs against a remote JWKS
/// endpoint (RFC 610.0002 §§ 4.1.3–4.1.8, 9.3).
///
/// Enforces:
/// - Compact 3-part unpadded JWS with `"alg": "ES384"`, `"typ": "JWT"`, valid
///   `"kid"`, and exact 96-byte IEEE P1363 raw `R || S` signature.
/// - Public JWK validation (`"kty": "EC"`, `"crv": "P-384"`, `"alg": "ES384"`,
///   64-character base64url on-curve `x` and `y`, no private `"d"` member).
/// - `iss`, `aud`, `iat`, `exp`, and optional `nbf` claims within [clockSkew].
///
/// Per RFC 7518 Section 3.4, both `(r, s)` and `(r, n - s)` ECDSA signatures
/// verify. Key replay or idempotency checks on a signed claim (such as `jti`
/// or `uid`), never on the raw JWT string or signature bytes.
final class Es384JwtVerifier {
  /// Creates an [Es384JwtVerifier].
  Es384JwtVerifier({
    required JwksClient jwksClient,
    required this.expectedIssuer,
    this.clockSkew = const Duration(seconds: 60),
  }) : _verifier = JwksJwtVerifier<JwtVerificationException>(
         jwksClient: jwksClient,
         algorithm: kEs384Algorithm,
         tokenLabel: 'JWT',
         requireTypHeader: true,
         requireKeyAlg: true,
         expectedSignatureLength: kEcP384SignatureLength,
         validateKey: _validateEcP384Key,
         createException: JwtVerificationException.new,
         clockSkew: clockSkew,
       );

  final JwksJwtVerifier<JwtVerificationException> _verifier;

  /// Expected `iss` claim value on inbound JWTs.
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

void _validateEcP384Key(String kid, JsonWebKey key) {
  if (key['kty'] != 'EC' || key['crv'] != 'P-384') {
    throw JwtVerificationException('Key "$kid" is not an EC P-384 public key.');
  }
  if (key['d'] != null) {
    throw JwtVerificationException(
      'Key "$kid" must not expose private key parameter "d".',
    );
  }
  final x = key['x'];
  final y = key['y'];
  if (x is! String || y is! String) {
    throw JwtVerificationException(
      'Key "$kid" is missing valid EC P-384 "x"/"y" coordinates.',
    );
  }
  try {
    EcP384PublicJwk.validateJwkCoordinates(x: x, y: y);
  } on FormatException catch (error) {
    throw JwtVerificationException(
      'Key "$kid" has invalid EC P-384 coordinates: ${error.message}',
    );
  }
}

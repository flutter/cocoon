// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server/jwks_client.dart';
import 'package:cocoon_server/jwks_jwt_verifier.dart';
import 'package:http/http.dart' as http;
import 'package:jose_plus/jose.dart';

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
  /// Throws [OidcVerificationException] on any structural, key, signature, or
  /// claim verification failure. Throws [JwksFetchException] when fetching or
  /// parsing Google's public OIDC certificates fails so callers can return a
  /// retryable `503 Service Unavailable`.
  Future<Map<String, Object?>> verify(
    String compactJwt, {
    required String expectedAudience,
    required String expectedEmail,
  });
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
  ///
  /// Throws an [ArgumentError] if [jwksClient] is provided together with
  /// [certsUri] or [httpClient].
  GoogleOidcVerifier({
    JwksClient? jwksClient,
    Uri? certsUri,
    http.Client? httpClient,
    Duration cacheTtl = const Duration(seconds: 300),
    Duration refreshCooldown = const Duration(seconds: 30),
    this.clockSkew = const Duration(seconds: 60),
  }) {
    final effectiveJwksClient = _resolveJwksClient(
      jwksClient: jwksClient,
      certsUri: certsUri,
      httpClient: httpClient,
      cacheTtl: cacheTtl,
      refreshCooldown: refreshCooldown,
    );
    _ownedJwksClient = jwksClient == null ? effectiveJwksClient : null;
    _verifier = JwksJwtVerifier<OidcVerificationException>(
      jwksClient: effectiveJwksClient,
      algorithm: 'RS256',
      tokenLabel: 'OIDC',
      requireTypHeader: false,
      requireKeyAlg: false,
      validateKey: _validateRsaKey,
      createException: OidcVerificationException.new,
      clockSkew: clockSkew,
    );
  }

  late final JwksJwtVerifier<OidcVerificationException> _verifier;
  late final JwksClient? _ownedJwksClient;

  /// Allowed clock skew for `exp`, `iat`, and `nbf` checks.
  final Duration clockSkew;

  /// Releases any HTTP resources owned by this verifier.
  void close() => _ownedJwksClient?.close();

  @override
  Future<Map<String, Object?>> verify(
    String compactJwt, {
    required String expectedAudience,
    required String expectedEmail,
  }) async {
    final claims = await _verifier.verifyAndDecodeClaims(compactJwt);
    _validateOidcClaims(
      claims,
      expectedAudience: expectedAudience,
      expectedEmail: expectedEmail,
    );
    return claims;
  }

  void _validateOidcClaims(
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
}

JwksClient _resolveJwksClient({
  required JwksClient? jwksClient,
  required Uri? certsUri,
  required http.Client? httpClient,
  required Duration cacheTtl,
  required Duration refreshCooldown,
}) {
  if (jwksClient != null) {
    if (certsUri != null || httpClient != null) {
      throw ArgumentError(
        'Cannot specify certsUri or httpClient when jwksClient is provided.',
      );
    }
    return jwksClient;
  }
  return JwksClient(
    jwksUri: certsUri ?? GoogleOidcVerifier.defaultGoogleCertsUri,
    httpClient: httpClient,
    cacheTtl: cacheTtl,
    refreshCooldown: refreshCooldown,
  );
}

void _validateRsaKey(String kid, JsonWebKey key) {
  if (key['kty'] != 'RSA') {
    throw OidcVerificationException(
      'Google OIDC key "$kid" is not an RSA key.',
    );
  }
}

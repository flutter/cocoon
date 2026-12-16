// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:jose_plus/jose.dart';

import 'jwks_client.dart';
import 'src/jwks_key_id.dart';

final RegExp _controlCharsPattern = RegExp(r'[\x00-\x1F\x7F]');
final RegExp _nonBase64UrlPattern = RegExp(r'[^A-Za-z0-9_-]');
const int _kMaxDiagnosticChars = 80;

/// Shared compact JWS signature and temporal-claim verifier backed by
/// [JwksClient].
///
/// Used by algorithm-specific JWT verifiers (for example, `EdDSA`, `ES384`,
/// or `RS256`) so structural parsing, JWK metadata checks, signature
/// length/cryptographic verification, and `iat`/`exp`/`nbf` clock-skew
/// validation share a single implementation.
final class JwksJwtVerifier<E extends Exception> {
  /// Creates a [JwksJwtVerifier].
  JwksJwtVerifier({
    required JwksClient jwksClient,
    required this.algorithm,
    required this.tokenLabel,
    required this.requireTypHeader,
    required this.requireKeyAlg,
    required this.validateKey,
    required this.createException,
    this.expectedSignatureLength,
    this.clockSkew = const Duration(seconds: 60),
  }) : _jwksClient = jwksClient {
    if (clockSkew.isNegative) {
      throw ArgumentError.value(
        clockSkew,
        'clockSkew',
        'Must be non-negative.',
      );
    }
    if (expectedSignatureLength case final length? when length < 1) {
      throw RangeError.value(
        length,
        'expectedSignatureLength',
        'Must be positive when specified.',
      );
    }
  }

  final JwksClient _jwksClient;

  /// Expected JWS `alg` value (for example, `EdDSA`, `ES384`, or `RS256`).
  final String algorithm;

  /// Short label prefixed to verification error messages (`JWT` or `OIDC`).
  final String tokenLabel;

  /// Whether the protected header `typ` field must be present and equal
  /// `'JWT'`.
  ///
  /// When `false`, `typ` may be omitted, but if present must still be `'JWT'`.
  final bool requireTypHeader;

  /// Whether the resolved JWK must explicitly specify `"alg"` equal to
  /// [algorithm].
  ///
  /// When `false`, a missing `"alg"` on the JWK is permitted, though a present
  /// `"alg"` must still equal [algorithm].
  final bool requireKeyAlg;

  /// Optional exact decoded signature length in bytes (for example, `96` for
  /// `ES384` IEEE P1363 raw `R || S` signatures).
  final int? expectedSignatureLength;

  /// Key-type-specific validator (for example, checking `kty`/`crv`).
  ///
  /// Should throw [E] if the resolved key does not satisfy the verifier's key
  /// constraints.
  final void Function(String kid, JsonWebKey key) validateKey;

  /// Factory creating the caller-specific verification exception [E].
  final E Function(String message) createException;

  /// Allowed clock skew for `exp`, `iat`, and `nbf` validation.
  final Duration clockSkew;

  /// Parses [compactJwt], resolves its signing key via [_jwksClient], verifies
  /// its signature, decodes its JSON object payload, and validates `iat`,
  /// `exp`, and optional `nbf` claims.
  ///
  /// Throws [E] on any structural, header, key, signature, or temporal claim
  /// failure. Lets [JwksFetchException] propagate so callers can treat remote
  /// JWKS outages as retryable (`503 Service Unavailable`).
  Future<Map<String, Object?>> verifyAndDecodeClaims(String compactJwt) async {
    final trimmed = compactJwt.trim();
    final parts = trimmed.split('.');
    if (parts.length != 3 ||
        parts.any((String part) => part.isEmpty) ||
        _nonBase64UrlPattern.hasMatch(parts[0]) ||
        _nonBase64UrlPattern.hasMatch(parts[1])) {
      throw createException(
        '$tokenLabel must be a 3-part unpadded compact JWS serialization.',
      );
    }

    final kid = _parseAndValidateHeader(parts[0]);
    _validateSignatureEncoding(parts[2]);
    final key = await _fetchAndValidateKey(kid);
    final claims = await _verifySignatureAndDecodePayload(trimmed, key);
    _validateTemporalClaims(claims);
    return claims;
  }

  String _parseAndValidateHeader(String encodedHeader) {
    final header = _decodeJsonObjectSegment(encodedHeader, 'protected header');
    final alg = header['alg'];
    if (alg != algorithm) {
      throw createException(
        'Unsupported $tokenLabel algorithm; expected "$algorithm".',
      );
    }

    final typ = header['typ'];
    if ((requireTypHeader && typ != 'JWT') || (typ != null && typ != 'JWT')) {
      throw createException('Unsupported $tokenLabel type; expected "JWT".');
    }

    final kid = header['kid'];
    if (kid is! String || !isValidJwksKeyId(kid)) {
      throw createException('Missing or invalid $tokenLabel "kid" header.');
    }
    return kid;
  }

  void _validateSignatureEncoding(String encodedSignature) {
    final expectedLen = expectedSignatureLength;
    final encodedLen = encodedSignature.length;
    final remainder = encodedLen & 3;
    if (expectedLen != null) {
      if (encodedSignature.endsWith('=')) {
        throw createException(
          '$tokenLabel must be a 3-part unpadded compact JWS serialization.',
        );
      }
      if (remainder == 1) {
        throw createException(
          'Malformed $tokenLabel signature: invalid base64url encoding length.',
        );
      }
      final decodedLen =
          (encodedLen >> 2) * 3 + (remainder == 0 ? 0 : remainder - 1);
      if (decodedLen != expectedLen) {
        throw createException(
          '$tokenLabel signature length is invalid; expected $expectedLen bytes.',
        );
      }
    }
    if (_nonBase64UrlPattern.hasMatch(encodedSignature)) {
      throw createException(
        '$tokenLabel must be a 3-part unpadded compact JWS serialization.',
      );
    }
    if (remainder == 1) {
      throw createException(
        'Malformed $tokenLabel signature: invalid base64url encoding length.',
      );
    }
    if (expectedLen == null || remainder == 0) {
      return;
    }
    try {
      _decodeUnpaddedBase64Url(encodedSignature);
    } on FormatException catch (error) {
      throw createException(
        'Malformed $tokenLabel signature: ${_safeErrorSummary(error)}',
      );
    }
  }

  Future<JsonWebKey> _fetchAndValidateKey(String kid) async {
    final key = await _jwksClient.getKeyById(kid);
    if (key == null) {
      throw createException('Unknown $tokenLabel key ID: "$kid".');
    }

    validateKey(kid, key);

    final keyUse = key['use'];
    if (keyUse != null && keyUse != 'sig') {
      throw createException(
        'Key "$kid" has unsupported "use" value "$keyUse"; expected "sig".',
      );
    }
    final keyAlg = key['alg'];
    if (requireKeyAlg && keyAlg == null) {
      throw createException(
        'Key "$kid" is missing required "alg" value; expected "$algorithm".',
      );
    }
    if (keyAlg != null && keyAlg != algorithm) {
      throw createException(
        'Key "$kid" has unsupported "alg" value "$keyAlg"; '
        'expected "$algorithm".',
      );
    }
    final keyOps = key['key_ops'];
    if (keyOps != null &&
        (keyOps is! List<Object?> || !keyOps.contains('verify'))) {
      throw createException(
        'Key "$kid" does not permit signature verification in "key_ops".',
      );
    }
    return key;
  }

  Future<Map<String, Object?>> _verifySignatureAndDecodePayload(
    String compactJwt,
    JsonWebKey key,
  ) async {
    final JosePayload verifiedPayload;
    try {
      final jws = JsonWebSignature.fromCompactSerialization(compactJwt);
      final keyStore = JsonWebKeyStore()..addKey(key);
      verifiedPayload = await jws.getPayload(
        keyStore,
        allowedAlgorithms: <String>[algorithm],
      );
    } catch (error) {
      throw createException(
        '$tokenLabel signature verification failed: '
        '${_safeErrorSummary(error)}',
      );
    }

    final Object? decodedClaims;
    try {
      decodedClaims = jsonDecode(verifiedPayload.stringContent);
    } on FormatException catch (error) {
      throw createException(
        '$tokenLabel payload is not valid JSON: ${_safeErrorSummary(error)}',
      );
    }
    if (decodedClaims is! Map<String, Object?>) {
      throw createException('$tokenLabel payload must be a JSON object.');
    }
    return decodedClaims;
  }

  void _validateTemporalClaims(Map<String, Object?> claims) {
    final iat = claims['iat'];
    final exp = claims['exp'];
    if (iat is! num || !iat.isFinite) {
      throw createException('$tokenLabel "iat" claim must be a finite number.');
    }
    if (exp is! num || !exp.isFinite) {
      throw createException('$tokenLabel "exp" claim must be a finite number.');
    }
    if (exp < iat) {
      throw createException('$tokenLabel "exp" precedes "iat".');
    }

    final nowSeconds = clock.now().toUtc().millisecondsSinceEpoch / 1000.0;
    final skewSeconds = clockSkew.inMilliseconds / 1000.0;
    if (nowSeconds > exp + skewSeconds) {
      throw createException('$tokenLabel has expired.');
    }
    if (iat > nowSeconds + skewSeconds) {
      throw createException(
        '$tokenLabel "iat" claim is too far in the future.',
      );
    }
    if (claims.containsKey('nbf')) {
      final nbf = claims['nbf'];
      if (nbf is! num || !nbf.isFinite) {
        throw createException(
          '$tokenLabel "nbf" claim must be a finite number.',
        );
      }
      if (nbf > nowSeconds + skewSeconds) {
        throw createException('$tokenLabel is not yet valid ("nbf").');
      }
    }
  }

  Map<String, Object?> _decodeJsonObjectSegment(String segment, String label) {
    try {
      final bytes = _decodeUnpaddedBase64Url(segment);
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, Object?>) {
        throw createException('$tokenLabel $label must be a JSON object.');
      }
      return decoded;
    } on E {
      rethrow;
    } catch (error) {
      throw createException(
        'Malformed $tokenLabel $label: ${_safeErrorSummary(error)}',
      );
    }
  }
}

// Callers must reject empty segments and non-base64url characters first;
// Dart's `base64Url.decode` also accepts `+`, `/`, `=`, and `%3D`.
Uint8List _decodeUnpaddedBase64Url(String segment) {
  final padding = (4 - segment.length % 4) % 4;
  return base64Url.decode('$segment${'=' * padding}');
}

String _safeErrorSummary(Object error) {
  final raw = error is FormatException ? error.message : '${error.runtimeType}';
  final cleaned = raw.replaceAll(_controlCharsPattern, ' ').trim();
  if (cleaned.length <= _kMaxDiagnosticChars) {
    return cleaned;
  }
  return '${cleaned.substring(0, _kMaxDiagnosticChars)}...';
}

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:meta/meta.dart';

import 'cloud_kms_service.dart';
import 'ec_p384_jwk.dart';
import 'ttl_value.dart';

/// Cached active Cloud KMS signing key version and its parsed public JWK.
typedef _ResolvedSigningKey = ({String versionName, EcP384PublicJwk jwk});

/// Signs outbound RFC 7518 `ES384` (ECDSA P-384 / SHA-384) JWTs using Google
/// Cloud KMS `asymmetricSign` and the oldest enabled key version (lowest
/// numeric version ID, per RFC 610.0002 § 9.3).
///
/// The resolved active key version and public JWK are cached in memory via
/// [TtlValue] (with single-flight coalescing) to avoid redundant Cloud KMS
/// `list` and `getPublicKey` round-trips on every signature. If signing fails
/// (for example after the cached version is disabled during rotation), the
/// cache is invalidated and re-resolved once before retrying.
final class Es384JwtSigner {
  /// Creates an [Es384JwtSigner] for [cryptoKeyName] backed by [cloudKms].
  Es384JwtSigner({
    required CloudKmsService cloudKms,
    required this.cryptoKeyName,
    Duration cacheTtl = const Duration(minutes: 5),
  }) : _cloudKms = cloudKms {
    _signingKeyCache = TtlValue<_ResolvedSigningKey>(
      ttl: cacheTtl,
      loader: _resolveActiveSigningKey,
    );
  }

  final CloudKmsService _cloudKms;

  /// Full Cloud KMS CryptoKey resource name.
  final String cryptoKeyName;

  late final TtlValue<_ResolvedSigningKey> _signingKeyCache;
  Future<_ResolvedSigningKey>? _inFlightRotationRefresh;
  String? _refreshingFailedVersion;

  /// Signs a short-lived Pluggable CI JWT with standard `iss`, `aud`, `iat`,
  /// `exp`, optional `version`, and `data` claims (RFC 610.0002 § 4.1.6).
  ///
  /// Throws an [ArgumentError] if [ttl] is less than one second, or if
  /// [issuer], [audience], or a provided [version] is blank.
  Future<String> signJwt({
    required String issuer,
    required String audience,
    required Duration ttl,
    required Map<String, Object?> data,
    String? version,
  }) async {
    if (ttl < const Duration(seconds: 1)) {
      throw ArgumentError.value(ttl, 'ttl', 'Must be at least one second.');
    }
    if (issuer.trim().isEmpty) {
      throw ArgumentError.value(issuer, 'issuer', 'Must not be empty.');
    }
    if (audience.trim().isEmpty) {
      throw ArgumentError.value(audience, 'audience', 'Must not be empty.');
    }
    if (version != null && version.trim().isEmpty) {
      throw ArgumentError.value(version, 'version', 'Must not be empty.');
    }

    final nowSeconds = clock.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final expSeconds = nowSeconds + ttl.inSeconds;

    return signClaims(<String, Object?>{
      'iss': issuer,
      'aud': audience,
      'iat': nowSeconds,
      'exp': expSeconds,
      'version': ?version,
      'data': data,
    });
  }

  /// Signs arbitrary JWT [claims] using the oldest enabled ECDSA P-384 key
  /// version under [cryptoKeyName].
  @visibleForTesting
  Future<String> signClaims(Map<String, Object?> claims) async {
    final encodedPayload = _base64UrlUnpadded(utf8.encode(jsonEncode(claims)));
    final resolved = await _signingKeyCache.getOrLoad();

    try {
      return await _signWithKey(resolved, encodedPayload);
    } on FormatException {
      rethrow;
    } catch (error, stackTrace) {
      final _ResolvedSigningKey refreshed;
      try {
        refreshed = await _refreshAfterSignFailure(resolved.versionName);
      } catch (_) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      if (refreshed.versionName == resolved.versionName) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      return _signWithKey(refreshed, encodedPayload);
    }
  }

  Future<_ResolvedSigningKey> _refreshAfterSignFailure(
    String failedVersionName,
  ) {
    final current = _signingKeyCache.peek;
    if (current != null && current.versionName != failedVersionName) {
      return Future<_ResolvedSigningKey>.value(current);
    }
    final inFlight = _inFlightRotationRefresh;
    if (inFlight != null && _refreshingFailedVersion == failedVersionName) {
      return inFlight;
    }
    _signingKeyCache.invalidate();
    _refreshingFailedVersion = failedVersionName;
    late final Future<_ResolvedSigningKey> refresh;
    refresh = _signingKeyCache.getOrLoad(forceRefresh: true).whenComplete(() {
      if (identical(_inFlightRotationRefresh, refresh)) {
        _inFlightRotationRefresh = null;
        _refreshingFailedVersion = null;
      }
    });
    return _inFlightRotationRefresh = refresh;
  }

  Future<String> _signWithKey(
    _ResolvedSigningKey resolved,
    String encodedPayload,
  ) async {
    final header = <String, Object>{
      'alg': kEs384Algorithm,
      'typ': 'JWT',
      'kid': resolved.jwk.kid,
    };

    final encodedHeader = _base64UrlUnpadded(utf8.encode(jsonEncode(header)));
    final signingInput = ascii.encode('$encodedHeader.$encodedPayload');

    final signature = await _cloudKms.asymmetricSign(
      resolved.versionName,
      signingInput,
    );
    if (signature.length != kEcP384SignatureLength) {
      throw FormatException(
        'Expected $kEcP384SignatureLength-byte ES384 signature, '
        'got ${signature.length} bytes.',
      );
    }

    final encodedSignature = _base64UrlUnpadded(signature);
    return '$encodedHeader.$encodedPayload.$encodedSignature';
  }

  Future<_ResolvedSigningKey> _resolveActiveSigningKey() async {
    final versions = await _cloudKms.listEnabledEcP384KeyVersionNames(
      cryptoKeyName,
    );
    final activeVersion = CloudKmsService.selectOldestKeyVersionName(versions);
    final pem = await _cloudKms.getPublicKeyPem(activeVersion);
    final jwk = EcP384PublicJwk.fromPublicKeyPem(pem);
    return (versionName: activeVersion, jwk: jwk);
  }
}

String _base64UrlUnpadded(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

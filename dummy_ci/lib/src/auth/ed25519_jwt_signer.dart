// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:cocoon_server/ttl_value.dart';

import '../model/ed25519_jwk.dart';
import '../model/task_record.dart';
import '../service/cloud_kms_service.dart';

/// Cached active Cloud KMS signing key version and its parsed public JWK.
typedef _ResolvedSigningKey = ({String versionName, Ed25519PublicJwk jwk});

/// Signs outbound RFC 8037 EdDSA (`Ed25519`) JWTs using Google Cloud KMS
/// `asymmetricSign` and the oldest enabled key version (lowest numeric version
/// ID, per RFC 610.0002 § 9.3).
///
/// The resolved active key version and public JWK are cached in memory via
/// [TtlValue] (with single-flight coalescing) to avoid redundant Cloud KMS
/// `list` and `getPublicKey` round-trips on every signature. If signing fails
/// (for example after the cached version is disabled during rotation), the
/// cache is invalidated and re-resolved once before retrying.
final class Ed25519JwtSigner {
  /// Creates an [Ed25519JwtSigner] for [cryptoKeyName] backed by [cloudKms].
  Ed25519JwtSigner({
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

  /// Signs an outbound Pluggable CI callback JWT for terminal [task]
  /// (RFC 610.0002 §§ 4.2, 8.1.2).
  ///
  /// Intentionally omits any top-level `version` claim per RFC 4.2.1 / 8.1.2.
  Future<String> signCallbackJwt({
    required String issuer,
    required String audience,
    required Duration ttl,
    required TaskRecord task,
  }) {
    if (ttl < const Duration(seconds: 1)) {
      throw ArgumentError.value(ttl, 'ttl', 'Must be at least one second.');
    }
    if (!task.status.isTerminal) {
      throw StateError(
        'Cannot sign callback JWT for non-terminal task status '
        '"${task.status.wireValue}".',
      );
    }
    for (final detail in task.details) {
      if (!detail.status.isTerminal) {
        throw StateError(
          'Cannot sign callback JWT with non-terminal detail status '
          '"${detail.name}: ${detail.status.wireValue}".',
        );
      }
    }

    final nowSeconds = clock.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final expSeconds = nowSeconds + ttl.inSeconds;

    final data = <String, Object?>{
      'uid': task.uid,
      'status': task.status.wireValue,
      if (task.message != null) 'message': task.message,
      'details': <Map<String, Object>>[
        for (final detail in task.details) detail.toJson(),
      ],
    };

    return signClaims(<String, Object?>{
      'iss': issuer,
      'aud': audience,
      'iat': nowSeconds,
      'exp': expSeconds,
      'data': data,
    });
  }

  /// Signs arbitrary JWT [claims] using the oldest enabled Ed25519 key version
  /// under [cryptoKeyName].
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
      'alg': 'EdDSA',
      'typ': 'JWT',
      'kid': resolved.jwk.kid,
    };

    final encodedHeader = _base64UrlUnpadded(utf8.encode(jsonEncode(header)));
    final signingInput = ascii.encode('$encodedHeader.$encodedPayload');

    final signature = await _cloudKms.asymmetricSign(
      resolved.versionName,
      signingInput,
    );
    if (signature.length != kEd25519SignatureLength) {
      throw FormatException(
        'Expected $kEd25519SignatureLength-byte Ed25519 signature, '
        'got ${signature.length} bytes.',
      );
    }

    final encodedSignature = _base64UrlUnpadded(signature);
    return '$encodedHeader.$encodedPayload.$encodedSignature';
  }

  Future<_ResolvedSigningKey> _resolveActiveSigningKey() async {
    final versions = await _cloudKms.listEnabledEd25519KeyVersionNames(
      cryptoKeyName,
    );
    final activeVersion = CloudKmsService.selectOldestKeyVersionName(versions);
    final pem = await _cloudKms.getPublicKeyPem(activeVersion);
    final jwk = Ed25519PublicJwk.fromPublicKeyPem(pem);
    return (versionName: activeVersion, jwk: jwk);
  }
}

String _base64UrlUnpadded(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

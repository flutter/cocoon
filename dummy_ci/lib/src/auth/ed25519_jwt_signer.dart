// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import '../cache/ttl_cache.dart';
import '../model/ed25519_jwk.dart';
import '../model/task_record.dart';
import '../service/cloud_kms_service.dart';

/// Cached active Cloud KMS signing key version and its parsed public JWK.
typedef _ResolvedSigningKey = ({String versionName, Ed25519PublicJwk jwk});

/// Signs outbound RFC 8037 EdDSA (`Ed25519`) JWTs using Google Cloud KMS
/// `asymmetricSign` and the highest-numbered enabled key version.
///
/// The resolved active key version and public JWK are cached in memory via
/// [TtlCache] (with single-flight coalescing) to avoid redundant Cloud KMS
/// `list` and `getPublicKey` round-trips on every signature.
final class Ed25519JwtSigner {
  /// Creates an [Ed25519JwtSigner] for [cryptoKeyName] backed by [cloudKms].
  Ed25519JwtSigner({
    required CloudKmsService cloudKms,
    required this.cryptoKeyName,
    Duration cacheTtl = const Duration(minutes: 5),
    Clock? clock,
  }) : _cloudKms = cloudKms,
       _clock = clock ?? _defaultClock,
       _signingKeyCache = TtlCache<_ResolvedSigningKey>(
         ttl: cacheTtl,
         clock: clock,
       );

  final CloudKmsService _cloudKms;

  /// Full Cloud KMS CryptoKey resource name.
  final String cryptoKeyName;

  final Clock _clock;
  final TtlCache<_ResolvedSigningKey> _signingKeyCache;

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

    final nowSeconds = _clock().toUtc().millisecondsSinceEpoch ~/ 1000;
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

  /// Signs arbitrary JWT [claims] using the highest-numbered active Ed25519
  /// key version under [cryptoKeyName].
  Future<String> signClaims(Map<String, Object?> claims) async {
    final resolved = await _signingKeyCache.getOrLoad(_resolveLatestSigningKey);

    final header = <String, Object>{
      'alg': 'EdDSA',
      'typ': 'JWT',
      'kid': resolved.jwk.kid,
    };

    final encodedHeader = _base64UrlUnpadded(utf8.encode(jsonEncode(header)));
    final encodedPayload = _base64UrlUnpadded(utf8.encode(jsonEncode(claims)));
    final signingInput = Uint8List.fromList(
      ascii.encode('$encodedHeader.$encodedPayload'),
    );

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

  Future<_ResolvedSigningKey> _resolveLatestSigningKey() async {
    final versions = await _cloudKms.listEnabledEd25519KeyVersionNames(
      cryptoKeyName,
    );
    final latestVersion = CloudKmsService.selectLatestKeyVersionName(versions);
    final pem = await _cloudKms.getPublicKeyPem(latestVersion);
    final jwk = Ed25519PublicJwk.fromPublicKeyPem(pem);
    return (versionName: latestVersion, jwk: jwk);
  }
}

String _base64UrlUnpadded(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

DateTime _defaultClock() => DateTime.now().toUtc();

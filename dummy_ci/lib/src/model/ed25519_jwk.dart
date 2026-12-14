// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// Standalone mirror of `app_dart/lib/src/model/jwks/ed25519_jwk.dart` kept
// inside `dummy_ci/` so Cloud Run source deployments stay self-contained.
// Keep parser, thumbprint, and validation fixes aligned across both copies.

import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:jose_plus/jose.dart';
import 'package:meta/meta.dart';
import 'package:pem/pem.dart';

/// Size in bytes of an Ed25519 public key (`x`).
const int kEd25519KeyLength = 32;

/// Size in bytes of an Ed25519 signature.
const int kEd25519SignatureLength = 64;

/// Maximum accepted length for a JWKS Key ID (`kid`).
///
/// RFC 7638 SHA-256 thumbprints are 43 characters; capping at 128 bounds
/// untrusted JWT header values while still allowing non-thumbprint partner IDs.
const int _kMaxJwksKeyIdLength = 128;

/// Fixed 12-byte RFC 8410 Section 4 SubjectPublicKeyInfo DER prefix for
/// Ed25519.
///
/// Because DER enforces unique minimal length encoding, RFC 8410 Section 3
/// forbids `AlgorithmIdentifier` parameters, and Ed25519 public keys are always
/// 32 bytes with 0 unused bits, every valid RFC 8410 Ed25519 SPKI DER payload
/// is exactly 44 bytes beginning with this prefix.
const List<int> _kEd25519SpkiPrefix = <int>[
  0x30, 0x2a, // SEQUENCE (42 bytes)
  0x30, 0x05, // SEQUENCE (5 bytes) - AlgorithmIdentifier
  0x06, 0x03, 0x2b, 0x65, 0x70, // OID 1.3.101.112 (id-Ed25519)
  0x03, 0x21, 0x00, // BIT STRING (33 bytes, 0 unused bits)
];

/// Pattern for valid Key IDs (unpadded base64url characters).
final RegExp _validKidPattern = RegExp(r'^[A-Za-z0-9_-]+$');

/// Returns whether [kid] is a non-empty base64url Key ID within length limits.
bool isValidJwksKeyId(String kid) =>
    kid.isNotEmpty &&
    kid.length <= _kMaxJwksKeyIdLength &&
    _validKidPattern.hasMatch(kid);

/// RFC 8037 Octet Key Pair (`OKP`) JSON Web Key representation of an Ed25519
/// public key.
///
/// The [kid] is computed as the RFC 7638 JWK Thumbprint using SHA-256 over the
/// canonical JWK members (`crv`, `kty`, `x`).
@immutable
final class Ed25519PublicJwk {
  Ed25519PublicJwk._({
    required Uint8List publicKeyBytes,
    required this.x,
    required this.kid,
  }) : _publicKeyBytes = publicKeyBytes;

  /// Constructs an [Ed25519PublicJwk] from raw 32-byte Ed25519
  /// [publicKeyBytes].
  factory Ed25519PublicJwk.fromPublicKeyBytes(List<int> publicKeyBytes) {
    if (publicKeyBytes.length != kEd25519KeyLength) {
      throw FormatException(
        'Ed25519 public key must be $kEd25519KeyLength bytes, '
        'got ${publicKeyBytes.length}.',
      );
    }
    if (publicKeyBytes is! Uint8List &&
        publicKeyBytes.any((b) => b < 0 || b > 255)) {
      throw const FormatException(
        'Ed25519 public key bytes must be in range 0..255.',
      );
    }
    final bytes = Uint8List.fromList(publicKeyBytes);
    final x = _base64UrlUnpadded(bytes);
    final kid = _computeThumbprintForX(x);
    return Ed25519PublicJwk._(publicKeyBytes: bytes, x: x, kid: kid);
  }

  /// Parses an RFC 8410 SubjectPublicKeyInfo (`PUBLIC KEY`) [pem] into an
  /// [Ed25519PublicJwk].
  ///
  /// Compatible with the SPKI PEM returned by Google Cloud KMS
  /// `cryptoKeyVersions.getPublicKey` for `EC_SIGN_ED25519` keys.
  ///
  /// Rejects inputs containing more than one PEM block (including mixed
  /// `PRIVATE KEY` / `PUBLIC KEY` blocks). If [expectedKid] is provided,
  /// throws a [FormatException] if the computed RFC 7638 thumbprint does not
  /// match [expectedKid].
  factory Ed25519PublicJwk.fromPublicKeyPem(String pem, {String? expectedKid}) {
    final beginMarkerCount = '-----BEGIN '.allMatches(pem).length;
    if (beginMarkerCount > 1) {
      throw FormatException(
        'Expected a single PEM block, found $beginMarkerCount.',
      );
    }
    final blocks = decodePemBlocks(.publicKey, pem);
    if (blocks.isEmpty) {
      throw const FormatException(
        'Expected PEM block with -----BEGIN PUBLIC KEY-----.',
      );
    }
    final der = blocks.single;
    final expectedDerLength = _kEd25519SpkiPrefix.length + kEd25519KeyLength;
    if (der.length != expectedDerLength ||
        !const ListEquality<int>().equals(
          der.sublist(0, _kEd25519SpkiPrefix.length),
          _kEd25519SpkiPrefix,
        )) {
      throw const FormatException(
        'Invalid SPKI DER structure for Ed25519 public key.',
      );
    }

    final jwk = Ed25519PublicJwk.fromPublicKeyBytes(
      der.sublist(_kEd25519SpkiPrefix.length),
    );
    if (expectedKid != null && jwk.kid != expectedKid) {
      throw FormatException(
        'Computed RFC 7638 JWK thumbprint (${jwk.kid}) does not match '
        'expected kid ($expectedKid).',
      );
    }
    return jwk;
  }

  final Uint8List _publicKeyBytes;

  /// JWK Key Type (`"OKP"` per RFC 8037).
  String get kty => 'OKP';

  /// JWK Curve (`"Ed25519"` per RFC 8037).
  String get crv => 'Ed25519';

  /// JWK Public Key Use (`"sig"` for signature verification).
  String get use => 'sig';

  /// JWK Algorithm (`"EdDSA"` per RFC 8037).
  String get alg => 'EdDSA';

  /// Base64url-encoded (unpadded) 32-byte Ed25519 public key (`x`).
  final String x;

  /// Key ID calculated as the RFC 7638 SHA-256 JWK Thumbprint.
  final String kid;

  /// Computes the RFC 7638 SHA-256 JWK Thumbprint for a canonical base64url
  /// Ed25519 public key [x].
  ///
  /// Per RFC 7638 Section 3.1 and RFC 8037 Appendix A.3, the required members
  /// for an `"OKP"` public key in lexicographic order are `crv`, `kty`, and
  /// `x`.
  static String _computeThumbprintForX(String x) {
    final canonicalJson = '{"crv":"Ed25519","kty":"OKP","x":"$x"}';
    final digest = sha256.convert(utf8.encode(canonicalJson));
    return _base64UrlUnpadded(digest.bytes);
  }

  /// Encodes this public key as an RFC 8410 SubjectPublicKeyInfo (`PUBLIC KEY`)
  /// PEM string.
  String toPublicKeyPem() {
    return encodePemBlock(.publicKey, <int>[
      ..._kEd25519SpkiPrefix,
      ..._publicKeyBytes,
    ]);
  }

  /// Converts this public key to a [JsonWebKey] for `jose_plus` JWT
  /// verification.
  JsonWebKey toJoseKey() => JsonWebKey.fromJson(toJson())!;

  /// Serializes this public key to an RFC 7517 / RFC 8037 JWK JSON object.
  Map<String, Object> toJson() => <String, Object>{
    'kty': kty,
    'crv': crv,
    'use': use,
    'alg': alg,
    'kid': kid,
    'x': x,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is Ed25519PublicJwk && other.x == x);

  @override
  int get hashCode => x.hashCode;

  @override
  String toString() => 'Ed25519PublicJwk(kid: $kid, x: $x)';
}

String _base64UrlUnpadded(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

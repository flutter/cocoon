// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:jose_plus/jose.dart';
import 'package:meta/meta.dart';
import 'package:pem/pem.dart';

/// Size in bytes of a NIST P-384 field coordinate (`x` or `y`) or scalar (`r`/`s`).
const int kEcP384CoordinateLength = 48;

/// Size in bytes of an uncompressed NIST P-384 EC point (`0x04 || x || y`).
const int kEcP384UncompressedPointLength = 1 + kEcP384CoordinateLength * 2;

/// Size in bytes of an RFC 7518 Section 3.4 `ES384` signature (`R || S` in
/// IEEE P1363 format).
const int kEcP384SignatureLength = kEcP384CoordinateLength * 2;

/// Exact base64url (unpadded) character length of a 48-byte P-384 coordinate.
const int kEcP384Base64UrlCoordinateLength = 64;

/// JWS / JWK algorithm identifier for ECDSA using P-384 and SHA-384
/// (RFC 7518 Section 3.4).
const String kEs384Algorithm = 'ES384';

/// Maximum accepted length for a JWKS Key ID (`kid`).
///
/// RFC 7638 SHA-256 thumbprints are 43 characters; capping at 128 bounds
/// untrusted JWT header values while still allowing non-thumbprint partner IDs.
const int _kMaxJwksKeyIdLength = 128;

/// Fixed 24-byte RFC 5480 SubjectPublicKeyInfo DER prefix for an uncompressed
/// NIST P-384 (`secp384r1`) EC public key.
///
/// Because DER enforces unique minimal length encoding and uncompressed P-384
/// points are always 97 bytes (`0x04 || x(48) || y(48)`) with 0 unused bits,
/// every valid uncompressed RFC 5480 P-384 SPKI DER payload is exactly 120
/// bytes beginning with this prefix.
const List<int> _kEcP384SpkiPrefix = <int>[
  0x30, 0x76, // SEQUENCE (118 bytes)
  0x30, 0x10, // SEQUENCE (16 bytes) - AlgorithmIdentifier
  0x06,
  0x07,
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x02,
  0x01, // 1.2.840.10045.2.1 (id-ecPublicKey)
  0x06,
  0x05,
  0x2b,
  0x81,
  0x04,
  0x00,
  0x22, // 1.3.132.0.34 (secp384r1 / NIST P-384)
  0x03, 0x62, 0x00, // BIT STRING (98 bytes, 0 unused bits)
  0x04, // Uncompressed EC point indicator (SEC 1 Section 2.3.3)
];

/// NIST P-384 (secp384r1) prime field modulus `p`.
final BigInt _kP384Prime = BigInt.parse(
  'ffffffffffffffffffffffffffffffffffffffffffffffff'
  'fffffffffffffffeffffffff0000000000000000ffffffff',
  radix: 16,
);

/// NIST P-384 (secp384r1) curve parameter `a = p - 3`.
final BigInt _kP384A = _kP384Prime - BigInt.from(3);

/// NIST P-384 (secp384r1) curve parameter `b`.
final BigInt _kP384B = BigInt.parse(
  'b3312fa7e23ee7e4988e056be3f82d19181d9c6efe814112'
  '0314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef',
  radix: 16,
);

/// NIST P-384 (secp384r1) base point order `n`.
final BigInt _kP384Order = BigInt.parse(
  'ffffffffffffffffffffffffffffffffffffffffffffffff'
  'c7634d81f4372ddf581a0db248b0a77aecec196accc52973',
  radix: 16,
);

/// Pattern for valid Key IDs (unpadded base64url characters).
final RegExp _validKidPattern = RegExp(r'^[A-Za-z0-9_-]+$');

/// Pattern for fixed-width 48-byte base64url-encoded P-384 coordinates.
final RegExp _validP384CoordinatePattern = RegExp(r'^[A-Za-z0-9_-]{64}$');

/// Returns whether [kid] is a non-empty base64url Key ID within length limits.
bool isValidJwksKeyId(String kid) =>
    kid.isNotEmpty &&
    kid.length <= _kMaxJwksKeyIdLength &&
    _validKidPattern.hasMatch(kid);

/// RFC 7518 Section 6.2.1 Elliptic Curve (`EC`) JSON Web Key representation of
/// a NIST `P-384` public key for `ES384` signature verification.
///
/// The [kid] is computed as the RFC 7638 JWK Thumbprint using SHA-256 over the
/// canonical JWK members (`crv`, `kty`, `x`, `y`).
@immutable
final class EcP384PublicJwk {
  EcP384PublicJwk._({
    required Uint8List xBytes,
    required Uint8List yBytes,
    required this.x,
    required this.y,
    required this.kid,
  }) : _xBytes = xBytes,
       _yBytes = yBytes;

  /// Constructs an [EcP384PublicJwk] from raw 48-byte big-endian unsigned
  /// [xBytes] and [yBytes] coordinates on the NIST P-384 curve.
  ///
  /// Throws a [FormatException] if either coordinate has the wrong length,
  /// contains out-of-range byte values, or does not lie on the NIST P-384
  /// curve.
  factory EcP384PublicJwk.fromCoordinates({
    required List<int> xBytes,
    required List<int> yBytes,
  }) {
    _validateCoordinateBytes(xBytes, 'x');
    _validateCoordinateBytes(yBytes, 'y');

    final xCopy = Uint8List.fromList(xBytes);
    final yCopy = Uint8List.fromList(yBytes);
    _assertOnP384Curve(xCopy, yCopy);

    final x = _base64UrlUnpadded(xCopy);
    final y = _base64UrlUnpadded(yCopy);
    final kid = computeThumbprint(x: x, y: y);
    return EcP384PublicJwk._(
      xBytes: xCopy,
      yBytes: yCopy,
      x: x,
      y: y,
      kid: kid,
    );
  }

  /// Constructs an [EcP384PublicJwk] from an uncompressed 97-byte SEC 1 EC
  /// point (`0x04 || x(48) || y(48)`).
  factory EcP384PublicJwk.fromUncompressedPoint(List<int> pointBytes) {
    if (pointBytes.length != kEcP384UncompressedPointLength) {
      throw FormatException(
        'Uncompressed P-384 public key point must be '
        '$kEcP384UncompressedPointLength bytes, got ${pointBytes.length}.',
      );
    }
    if (pointBytes[0] != 0x04) {
      throw FormatException(
        'Expected uncompressed EC point prefix 0x04, got '
        '0x${pointBytes[0].toRadixString(16).padLeft(2, '0')}.',
      );
    }
    return EcP384PublicJwk.fromCoordinates(
      xBytes: pointBytes.sublist(1, 1 + kEcP384CoordinateLength),
      yBytes: pointBytes.sublist(1 + kEcP384CoordinateLength),
    );
  }

  /// Parses an RFC 5480 SubjectPublicKeyInfo (`PUBLIC KEY`) [pem] into an
  /// [EcP384PublicJwk].
  ///
  /// Compatible with the SPKI PEM returned by Google Cloud KMS
  /// `cryptoKeyVersions.getPublicKey` for `EC_SIGN_P384_SHA384` keys.
  ///
  /// Rejects inputs containing more than one PEM block (including mixed
  /// `PRIVATE KEY` / `PUBLIC KEY` blocks). If [expectedKid] is provided,
  /// throws a [FormatException] if the computed RFC 7638 thumbprint does not
  /// match [expectedKid].
  factory EcP384PublicJwk.fromPublicKeyPem(String pem, {String? expectedKid}) {
    final beginMarkerCount = '-----BEGIN '.allMatches(pem).length;
    if (beginMarkerCount > 1) {
      throw FormatException(
        'Expected a single PEM block, found $beginMarkerCount.',
      );
    }
    final blocks = decodePemBlocks(PemLabel.publicKey, pem);
    if (blocks.isEmpty) {
      throw const FormatException(
        'Expected PEM block with -----BEGIN PUBLIC KEY-----.',
      );
    }
    final der = blocks.single;
    final expectedDerLength =
        _kEcP384SpkiPrefix.length + kEcP384CoordinateLength * 2;
    if (der.length != expectedDerLength ||
        !const ListEquality<int>().equals(
          der.sublist(0, _kEcP384SpkiPrefix.length),
          _kEcP384SpkiPrefix,
        )) {
      throw const FormatException(
        'Invalid SPKI DER structure for NIST P-384 public key.',
      );
    }

    final xStart = _kEcP384SpkiPrefix.length;
    final yStart = xStart + kEcP384CoordinateLength;
    final jwk = EcP384PublicJwk.fromCoordinates(
      xBytes: der.sublist(xStart, yStart),
      yBytes: der.sublist(yStart),
    );
    if (expectedKid != null && jwk.kid != expectedKid) {
      throw FormatException(
        'Computed RFC 7638 JWK thumbprint (${jwk.kid}) does not match '
        'expected kid ($expectedKid).',
      );
    }
    return jwk;
  }

  /// Validates that [x] and [y] are canonical 64-character base64url strings
  /// encoding an on-curve NIST P-384 public key point (RFC 7518 §§ 6.2.1.2–3).
  ///
  /// Throws a [FormatException] if either coordinate is malformed or the point
  /// is not on the NIST P-384 curve.
  static void validateJwkCoordinates({required String x, required String y}) {
    if (!_validP384CoordinatePattern.hasMatch(x)) {
      throw const FormatException(
        'JWK "x" coordinate must be a 64-character unpadded base64url string.',
      );
    }
    if (!_validP384CoordinatePattern.hasMatch(y)) {
      throw const FormatException(
        'JWK "y" coordinate must be a 64-character unpadded base64url string.',
      );
    }
    final xBytes = base64Url.decode(x);
    final yBytes = base64Url.decode(y);
    _assertOnP384Curve(xBytes, yBytes);
  }

  final Uint8List _xBytes;
  final Uint8List _yBytes;

  /// Raw 48-byte big-endian unsigned X coordinate.
  Uint8List get xBytes => Uint8List.fromList(_xBytes);

  /// Raw 48-byte big-endian unsigned Y coordinate.
  Uint8List get yBytes => Uint8List.fromList(_yBytes);

  /// JWK Key Type (`"EC"` per RFC 7518 Section 6.2).
  String get kty => 'EC';

  /// JWK Curve (`"P-384"` per RFC 7518 Section 6.2.1.1).
  String get crv => 'P-384';

  /// JWK Public Key Use (`"sig"` for signature verification).
  String get use => 'sig';

  /// JWK Algorithm (`"ES384"` per RFC 7518 Section 3.4).
  String get alg => kEs384Algorithm;

  /// Base64url-encoded (unpadded, 64-char) 48-byte P-384 X coordinate.
  final String x;

  /// Base64url-encoded (unpadded, 64-char) 48-byte P-384 Y coordinate.
  final String y;

  /// Key ID calculated as the RFC 7638 SHA-256 JWK Thumbprint.
  final String kid;

  /// Computes the RFC 7638 SHA-256 JWK Thumbprint for canonical P-384
  /// base64url coordinates [x] and [y].
  ///
  /// Per RFC 7638 Section 3.2, the required members for an `"EC"` public key
  /// in lexicographic order are `crv`, `kty`, `x`, and `y`.
  static String computeThumbprint({required String x, required String y}) {
    final canonicalJson = '{"crv":"P-384","kty":"EC","x":"$x","y":"$y"}';
    final digest = sha256.convert(utf8.encode(canonicalJson));
    return _base64UrlUnpadded(digest.bytes);
  }

  /// Encodes this public key as an RFC 5480 SubjectPublicKeyInfo (`PUBLIC KEY`)
  /// PEM string.
  String toPublicKeyPem() {
    return encodePemBlock(PemLabel.publicKey, <int>[
      ..._kEcP384SpkiPrefix,
      ..._xBytes,
      ..._yBytes,
    ]);
  }

  /// Converts this public key to a [JsonWebKey] for `jose_plus` JWT
  /// verification.
  JsonWebKey toJoseKey() => JsonWebKey.fromJson(toJson())!;

  /// Serializes this public key to an RFC 7517 / RFC 7518 JWK JSON object.
  Map<String, Object> toJson() => <String, Object>{
    'kty': kty,
    'crv': crv,
    'use': use,
    'alg': alg,
    'kid': kid,
    'x': x,
    'y': y,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is EcP384PublicJwk && other.x == x && other.y == y);

  @override
  int get hashCode => Object.hash(x, y);

  @override
  String toString() => 'EcP384PublicJwk(kid: $kid, x: $x, y: $y)';
}

/// Converts a strict ASN.1 DER-encoded ECDSA P-384 signature (`Ecdsa-Sig-Value`
/// returned by Google Cloud KMS `EC_SIGN_P384_SHA384` / OpenSSL) to the
/// 96-byte IEEE P1363 raw `R || S` format required by RFC 7518 Section 3.4
/// (`ES384`).
///
/// Enforces canonical minimal DER encoding, rejects trailing bytes, and
/// validates `0 < r < n` and `0 < s < n` for the NIST P-384 curve order `n`.
Uint8List ecdsaP384DerSignatureToRaw(List<int> derSignature) {
  if (derSignature.length < 8) {
    throw FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: too short '
      '(${derSignature.length} bytes).',
    );
  }
  if (derSignature is! Uint8List &&
      derSignature.any((int b) => b < 0 || b > 255)) {
    throw const FormatException(
      'ASN.1 DER ECDSA signature bytes must be in range 0..255.',
    );
  }
  if (derSignature[0] != 0x30) {
    throw const FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: expected SEQUENCE tag 0x30.',
    );
  }

  // Max content length for P-384 SEQUENCE { r INTEGER, s INTEGER } is
  // 2 * (1 + 1 + 49) = 102 bytes (< 128), so minimal DER requires short-form
  // single-byte length.
  final sequenceLength = derSignature[1];
  if (sequenceLength >= 0x80 || sequenceLength + 2 != derSignature.length) {
    throw const FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: invalid SEQUENCE length.',
    );
  }

  final (valueBytes: rBytes, nextOffset: sOffset) = _readDerP384Scalar(
    derSignature,
    2,
    'r',
  );
  final (valueBytes: sBytes, nextOffset: endOffset) = _readDerP384Scalar(
    derSignature,
    sOffset,
    's',
  );
  if (endOffset != derSignature.length) {
    throw const FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: unexpected trailing bytes.',
    );
  }

  final raw = Uint8List(kEcP384SignatureLength)
    ..setRange(0, kEcP384CoordinateLength, rBytes)
    ..setRange(kEcP384CoordinateLength, kEcP384SignatureLength, sBytes);
  return raw;
}

/// Converts a 96-byte IEEE P1363 raw `R || S` ECDSA P-384 signature (`ES384`)
/// into canonical ASN.1 DER `Ecdsa-Sig-Value` encoding (`SEQUENCE { r, s }`).
///
/// Validates `0 < r < n` and `0 < s < n` for the NIST P-384 curve order `n`.
Uint8List ecdsaP384RawSignatureToDer(List<int> rawSignature) {
  if (rawSignature.length != kEcP384SignatureLength) {
    throw FormatException(
      'Raw ES384 signature must be $kEcP384SignatureLength bytes, '
      'got ${rawSignature.length}.',
    );
  }
  if (rawSignature is! Uint8List &&
      rawSignature.any((int b) => b < 0 || b > 255)) {
    throw const FormatException(
      'Raw ES384 signature bytes must be in range 0..255.',
    );
  }
  final rBytes = rawSignature.sublist(0, kEcP384CoordinateLength);
  final sBytes = rawSignature.sublist(kEcP384CoordinateLength);
  final r = _bytesToBigInt(rBytes);
  final s = _bytesToBigInt(sBytes);
  if (r <= BigInt.zero || r >= _kP384Order) {
    throw const FormatException(
      'Invalid ES384 signature: "r" scalar out of NIST P-384 order range.',
    );
  }
  if (s <= BigInt.zero || s >= _kP384Order) {
    throw const FormatException(
      'Invalid ES384 signature: "s" scalar out of NIST P-384 order range.',
    );
  }

  final rDer = _encodeDerPositiveInteger(rBytes);
  final sDer = _encodeDerPositiveInteger(sBytes);
  final contentLength = rDer.length + sDer.length;
  return Uint8List.fromList(<int>[0x30, contentLength, ...rDer, ...sDer]);
}

({Uint8List valueBytes, int nextOffset}) _readDerP384Scalar(
  List<int> der,
  int offset,
  String label,
) {
  if (offset + 2 > der.length || der[offset] != 0x02) {
    throw FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: expected INTEGER for "$label".',
    );
  }
  final intLength = der[offset + 1];
  if (intLength == 0 ||
      intLength >= 0x80 ||
      intLength > kEcP384CoordinateLength + 1 ||
      offset + 2 + intLength > der.length) {
    throw FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: invalid "$label" INTEGER '
      'length.',
    );
  }

  final contentStart = offset + 2;
  final firstByte = der[contentStart];
  if ((firstByte & 0x80) != 0) {
    throw FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: "$label" must be positive.',
    );
  }
  if (intLength > 1 &&
      firstByte == 0x00 &&
      (der[contentStart + 1] & 0x80) == 0) {
    throw FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: non-minimal leading zero in '
      '"$label".',
    );
  }

  final magnitudeStart = firstByte == 0x00 && intLength > 1
      ? contentStart + 1
      : contentStart;
  final magnitudeLength = contentStart + intLength - magnitudeStart;
  if (magnitudeLength > kEcP384CoordinateLength) {
    throw FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: "$label" exceeds '
      '$kEcP384CoordinateLength bytes.',
    );
  }

  final padded = Uint8List(kEcP384CoordinateLength);
  final padOffset = kEcP384CoordinateLength - magnitudeLength;
  for (var i = 0; i < magnitudeLength; i++) {
    padded[padOffset + i] = der[magnitudeStart + i];
  }

  final scalar = _bytesToBigInt(padded);
  if (scalar <= BigInt.zero || scalar >= _kP384Order) {
    throw FormatException(
      'Invalid ASN.1 DER ECDSA P-384 signature: "$label" scalar out of range.',
    );
  }

  return (valueBytes: padded, nextOffset: contentStart + intLength);
}

List<int> _encodeDerPositiveInteger(List<int> unsignedBigEndian) {
  var start = 0;
  while (start < unsignedBigEndian.length - 1 &&
      unsignedBigEndian[start] == 0) {
    start++;
  }
  final needsSignPad = (unsignedBigEndian[start] & 0x80) != 0;
  final payloadLen =
      (unsignedBigEndian.length - start) + (needsSignPad ? 1 : 0);
  return <int>[
    0x02,
    payloadLen,
    if (needsSignPad) 0x00,
    ...unsignedBigEndian.sublist(start),
  ];
}

void _validateCoordinateBytes(List<int> bytes, String label) {
  if (bytes.length != kEcP384CoordinateLength) {
    throw FormatException(
      'NIST P-384 "$label" coordinate must be $kEcP384CoordinateLength bytes, '
      'got ${bytes.length}.',
    );
  }
  if (bytes is! Uint8List && bytes.any((int b) => b < 0 || b > 255)) {
    throw FormatException(
      'NIST P-384 "$label" coordinate bytes must be in range 0..255.',
    );
  }
}

void _assertOnP384Curve(List<int> xBytes, List<int> yBytes) {
  final x = _bytesToBigInt(xBytes);
  final y = _bytesToBigInt(yBytes);
  if (x >= _kP384Prime || y >= _kP384Prime) {
    throw const FormatException(
      'EC public key coordinates are outside the NIST P-384 field prime.',
    );
  }
  final lhs = (y * y) % _kP384Prime;
  final rhs = (x * x * x + _kP384A * x + _kP384B) % _kP384Prime;
  if (lhs != rhs) {
    throw const FormatException(
      'EC public key point does not lie on the NIST P-384 curve.',
    );
  }
}

BigInt _bytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b);
  }
  return result;
}

String _base64UrlUnpadded(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

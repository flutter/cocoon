// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:jose_plus/jose.dart';
import 'package:meta/meta.dart';
import 'package:pointycastle/asn1.dart' as asn1;
import 'package:pointycastle/ecc/curves/secp384r1.dart';
import 'package:pointycastle/ecc/ecc_fp.dart' as ec_fp;
import 'package:x509_plus/x509.dart' as x509;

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

const int _kMaxJwksKeyIdLength = 128;
const String _kEcPublicKeyOid = '1.2.840.10045.2.1';
const String _kSecp384r1Oid = '1.3.132.0.34';

final ECCurve_secp384r1 _p384Domain = ECCurve_secp384r1();
final ec_fp.ECCurve _p384Curve = _p384Domain.curve as ec_fp.ECCurve;
final BigInt _p384Prime = _p384Curve.q!;
final BigInt _p384A = _p384Curve.a!.toBigInteger()!;
final BigInt _p384B = _p384Curve.b!.toBigInteger()!;
final BigInt _p384Order = _p384Domain.n;

final RegExp _validKidPattern = RegExp(r'^[A-Za-z0-9_-]+$');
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
  factory EcP384PublicJwk.fromCoordinates({
    required List<int> xBytes,
    required List<int> yBytes,
  }) {
    final xCopy = _copyCoordinateBytes(xBytes, 'x');
    final yCopy = _copyCoordinateBytes(yBytes, 'y');
    _validateOnP384Curve(_bytesToBigInt(xCopy), _bytesToBigInt(yCopy));

    final encodedX = _base64UrlUnpadded(xCopy);
    final encodedY = _base64UrlUnpadded(yCopy);
    return EcP384PublicJwk._(
      xBytes: xCopy,
      yBytes: yCopy,
      x: encodedX,
      y: encodedY,
      kid: computeThumbprint(x: encodedX, y: encodedY),
    );
  }

  /// Constructs an [EcP384PublicJwk] from a 97-byte SEC 1 uncompressed EC
  /// point (`0x04 || x(48) || y(48)`).
  factory EcP384PublicJwk.fromUncompressedPoint(List<int> pointBytes) {
    if (pointBytes.length != kEcP384UncompressedPointLength ||
        pointBytes[0] != 0x04) {
      throw const FormatException(
        'Expected $kEcP384UncompressedPointLength-byte uncompressed P-384 '
        'point starting with 0x04.',
      );
    }
    return EcP384PublicJwk.fromCoordinates(
      xBytes: pointBytes.sublist(1, 1 + kEcP384CoordinateLength),
      yBytes: pointBytes.sublist(1 + kEcP384CoordinateLength),
    );
  }

  /// Parses an RFC 5480 SubjectPublicKeyInfo (SPKI) PEM-encoded NIST P-384
  /// (`secp384r1`) public key (as returned by Google Cloud KMS
  /// `getPublicKey` for `EC_SIGN_P384_SHA384`) into an [EcP384PublicJwk].
  factory EcP384PublicJwk.fromPublicKeyPem(String pem) {
    final List<Object?> blocks;
    try {
      blocks = List<Object?>.of(x509.parsePem(pem));
    } catch (error) {
      throw FormatException('Invalid EC P-384 SPKI PEM: $error');
    }
    if (blocks case [
      x509.SubjectPublicKeyInfo(
        subjectPublicKey: x509.EcPublicKey(
          curve: final curve,
          xCoordinate: final x,
          yCoordinate: final y,
        ),
      ),
    ] when curve == x509.curves.p384) {
      final jwk = EcP384PublicJwk.fromCoordinates(
        xBytes: _bigIntToFixed48(x),
        yBytes: _bigIntToFixed48(y),
      );
      // Reject non-canonical SPKI DER (e.g. non-zero BIT STRING unused bits or
      // non-97-byte uncompressed point) by comparing against canonical DER.
      final decodedDer = _decodeSinglePublicKeyPemDer(pem);
      if (!const ListEquality<int>().equals(decodedDer, jwk._toSpkiDer())) {
        throw const FormatException(
          'Invalid or non-canonical EC P-384 SPKI DER encoding.',
        );
      }
      return jwk;
    }
    throw const FormatException(
      'Expected a single EC P-384 (secp384r1) PUBLIC KEY PEM block.',
    );
  }

  /// Validates that base64url-encoded JWK [x] and [y] coordinates are canonical
  /// 64-character unpadded 48-byte values representing a point on NIST P-384.
  static void validateJwkCoordinates({required String x, required String y}) {
    if (!_validP384CoordinatePattern.hasMatch(x)) {
      throw const FormatException(
        'JWK "x" must be a 64-character unpadded base64url P-384 coordinate.',
      );
    }
    if (!_validP384CoordinatePattern.hasMatch(y)) {
      throw const FormatException(
        'JWK "y" must be a 64-character unpadded base64url P-384 coordinate.',
      );
    }
    final xBytes = base64Url.decode(x);
    final yBytes = base64Url.decode(y);
    _validateOnP384Curve(_bytesToBigInt(xBytes), _bytesToBigInt(yBytes));
  }

  /// Computes the RFC 7638 SHA-256 JWK Thumbprint for a NIST P-384 `EC` key
  /// with base64url-encoded [x] and [y] coordinates.
  static String computeThumbprint({required String x, required String y}) {
    validateJwkCoordinates(x: x, y: y);
    // RFC 7638 Section 3.2: keys ordered lexicographically with no whitespace.
    final canonicalJson = '{"crv":"P-384","kty":"EC","x":"$x","y":"$y"}';
    return _base64UrlUnpadded(sha256.convert(utf8.encode(canonicalJson)).bytes);
  }

  final Uint8List _xBytes;
  final Uint8List _yBytes;

  /// JWK Key Type (`EC`, RFC 7518 Section 6.2).
  final String kty = 'EC';

  /// JWK Curve (`P-384`, RFC 7518 Section 6.2.1.1).
  final String crv = 'P-384';

  /// JWK Public Key Use (`sig`, RFC 7517 Section 4.2).
  final String use = 'sig';

  /// JWK Algorithm (`ES384`, RFC 7518 Section 3.4).
  final String alg = kEs384Algorithm;

  /// Unpadded base64url-encoded 48-byte big-endian `x` coordinate (64 chars).
  final String x;

  /// Unpadded base64url-encoded 48-byte big-endian `y` coordinate (64 chars).
  final String y;

  /// RFC 7638 SHA-256 JWK Thumbprint used as the JWK Key ID (`kid`).
  final String kid;

  /// Defensive copy of the 48-byte big-endian `x` coordinate.
  Uint8List get xBytes => Uint8List.fromList(_xBytes);

  /// Defensive copy of the 48-byte big-endian `y` coordinate.
  Uint8List get yBytes => Uint8List.fromList(_yBytes);

  /// Serializes this JWK as a JSON-encodable map matching RFC 7517 / RFC 7518.
  Map<String, Object> toJson() => <String, Object>{
    'kty': kty,
    'crv': crv,
    'use': use,
    'alg': alg,
    'kid': kid,
    'x': x,
    'y': y,
  };

  /// Converts this public JWK to a `package:jose_plus` [JsonWebKey].
  JsonWebKey toJoseKey() => JsonWebKey.fromJson(toJson())!;

  Uint8List _toSpkiDer() {
    final uncompressedPoint = Uint8List(kEcP384UncompressedPointLength)
      ..[0] = 0x04
      ..setRange(1, 1 + kEcP384CoordinateLength, _xBytes)
      ..setRange(
        1 + kEcP384CoordinateLength,
        kEcP384UncompressedPointLength,
        _yBytes,
      );
    final algorithmId = asn1.ASN1Sequence()
      ..add(asn1.ASN1ObjectIdentifier.fromIdentifierString(_kEcPublicKeyOid))
      ..add(asn1.ASN1ObjectIdentifier.fromIdentifierString(_kSecp384r1Oid));
    final spki = asn1.ASN1Sequence()
      ..add(algorithmId)
      ..add(asn1.ASN1BitString(stringValues: uncompressedPoint));
    return spki.encode();
  }

  /// Serializes this public key as an RFC 5480 SPKI PEM string.
  String toPublicKeyPem() {
    final encoded = base64.encode(_toSpkiDer());
    final buffer = StringBuffer('-----BEGIN PUBLIC KEY-----\n');
    for (var i = 0; i < encoded.length; i += 64) {
      final end = i + 64 < encoded.length ? i + 64 : encoded.length;
      buffer.writeln(encoded.substring(i, end));
    }
    buffer.writeln('-----END PUBLIC KEY-----');
    return buffer.toString();
  }

  @override
  bool operator ==(Object other) =>
      other is EcP384PublicJwk &&
      other.x == x &&
      other.y == y &&
      other.kid == kid;

  @override
  int get hashCode => Object.hash(x, y, kid);

  @override
  String toString() => 'EcP384PublicJwk(kid: $kid)';
}

/// Converts a strict ASN.1 DER-encoded ECDSA P-384 signature (`Ecdsa-Sig-Value`,
/// as returned by Google Cloud KMS `EC_SIGN_P384_SHA384`) to the 96-byte
/// IEEE P1363 raw `R || S` format required by JWS `ES384` (RFC 7518 §3.4).
Uint8List ecdsaP384DerSignatureToRaw(Uint8List derSignature) {
  if (derSignature.isEmpty) {
    throw const FormatException('DER ECDSA signature must not be empty.');
  }
  final asn1.ASN1Parser parser;
  final asn1.ASN1Object root;
  try {
    parser = asn1.ASN1Parser(derSignature);
    root = parser.nextObject();
  } catch (error) {
    throw FormatException('Malformed DER ECDSA signature: $error');
  }
  if (root case asn1.ASN1Sequence(
    elements: [
      asn1.ASN1Integer(integer: final r?),
      asn1.ASN1Integer(integer: final s?),
    ],
  ) when !parser.hasNext()) {
    _validateP384Scalar(r, 'r');
    _validateP384Scalar(s, 's');
    final raw = Uint8List(kEcP384SignatureLength)
      ..setRange(0, kEcP384CoordinateLength, _bigIntToFixed48(r))
      ..setRange(
        kEcP384CoordinateLength,
        kEcP384SignatureLength,
        _bigIntToFixed48(s),
      );
    // Round-trip DER re-encoding enforces strict minimal canonical DER.
    if (!const ListEquality<int>().equals(
      ecdsaP384RawSignatureToDer(raw),
      derSignature,
    )) {
      throw const FormatException('Non-canonical DER ECDSA signature.');
    }
    return raw;
  }
  throw const FormatException(
    'DER ECDSA signature must be a SEQUENCE of two INTEGERs.',
  );
}

/// Converts a 96-byte IEEE P1363 raw `R || S` ECDSA P-384 signature to a
/// minimal ASN.1 DER-encoded `Ecdsa-Sig-Value` (`SEQUENCE { r INTEGER, s INTEGER }`).
Uint8List ecdsaP384RawSignatureToDer(Uint8List rawSignature) {
  if (rawSignature.length != kEcP384SignatureLength) {
    throw FormatException(
      'Expected $kEcP384SignatureLength-byte raw ES384 signature, '
      'got ${rawSignature.length} bytes.',
    );
  }
  final r = _bytesToBigInt(rawSignature.sublist(0, kEcP384CoordinateLength));
  final s = _bytesToBigInt(rawSignature.sublist(kEcP384CoordinateLength));
  _validateP384Scalar(r, 'r');
  _validateP384Scalar(s, 's');

  final seq = asn1.ASN1Sequence()
    ..add(asn1.ASN1Integer(r))
    ..add(asn1.ASN1Integer(s));
  return seq.encode();
}

Uint8List _decodeSinglePublicKeyPemDer(String pem) {
  final lines = LineSplitter.split(
    pem,
  ).map((String line) => line.trim()).where((String line) => line.isNotEmpty);
  final body = lines
      .skipWhile((String line) => line != '-----BEGIN PUBLIC KEY-----')
      .skip(1)
      .takeWhile((String line) => line != '-----END PUBLIC KEY-----')
      .join();
  return base64.decode(body);
}

Uint8List _copyCoordinateBytes(List<int> bytes, String name) {
  if (bytes.length != kEcP384CoordinateLength) {
    throw FormatException(
      'EC P-384 "$name" coordinate must be exactly '
      '$kEcP384CoordinateLength bytes, got ${bytes.length}.',
    );
  }
  for (final byte in bytes) {
    if (byte < 0 || byte > 0xff) {
      throw FormatException('EC P-384 "$name" byte out of range: $byte.');
    }
  }
  return Uint8List.fromList(bytes);
}

void _validateOnP384Curve(BigInt x, BigInt y) {
  if (x < BigInt.zero || x >= _p384Prime) {
    throw const FormatException('EC P-384 x coordinate is out of field range.');
  }
  if (y < BigInt.zero || y >= _p384Prime) {
    throw const FormatException('EC P-384 y coordinate is out of field range.');
  }
  final lhs = (y * y) % _p384Prime;
  final rhs = (((x * x) % _p384Prime) * x + _p384A * x + _p384B) % _p384Prime;
  if (lhs != rhs) {
    throw const FormatException(
      'EC P-384 coordinates do not lie on the NIST P-384 curve.',
    );
  }
}

void _validateP384Scalar(BigInt value, String name) {
  if (value <= BigInt.zero || value >= _p384Order) {
    throw FormatException(
      'ECDSA P-384 signature component "$name" is out of range (1..n-1).',
    );
  }
}

BigInt _bytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final byte in bytes) {
    result = (result << 8) | BigInt.from(byte);
  }
  return result;
}

Uint8List _bigIntToFixed48(BigInt value) {
  if (value.isNegative) {
    throw const FormatException('EC P-384 value must be non-negative.');
  }
  final out = Uint8List(kEcP384CoordinateLength);
  var remaining = value;
  for (var i = kEcP384CoordinateLength - 1; i >= 0; i--) {
    out[i] = (remaining & BigInt.from(0xff)).toInt();
    remaining = remaining >> 8;
  }
  if (remaining != BigInt.zero) {
    throw const FormatException(
      'EC P-384 value exceeds $kEcP384CoordinateLength bytes.',
    );
  }
  return out;
}

String _base64UrlUnpadded(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

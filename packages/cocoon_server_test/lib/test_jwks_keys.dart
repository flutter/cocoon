// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:jose_plus/jose.dart';

/// Deterministic NIST P-384 (`secp384r1`) SPKI public key PEM fixture #1 for
/// tests and local development servers.
const String kTestEcP384PublicKeyPem =
    '-----BEGIN PUBLIC KEY-----\n'
    'MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEp7vsnehNSz6tU70PhN8KeB54IE+TCtIP\n'
    'yPLAns1KSPX0ndLghrG/1eWFm3w6IK0bk75uRdkkOiPbe5NwRSBfcfmWSv2W1okR\n'
    'OedpcnFj/KlSFw3AEhOSOpAKCT1z6DNr\n'
    '-----END PUBLIC KEY-----\n';

/// Deterministic NIST P-384 (`secp384r1`) SPKI public key PEM fixture #2 for
/// multi-key and key-rotation tests.
const String kTestEcP384PublicKeyPem2 =
    '-----BEGIN PUBLIC KEY-----\n'
    'MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAENcgLwxTPrJKBuv3XRwDhVjpu+w+3OAEZ\n'
    'xiuIu502AjA5ReSeo7k2GUiyvrfoiiy7BfgqKrLpzhbxG3g8zPq0v5faXDweUuIQ\n'
    'fys2td8qQ8e3BDIcP4eK5J1gWAVpiLRL\n'
    '-----END PUBLIC KEY-----\n';

const String _kTestKey1X =
    'p7vsnehNSz6tU70PhN8KeB54IE-TCtIPyPLAns1KSPX0ndLghrG_1eWFm3w6IK0b';
const String _kTestKey1Y =
    'k75uRdkkOiPbe5NwRSBfcfmWSv2W1okROedpcnFj_KlSFw3AEhOSOpAKCT1z6DNr';
const String _kTestKey1D =
    'VpWsVKTq9pRekUxHwrwF2N3wNPudpjasWxX0BdtmZh8WwcOHF2hLWfdVLWdhEg8T';

const String _kTestKey2X =
    'NcgLwxTPrJKBuv3XRwDhVjpu-w-3OAEZxiuIu502AjA5ReSeo7k2GUiyvrfoiiy7';
const String _kTestKey2Y =
    'BfgqKrLpzhbxG3g8zPq0v5faXDweUuIQfys2td8qQ8e3BDIcP4eK5J1gWAVpiLRL';
const String _kTestKey2D =
    '2HqIXARfZkgCe7SvKwbTqRhYI4VG3fA549dnYcIDK6UVODVTwIVVYH0ephJ1Fp7y';

/// NIST P-384 (`ES384`) test keypair backed by `jose_plus` for unit tests and
/// local development servers.
final class TestEcP384KeyPair {
  TestEcP384KeyPair._({
    required this.privateKey,
    required this.publicJwk,
    required this.kid,
  });

  /// Deterministic NIST P-384 test keypair #1 (matches [kTestEcP384PublicKeyPem]).
  factory TestEcP384KeyPair.testKey1() =>
      _fromBase64Url(x: _kTestKey1X, y: _kTestKey1Y, d: _kTestKey1D);

  /// Deterministic NIST P-384 test keypair #2 (matches [kTestEcP384PublicKeyPem2]).
  factory TestEcP384KeyPair.testKey2() =>
      _fromBase64Url(x: _kTestKey2X, y: _kTestKey2Y, d: _kTestKey2D);

  /// Generates a fresh random NIST P-384 test keypair with canonical 48-byte
  /// zero-padded `x`, `y`, and `d` coordinates.
  factory TestEcP384KeyPair.generate() {
    final generated = JsonWebKey.generate(kEs384Algorithm);
    final xBytes = _padLeft48(
      base64Url.decode(base64Url.normalize(generated['x'] as String)),
    );
    final yBytes = _padLeft48(
      base64Url.decode(base64Url.normalize(generated['y'] as String)),
    );
    final dBytes = _padLeft48(
      base64Url.decode(base64Url.normalize(generated['d'] as String)),
    );
    final publicJwk = EcP384PublicJwk.fromCoordinates(
      xBytes: xBytes,
      yBytes: yBytes,
    );
    final privateKey = JsonWebKey.fromJson(<String, dynamic>{
      'kty': 'EC',
      'crv': 'P-384',
      'd': _b64Url(dBytes),
      'x': publicJwk.x,
      'y': publicJwk.y,
      'alg': kEs384Algorithm,
      'use': 'sig',
      'kid': publicJwk.kid,
    })!;
    return TestEcP384KeyPair._(
      privateKey: privateKey,
      publicJwk: publicJwk,
      kid: publicJwk.kid,
    );
  }

  static TestEcP384KeyPair _fromBase64Url({
    required String x,
    required String y,
    required String d,
  }) {
    final publicJwk = EcP384PublicJwk.fromCoordinates(
      xBytes: base64Url.decode(x),
      yBytes: base64Url.decode(y),
    );
    final privateKey = JsonWebKey.fromJson(<String, dynamic>{
      'kty': 'EC',
      'crv': 'P-384',
      'd': d,
      'x': x,
      'y': y,
      'alg': kEs384Algorithm,
      'use': 'sig',
      'kid': publicJwk.kid,
    })!;
    return TestEcP384KeyPair._(
      privateKey: privateKey,
      publicJwk: publicJwk,
      kid: publicJwk.kid,
    );
  }

  /// Full JWK (including private key `d`) for signing test JWTs.
  final JsonWebKey privateKey;

  /// Public [EcP384PublicJwk] matching [privateKey].
  final EcP384PublicJwk publicJwk;

  /// RFC 7638 thumbprint Key ID.
  final String kid;

  /// Produces a raw 96-byte IEEE P1363 `R || S` ES384 signature over [data].
  Uint8List signBytes(Uint8List data) =>
      Uint8List.fromList(privateKey.sign(data, algorithm: kEs384Algorithm));

  /// Produces an ASN.1 DER-encoded ECDSA P-384 signature over [data] matching
  /// Google Cloud KMS `EC_SIGN_P384_SHA384` `asymmetricSign` output.
  Uint8List signDerBytes(Uint8List data) =>
      ecdsaP384RawSignatureToDer(signBytes(data));

  /// Signs [claims] as a compact `ES384` JWT with header `alg`, `typ`, `kid`.
  String signJwt(
    Map<String, Object?> claims, {
    String alg = kEs384Algorithm,
    String? typ = 'JWT',
    String? kidOverride,
    bool omitKid = false,
  }) {
    final header = <String, Object?>{
      'alg': alg,
      'typ': ?typ,
      if (!omitKid) 'kid': kidOverride ?? kid,
    };
    final encodedHeader = _b64Url(utf8.encode(jsonEncode(header)));
    final encodedPayload = _b64Url(utf8.encode(jsonEncode(claims)));
    final signingInput = Uint8List.fromList(
      ascii.encode('$encodedHeader.$encodedPayload'),
    );
    final signature = signBytes(signingInput);
    return '$encodedHeader.$encodedPayload.${_b64Url(signature)}';
  }
}

Uint8List _padLeft48(List<int> bytes) {
  if (bytes.length == kEcP384CoordinateLength) {
    return Uint8List.fromList(bytes);
  }
  if (bytes.length > kEcP384CoordinateLength) {
    throw FormatException(
      'Coordinate exceeds $kEcP384CoordinateLength bytes: ${bytes.length}.',
    );
  }
  final padded = Uint8List(kEcP384CoordinateLength);
  padded.setRange(
    kEcP384CoordinateLength - bytes.length,
    kEcP384CoordinateLength,
    bytes,
  );
  return padded;
}

String _b64Url(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:jose_plus/jose.dart';

/// Deterministic Ed25519 test keypair backed by `jose_plus` for unit tests.
final class TestEd25519KeyPair {
  TestEd25519KeyPair._({
    required this.privateKey,
    required this.publicJwk,
    required this.kid,
  });

  /// Official RFC 8037 Appendix A.1 Ed25519 test keypair.
  factory TestEd25519KeyPair.rfc8037() {
    const x = '11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo';
    const d = 'nWGxne_9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A';
    final publicJwk = Ed25519PublicJwk.fromPublicKeyBytes(
      base64Url.decode(base64Url.normalize(x)),
    );
    final privateKey = JsonWebKey.fromJson(<String, dynamic>{
      'kty': 'OKP',
      'crv': 'Ed25519',
      'd': d,
      'x': x,
      'alg': 'EdDSA',
      'use': 'sig',
      'kid': publicJwk.kid,
    })!;
    return TestEd25519KeyPair._(
      privateKey: privateKey,
      publicJwk: publicJwk,
      kid: publicJwk.kid,
    );
  }

  /// Generates a fresh random Ed25519 test keypair.
  factory TestEd25519KeyPair.generate() {
    final generated = JsonWebKey.generate('EdDSA');
    final x = generated['x'] as String;
    final d = generated['d'] as String;
    final publicJwk = Ed25519PublicJwk.fromPublicKeyBytes(
      base64Url.decode(base64Url.normalize(x)),
    );
    final privateKey = JsonWebKey.fromJson(<String, dynamic>{
      'kty': 'OKP',
      'crv': 'Ed25519',
      'd': d,
      'x': x,
      'alg': 'EdDSA',
      'use': 'sig',
      'kid': publicJwk.kid,
    })!;
    return TestEd25519KeyPair._(
      privateKey: privateKey,
      publicJwk: publicJwk,
      kid: publicJwk.kid,
    );
  }

  /// Full JWK (including private key `d`) for signing test JWTs.
  final JsonWebKey privateKey;

  /// Public [Ed25519PublicJwk] matching [privateKey].
  final Ed25519PublicJwk publicJwk;

  /// RFC 7638 thumbprint Key ID.
  final String kid;

  /// Produces a raw 64-byte Ed25519 signature over [data].
  Uint8List signBytes(Uint8List data) =>
      Uint8List.fromList(privateKey.sign(data, algorithm: 'EdDSA'));

  /// Signs [claims] as a compact EdDSA JWT with header `alg`, `typ`, `kid`.
  String signJwt(
    Map<String, Object?> claims, {
    String alg = 'EdDSA',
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

String _b64Url(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

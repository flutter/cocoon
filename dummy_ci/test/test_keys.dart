// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:dummy_ci/src/model/ed25519_jwk.dart';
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

/// RSA (`RS256`) test keypair backed by `jose_plus` for simulating Google OIDC
/// ID token signing and verification.
final class TestRsaKeyPair {
  TestRsaKeyPair._({
    required this.privateKey,
    required this.publicJwkJson,
    required this.kid,
  });

  /// Generates a test RSA keypair for RS256 signing.
  factory TestRsaKeyPair.generate({String kid = 'google-rsa-kid-1'}) {
    final generated = JsonWebKey.generate('RS256');
    final raw = generated.toJson();
    final privateJson = <String, dynamic>{
      ...raw,
      'kid': kid,
      'alg': 'RS256',
      'use': 'sig',
    };
    final publicJson = <String, Object>{
      'kty': 'RSA',
      'n': raw['n'] as String,
      'e': raw['e'] as String,
      'kid': kid,
      'alg': 'RS256',
      'use': 'sig',
    };
    return TestRsaKeyPair._(
      privateKey: JsonWebKey.fromJson(privateJson)!,
      publicJwkJson: publicJson,
      kid: kid,
    );
  }

  /// Private RSA JWK for signing test OIDC JWTs.
  final JsonWebKey privateKey;

  /// Public RSA JWK JSON map for mocked Google OIDC certs responses.
  final Map<String, Object> publicJwkJson;

  /// Key ID published in Google OIDC certs.
  final String kid;

  /// Signs [claims] as a compact `RS256` OIDC JWT.
  String signJwt(
    Map<String, Object?> claims, {
    String alg = 'RS256',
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
    final signingInput = ascii.encode('$encodedHeader.$encodedPayload');
    final signature = privateKey.sign(signingInput, algorithm: 'RS256');
    return '$encodedHeader.$encodedPayload.${_b64Url(signature)}';
  }
}

String _b64Url(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

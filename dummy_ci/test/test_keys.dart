// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:jose_plus/jose.dart';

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

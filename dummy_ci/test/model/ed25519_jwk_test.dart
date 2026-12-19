// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:dummy_ci/src/model/ed25519_jwk.dart';
import 'package:jose_plus/jose.dart';
import 'package:test/test.dart';

void main() {
  // Official IETF RFC 8037 Appendix A.1 / A.3 & RFC 8410 Section 4 test vectors.
  const rfcExpectedX = '11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo';
  const rfcExpectedKid = 'kPrK_qmxVWaYVA9wwBF6Iuo3vVzz7TxHCTwXBygrS4k';
  const rfcExpectedPublicPem =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
      '-----END PUBLIC KEY-----\n';
  const rfcPrivatePem =
      '-----BEGIN PRIVATE KEY-----\n'
      'MC4CAQAwBQYDK2VwBCIEIJ1hsZ3v/VpguoRK9JLsLMREScVpezJpGXA7rAMcrn9g\n'
      '-----END PRIVATE KEY-----\n';

  // Official RFC 8410 Section 4 Ed25519 SPKI PEM test vector.
  const rfc8410PublicPem =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEAGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE=\n'
      '-----END PUBLIC KEY-----\n';

  // Official RFC 8037 Appendix A.4 EdDSA JWS signed with the Appendix A.1 key.
  const rfc8037SignedJws =
      'eyJhbGciOiJFZERTQSJ9.'
      'RXhhbXBsZSBvZiBFZDI1NTE5IHNpZ25pbmc.'
      'hgyY0il_MGCjP0JzlnLWG1PPOt7-09PGcvMg3AIbQR6dWbhijcNR4ki4iylGjg5BhVsPt9g'
      '7sVvpAr_MuM0KAg';

  Uint8List decodeBase64UrlUnpadded(String input) {
    return base64Url.decode(base64Url.normalize(input));
  }

  Matcher throwsFormatExceptionContaining(String substring) {
    return throwsA(
      isA<FormatException>().having(
        (FormatException e) => e.message,
        'message',
        contains(substring),
      ),
    );
  }

  group('Ed25519PublicJwk', () {
    test('matches RFC 8037 and RFC 8410 public key test vectors', () {
      final parsed = Ed25519PublicJwk.fromPublicKeyPem(
        rfcExpectedPublicPem,
        expectedKid: rfcExpectedKid,
      );

      expect(parsed.x, rfcExpectedX);
      expect(parsed.kid, rfcExpectedKid);
      expect(parsed.toPublicKeyPem(), rfcExpectedPublicPem);
      expect(
        parsed.toString(),
        'Ed25519PublicJwk(kid: $rfcExpectedKid, x: $rfcExpectedX)',
      );
      expect(parsed.toJson(), <String, Object>{
        'kty': 'OKP',
        'crv': 'Ed25519',
        'use': 'sig',
        'alg': 'EdDSA',
        'kid': rfcExpectedKid,
        'x': rfcExpectedX,
      });

      final mutableBytes = Uint8List.fromList(
        decodeBase64UrlUnpadded(rfcExpectedX),
      );
      final fromBytes = Ed25519PublicJwk.fromPublicKeyBytes(mutableBytes);
      // Mutating the input list after construction must not affect the JWK.
      mutableBytes[0] ^= 0xff;
      expect(fromBytes, parsed);
      expect(fromBytes.hashCode, parsed.hashCode);
      expect(fromBytes.toPublicKeyPem(), rfcExpectedPublicPem);

      final rfc8410Parsed = Ed25519PublicJwk.fromPublicKeyPem(rfc8410PublicPem);
      expect(parsed, isNot(rfc8410Parsed));
      expect(rfc8410Parsed.toPublicKeyPem(), rfc8410PublicPem);
      expect(rfc8410Parsed.kid, hasLength(43));
      expect(isValidJwksKeyId(rfc8410Parsed.kid), isTrue);
    });

    test(
      'verifies RFC 8037 Appendix A.4 EdDSA JWS using jose_plus and public JWK',
      () async {
        final publicJwk = Ed25519PublicJwk.fromPublicKeyPem(
          rfcExpectedPublicPem,
        );
        final keyStore = JsonWebKeyStore()..addKey(publicJwk.toJoseKey());

        final jws = JsonWebSignature.fromCompactSerialization(rfc8037SignedJws);
        final payload = await jws.getPayload(
          keyStore,
          allowedAlgorithms: const <String>['EdDSA'],
        );
        expect(payload.stringContent, 'Example of Ed25519 signing');

        final wrongKey = Ed25519PublicJwk.fromPublicKeyPem(rfc8410PublicPem);
        final wrongKeyStore = JsonWebKeyStore()..addKey(wrongKey.toJoseKey());
        await expectLater(
          jws.getPayload(
            wrongKeyStore,
            allowedAlgorithms: const <String>['EdDSA'],
          ),
          throwsA(isA<JoseException>()),
        );
      },
    );

    test('rejects expectedKid mismatch', () {
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(
          rfcExpectedPublicPem,
          expectedKid: 'wrong-kid',
        ),
        throwsFormatExceptionContaining('thumbprint'),
      );
    });

    test('rejects wrong PEM types and malformed inputs', () {
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(rfcPrivatePem),
        throwsFormatExceptionContaining('BEGIN PUBLIC KEY'),
      );
      expect(
        () => Ed25519PublicJwk.fromPublicKeyBytes(Uint8List(31)),
        throwsFormatExceptionContaining('32 bytes'),
      );
      expect(
        () => Ed25519PublicJwk.fromPublicKeyBytes(List<int>.filled(32, 256)),
        throwsFormatExceptionContaining('0..255'),
      );
      expect(
        () => Ed25519PublicJwk.fromPublicKeyBytes(List<int>.filled(32, -1)),
        throwsFormatExceptionContaining('0..255'),
      );
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(
          '-----BEGIN PUBLIC KEY-----\n-----END PUBLIC KEY-----',
        ),
        throwsFormatExceptionContaining('Invalid SPKI DER'),
      );
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(
          '-----BEGIN PUBLIC KEY-----\n!!!not-base64!!!\n'
          '-----END PUBLIC KEY-----',
        ),
        throwsFormatExceptionContaining('BEGIN PUBLIC KEY'),
      );

      // SPKI with disallowed NULL parameter in AlgorithmIdentifier
      // (RFC 8410 §3).
      final pubBytes = decodeBase64UrlUnpadded(rfcExpectedX);
      final badAlgSpki = Uint8List.fromList(<int>[
        0x30, 0x2c,
        0x30, 0x07, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x05, 0x00, // extra NULL
        0x03, 0x21, 0x00,
        ...pubBytes,
      ]);
      final badPem =
          '-----BEGIN PUBLIC KEY-----\n'
          '${base64Encode(badAlgSpki)}\n'
          '-----END PUBLIC KEY-----\n';
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(badPem),
        throwsFormatExceptionContaining('Invalid SPKI DER'),
      );

      // Wrong OID (e.g. X25519 1.3.101.110 instead of Ed25519 1.3.101.112).
      final wrongOidSpki = Uint8List.fromList(<int>[
        0x30,
        0x2a,
        0x30,
        0x05,
        0x06,
        0x03,
        0x2b,
        0x65,
        0x6e,
        0x03,
        0x21,
        0x00,
        ...pubBytes,
      ]);
      final wrongOidPem =
          '-----BEGIN PUBLIC KEY-----\n'
          '${base64Encode(wrongOidSpki)}\n'
          '-----END PUBLIC KEY-----\n';
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(wrongOidPem),
        throwsFormatExceptionContaining('Invalid SPKI DER'),
      );

      // Trailing bytes after valid 44-byte SPKI DER should be rejected.
      final trailingBytesSpki = Uint8List.fromList(<int>[
        0x30,
        0x2a,
        0x30,
        0x05,
        0x06,
        0x03,
        0x2b,
        0x65,
        0x70,
        0x03,
        0x21,
        0x00,
        ...pubBytes,
        0x00,
      ]);
      final trailingBytesPem =
          '-----BEGIN PUBLIC KEY-----\n'
          '${base64Encode(trailingBytesSpki)}\n'
          '-----END PUBLIC KEY-----\n';
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(trailingBytesPem),
        throwsFormatExceptionContaining('Invalid SPKI DER'),
      );

      // Multiple PEM blocks (same label or mixed labels) should be rejected.
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(
          '$rfcExpectedPublicPem$rfc8410PublicPem',
        ),
        throwsFormatExceptionContaining('single PEM block'),
      );
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(
          '$rfcPrivatePem$rfcExpectedPublicPem',
        ),
        throwsFormatExceptionContaining('single PEM block'),
      );
      expect(
        () => Ed25519PublicJwk.fromPublicKeyPem(
          '-----BEGIN PUBLIC KEY-----\n!!!corrupt!!!\n'
          '-----END PUBLIC KEY-----\n$rfcExpectedPublicPem',
        ),
        throwsFormatExceptionContaining('single PEM block'),
      );
    });

    test('ignores leading and trailing PEM metadata and comments', () {
      const pemWithMetadata =
          'Bag Attributes\r\n'
          '    friendlyName: pluggable-ci\r\n'
          '# Generated by Cloud KMS\r\n'
          '-----BEGIN PUBLIC KEY-----\r\n'
          'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\r\n'
          '-----END PUBLIC KEY-----\r\n'
          'Trailing note\r\n';

      final parsed = Ed25519PublicJwk.fromPublicKeyPem(
        pemWithMetadata,
        expectedKid: rfcExpectedKid,
      );
      expect(parsed.x, rfcExpectedX);
      expect(parsed.kid, rfcExpectedKid);
    });

    test('validates key ID format', () {
      expect(isValidJwksKeyId(rfcExpectedKid), isTrue);
      expect(isValidJwksKeyId('abc_123-XYZ'), isTrue);
      expect(isValidJwksKeyId('a' * 128), isTrue);
      expect(isValidJwksKeyId('a' * 129), isFalse);
      expect(isValidJwksKeyId(''), isFalse);
      expect(isValidJwksKeyId('../secret'), isFalse);
      expect(isValidJwksKeyId('abc=def'), isFalse);
      expect(isValidJwksKeyId('abc+def'), isFalse);
      expect(isValidJwksKeyId('abc def'), isFalse);
    });
  });
}

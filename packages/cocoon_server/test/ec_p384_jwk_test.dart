// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:jose_plus/jose.dart';
import 'package:test/test.dart';

void main() {
  // OpenSSL-verified NIST P-384 (secp384r1) test vectors matching
  // kTestEcP384PublicKeyPem and kTestEcP384PublicKeyPem2.
  const expectedX1 =
      'p7vsnehNSz6tU70PhN8KeB54IE-TCtIPyPLAns1KSPX0ndLghrG_1eWFm3w6IK0b';
  const expectedY1 =
      'k75uRdkkOiPbe5NwRSBfcfmWSv2W1okROedpcnFj_KlSFw3AEhOSOpAKCT1z6DNr';
  const expectedKid1 = 'G1KS0B3l4iaWodqksYWtNuLXtMyHEmvOddGjsX9IR9s';

  // OpenSSL `openssl dgst -sha384 -sign` ASN.1 DER signature over
  // `eyJhbGciOiJFUzM4NCJ9.RXhhbXBsZSBvZiBFUzM4NCBzaWduaW5n` using Key 1.
  const openSslDerSigB64 =
      'MGQCMBpf1/U3x8Pq7eVgcTEWwIv82fNwZsL64E3RCSUlAfKrvoq2wL1XU8hMPOrI'
      '5DiTVwIwVnbtjyUbp93Zmnfd/bIa39VayaXMyKtsywyMW9m/mLi//+Io6FCNhptK'
      'JAYtJTpT';
  const openSslRawSigB64Url =
      'Gl_X9TfHw-rt5WBxMRbAi_zZ83BmwvrgTdEJJSUB8qu-irbAvVdTyEw86sjkOJNX'
      'VnbtjyUbp93Zmnfd_bIa39VayaXMyKtsywyMW9m_mLi__-Io6FCNhptKJAYtJTpT';
  const openSslSignedJws =
      'eyJhbGciOiJFUzM4NCJ9.'
      'RXhhbXBsZSBvZiBFUzM4NCBzaWduaW5n.'
      '$openSslRawSigB64Url';

  // RFC 610.0002 Addendum 2 (PR #58) example Cocoon P-384 public key.
  const rfc6100002ExampleX =
      '7Ya3hIni5zWsD6lpnzwmmbEvDbyBwhsrEucH-71RpuHyqDKmBKVLnY9GCcuc6pLZ';
  const rfc6100002ExampleY =
      'cVHdvIcxqdo9xOa8JYNaNxCLm26DO-uhJKR9HGaGl4BsuQnIMxoYDGkEf1eZPMc1';
  const rfc6100002ExampleKid = '7esAhLI4hRhp_TksKpMHdsPHPSNrACqyrv3ZmRwTTNk';

  const privatePem =
      '-----BEGIN PRIVATE KEY-----\n'
      'MC4CAQAwBQYDK2VwBCIEIJ1hsZ3v/VpguoRK9JLsLMREScVpezJpGXA7rAMcrn9g\n'
      '-----END PRIVATE KEY-----\n';

  Matcher throwsFormatExceptionContaining(String substring) {
    return throwsA(
      isA<FormatException>().having(
        (FormatException e) => e.message,
        'message',
        contains(substring),
      ),
    );
  }

  group('EcP384PublicJwk', () {
    test('parses OpenSSL P-384 SPKI PEM and matches expected JWK fields', () {
      final parsed = EcP384PublicJwk.fromPublicKeyPem(
        kTestEcP384PublicKeyPem,
        expectedKid: expectedKid1,
      );

      expect(parsed.x, expectedX1);
      expect(parsed.y, expectedY1);
      expect(parsed.kid, expectedKid1);
      expect(parsed.x, hasLength(kEcP384Base64UrlCoordinateLength));
      expect(parsed.y, hasLength(kEcP384Base64UrlCoordinateLength));
      expect(parsed.kid, hasLength(43));
      expect(parsed.toPublicKeyPem(), kTestEcP384PublicKeyPem);
      expect(parsed.xBytes, base64Url.decode(expectedX1));
      expect(parsed.yBytes, base64Url.decode(expectedY1));
      expect(
        parsed.toString(),
        'EcP384PublicJwk(kid: $expectedKid1, x: $expectedX1, y: $expectedY1)',
      );
      expect(parsed.toJson(), <String, Object>{
        'kty': 'EC',
        'crv': 'P-384',
        'use': 'sig',
        'alg': 'ES384',
        'kid': expectedKid1,
        'x': expectedX1,
        'y': expectedY1,
      });

      final mutableX = Uint8List.fromList(base64Url.decode(expectedX1));
      final mutableY = Uint8List.fromList(base64Url.decode(expectedY1));
      final fromCoords = EcP384PublicJwk.fromCoordinates(
        xBytes: mutableX,
        yBytes: mutableY,
      );
      // Mutating caller buffers after construction must not affect the JWK.
      mutableX[0] ^= 0xff;
      mutableY[0] ^= 0xff;
      expect(fromCoords, parsed);
      expect(fromCoords.hashCode, parsed.hashCode);
      expect(fromCoords.toPublicKeyPem(), kTestEcP384PublicKeyPem);

      // Uncompressed SEC 1 point constructor matches.
      final fromPoint = EcP384PublicJwk.fromUncompressedPoint(<int>[
        0x04,
        ...parsed.xBytes,
        ...parsed.yBytes,
      ]);
      expect(fromPoint, parsed);

      final parsed2 = EcP384PublicJwk.fromPublicKeyPem(
        kTestEcP384PublicKeyPem2,
      );
      expect(parsed2, isNot(parsed));
      expect(parsed2.toPublicKeyPem(), kTestEcP384PublicKeyPem2);
      expect(isValidJwksKeyId(parsed2.kid), isTrue);

      // Verify RFC 610.0002 PR #58 example coordinates are valid on P-384.
      final rfcExample = EcP384PublicJwk.fromCoordinates(
        xBytes: base64Url.decode(rfc6100002ExampleX),
        yBytes: base64Url.decode(rfc6100002ExampleY),
      );
      expect(rfcExample.kid, rfc6100002ExampleKid);
      expect(
        () => EcP384PublicJwk.validateJwkCoordinates(
          x: rfc6100002ExampleX,
          y: rfc6100002ExampleY,
        ),
        returnsNormally,
      );
    });

    test(
      'verifies OpenSSL ES384 JWS using jose_plus and rejects wrong key',
      () async {
        final publicJwk = EcP384PublicJwk.fromPublicKeyPem(
          kTestEcP384PublicKeyPem,
        );
        final keyStore = JsonWebKeyStore()..addKey(publicJwk.toJoseKey());

        final jws = JsonWebSignature.fromCompactSerialization(openSslSignedJws);
        final payload = await jws.getPayload(
          keyStore,
          allowedAlgorithms: const <String>['ES384'],
        );
        expect(payload.stringContent, 'Example of ES384 signing');

        final wrongKey = EcP384PublicJwk.fromPublicKeyPem(
          kTestEcP384PublicKeyPem2,
        );
        final wrongKeyStore = JsonWebKeyStore()..addKey(wrongKey.toJoseKey());
        await expectLater(
          jws.getPayload(
            wrongKeyStore,
            allowedAlgorithms: const <String>['ES384'],
          ),
          throwsA(isA<JoseException>()),
        );
      },
    );

    test('rejects expectedKid mismatch', () {
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(
          kTestEcP384PublicKeyPem,
          expectedKid: 'wrong-kid',
        ),
        throwsFormatExceptionContaining('thumbprint'),
      );
    });

    test('rejects off-curve points, bad coordinates, and malformed PEMs', () {
      final validJwk = EcP384PublicJwk.fromPublicKeyPem(
        kTestEcP384PublicKeyPem,
      );

      // Wrong PEM type.
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(privatePem),
        throwsFormatExceptionContaining('BEGIN PUBLIC KEY'),
      );
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(
          '-----BEGIN PUBLIC KEY-----\n-----END PUBLIC KEY-----',
        ),
        throwsFormatExceptionContaining('Invalid SPKI DER'),
      );
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(
          '-----BEGIN PUBLIC KEY-----\n!!!not-base64!!!\n'
          '-----END PUBLIC KEY-----',
        ),
        throwsFormatExceptionContaining('BEGIN PUBLIC KEY'),
      );

      // Ed25519 SPKI PEM must be rejected.
      const ed25519Pem =
          '-----BEGIN PUBLIC KEY-----\n'
          'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
          '-----END PUBLIC KEY-----\n';
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(ed25519Pem),
        throwsFormatExceptionContaining('Invalid SPKI DER'),
      );

      // Wrong curve OID (P-256 instead of P-384) must be rejected.
      final wrongCurveDer = Uint8List.fromList(<int>[
        0x30, 0x76,
        0x30, 0x10,
        0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
        0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x23, // wrong OID
        0x03, 0x62, 0x00,
        0x04,
        ...validJwk.xBytes,
        ...validJwk.yBytes,
      ]);
      final wrongCurvePem =
          '-----BEGIN PUBLIC KEY-----\n'
          '${base64Encode(wrongCurveDer)}\n'
          '-----END PUBLIC KEY-----\n';
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(wrongCurvePem),
        throwsFormatExceptionContaining('Invalid SPKI DER'),
      );

      // Trailing bytes after valid 120-byte SPKI DER must be rejected.
      final trailingDer = Uint8List.fromList(<int>[
        0x30,
        0x76,
        0x30,
        0x10,
        0x06,
        0x07,
        0x2a,
        0x86,
        0x48,
        0xce,
        0x3d,
        0x02,
        0x01,
        0x06,
        0x05,
        0x2b,
        0x81,
        0x04,
        0x00,
        0x22,
        0x03,
        0x62,
        0x00,
        0x04,
        ...validJwk.xBytes,
        ...validJwk.yBytes,
        0x00,
      ]);
      final trailingPem =
          '-----BEGIN PUBLIC KEY-----\n'
          '${base64Encode(trailingDer)}\n'
          '-----END PUBLIC KEY-----\n';
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(trailingPem),
        throwsFormatExceptionContaining('Invalid SPKI DER'),
      );

      // Multiple PEM blocks (same or mixed labels) must be rejected.
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(
          '$kTestEcP384PublicKeyPem$kTestEcP384PublicKeyPem2',
        ),
        throwsFormatExceptionContaining('single PEM block'),
      );
      expect(
        () => EcP384PublicJwk.fromPublicKeyPem(
          '$privatePem$kTestEcP384PublicKeyPem',
        ),
        throwsFormatExceptionContaining('single PEM block'),
      );

      // Coordinate length and byte-range checks.
      expect(
        () => EcP384PublicJwk.fromCoordinates(
          xBytes: Uint8List(47),
          yBytes: validJwk.yBytes,
        ),
        throwsFormatExceptionContaining('48 bytes'),
      );
      expect(
        () => EcP384PublicJwk.fromCoordinates(
          xBytes: List<int>.filled(48, 256),
          yBytes: validJwk.yBytes,
        ),
        throwsFormatExceptionContaining('0..255'),
      );
      expect(
        () => EcP384PublicJwk.fromCoordinates(
          xBytes: validJwk.xBytes,
          yBytes: List<int>.filled(48, -1),
        ),
        throwsFormatExceptionContaining('0..255'),
      );

      // Uncompressed point prefix and length checks.
      expect(
        () => EcP384PublicJwk.fromUncompressedPoint(Uint8List(96)),
        throwsFormatExceptionContaining('97 bytes'),
      );
      expect(
        () => EcP384PublicJwk.fromUncompressedPoint(<int>[
          0x02,
          ...validJwk.xBytes,
          ...validJwk.yBytes,
        ]),
        throwsFormatExceptionContaining('0x04'),
      );

      // Point (0, 0) and tampered off-curve point must be rejected.
      expect(
        () => EcP384PublicJwk.fromCoordinates(
          xBytes: Uint8List(48),
          yBytes: Uint8List(48),
        ),
        throwsFormatExceptionContaining('does not lie on the NIST P-384 curve'),
      );
      final tamperedY = Uint8List.fromList(validJwk.yBytes);
      tamperedY[47] ^= 0x01;
      expect(
        () => EcP384PublicJwk.fromCoordinates(
          xBytes: validJwk.xBytes,
          yBytes: tamperedY,
        ),
        throwsFormatExceptionContaining('does not lie on the NIST P-384 curve'),
      );

      // Coordinates >= P-384 prime modulus must be rejected.
      expect(
        () => EcP384PublicJwk.fromCoordinates(
          xBytes: Uint8List.fromList(List<int>.filled(48, 0xff)),
          yBytes: validJwk.yBytes,
        ),
        throwsFormatExceptionContaining('outside the NIST P-384 field prime'),
      );

      // validateJwkCoordinates rejects short, padded, or off-curve strings.
      expect(
        () => EcP384PublicJwk.validateJwkCoordinates(
          x: expectedX1.substring(0, 63),
          y: expectedY1,
        ),
        throwsFormatExceptionContaining('64-character'),
      );
      expect(
        () => EcP384PublicJwk.validateJwkCoordinates(
          x: expectedX1,
          y: '${expectedY1.substring(0, 63)}=',
        ),
        throwsFormatExceptionContaining('64-character'),
      );
      expect(
        () => EcP384PublicJwk.validateJwkCoordinates(
          x: expectedX1,
          y: base64UrlEncode(tamperedY).replaceAll('=', ''),
        ),
        throwsFormatExceptionContaining('does not lie on the NIST P-384 curve'),
      );
    });

    test('ignores leading and trailing PEM metadata and comments', () {
      final pemWithMetadata =
          'Bag Attributes\r\n'
          '    friendlyName: pluggable-ci\r\n'
          '# Generated by Cloud KMS\r\n'
          '${kTestEcP384PublicKeyPem.replaceAll('\n', '\r\n')}'
          'Trailing note\r\n';

      final parsed = EcP384PublicJwk.fromPublicKeyPem(
        pemWithMetadata,
        expectedKid: expectedKid1,
      );
      expect(parsed.x, expectedX1);
      expect(parsed.y, expectedY1);
      expect(parsed.kid, expectedKid1);
    });

    test('validates key ID format', () {
      expect(isValidJwksKeyId(expectedKid1), isTrue);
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

  group('ECDSA P-384 ASN.1 DER <-> IEEE P1363 conversion', () {
    test('converts real OpenSSL DER signature to exact 96-byte raw R||S', () {
      final derBytes = base64Decode(openSslDerSigB64);
      final rawBytes = ecdsaP384DerSignatureToRaw(derBytes);
      expect(rawBytes, hasLength(kEcP384SignatureLength));
      expect(
        base64UrlEncode(rawBytes).replaceAll('=', ''),
        openSslRawSigB64Url,
      );

      // Round-trip raw -> DER -> raw matches byte-for-byte.
      final reEncodedDer = ecdsaP384RawSignatureToDer(rawBytes);
      expect(reEncodedDer, derBytes);
      expect(ecdsaP384DerSignatureToRaw(reEncodedDer), rawBytes);
    });

    test(
      'handles high-bit (49-byte DER) and short (leading-zero) R/S scalars',
      () {
        // R with MSB set (requires 0x00 sign pad in DER -> 49 bytes).
        final rHighBit = Uint8List(48)
          ..[0] = 0x80
          ..[47] = 0x01;
        // S with leading zeros (short 2-byte DER integer -> left-padded to 48).
        final sShort = Uint8List(48)
          ..[46] = 0x12
          ..[47] = 0x34;

        final raw = Uint8List(96)
          ..setRange(0, 48, rHighBit)
          ..setRange(48, 96, sShort);
        final der = ecdsaP384RawSignatureToDer(raw);

        // SEQUENCE(55): INTEGER(49: 0x00, 0x80, ... 0x01), INTEGER(2: 0x12, 0x34).
        expect(der[0], 0x30);
        expect(der[1], 2 + 49 + 2 + 2);
        expect(der[2], 0x02);
        expect(der[3], 49);
        expect(der[4], 0x00);
        expect(der[5], 0x80);
        expect(der[2 + 2 + 49], 0x02);
        expect(der[2 + 2 + 49 + 1], 2);

        expect(ecdsaP384DerSignatureToRaw(der), raw);
      },
    );

    test(
      'rejects malformed, non-canonical, or out-of-range DER signatures',
      () {
        final validDer = base64Decode(openSslDerSigB64);

        // Too short / wrong tag / wrong length / trailing byte.
        expect(
          () => ecdsaP384DerSignatureToRaw(Uint8List(4)),
          throwsFormatException,
        );
        expect(
          () => ecdsaP384DerSignatureToRaw(List<int>.filled(10, 256)),
          throwsFormatException,
        );
        expect(
          () => ecdsaP384DerSignatureToRaw(<int>[0x31, ...validDer.sublist(1)]),
          throwsFormatException,
        );
        expect(
          () => ecdsaP384DerSignatureToRaw(<int>[...validDer, 0x00]),
          throwsFormatException,
        );
        // Long-form SEQUENCE length (non-minimal DER for <= 102 bytes).
        expect(
          () => ecdsaP384DerSignatureToRaw(<int>[
            0x30,
            0x81,
            validDer[1],
            ...validDer.sublist(2),
          ]),
          throwsFormatException,
        );
        // Zero scalar (r == 0).
        expect(
          () => ecdsaP384DerSignatureToRaw(const <int>[
            0x30,
            0x06,
            0x02,
            0x01,
            0x00,
            0x02,
            0x01,
            0x01,
          ]),
          throwsFormatException,
        );
        // Negative scalar (MSB set without leading 0x00).
        expect(
          () => ecdsaP384DerSignatureToRaw(const <int>[
            0x30,
            0x06,
            0x02,
            0x01,
            0x80,
            0x02,
            0x01,
            0x01,
          ]),
          throwsFormatException,
        );
        // Non-minimal leading zero (0x00 followed by MSB == 0).
        expect(
          () => ecdsaP384DerSignatureToRaw(const <int>[
            0x30,
            0x07,
            0x02,
            0x02,
            0x00,
            0x01,
            0x02,
            0x01,
            0x01,
          ]),
          throwsFormatException,
        );
        // Scalar >= curve order n (all 0xff for 48 bytes with 0x00 sign pad).
        expect(
          () => ecdsaP384DerSignatureToRaw(<int>[
            0x30,
            2 + 49 + 3,
            0x02,
            49,
            0x00,
            ...List<int>.filled(48, 0xff),
            0x02,
            0x01,
            0x01,
          ]),
          throwsFormatException,
        );
        // 49-byte non-zero scalar (exceeds 48 bytes).
        expect(
          () => ecdsaP384DerSignatureToRaw(<int>[
            0x30,
            2 + 49 + 3,
            0x02,
            49,
            0x01,
            ...List<int>.filled(48, 0x00),
            0x02,
            0x01,
            0x01,
          ]),
          throwsFormatException,
        );
        // Raw -> DER rejects wrong length, zero scalars, and >= order n.
        expect(
          () => ecdsaP384RawSignatureToDer(Uint8List(95)),
          throwsFormatException,
        );
        expect(
          () => ecdsaP384RawSignatureToDer(Uint8List(96)),
          throwsFormatException,
        );
        expect(
          () => ecdsaP384RawSignatureToDer(List<int>.filled(96, 0xff)),
          throwsFormatException,
        );
      },
    );
  });
}

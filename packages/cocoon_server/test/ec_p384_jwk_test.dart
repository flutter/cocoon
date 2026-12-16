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
  // kTestEcP384PublicKeyPem.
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

  const ed25519Pem =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
      '-----END PUBLIC KEY-----\n';

  const p256Pem =
      '-----BEGIN PUBLIC KEY-----\n'
      'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEfX+uC7s9y0p0v5lH9dZ8W8tG2W9S\n'
      '5l4zR3+h9X0n0e8b8a8c8d8e8f8a8b8c8d8e8f8a8b8c8d8e8f8a8b8c8Q==\n'
      '-----END PUBLIC KEY-----\n';

  group('isValidJwksKeyId', () {
    test('accepts valid base64url kids and rejects invalid values', () {
      expect(isValidJwksKeyId(expectedKid1), isTrue);
      expect(isValidJwksKeyId('a' * 128), isTrue);
      expect(isValidJwksKeyId(''), isFalse);
      expect(isValidJwksKeyId('a' * 129), isFalse);
      expect(isValidJwksKeyId('kid=padded'), isFalse);
      expect(isValidJwksKeyId('kid/slash'), isFalse);
      expect(isValidJwksKeyId('kid\nline'), isFalse);
    });
  });

  group('EcP384PublicJwk', () {
    test('parses OpenSSL P-384 SPKI PEM and round-trips PEM and JWK', () {
      final parsed = EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem);

      expect(parsed.x, expectedX1);
      expect(parsed.y, expectedY1);
      expect(parsed.kid, expectedKid1);
      expect(parsed.x, hasLength(kEcP384Base64UrlCoordinateLength));
      expect(parsed.y, hasLength(kEcP384Base64UrlCoordinateLength));
      expect(parsed.kid, hasLength(43));
      expect(parsed.toPublicKeyPem(), kTestEcP384PublicKeyPem);
      expect(parsed.toString(), 'EcP384PublicJwk(kid: $expectedKid1)');
      expect(parsed.toJson(), <String, Object>{
        'kty': 'EC',
        'crv': 'P-384',
        'use': 'sig',
        'alg': 'ES384',
        'kid': expectedKid1,
        'x': expectedX1,
        'y': expectedY1,
      });

      // Defensive copies on construction and getters.
      final mutableX = Uint8List.fromList(base64Url.decode(expectedX1));
      final mutableY = Uint8List.fromList(base64Url.decode(expectedY1));
      final fromCoords = EcP384PublicJwk.fromCoordinates(
        xBytes: mutableX,
        yBytes: mutableY,
      );
      mutableX[0] ^= 0xff;
      mutableY[0] ^= 0xff;
      expect(fromCoords, parsed);
      expect(fromCoords.hashCode, parsed.hashCode);
      final leakedX = fromCoords.xBytes;
      leakedX[0] ^= 0xff;
      expect(fromCoords.xBytes, parsed.xBytes);

      final uncompressed = Uint8List.fromList(<int>[
        0x04,
        ...parsed.xBytes,
        ...parsed.yBytes,
      ]);
      expect(EcP384PublicJwk.fromUncompressedPoint(uncompressed), parsed);

      // RFC 610.0002 Addendum 2 example thumbprint matches spec.
      expect(
        EcP384PublicJwk.computeThumbprint(
          x: rfc6100002ExampleX,
          y: rfc6100002ExampleY,
        ),
        rfc6100002ExampleKid,
      );
    });

    test(
      'verifies OpenSSL ES384 JWS via jose_plus and rejects wrong key',
      () async {
        final key1 = EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem);
        final key2 = EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem2);

        final store1 = JsonWebKeyStore()..addKey(key1.toJoseKey());
        final jws = JsonWebSignature.fromCompactSerialization(openSslSignedJws);
        final payload = await jws.getPayload(
          store1,
          allowedAlgorithms: const <String>['ES384'],
        );
        expect(payload.stringContent, 'Example of ES384 signing');

        final store2 = JsonWebKeyStore()..addKey(key2.toJoseKey());
        await expectLater(
          jws.getPayload(store2, allowedAlgorithms: const <String>['ES384']),
          throwsA(isA<JoseException>()),
        );
      },
    );

    test('rejects invalid PEMs, non-P-384 curves, and non-canonical SPKI', () {
      // Non-zero BIT STRING unused bits byte must be rejected.
      final validDer = base64.decode(
        LineSplitter.split(
          kTestEcP384PublicKeyPem,
        ).where((String line) => !line.startsWith('-----')).join(),
      );
      final badUnusedBits = Uint8List.fromList(validDer)..[22] = 0x01;
      final badPem =
          '-----BEGIN PUBLIC KEY-----\n'
          '${base64.encode(badUnusedBits)}\n'
          '-----END PUBLIC KEY-----\n';

      final trailingBytePem =
          '-----BEGIN PUBLIC KEY-----\n'
          '${base64.encode(Uint8List.fromList(<int>[...validDer, 0x00]))}\n'
          '-----END PUBLIC KEY-----\n';
      const corruptPublicPem =
          '-----BEGIN PUBLIC KEY-----\n'
          '!!!not-base64!!!\n'
          '-----END PUBLIC KEY-----\n';

      for (final invalidPem in <String>[
        'not-a-pem',
        '-----BEGIN PUBLIC KEY-----\n-----END PUBLIC KEY-----',
        corruptPublicPem,
        privatePem,
        ed25519Pem,
        p256Pem,
        '$kTestEcP384PublicKeyPem\n$kTestEcP384PublicKeyPem2',
        '$privatePem\n$kTestEcP384PublicKeyPem',
        '$corruptPublicPem\n$kTestEcP384PublicKeyPem',
        trailingBytePem,
        'Bag Attributes\n$kTestEcP384PublicKeyPem',
        '$kTestEcP384PublicKeyPem\n# Trailing comment\n',
        badPem,
      ]) {
        expect(
          () => EcP384PublicJwk.fromPublicKeyPem(invalidPem),
          throwsFormatException,
        );
      }

      // Accepts a bare PUBLIC KEY block with CRLF line endings.
      final crlfPem = kTestEcP384PublicKeyPem.trim().replaceAll('\n', '\r\n');
      expect(
        EcP384PublicJwk.fromPublicKeyPem('$crlfPem\r\n'),
        EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem),
      );
    });

    test(
      'rejects invalid coordinates, off-curve points, and compressed points',
      () {
        final valid = EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem);

        // Wrong length & byte out of range.
        expect(
          () => EcP384PublicJwk.fromCoordinates(
            xBytes: Uint8List(47),
            yBytes: valid.yBytes,
          ),
          throwsFormatException,
        );
        expect(
          () => EcP384PublicJwk.fromCoordinates(
            xBytes: List<int>.filled(48, 256),
            yBytes: valid.yBytes,
          ),
          throwsFormatException,
        );

        // Off-curve point (flipping one bit of y).
        final offCurveY = valid.yBytes..[47] ^= 0x01;
        expect(
          () => EcP384PublicJwk.fromCoordinates(
            xBytes: valid.xBytes,
            yBytes: offCurveY,
          ),
          throwsFormatException,
        );

        // Coordinate >= P-384 prime modulus p.
        expect(
          () => EcP384PublicJwk.fromCoordinates(
            xBytes: Uint8List.fromList(List<int>.filled(48, 0xff)),
            yBytes: valid.yBytes,
          ),
          throwsFormatException,
        );

        // Compressed point prefix (0x02) rejected.
        final badPrefix = Uint8List.fromList(<int>[
          0x02,
          ...valid.xBytes,
          ...valid.yBytes,
        ]);
        expect(
          () => EcP384PublicJwk.fromUncompressedPoint(badPrefix),
          throwsFormatException,
        );

        // Malformed / padded / short base64url JWK coordinates rejected.
        expect(
          () => EcP384PublicJwk.validateJwkCoordinates(
            x: '${expectedX1.substring(0, 62)}==',
            y: expectedY1,
          ),
          throwsFormatException,
        );
        expect(
          () => EcP384PublicJwk.validateJwkCoordinates(
            x: expectedX1.substring(0, 63),
            y: expectedY1,
          ),
          throwsFormatException,
        );
      },
    );
  });

  group('ECDSA P-384 DER <-> IEEE P1363 conversion', () {
    test(
      'converts real OpenSSL DER signature to 96-byte raw R||S and back',
      () {
        final der = base64.decode(openSslDerSigB64);
        final raw = ecdsaP384DerSignatureToRaw(der);

        expect(raw, hasLength(kEcP384SignatureLength));
        expect(base64UrlEncode(raw).replaceAll('=', ''), openSslRawSigB64Url);
        expect(ecdsaP384RawSignatureToDer(raw), der);
      },
    );

    test('handles leading-zero scalars and high-bit scalars cleanly', () {
      // r has multiple leading zeros (0x00, 0x00, 0x01, ...); s has high bit set.
      final raw = Uint8List(kEcP384SignatureLength);
      raw[2] = 0x01;
      raw[47] = 0x05;
      raw[48] = 0x80;
      raw[95] = 0x7f;

      final der = ecdsaP384RawSignatureToDer(raw);
      expect(ecdsaP384DerSignatureToRaw(der), raw);
    });

    test(
      'rejects malformed, non-canonical, and out-of-range DER/raw signatures',
      () {
        final validDer = base64.decode(openSslDerSigB64);
        final badDers = <Uint8List>[
          Uint8List(0),
          validDer.sublist(0, 10),
          Uint8List.fromList(<int>[...validDer, 0x00]),
          Uint8List.fromList(<int>[
            0x30, 0x81, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x02, // non-minimal
          ]),
          Uint8List.fromList(<int>[
            0x30, 0x07, 0x02, 0x02, 0x00, 0x01, 0x02, 0x01, 0x02, // extra zero
          ]),
          Uint8List.fromList(<int>[
            0x30, 0x06, 0x02, 0x01, 0x80, 0x02, 0x01, 0x02, // negative int
          ]),
        ];
        for (final badDer in badDers) {
          expect(
            () => ecdsaP384DerSignatureToRaw(badDer),
            throwsFormatException,
          );
        }

        final badRaws = <Uint8List>[
          Uint8List(kEcP384SignatureLength)..[95] = 1,
          Uint8List.fromList(List<int>.filled(kEcP384SignatureLength, 0xff)),
          Uint8List(95),
        ];
        for (final badRaw in badRaws) {
          expect(
            () => ecdsaP384RawSignatureToDer(badRaw),
            throwsFormatException,
          );
        }
      },
    );
  });

  group('TestEcP384KeyPair', () {
    test(
      'testKey1, testKey2, and generate produce valid verifiable ES384 keys',
      () async {
        final pairs = <TestEcP384KeyPair>[
          TestEcP384KeyPair.testKey1(),
          TestEcP384KeyPair.testKey2(),
          TestEcP384KeyPair.generate(),
        ];
        expect(pairs[0].publicJwk.toPublicKeyPem(), kTestEcP384PublicKeyPem);
        expect(pairs[1].publicJwk.toPublicKeyPem(), kTestEcP384PublicKeyPem2);

        for (final pair in pairs) {
          expect(pair.publicJwk.x, hasLength(kEcP384Base64UrlCoordinateLength));
          expect(pair.publicJwk.y, hasLength(kEcP384Base64UrlCoordinateLength));
          final jwt = pair.signJwt(<String, Object?>{'sub': 'test'});
          final keyStore = JsonWebKeyStore()
            ..addKey(pair.publicJwk.toJoseKey());
          final payload = await JsonWebSignature.fromCompactSerialization(
            jwt,
          ).getPayload(keyStore, allowedAlgorithms: const <String>['ES384']);
          expect(jsonDecode(payload.stringContent), <String, Object?>{
            'sub': 'test',
          });

          final der = pair.signDerBytes(Uint8List.fromList(utf8.encode('msg')));
          expect(
            ecdsaP384DerSignatureToRaw(der),
            hasLength(kEcP384SignatureLength),
          );
        }
      },
    );
  });
}

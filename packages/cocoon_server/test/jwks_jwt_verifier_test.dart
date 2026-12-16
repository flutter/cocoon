// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:cocoon_server/es384_jwt_verifier.dart';
import 'package:cocoon_server/jwks_client.dart';
import 'package:cocoon_server/jwks_jwt_verifier.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
  final nowSec = now.millisecondsSinceEpoch ~/ 1000;
  final jwksUri = Uri.parse('https://cocoon.example.com/api/v1/jwks');

  group('JwksJwtVerifier', () {
    late TestEcP384KeyPair key;

    setUp(() {
      key = TestEcP384KeyPair.testKey1();
    });

    Matcher throwsFormatMsg(String text) => throwsA(
      isA<FormatException>().having(
        (FormatException e) => e.message,
        'message',
        contains(text),
      ),
    );

    Matcher throwsJwtMsg(String text) => throwsA(
      isA<JwtVerificationException>().having(
        (JwtVerificationException e) => e.message,
        'message',
        contains(text),
      ),
    );

    test(
      'rejects standard base64, percent-encoding, empty segments, and non-zero pad bits before JWKS fetch',
      () async {
        var jwksFetchCount = 0;
        final jwksClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient((_) async {
            jwksFetchCount++;
            throw StateError('Unexpected JWKS fetch');
          }),
        );
        final verifier = Es384JwtVerifier(
          jwksClient: jwksClient,
          expectedIssuer: 'cocoon',
        );
        Map<String, Object?> claims(int n) => <String, Object?>{
          'iss': 'cocoon',
          'aud': 'https://dummy-ci.example.run.app',
          'iat': nowSec,
          'exp': nowSec + 300,
          'n': n,
        };

        // Find a real ES384 signature containing both '-' and '_' so
        // substituting '+' and '/' tests both URL-safe characters every run.
        var parts = key.signJwt(claims(0)).split('.');
        for (
          var i = 1;
          i < 64 && (!parts[2].contains('-') || !parts[2].contains('_'));
          i++
        ) {
          parts = key.signJwt(claims(i)).split('.');
        }
        expect(parts[2], allOf(contains('-'), contains('_')));
        final stdB64Sig = parts[2].replaceAll('-', '+').replaceAll('_', '/');

        await withClock(Clock.fixed(now), () async {
          for (final token in <String>[
            '${parts[0]}.${parts[1]}.$stdB64Sig',
            '${parts[0]}.${parts[1]}.${'A' * 126}+/',
            '${parts[0]}.${parts[1]}.${'A' * 125}%41',
            '${parts[0]}%3D%3D.${parts[1]}.${parts[2]}',
            '${parts[0]}%41.${parts[1]}.${parts[2]}',
            '${parts[0]}.${parts[1]}+.${parts[2]}',
            'e30..sig',
          ]) {
            await expectLater(
              verifier.verify(
                token,
                expectedAudience: 'https://dummy-ci.example.run.app',
              ),
              throwsJwtMsg('unpadded compact JWS'),
            );
          }

          // 96-byte payload under old base64Url.normalize ('A' * 127 + '%41')
          // fails before JWKS fetch.
          await expectLater(
            verifier.verify(
              '${parts[0]}.${parts[1]}.${'A' * 127}%41',
              expectedAudience: 'https://dummy-ci.example.run.app',
            ),
            throwsJwtMsg('signature length is invalid; expected 96 bytes'),
          );

          // 1-char header fails _decodeUnpaddedBase64Url before JWKS fetch.
          await expectLater(
            verifier.verify(
              'A.${parts[1]}.${parts[2]}',
              expectedAudience: 'https://dummy-ci.example.run.app',
            ),
            throwsJwtMsg('Malformed JWT protected header'),
          );

          // Unbounded verifier (expectedSignatureLength == null) still enforces
          // unpadded base64url and length mod 4 != 1 before fetching JWKS.
          final unbounded = JwksJwtVerifier<FormatException>(
            jwksClient: jwksClient,
            algorithm: 'ES384',
            tokenLabel: 'JWT',
            requireTypHeader: true,
            requireKeyAlg: false,
            validateKey: (_, _) {},
            createException: FormatException.new,
          );
          for (final badSig in <String>[stdB64Sig, 'A%3D%3D', 'AA%3D%3D']) {
            await expectLater(
              unbounded.verifyAndDecodeClaims(
                '${parts[0]}.${parts[1]}.$badSig',
              ),
              throwsFormatMsg('unpadded compact JWS'),
            );
          }
          await expectLater(
            unbounded.verifyAndDecodeClaims('${parts[0]}.${parts[1]}.A'),
            throwsFormatMsg('invalid base64url encoding length'),
          );

          // Multi-megabyte segments (len % 4 == 0) must exercise the regex
          // without triggering RegExp StackOverflowError.
          await expectLater(
            unbounded.verifyAndDecodeClaims(
              '${parts[0]}.${parts[1]}.${'A' * 4199999}+',
            ),
            throwsFormatMsg('unpadded compact JWS'),
          );
        });

        JwksJwtVerifier<FormatException> sizedVerifier(int length) =>
            JwksJwtVerifier<FormatException>(
              jwksClient: jwksClient,
              algorithm: 'ES384',
              tokenLabel: 'JWT',
              requireTypHeader: true,
              requireKeyAlg: false,
              expectedSignatureLength: length,
              validateKey: (_, _) {},
              createException: FormatException.new,
            );

        // Non-multiple-of-3 signature lengths reject non-zero trailing pad
        // bits (rem==2 'AB' and rem==3 'AAB'), rem==1 ('A'), and '%3D%3D'.
        await expectLater(
          sizedVerifier(1).verifyAndDecodeClaims('${parts[0]}.${parts[1]}.AB'),
          throwsFormatMsg('Malformed JWT signature'),
        );
        await expectLater(
          sizedVerifier(2).verifyAndDecodeClaims('${parts[0]}.${parts[1]}.AAB'),
          throwsFormatMsg('Malformed JWT signature'),
        );
        await expectLater(
          sizedVerifier(1).verifyAndDecodeClaims('${parts[0]}.${parts[1]}.A'),
          throwsFormatMsg('invalid base64url encoding length'),
        );
        await expectLater(
          sizedVerifier(
            1,
          ).verifyAndDecodeClaims('${parts[0]}.${parts[1]}.AA%3D%3D'),
          throwsFormatMsg('signature length is invalid; expected 1 bytes'),
        );
        // Huge expectedSignatureLength must not wrap in signed 64-bit int.
        await expectLater(
          sizedVerifier(
            0x4000000000000001,
          ).verifyAndDecodeClaims('${parts[0]}.${parts[1]}.AB'),
          throwsFormatMsg('signature length is invalid'),
        );
        expect(jwksFetchCount, 0);

        // Valid 1-byte unpadded signature ('AA') passes encoding check and
        // reaches JWKS fetch.
        await expectLater(
          sizedVerifier(1).verifyAndDecodeClaims('${parts[0]}.${parts[1]}.AA'),
          throwsA(isA<JwksFetchException>()),
        );
        expect(jwksFetchCount, 1);
      },
    );

    test(
      'validates expectedSignatureLength, typ, key_ops, and requireKeyAlg behavior',
      () async {
        final claims = <String, Object?>{'iat': nowSec, 'exp': nowSec + 300};
        final token = key.signJwt(claims);

        JwksJwtVerifier<FormatException> build({
          required Map<String, Object?> jwkJson,
          required bool requireKeyAlg,
          int? expectedSignatureLength,
          void Function()? onFetch,
        }) {
          return JwksJwtVerifier<FormatException>(
            jwksClient: JwksClient(
              jwksUri: jwksUri,
              httpClient: MockClient((_) async {
                onFetch?.call();
                return http.Response(
                  jsonEncode(<String, Object>{
                    'keys': <Map<String, Object?>>[jwkJson],
                  }),
                  200,
                );
              }),
            ),
            algorithm: 'ES384',
            tokenLabel: 'JWT',
            requireTypHeader: true,
            requireKeyAlg: requireKeyAlg,
            expectedSignatureLength: expectedSignatureLength,
            validateKey: (_, _) {},
            createException: FormatException.new,
          );
        }

        final validJwk = key.publicJwk.toJson();
        final noAlgJwk = Map<String, Object?>.of(validJwk)..remove('alg');
        final wrongAlgJwk = Map<String, Object?>.of(validJwk)
          ..['alg'] = 'RS256';
        final badKeyOpsJwk = Map<String, Object?>.of(validJwk)
          ..['key_ops'] = 'verify';

        for (final badLen in const <int>[0, -1]) {
          expect(
            () => build(
              jwkJson: validJwk,
              requireKeyAlg: false,
              expectedSignatureLength: badLen,
            ),
            throwsRangeError,
          );
        }

        await withClock(Clock.fixed(now), () async {
          var fetches = 0;
          await expectLater(
            build(
              jwkJson: validJwk,
              requireKeyAlg: true,
              expectedSignatureLength: 64,
              onFetch: () => fetches++,
            ).verifyAndDecodeClaims(token),
            throwsFormatMsg('expected 64 bytes'),
          );
          await expectLater(
            build(
              jwkJson: validJwk,
              requireKeyAlg: true,
              onFetch: () => fetches++,
            ).verifyAndDecodeClaims(key.signJwt(claims, typ: null)),
            throwsFormatMsg('expected "JWT"'),
          );
          expect(fetches, 0);

          for (final len in const <int?>[96, null]) {
            expect(
              (await build(
                jwkJson: validJwk,
                requireKeyAlg: true,
                expectedSignatureLength: len,
              ).verifyAndDecodeClaims(token))['iat'],
              nowSec,
            );
          }

          await expectLater(
            build(
              jwkJson: badKeyOpsJwk,
              requireKeyAlg: true,
            ).verifyAndDecodeClaims(token),
            throwsFormatMsg('key_ops'),
          );
          await expectLater(
            build(
              jwkJson: noAlgJwk,
              requireKeyAlg: true,
            ).verifyAndDecodeClaims(token),
            throwsFormatMsg('missing required "alg"'),
          );
          await expectLater(
            build(
              jwkJson: wrongAlgJwk,
              requireKeyAlg: true,
            ).verifyAndDecodeClaims(token),
            throwsFormatMsg('unsupported "alg"'),
          );

          expect(
            (await build(
              jwkJson: noAlgJwk,
              requireKeyAlg: false,
            ).verifyAndDecodeClaims(token))['iat'],
            nowSec,
          );
          await expectLater(
            build(
              jwkJson: wrongAlgJwk,
              requireKeyAlg: false,
            ).verifyAndDecodeClaims(token),
            throwsFormatMsg('unsupported "alg"'),
          );
        });
      },
    );
  });
}

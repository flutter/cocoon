// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jose_plus/jose.dart';
import 'package:test/test.dart';

import '../test_keys.dart';

void main() {
  final jwksUri = Uri.parse('https://cocoon.example.com/api/v1/jwks');
  const expectedAudience = 'https://dummy-ci.example.run.app/webhook';
  const expectedIssuer = 'cocoon';

  group('CocoonJwtVerifier', () {
    late DateTime now;
    late TestEd25519KeyPair key1;
    late CocoonJwtVerifier verifier;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      key1 = TestEd25519KeyPair.rfc8037();
      final jwksClient = JwksClient(
        jwksUri: jwksUri,
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object>{
              'keys': <Map<String, Object>>[key1.publicJwk.toJson()],
            }),
            200,
          );
        }),
      );
      verifier = CocoonJwtVerifier(
        jwksClient: jwksClient,
        expectedIssuer: expectedIssuer,
        clockSkew: const Duration(seconds: 60),
      );
    });

    Map<String, Object?> validClaims({
      String iss = expectedIssuer,
      String aud = expectedAudience,
      int? iat,
      int? exp,
    }) {
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      return <String, Object?>{
        'iss': iss,
        'aud': aud,
        'iat': iat ?? nowSec,
        'exp': exp ?? (nowSec + 300),
        'version': 'v1',
        'data': <String, Object?>{'uid': 'task-1'},
      };
    }

    test('verifies valid EdDSA JWT and returns claims', () async {
      await withClock(Clock.fixed(now), () async {
        final token = key1.signJwt(validClaims());
        final claims = await verifier.verify(
          token,
          expectedAudience: expectedAudience,
        );

        expect(claims['iss'], expectedIssuer);
        expect(claims['aud'], expectedAudience);
        expect((claims['data'] as Map<String, Object?>)['uid'], 'task-1');
      });
    });

    test(
      'accepts exp/iat within clock skew and rejects outside skew',
      () async {
        await withClock(Clock.fixed(now), () async {
          final nowSec = now.millisecondsSinceEpoch ~/ 1000;

          // Expired 59s ago (within 60s skew) -> valid.
          final slightlyExpired = key1.signJwt(
            validClaims(iat: nowSec - 120, exp: nowSec - 59),
          );
          expect(
            await verifier.verify(
              slightlyExpired,
              expectedAudience: expectedAudience,
            ),
            isA<Map<String, Object?>>(),
          );

          // Expired 61s ago (outside 60s skew) -> rejected.
          final expired = key1.signJwt(
            validClaims(iat: nowSec - 120, exp: nowSec - 61),
          );
          await expectLater(
            verifier.verify(expired, expectedAudience: expectedAudience),
            throwsA(isA<JwtVerificationException>()),
          );

          // Issued 61s in the future -> rejected.
          final futureIat = key1.signJwt(
            validClaims(iat: nowSec + 61, exp: nowSec + 360),
          );
          await expectLater(
            verifier.verify(futureIat, expectedAudience: expectedAudience),
            throwsA(isA<JwtVerificationException>()),
          );
        });
      },
    );

    test('rejects algorithm confusion (none / HS256 / RS256)', () async {
      String b64(Object value) =>
          base64UrlEncode(utf8.encode(jsonEncode(value))).replaceAll('=', '');

      // alg=none unsigned token.
      final noneHeader = b64(<String, Object>{
        'alg': 'none',
        'typ': 'JWT',
        'kid': key1.kid,
      });
      final noneJwt = '$noneHeader.${b64(validClaims())}.';
      await expectLater(
        verifier.verify(noneJwt, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );

      // HS256 token signed with a symmetric key.
      final symKey = JsonWebKey.symmetric(key: BigInt.from(123456789));
      final hsBuilder = JsonWebSignatureBuilder()
        ..jsonContent = validClaims()
        ..setProtectedHeader('typ', 'JWT')
        ..setProtectedHeader('kid', key1.kid)
        ..addRecipient(symKey, algorithm: 'HS256');
      final hsJwt = hsBuilder.build().toCompactSerialization();
      await expectLater(
        verifier.verify(hsJwt, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );

      // Header claims RS256.
      final rsHeaderJwt = key1.signJwt(validClaims(), alg: 'RS256');
      await expectLater(
        verifier.verify(rsHeaderJwt, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );
    });

    test('rejects wrong typ, invalid kid, tampered signature, '
        'and bad iss/aud', () async {
      final wrongTyp = key1.signJwt(validClaims(), typ: 'at+jwt');
      await expectLater(
        verifier.verify(wrongTyp, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );

      final missingKid = key1.signJwt(validClaims(), omitKid: true);
      await expectLater(
        verifier.verify(missingKid, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );

      final badKidChars = key1.signJwt(validClaims(), kidOverride: '../evil');
      await expectLater(
        verifier.verify(badKidChars, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );

      final otherKey = TestEd25519KeyPair.generate();
      final wrongSig = otherKey.signJwt(validClaims(), kidOverride: key1.kid);
      await expectLater(
        verifier.verify(wrongSig, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );

      final wrongIss = key1.signJwt(validClaims(iss: 'other-issuer'));
      await expectLater(
        verifier.verify(wrongIss, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );

      final wrongAud = key1.signJwt(
        validClaims(aud: 'https://dummy-ci.example.run.app/status'),
      );
      await expectLater(
        verifier.verify(wrongAud, expectedAudience: expectedAudience),
        throwsA(isA<JwtVerificationException>()),
      );
    });
  });
}

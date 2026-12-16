// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:cocoon_server/jwks_client.dart';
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

  Matcher throwsJwtError(String messageSubstring) {
    return throwsA(
      isA<JwtVerificationException>().having(
        (JwtVerificationException e) => e.message,
        'message',
        contains(messageSubstring),
      ),
    );
  }

  group('CocoonJwtVerifier', () {
    late DateTime now;
    late TestEd25519KeyPair key1;
    late int jwksFetchCount;
    late CocoonJwtVerifier verifier;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      key1 = TestEd25519KeyPair.rfc8037();
      jwksFetchCount = 0;
      final jwksClient = JwksClient(
        jwksUri: jwksUri,
        httpClient: MockClient((_) async {
          jwksFetchCount++;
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
      Object? nbf,
      bool includeNbf = false,
    }) {
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      return <String, Object?>{
        'iss': iss,
        'aud': aud,
        'iat': iat ?? nowSec,
        'exp': exp ?? (nowSec + 300),
        if (includeNbf) 'nbf': nbf,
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
      'accepts exp/iat/nbf within clock skew and rejects outside skew',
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

          // nbf 59s in the future (within 60s skew) -> valid.
          final slightlyFutureNbf = key1.signJwt(
            validClaims(includeNbf: true, nbf: nowSec + 59),
          );
          expect(
            await verifier.verify(
              slightlyFutureNbf,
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
            throwsJwtError('JWT has expired'),
          );

          // Issued 61s in the future -> rejected.
          final futureIat = key1.signJwt(
            validClaims(iat: nowSec + 61, exp: nowSec + 360),
          );
          await expectLater(
            verifier.verify(futureIat, expectedAudience: expectedAudience),
            throwsJwtError('"iat" claim is too far in the future'),
          );

          // nbf 120s in the future -> rejected.
          final futureNbf = key1.signJwt(
            validClaims(includeNbf: true, nbf: nowSec + 120),
          );
          await expectLater(
            verifier.verify(futureNbf, expectedAudience: expectedAudience),
            throwsJwtError('not yet valid ("nbf")'),
          );

          // Non-numeric nbf -> rejected.
          final badNbf = key1.signJwt(
            validClaims(includeNbf: true, nbf: 'later'),
          );
          await expectLater(
            verifier.verify(badNbf, expectedAudience: expectedAudience),
            throwsJwtError('"nbf" claim must be a finite number'),
          );

          // exp < iat -> rejected.
          final expBeforeIat = key1.signJwt(
            validClaims(iat: nowSec, exp: nowSec - 1),
          );
          await expectLater(
            verifier.verify(expBeforeIat, expectedAudience: expectedAudience),
            throwsJwtError('"exp" precedes "iat"'),
          );
        });
      },
    );

    test(
      'rejects algorithm confusion (none / HS256 / RS256) before JWKS fetch',
      () async {
        await withClock(Clock.fixed(now), () async {
          String b64(Object value) => base64UrlEncode(
            utf8.encode(jsonEncode(value)),
          ).replaceAll('=', '');

          // alg=none with non-empty 3rd segment reaches the alg check instead
          // of exiting on parts.any(isEmpty).
          final noneHeader = b64(<String, Object>{
            'alg': 'none',
            'typ': 'JWT',
            'kid': key1.kid,
          });
          final noneJwt = '$noneHeader.${b64(validClaims())}.sig';
          await expectLater(
            verifier.verify(noneJwt, expectedAudience: expectedAudience),
            throwsJwtError('Unsupported JWT algorithm'),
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
            throwsJwtError('Unsupported JWT algorithm'),
          );

          // Header claims RS256.
          final rsHeaderJwt = key1.signJwt(validClaims(), alg: 'RS256');
          await expectLater(
            verifier.verify(rsHeaderJwt, expectedAudience: expectedAudience),
            throwsJwtError('Unsupported JWT algorithm'),
          );

          expect(jwksFetchCount, 0);
        });
      },
    );

    test('rejects non-canonical = padding in compact JWS segments', () async {
      await withClock(Clock.fixed(now), () async {
        final valid = key1.signJwt(validClaims());
        final parts = valid.split('.');
        final paddedSig =
            '${parts[0]}.${parts[1]}.${base64Url.normalize(parts[2])}';
        expect(paddedSig, endsWith('='));

        await expectLater(
          verifier.verify(paddedSig, expectedAudience: expectedAudience),
          throwsJwtError('unpadded compact JWS'),
        );
        expect(jwksFetchCount, 0);
      });
    });

    test(
      'rejects JWK with use=enc, wrong alg, or non-verify key_ops',
      () async {
        await withClock(Clock.fixed(now), () async {
          Future<void> verifyWithJwk(
            Map<String, Object?> jwkJson,
            String expectedError,
          ) async {
            final customVerifier = CocoonJwtVerifier(
              jwksClient: JwksClient(
                jwksUri: jwksUri,
                httpClient: MockClient((_) async {
                  return http.Response(
                    jsonEncode(<String, Object>{
                      'keys': <Map<String, Object?>>[jwkJson],
                    }),
                    200,
                  );
                }),
              ),
              expectedIssuer: expectedIssuer,
            );
            await expectLater(
              customVerifier.verify(
                key1.signJwt(validClaims()),
                expectedAudience: expectedAudience,
              ),
              throwsJwtError(expectedError),
            );
          }

          // Non-Ed25519 key (EC P-256).
          final ecKey = JsonWebKey.generate('ES256');
          final ecJwk = Map<String, Object?>.of(ecKey.toJson())
            ..remove('d')
            ..['kid'] = key1.kid;
          await verifyWithJwk(ecJwk, 'not an Ed25519 OKP public key');

          // use=enc with alg omitted.
          final encOnlyJwk = Map<String, Object?>.of(key1.publicJwk.toJson())
            ..remove('alg')
            ..['use'] = 'enc';
          await verifyWithJwk(encOnlyJwk, 'unsupported "use" value');

          // JWK alg != EdDSA.
          final wrongAlgJwk = Map<String, Object?>.of(key1.publicJwk.toJson())
            ..['alg'] = 'RS256';
          await verifyWithJwk(wrongAlgJwk, 'unsupported "alg" value');

          // key_ops missing 'verify'.
          final wrongKeyOpsJwk =
              Map<String, Object?>.of(key1.publicJwk.toJson())
                ..remove('use')
                ..['key_ops'] = <String>['encrypt'];
          await verifyWithJwk(wrongKeyOpsJwk, 'key_ops');
        });
      },
    );

    test('propagates JwksFetchException on transient JWKS outage', () async {
      await withClock(Clock.fixed(now), () async {
        final failingVerifier = CocoonJwtVerifier(
          jwksClient: JwksClient(
            jwksUri: jwksUri,
            httpClient: MockClient((_) async => http.Response('{}', 503)),
          ),
          expectedIssuer: expectedIssuer,
        );
        await expectLater(
          failingVerifier.verify(
            key1.signJwt(validClaims()),
            expectedAudience: expectedAudience,
          ),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('HTTP 503'),
            ),
          ),
        );
      });
    });

    test('rejects wrong typ, invalid kid, tampered signature, '
        'and bad iss/aud', () async {
      await withClock(Clock.fixed(now), () async {
        final wrongTyp = key1.signJwt(validClaims(), typ: 'at+jwt');
        await expectLater(
          verifier.verify(wrongTyp, expectedAudience: expectedAudience),
          throwsJwtError('Unsupported JWT type'),
        );

        final missingKid = key1.signJwt(validClaims(), omitKid: true);
        await expectLater(
          verifier.verify(missingKid, expectedAudience: expectedAudience),
          throwsJwtError('Missing or invalid JWT "kid"'),
        );

        final badKidChars = key1.signJwt(validClaims(), kidOverride: '../evil');
        await expectLater(
          verifier.verify(badKidChars, expectedAudience: expectedAudience),
          throwsJwtError('Missing or invalid JWT "kid"'),
        );

        final unknownKid = key1.signJwt(
          validClaims(),
          kidOverride: 'unknown-kid',
        );
        await expectLater(
          verifier.verify(unknownKid, expectedAudience: expectedAudience),
          throwsJwtError('Unknown JWT key ID'),
        );

        final otherKey = TestEd25519KeyPair.generate();
        final wrongSig = otherKey.signJwt(validClaims(), kidOverride: key1.kid);
        await expectLater(
          verifier.verify(wrongSig, expectedAudience: expectedAudience),
          throwsJwtError('JWT signature verification failed'),
        );

        final wrongIss = key1.signJwt(validClaims(iss: 'other-issuer'));
        await expectLater(
          verifier.verify(wrongIss, expectedAudience: expectedAudience),
          throwsJwtError('Invalid JWT "iss" claim'),
        );

        final wrongAud = key1.signJwt(
          validClaims(aud: 'https://dummy-ci.example.run.app/status'),
        );
        await expectLater(
          verifier.verify(wrongAud, expectedAudience: expectedAudience),
          throwsJwtError('Invalid JWT "aud" claim'),
        );

        // Non-object JSON header.
        final arrayHeader = base64UrlEncode(
          utf8.encode('[]'),
        ).replaceAll('=', '');
        await expectLater(
          verifier.verify(
            '$arrayHeader.e30.sig',
            expectedAudience: expectedAudience,
          ),
          throwsJwtError('protected header must be a JSON object'),
        );

        // Valid signature over non-JSON and non-object payloads.
        String signRawPayload(String payload) {
          final header = base64UrlEncode(
            utf8.encode(
              jsonEncode(<String, Object>{
                'alg': 'EdDSA',
                'typ': 'JWT',
                'kid': key1.kid,
              }),
            ),
          ).replaceAll('=', '');
          final encodedPayload = base64UrlEncode(
            utf8.encode(payload),
          ).replaceAll('=', '');
          final sig = key1.signBytes(ascii.encode('$header.$encodedPayload'));
          final encodedSig = base64UrlEncode(sig).replaceAll('=', '');
          return '$header.$encodedPayload.$encodedSig';
        }

        await expectLater(
          verifier.verify(
            signRawPayload('not-json'),
            expectedAudience: expectedAudience,
          ),
          throwsJwtError('payload is not valid JSON'),
        );
        await expectLater(
          verifier.verify(
            signRawPayload('[]'),
            expectedAudience: expectedAudience,
          ),
          throwsJwtError('payload must be a JSON object'),
        );

        expect(
          const JwtVerificationException('bad').toString(),
          'JwtVerificationException: bad',
        );
      });
    });
  });
}

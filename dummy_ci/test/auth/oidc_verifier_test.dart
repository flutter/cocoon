// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:cocoon_server/jwks_client.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../test_keys.dart';

void main() {
  const expectedAudience = 'https://dummy-ci.example.run.app/complete-run';
  const expectedEmail =
      'dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com';

  Matcher throwsOidcError(String messageSubstring) {
    return throwsA(
      isA<OidcVerificationException>().having(
        (OidcVerificationException e) => e.message,
        'message',
        contains(messageSubstring),
      ),
    );
  }

  group('GoogleOidcVerifier', () {
    late DateTime now;
    late TestRsaKeyPair googleKey;
    late GoogleOidcVerifier verifier;

    setUpAll(() {
      googleKey = TestRsaKeyPair.generate(kid: 'google-oidc-key-1');
    });

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      final mockHttp = MockClient((http.Request request) async {
        expect(request.url, GoogleOidcVerifier.defaultGoogleCertsUri);
        return http.Response(
          jsonEncode(<String, Object>{
            'keys': <Map<String, Object>>[googleKey.publicJwkJson],
          }),
          200,
        );
      });
      verifier = GoogleOidcVerifier(
        httpClient: mockHttp,
        clockSkew: const Duration(seconds: 60),
      );
    });

    Map<String, Object?> validClaims({
      String iss = 'https://accounts.google.com',
      String aud = expectedAudience,
      String email = expectedEmail,
      Object? emailVerified = true,
      Object? iat,
      Object? exp,
      Object? nbf,
      bool includeNbf = false,
    }) {
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      return <String, Object?>{
        'iss': iss,
        'aud': aud,
        'email': email,
        'email_verified': emailVerified,
        'iat': iat ?? nowSec,
        'exp': exp ?? (nowSec + 3600),
        if (includeNbf) 'nbf': nbf,
      };
    }

    test('verifies valid Google RS256 OIDC JWT for both valid issuers and '
        'omitted typ', () async {
      await withClock(Clock.fixed(now), () async {
        final tokenHttps = googleKey.signJwt(
          validClaims(iss: 'https://accounts.google.com'),
        );
        final claims1 = await verifier.verify(
          tokenHttps,
          expectedAudience: expectedAudience,
          expectedEmail: expectedEmail,
        );
        expect(claims1['email'], expectedEmail);

        final tokenBare = googleKey.signJwt(
          validClaims(iss: 'accounts.google.com'),
          typ: null,
        );
        final claims2 = await verifier.verify(
          tokenBare,
          expectedAudience: expectedAudience,
          expectedEmail: expectedEmail,
        );
        expect(claims2['iss'], 'accounts.google.com');
      });
    });

    test('accepts omitted JWK alg and rejects wrong JWK alg', () async {
      GoogleOidcVerifier withJwk(Map<String, Object?> jwk) =>
          GoogleOidcVerifier(
            httpClient: MockClient(
              (_) async => http.Response(
                jsonEncode(<String, Object>{
                  'keys': <Object>[jwk],
                }),
                200,
              ),
            ),
          );
      final token = googleKey.signJwt(validClaims());
      final noAlgJwk = Map<String, Object?>.of(googleKey.publicJwkJson)
        ..remove('alg');
      final wrongAlgJwk = Map<String, Object?>.of(googleKey.publicJwkJson)
        ..['alg'] = 'ES384';

      await withClock(Clock.fixed(now), () async {
        final claims = await withJwk(noAlgJwk).verify(
          token,
          expectedAudience: expectedAudience,
          expectedEmail: expectedEmail,
        );
        expect(claims['email'], expectedEmail);
        await expectLater(
          withJwk(wrongAlgJwk).verify(
            token,
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('unsupported "alg"'),
        );
      });
    });

    test('rejects wrong-key and tampered RS256 signatures', () async {
      await withClock(Clock.fixed(now), () async {
        final attackerKey = TestRsaKeyPair.generate(kid: googleKey.kid);
        await expectLater(
          verifier.verify(
            attackerKey.signJwt(validClaims()),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('signature verification failed'),
        );

        final parts = googleKey.signJwt(validClaims()).split('.');
        final last = parts[2].endsWith('A') ? 'B' : 'A';
        final tampered =
            '${parts[0]}.${parts[1]}.'
            '${parts[2].substring(0, parts[2].length - 1)}$last';
        await expectLater(
          verifier.verify(
            tampered,
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('signature verification failed'),
        );
      });
    });

    test('rejects unknown kid, non-RSA JWK, typ != JWT, malformed tokens, '
        'and propagates JwksFetchException', () async {
      await withClock(Clock.fixed(now), () async {
        // Malformed compact serialization.
        await expectLater(
          verifier.verify(
            'only.two',
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('3-part unpadded compact JWS'),
        );

        // Wrong typ header.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(), typ: 'at+jwt'),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('Unsupported OIDC type'),
        );

        // Missing kid.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(), omitKid: true),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('Missing or invalid OIDC "kid"'),
        );

        // Unknown kid.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(), kidOverride: 'unknown-kid'),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('Unknown OIDC key ID'),
        );

        // Non-RSA JWK (EC P-384 key published under the expected kid).
        final ecKey = TestEcP384KeyPair.testKey1();
        final nonRsaJwk = Map<String, Object?>.of(ecKey.publicJwk.toJson())
          ..['kid'] = googleKey.kid;
        final nonRsaVerifier = GoogleOidcVerifier(
          jwksClient: JwksClient(
            jwksUri: GoogleOidcVerifier.defaultGoogleCertsUri,
            httpClient: MockClient(
              (_) async => http.Response(
                jsonEncode(<String, Object>{
                  'keys': <Map<String, Object?>>[nonRsaJwk],
                }),
                200,
              ),
            ),
          ),
        );
        await expectLater(
          nonRsaVerifier.verify(
            googleKey.signJwt(validClaims()),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('is not an RSA key'),
        );

        // Propagates JwksFetchException on transient Google certs outage.
        final failingVerifier = GoogleOidcVerifier(
          httpClient: MockClient((_) async => http.Response('down', 503)),
        );
        await expectLater(
          failingVerifier.verify(
            googleKey.signJwt(validClaims()),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsA(isA<JwksFetchException>()),
        );

        expect(
          const OidcVerificationException('bad').toString(),
          'OidcVerificationException: bad',
        );
      });
    });

    test('rejects wrong alg, issuer, audience, email, email_verified, '
        'expired, future iat, exp < iat, and future/invalid nbf', () async {
      await withClock(Clock.fixed(now), () async {
        final nowSec = now.millisecondsSinceEpoch ~/ 1000;

        // Wrong algorithm (ES384 instead of RS256).
        final ecKey = TestEcP384KeyPair.testKey1();
        await expectLater(
          verifier.verify(
            ecKey.signJwt(validClaims(), kidOverride: googleKey.kid),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('Unsupported OIDC algorithm'),
        );

        // Wrong issuer.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(iss: 'https://evil.example.com')),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('Invalid OIDC "iss"'),
        );

        // Wrong audience.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(
              validClaims(aud: 'https://other-service.example.run.app'),
            ),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('Invalid OIDC "aud"'),
        );

        // Wrong service account email.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(email: 'attacker@example.com')),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('Invalid OIDC "email"'),
        );

        // Unverified email.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(emailVerified: false)),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('"email_verified" claim must be true'),
        );

        // Expired beyond clock skew.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(iat: nowSec - 120, exp: nowSec - 61)),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('OIDC has expired'),
        );

        // Future iat beyond clock skew.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(
              validClaims(iat: nowSec + 120, exp: nowSec + 3600),
            ),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('"iat" claim is too far in the future'),
        );

        // Non-numeric iat / exp.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(iat: 'bad')),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('"iat" claim must be a finite number'),
        );
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(exp: 'bad')),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('"exp" claim must be a finite number'),
        );

        // exp < iat.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(iat: nowSec, exp: nowSec - 1)),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('"exp" precedes "iat"'),
        );

        // Future nbf beyond clock skew.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(includeNbf: true, nbf: nowSec + 600)),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('not yet valid ("nbf")'),
        );

        // Non-numeric nbf.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(includeNbf: true, nbf: 'later')),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsOidcError('"nbf" claim must be a finite number'),
        );

        // nbf within clock skew succeeds.
        final validNbfClaims = await verifier.verify(
          googleKey.signJwt(validClaims(includeNbf: true, nbf: nowSec + 30)),
          expectedAudience: expectedAudience,
          expectedEmail: expectedEmail,
        );
        expect(validNbfClaims['email'], expectedEmail);
      });
    });

    test(
      'rejects conflicting constructor args, negative clockSkew, closes owned '
      'client, and omits untrusted header values from errors',
      () async {
        final injected = JwksClient(
          jwksUri: GoogleOidcVerifier.defaultGoogleCertsUri,
          httpClient: MockClient(
            (_) async => http.Response('{"keys":[]}', 200),
          ),
        );

        expect(
          () => GoogleOidcVerifier(
            jwksClient: injected,
            certsUri: Uri.parse('https://other.example.com/certs'),
          ),
          throwsArgumentError,
        );
        expect(
          () => GoogleOidcVerifier(
            jwksClient: injected,
            httpClient: MockClient((_) async => http.Response('', 500)),
          ),
          throwsArgumentError,
        );
        expect(
          () => GoogleOidcVerifier(
            jwksClient: injected,
            clockSkew: const Duration(seconds: -1),
          ),
          throwsArgumentError,
        );

        // Owned and injected close() paths succeed cleanly.
        GoogleOidcVerifier().close();
        GoogleOidcVerifier(jwksClient: injected).close();

        // Untrusted alg / typ values and raw malformed segments must not be
        // echoed into exception messages logged by handlers.
        await withClock(Clock.fixed(now), () async {
          const forgedAlg = 'EVIL\nINJECTED_LOG_LINE';
          await expectLater(
            verifier.verify(
              googleKey.signJwt(validClaims(), alg: forgedAlg),
              expectedAudience: expectedAudience,
              expectedEmail: expectedEmail,
            ),
            throwsA(
              isA<OidcVerificationException>()
                  .having(
                    (OidcVerificationException e) => e.message,
                    'message',
                    contains('Unsupported OIDC algorithm'),
                  )
                  .having(
                    (OidcVerificationException e) => e.message,
                    'message',
                    isNot(contains('INJECTED_LOG_LINE')),
                  ),
            ),
          );

          await expectLater(
            verifier.verify(
              googleKey.signJwt(validClaims(), typ: 'BAD\nTYP'),
              expectedAudience: expectedAudience,
              expectedEmail: expectedEmail,
            ),
            throwsA(
              isA<OidcVerificationException>().having(
                (OidcVerificationException e) => e.message,
                'message',
                isNot(contains('BAD\nTYP')),
              ),
            ),
          );

          final hugeBadHeader = base64UrlEncode(
            utf8.encode('not-json-${'x' * 200}'),
          ).replaceAll('=', '');
          await expectLater(
            verifier.verify(
              '$hugeBadHeader.e30.sig',
              expectedAudience: expectedAudience,
              expectedEmail: expectedEmail,
            ),
            throwsA(
              isA<OidcVerificationException>().having(
                (OidcVerificationException e) => e.message,
                'message',
                isNot(contains('xxxx')),
              ),
            ),
          );
        });
      },
    );
  });
}

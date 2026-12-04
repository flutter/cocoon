// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../test_keys.dart';

void main() {
  const expectedAudience = 'https://dummy-ci.example.run.app/complete-run';
  const expectedEmail =
      'dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com';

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
      int? iat,
      int? exp,
    }) {
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      return <String, Object?>{
        'iss': iss,
        'aud': aud,
        'email': email,
        'email_verified': emailVerified,
        'iat': iat ?? nowSec,
        'exp': exp ?? (nowSec + 3600),
      };
    }

    test(
      'verifies valid Google RS256 OIDC JWT for both valid issuers',
      () async {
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
          );
          final claims2 = await verifier.verify(
            tokenBare,
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          );
          expect(claims2['iss'], 'accounts.google.com');
        });
      },
    );

    test('rejects wrong alg, issuer, audience, email, email_verified, '
        'and expired tokens', () async {
      await withClock(Clock.fixed(now), () async {
        final nowSec = now.millisecondsSinceEpoch ~/ 1000;

        // Wrong algorithm (EdDSA instead of RS256).
        final edKey = TestEd25519KeyPair.rfc8037();
        await expectLater(
          verifier.verify(
            edKey.signJwt(validClaims(), kidOverride: googleKey.kid),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsA(isA<OidcVerificationException>()),
        );

        // Wrong issuer.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(iss: 'https://evil.example.com')),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsA(isA<OidcVerificationException>()),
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
          throwsA(isA<OidcVerificationException>()),
        );

        // Wrong service account email.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(email: 'attacker@example.com')),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsA(isA<OidcVerificationException>()),
        );

        // Unverified email.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(emailVerified: false)),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsA(isA<OidcVerificationException>()),
        );

        // Expired beyond clock skew.
        await expectLater(
          verifier.verify(
            googleKey.signJwt(validClaims(iat: nowSec - 120, exp: nowSec - 61)),
            expectedAudience: expectedAudience,
            expectedEmail: expectedEmail,
          ),
          throwsA(isA<OidcVerificationException>()),
        );
      });
    });
  });
}

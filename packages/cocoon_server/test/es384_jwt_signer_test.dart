// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:cocoon_server/es384_jwt_signer.dart';
import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:jose_plus/jose.dart';
import 'package:test/test.dart';

void main() {
  const cryptoKeyName =
      'projects/flutter-dashboard-dev/locations/global/'
      'keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci';

  Map<String, Object?> decodeHeader(String jwt) =>
      jsonDecode(
            utf8.decode(
              base64Url.decode(base64Url.normalize(jwt.split('.')[0])),
            ),
          )
          as Map<String, Object?>;

  group('Es384JwtSigner', () {
    test('selects oldest numeric key version, supports optional version claim, '
        'and produces verifiable ES384 JWT', () async {
      final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      final keyV2 = TestEcP384KeyPair.testKey1();
      final keyV10 = TestEcP384KeyPair.testKey2();

      String? signedWithVersion;
      final kms =
          FakeCloudKmsService(
              signHandler: (String versionName, Uint8List data) async {
                signedWithVersion = versionName;
                if (versionName.endsWith('/10')) {
                  return keyV10.signBytes(data);
                }
                return keyV2.signBytes(data);
              },
            )
            ..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/10',
              pem: keyV10.publicJwk.toPublicKeyPem(),
            )
            ..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/2',
              pem: keyV2.publicJwk.toPublicKeyPem(),
            );

      final signer = Es384JwtSigner(
        cloudKms: kms,
        cryptoKeyName: cryptoKeyName,
      );

      final jwt = await withClock(
        Clock.fixed(now),
        () => signer.signJwt(
          issuer: 'cocoon',
          audience: 'https://partner.example.com/webhook',
          ttl: const Duration(seconds: 300),
          version: 'v1',
          data: const <String, Object?>{'uid': 'task-uid-99'},
        ),
      );

      // Numeric ordering must pick version 2 over version 10.
      expect(signedWithVersion, '$cryptoKeyName/cryptoKeyVersions/2');

      final parts = jwt.split('.');
      expect(parts, hasLength(3));
      expect(decodeHeader(jwt), <String, Object>{
        'alg': 'ES384',
        'typ': 'JWT',
        'kid': keyV2.kid,
      });

      final keyStore = JsonWebKeyStore()..addKey(keyV2.publicJwk.toJoseKey());
      final jws = JsonWebSignature.fromCompactSerialization(jwt);
      final payload = await jws.getPayload(
        keyStore,
        allowedAlgorithms: const <String>['ES384'],
      );
      final claims = jsonDecode(payload.stringContent) as Map<String, Object?>;

      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      expect(claims, <String, Object?>{
        'iss': 'cocoon',
        'aud': 'https://partner.example.com/webhook',
        'iat': nowSec,
        'exp': nowSec + 300,
        'version': 'v1',
        'data': <String, Object?>{'uid': 'task-uid-99'},
      });

      // Omitting `version` omits the top-level claim (RFC 610.0002 §4.2.1).
      final unversionedJwt = await withClock(
        Clock.fixed(now),
        () => signer.signJwt(
          issuer: 'dummy-ci',
          audience: 'https://cocoon.example.com/api/v1/partner/callback',
          ttl: const Duration(seconds: 300),
          data: const <String, Object?>{'uid': 'task-uid-99'},
        ),
      );
      final unversionedPayload =
          await JsonWebSignature.fromCompactSerialization(
            unversionedJwt,
          ).getPayload(keyStore, allowedAlgorithms: const <String>['ES384']);
      final unversionedClaims =
          jsonDecode(unversionedPayload.stringContent) as Map<String, Object?>;
      expect(unversionedClaims.containsKey('version'), isFalse);
    });

    test(
      'caches resolved key version within TTL and refreshes on expiry',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final keyV1 = TestEcP384KeyPair.testKey1();
        final keyV2 = TestEcP384KeyPair.testKey2();

        final kms =
            FakeCloudKmsService(
              signHandler: (String versionName, Uint8List data) async {
                if (versionName.endsWith('/2')) {
                  return keyV2.signBytes(data);
                }
                return keyV1.signBytes(data);
              },
            )..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/1',
              pem: keyV1.publicJwk.toPublicKeyPem(),
            );

        final signer = Es384JwtSigner(
          cloudKms: kms,
          cryptoKeyName: cryptoKeyName,
          cacheTtl: const Duration(seconds: 300),
        );

        await withClock(Clock(() => now), () async {
          await signer.signClaims(<String, Object?>{'n': 1});
          await signer.signClaims(<String, Object?>{'n': 2});
          expect(kms.listCallCount, 1);
          expect(kms.getPublicKeyCallCount, 1);
          expect(kms.signCallCount, 2);

          // Pre-publish v2 and disable v1, then advance past TTL -> picks v2.
          kms
            ..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/2',
              pem: keyV2.publicJwk.toPublicKeyPem(),
            )
            ..removeKeyVersion('$cryptoKeyName/cryptoKeyVersions/1');
          now = now.add(const Duration(seconds: 301));

          final rotatedJwt = await signer.signClaims(<String, Object?>{'n': 3});
          expect(kms.listCallCount, 2);
          expect(kms.getPublicKeyCallCount, 2);
          expect(kms.signCallCount, 3);
          expect(decodeHeader(rotatedJwt)['kid'], keyV2.kid);
        });
      },
    );

    test(
      'refreshes cached key version immediately when KMS disables cached key',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final keyV1 = TestEcP384KeyPair.testKey1();
        final keyV2 = TestEcP384KeyPair.testKey2();
        var v1Disabled = false;

        final kms =
            FakeCloudKmsService(
              signHandler: (String version, Uint8List data) async {
                if (version.endsWith('/1') && v1Disabled) {
                  throw StateError(
                    'FAILED_PRECONDITION: version 1 is DISABLED',
                  );
                }
                return version.endsWith('/2')
                    ? keyV2.signBytes(data)
                    : keyV1.signBytes(data);
              },
            )..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/1',
              pem: keyV1.publicJwk.toPublicKeyPem(),
            );

        final signer = Es384JwtSigner(
          cloudKms: kms,
          cryptoKeyName: cryptoKeyName,
          cacheTtl: const Duration(seconds: 300),
        );

        await withClock(Clock(() => now), () async {
          final firstJwt = await signer.signClaims(<String, Object?>{'n': 1});
          expect(decodeHeader(firstJwt)['kid'], keyV1.kid);

          kms
            ..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/2',
              pem: keyV2.publicJwk.toPublicKeyPem(),
            )
            ..removeKeyVersion('$cryptoKeyName/cryptoKeyVersions/1');
          v1Disabled = true;
          now = now.add(const Duration(seconds: 10));

          final jwt = await signer.signClaims(<String, Object?>{'n': 2});
          expect(jwt.split('.'), hasLength(3));
          expect(decodeHeader(jwt)['kid'], keyV2.kid);
          expect(kms.listCallCount, 2);

          final keyStore = JsonWebKeyStore()
            ..addKey(keyV2.publicJwk.toJoseKey());
          final payload = await JsonWebSignature.fromCompactSerialization(
            jwt,
          ).getPayload(keyStore, allowedAlgorithms: const <String>['ES384']);
          expect(jsonDecode(payload.stringContent), <String, Object?>{'n': 2});
        });
      },
    );

    test(
      'coalesces concurrent disabled-key refreshes and reuses already-rotated '
      'key without evicting it',
      () async {
        final keyV1 = TestEcP384KeyPair.testKey1();
        final keyV2 = TestEcP384KeyPair.testKey2();
        var v1Disabled = false;
        final allEnteredV1 = Completer<void>();
        final caller3FailGate = Completer<void>();
        var v1FailureCount = 0;

        late final FakeCloudKmsService kms;
        kms =
            FakeCloudKmsService(
              signHandler: (String version, Uint8List data) async {
                if (version.endsWith('/1') && v1Disabled) {
                  final attempt = ++v1FailureCount;
                  if (attempt == 3) {
                    kms.removeKeyVersion('$cryptoKeyName/cryptoKeyVersions/1');
                    allEnteredV1.complete();
                    await caller3FailGate.future;
                    throw StateError('FAILED_PRECONDITION: v1 disabled');
                  }
                  await allEnteredV1.future;
                  throw StateError('FAILED_PRECONDITION: v1 disabled');
                }
                return version.endsWith('/2')
                    ? keyV2.signBytes(data)
                    : keyV1.signBytes(data);
              },
            )..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/1',
              pem: keyV1.publicJwk.toPublicKeyPem(),
            );

        final signer = Es384JwtSigner(
          cloudKms: kms,
          cryptoKeyName: cryptoKeyName,
        );

        await signer.signClaims(<String, Object?>{'n': 0});
        expect(kms.listCallCount, 1);

        kms.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/2',
          pem: keyV2.publicJwk.toPublicKeyPem(),
        );
        v1Disabled = true;

        final f1 = signer.signClaims(<String, Object?>{'n': 1});
        final f2 = signer.signClaims(<String, Object?>{'n': 2});
        final f3 = signer.signClaims(<String, Object?>{'n': 3});

        final jwts12 = await <Future<String>>[f1, f2].wait;
        caller3FailGate.complete();
        final jwt3 = await f3;

        for (final jwt in <String>[...jwts12, jwt3]) {
          expect(decodeHeader(jwt)['kid'], keyV2.kid);
        }
        expect(kms.listCallCount, 2);
      },
    );

    test(
      'rethrows sign error when refreshed key is unchanged or refresh fails',
      () async {
        final keyV1 = TestEcP384KeyPair.testKey1();
        final kms =
            FakeCloudKmsService(
              signHandler: (_, _) async =>
                  throw StateError('transient KMS err'),
            )..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/1',
              pem: keyV1.publicJwk.toPublicKeyPem(),
            );

        final signer = Es384JwtSigner(
          cloudKms: kms,
          cryptoKeyName: cryptoKeyName,
        );

        await expectLater(
          signer.signClaims(<String, Object?>{'n': 1}),
          throwsA(
            isA<StateError>().having(
              (StateError e) => e.message,
              'message',
              'transient KMS err',
            ),
          ),
        );
        expect(kms.signCallCount, 1);
        expect(kms.listCallCount, 2);

        final kms2 = FakeCloudKmsService()
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/1',
            pem: keyV1.publicJwk.toPublicKeyPem(),
          );
        final signer2 = Es384JwtSigner(
          cloudKms: kms2,
          cryptoKeyName: cryptoKeyName,
        );
        kms2.signHandler = (_, _) async {
          kms2.listError = StateError('list failed');
          throw StateError('sign failed');
        };
        await expectLater(
          signer2.signClaims(<String, Object?>{'n': 2}),
          throwsA(
            isA<StateError>().having(
              (StateError e) => e.message,
              'message',
              'sign failed',
            ),
          ),
        );
      },
    );

    test('rejects non-positive ttl and bad signature length', () async {
      final key = TestEcP384KeyPair.testKey1();
      final kms =
          FakeCloudKmsService(signHandler: (_, _) async => Uint8List(32))
            ..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/1',
              pem: key.publicJwk.toPublicKeyPem(),
            );
      final signer = Es384JwtSigner(
        cloudKms: kms,
        cryptoKeyName: cryptoKeyName,
      );

      for (final invalidTtl in const <Duration>[
        Duration.zero,
        Duration(seconds: -10),
        Duration(milliseconds: 500),
      ]) {
        expect(
          () => signer.signJwt(
            issuer: 'dummy-ci',
            audience: 'https://cocoon.example.com/api/v1/partner/callback',
            ttl: invalidTtl,
            data: const <String, Object?>{'uid': 't1'},
          ),
          throwsArgumentError,
          reason: 'invalidTtl=$invalidTtl',
        );
      }

      await expectLater(
        signer.signClaims(<String, Object?>{'iss': 'dummy-ci'}),
        throwsFormatException,
      );
    });
  });
}

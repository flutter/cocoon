// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:jose_plus/jose.dart';
import 'package:test/test.dart';

import '../test_keys.dart';

void main() {
  const cryptoKeyName =
      'projects/flutter-dashboard-dev/locations/global/'
      'keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci';

  group('Ed25519JwtSigner', () {
    test('selects highest numeric key version, omits version claim, '
        'and produces verifiable EdDSA callback JWT', () async {
      final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      final keyV2 = TestEd25519KeyPair.rfc8037();
      final keyV10 = TestEd25519KeyPair.generate();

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
              '$cryptoKeyName/cryptoKeyVersions/2',
              pem: keyV2.publicJwk.toPublicKeyPem(),
            )
            ..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/10',
              pem: keyV10.publicJwk.toPublicKeyPem(),
            );

      final signer = Ed25519JwtSigner(
        cloudKms: kms,
        cryptoKeyName: cryptoKeyName,
      );

      final task = TaskRecord(
        uid: 'task-uid-99',
        slug: 'flutter/flutter',
        branch: 'main',
        pr: 123,
        sha: 'deadbeef',
        status: TaskStatus.succeeded,
        message: 'All 4 mock test suites succeeded.',
        details: const <TaskDetail>[
          TaskDetail(
            name: 'device_1_test_suite_1',
            status: TaskStatus.succeeded,
            url:
                'https://dummy-ci.example.run.app/logs/task-uid-99/device_1_test_suite_1',
          ),
        ],
        taskScheduled: true,
        callbackDelivered: false,
        createdAt: now,
        updatedAt: now,
        completedAt: now,
      );

      final jwt = await withClock(
        Clock.fixed(now),
        () => signer.signCallbackJwt(
          issuer: 'dummy-ci',
          audience: 'https://cocoon.example.com/api/v1/partner/callback',
          ttl: const Duration(seconds: 300),
          task: task,
        ),
      );

      // Numeric ordering must pick version 10 over version 2.
      expect(signedWithVersion, '$cryptoKeyName/cryptoKeyVersions/10');

      final parts = jwt.split('.');
      expect(parts, hasLength(3));
      final header =
          jsonDecode(
                utf8.decode(base64Url.decode(base64Url.normalize(parts[0]))),
              )
              as Map<String, Object?>;
      expect(header, <String, Object>{
        'alg': 'EdDSA',
        'typ': 'JWT',
        'kid': keyV10.kid,
      });

      // Verify signature strictly with jose_plus against keyV10's public JWK.
      final keyStore = JsonWebKeyStore()..addKey(keyV10.publicJwk.toJoseKey());
      final jws = JsonWebSignature.fromCompactSerialization(jwt);
      final payload = await jws.getPayload(
        keyStore,
        allowedAlgorithms: const <String>['EdDSA'],
      );
      final claims = jsonDecode(payload.stringContent) as Map<String, Object?>;

      expect(claims.containsKey('version'), isFalse);
      expect(claims['iss'], 'dummy-ci');
      expect(
        claims['aud'],
        'https://cocoon.example.com/api/v1/partner/callback',
      );
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      expect(claims['iat'], nowSec);
      expect(claims['exp'], nowSec + 300);
      expect(claims['data'], <String, Object?>{
        'uid': 'task-uid-99',
        'status': 'succeeded',
        'message': 'All 4 mock test suites succeeded.',
        'details': <Map<String, Object>>[
          <String, Object>{
            'name': 'device_1_test_suite_1',
            'status': 'succeeded',
            'url':
                'https://dummy-ci.example.run.app/logs/task-uid-99/device_1_test_suite_1',
          },
        ],
      });
    });

    test(
      'caches resolved key version within TTL and refreshes on expiry',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final keyV1 = TestEd25519KeyPair.rfc8037();
        final keyV2 = TestEd25519KeyPair.generate();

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

        final signer = Ed25519JwtSigner(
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

          // Rotate key in KMS and advance past TTL -> reloads version 2.
          kms.putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/2',
            pem: keyV2.publicJwk.toPublicKeyPem(),
          );
          now = now.add(const Duration(seconds: 301));

          final rotatedJwt = await signer.signClaims(<String, Object?>{'n': 3});
          expect(kms.listCallCount, 2);
          expect(kms.getPublicKeyCallCount, 2);
          expect(kms.signCallCount, 3);

          final header =
              jsonDecode(
                    utf8.decode(
                      base64Url.decode(
                        base64Url.normalize(rotatedJwt.split('.')[0]),
                      ),
                    ),
                  )
                  as Map<String, Object?>;
          expect(header['kid'], keyV2.kid);
        });
      },
    );

    test('rejects signing non-terminal task or non-terminal detail', () async {
      final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      final signer = Ed25519JwtSigner(
        cloudKms: FakeCloudKmsService(),
        cryptoKeyName: cryptoKeyName,
      );

      final inProgressTask = TaskRecord.initialFromWebhook(
        const WebhookPayload(
          uid: 'task-1',
          slug: 'flutter/flutter',
          branch: 'main',
          pr: 1,
          sha: 'abc',
        ),
        now: now,
        logUrlBuilder: (String uid, String test) =>
            'https://dummy.example/logs/$uid/$test',
      );

      expect(
        () => signer.signCallbackJwt(
          issuer: 'dummy-ci',
          audience: 'https://cocoon.example.com/api/v1/partner/callback',
          ttl: const Duration(seconds: 300),
          task: inProgressTask,
        ),
        throwsStateError,
      );
    });
  });
}

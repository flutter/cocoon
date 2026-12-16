// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:jose_plus/jose.dart';
import 'package:shelf/shelf.dart';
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

  group('CallbackJwtSigner', () {
    test('selects oldest numeric key version, omits version claim, '
        'and produces verifiable ES384 callback JWT', () async {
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

      final signer = CallbackJwtSigner.fromCloudKms(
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

      // Numeric ordering must pick version 2 over version 10 (not '10' < '2').
      expect(signedWithVersion, '$cryptoKeyName/cryptoKeyVersions/2');

      final parts = jwt.split('.');
      expect(parts, hasLength(3));
      expect(decodeHeader(jwt), <String, Object>{
        'alg': 'ES384',
        'typ': 'JWT',
        'kid': keyV2.kid,
      });

      // Verify signature strictly with jose_plus against keyV2's public JWK.
      final keyStore = JsonWebKeyStore()..addKey(keyV2.publicJwk.toJoseKey());
      final jws = JsonWebSignature.fromCompactSerialization(jwt);
      final payload = await jws.getPayload(
        keyStore,
        allowedAlgorithms: const <String>['ES384'],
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
      'rotation keeps signing with v1 while v2 pre-publishes on /api/v1/jwks',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final keyV1 = TestEcP384KeyPair.testKey1();
        final keyV2 = TestEcP384KeyPair.testKey2();
        final kms =
            FakeCloudKmsService(
              signHandler: (String v, Uint8List d) async =>
                  v.endsWith('/2') ? keyV2.signBytes(d) : keyV1.signBytes(d),
            )..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/1',
              pem: keyV1.publicJwk.toPublicKeyPem(),
            );

        final config = DummyCiConfig(
          serviceBaseUrl: 'https://dummy-ci.example.run.app',
          cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
          cocoonCallbackUrl:
              'https://cocoon.example.com/api/v1/partner/callback',
          jwksCacheTtlSeconds: 300,
        );
        final jwksHandler = JwksHandler(config: config, cloudKms: kms);

        await withClock(Clock(() => now), () async {
          await jwksHandler(
            Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
          );

          // Pre-publish v2 while v1 remains enabled (RFC 610.0002 §9.3).
          now = now.add(const Duration(seconds: 10));
          kms.putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/2',
            pem: keyV2.publicJwk.toPublicKeyPem(),
          );

          // Even a cold signer instance must keep signing with v1 while
          // /api/v1/jwks serves the cached v1 key set.
          final signer = CallbackJwtSigner.fromCloudKms(
            cloudKms: kms,
            cryptoKeyName: cryptoKeyName,
          );
          final task = TaskRecord(
            uid: 'task-rot-1',
            slug: 'flutter/flutter',
            branch: 'main',
            pr: 1,
            sha: 'abc',
            status: TaskStatus.succeeded,
            message: 'ok',
            details: const <TaskDetail>[
              TaskDetail(
                name: 'suite_1',
                status: TaskStatus.succeeded,
                url: 'https://dummy-ci.example.run.app/logs/task-rot-1/suite_1',
              ),
            ],
            taskScheduled: true,
            callbackDelivered: false,
            createdAt: now,
            updatedAt: now,
            completedAt: now,
          );
          final jwt = await signer.signCallbackJwt(
            issuer: 'dummy-ci',
            audience: 'https://cocoon.example.com/api/v1/partner/callback',
            ttl: const Duration(seconds: 300),
            task: task,
          );
          expect(decodeHeader(jwt)['kid'], keyV1.kid);
        });
      },
    );

    test(
      'rejects non-positive ttl and non-terminal task or detail statuses',
      () async {
        final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final key = TestEcP384KeyPair.testKey1();
        final kms = FakeCloudKmsService()
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/1',
            pem: key.publicJwk.toPublicKeyPem(),
          );
        final signer = CallbackJwtSigner.fromCloudKms(
          cloudKms: kms,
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

        final mixedTask = TaskRecord(
          uid: 'task-mixed',
          slug: 'flutter/flutter',
          branch: 'main',
          pr: 1,
          sha: 'abc',
          status: TaskStatus.succeeded,
          message: 'done',
          details: const <TaskDetail>[
            TaskDetail(
              name: 'suite_1',
              status: TaskStatus.inProgress,
              url: 'https://dummy.example/logs/task-mixed/suite_1',
            ),
          ],
          taskScheduled: true,
          callbackDelivered: false,
          createdAt: now,
          updatedAt: now,
          completedAt: now,
        );

        expect(
          () => signer.signCallbackJwt(
            issuer: 'dummy-ci',
            audience: 'https://cocoon.example.com/api/v1/partner/callback',
            ttl: const Duration(seconds: 300),
            task: mixedTask,
          ),
          throwsStateError,
        );

        final terminalTask = mixedTask.copyWith(
          details: const <TaskDetail>[
            TaskDetail(
              name: 'suite_1',
              status: TaskStatus.succeeded,
              url: 'https://dummy.example/logs/task-mixed/suite_1',
            ),
          ],
        );

        for (final invalidTtl in const <Duration>[
          Duration.zero,
          Duration(seconds: -10),
          Duration(milliseconds: 500),
        ]) {
          expect(
            () => signer.signCallbackJwt(
              issuer: 'dummy-ci',
              audience: 'https://cocoon.example.com/api/v1/partner/callback',
              ttl: invalidTtl,
              task: terminalTask,
            ),
            throwsArgumentError,
            reason: 'invalidTtl=$invalidTtl',
          );
        }
      },
    );
  });
}

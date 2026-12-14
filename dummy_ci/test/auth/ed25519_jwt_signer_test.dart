// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:jose_plus/jose.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_keys.dart';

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

  group('Ed25519JwtSigner', () {
    test('selects oldest numeric key version, omits version claim, '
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
              '$cryptoKeyName/cryptoKeyVersions/10',
              pem: keyV10.publicJwk.toPublicKeyPem(),
            )
            ..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/2',
              pem: keyV2.publicJwk.toPublicKeyPem(),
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

      // Numeric ordering must pick version 2 over version 10 (not '10' < '2').
      expect(signedWithVersion, '$cryptoKeyName/cryptoKeyVersions/2');

      final parts = jwt.split('.');
      expect(parts, hasLength(3));
      expect(decodeHeader(jwt), <String, Object>{
        'alg': 'EdDSA',
        'typ': 'JWT',
        'kid': keyV2.kid,
      });

      // Verify signature strictly with jose_plus against keyV2's public JWK.
      final keyStore = JsonWebKeyStore()..addKey(keyV2.publicJwk.toJoseKey());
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
      'rotation keeps signing with v1 while v2 pre-publishes on /api/v1/jwks',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final keyV1 = TestEd25519KeyPair.rfc8037();
        final keyV2 = TestEd25519KeyPair.generate();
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
          final signer = Ed25519JwtSigner(
            cloudKms: kms,
            cryptoKeyName: cryptoKeyName,
          );
          final jwt = await signer.signClaims(<String, Object?>{
            'iss': 'dummy-ci',
          });
          expect(decodeHeader(jwt)['kid'], keyV1.kid);
        });
      },
    );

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
        final keyV1 = TestEd25519KeyPair.rfc8037();
        final keyV2 = TestEd25519KeyPair.generate();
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

        final signer = Ed25519JwtSigner(
          cloudKms: kms,
          cryptoKeyName: cryptoKeyName,
          cacheTtl: const Duration(seconds: 300),
        );

        await withClock(Clock(() => now), () async {
          final firstJwt = await signer.signClaims(<String, Object?>{'n': 1});
          expect(decodeHeader(firstJwt)['kid'], keyV1.kid);

          // Disable v1 after v2 is enabled, well within the 5m cache TTL.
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

          // Verify signature against keyV2's public JWK.
          final keyStore = JsonWebKeyStore()
            ..addKey(keyV2.publicJwk.toJoseKey());
          final payload = await JsonWebSignature.fromCompactSerialization(
            jwt,
          ).getPayload(keyStore, allowedAlgorithms: const <String>['EdDSA']);
          expect(jsonDecode(payload.stringContent), <String, Object?>{'n': 2});
        });
      },
    );

    test(
      'coalesces concurrent disabled-key refreshes and reuses already-rotated '
      'key without evicting it',
      () async {
        final keyV1 = TestEd25519KeyPair.rfc8037();
        final keyV2 = TestEd25519KeyPair.generate();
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
                    // Caller 3 fails after cache has already rotated to v2.
                    await caller3FailGate.future;
                    throw StateError('FAILED_PRECONDITION: v1 disabled');
                  }
                  await allEnteredV1.future;
                  // Callers 1 and 2 fail concurrently while refresh runs.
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

        final signer = Ed25519JwtSigner(
          cloudKms: kms,
          cryptoKeyName: cryptoKeyName,
        );

        // Warm cache with v1.
        await signer.signClaims(<String, Object?>{'n': 0});
        expect(kms.listCallCount, 1);

        // Pre-publish v2; v1 will be disabled as soon as all 3 concurrent
        // callers enter KMS sign with cached v1.
        kms.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/2',
          pem: keyV2.publicJwk.toPublicKeyPem(),
        );
        v1Disabled = true;

        final f1 = signer.signClaims(<String, Object?>{'n': 1});
        final f2 = signer.signClaims(<String, Object?>{'n': 2});
        final f3 = signer.signClaims(<String, Object?>{'n': 3});

        final jwts12 = await [f1, f2].wait;
        // Release caller 3 after v2 is already cached -> must reuse peek.
        caller3FailGate.complete();
        final jwt3 = await f3;

        for (final jwt in <String>[...jwts12, jwt3]) {
          expect(decodeHeader(jwt)['kid'], keyV2.kid);
        }
        // Only ONE rotation list call (initial 1 + single coalesced refresh 1).
        expect(kms.listCallCount, 2);
      },
    );

    test(
      'rethrows sign error when refreshed key is unchanged or refresh fails',
      () async {
        final keyV1 = TestEd25519KeyPair.rfc8037();
        final kms =
            FakeCloudKmsService(
              signHandler: (_, _) async =>
                  throw StateError('transient KMS err'),
            )..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/1',
              pem: keyV1.publicJwk.toPublicKeyPem(),
            );

        final signer = Ed25519JwtSigner(
          cloudKms: kms,
          cryptoKeyName: cryptoKeyName,
        );

        // Same version returned on refresh -> does not re-attempt sign.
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

        // Refresh itself fails (no enabled versions) -> rethrows original sign
        // error.
        kms.removeKeyVersion('$cryptoKeyName/cryptoKeyVersions/1');
        // Re-seed cached key first via another signer.
        final kms2 =
            FakeCloudKmsService(
              signHandler: (_, _) async => throw StateError('sign failed'),
            )..putKeyVersion(
              '$cryptoKeyName/cryptoKeyVersions/1',
              pem: keyV1.publicJwk.toPublicKeyPem(),
            );
        final signer2 = Ed25519JwtSigner(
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

    test(
      'rejects non-positive ttl, non-terminal task/detail, and bad signature '
      'length',
      () async {
        final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final key = TestEd25519KeyPair.rfc8037();
        final kms =
            FakeCloudKmsService(signHandler: (_, _) async => Uint8List(32))
              ..putKeyVersion(
                '$cryptoKeyName/cryptoKeyVersions/1',
                pem: key.publicJwk.toPublicKeyPem(),
              );
        final signer = Ed25519JwtSigner(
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

        await expectLater(
          signer.signClaims(<String, Object?>{'iss': 'dummy-ci'}),
          throwsFormatException,
        );
      },
    );
  });
}

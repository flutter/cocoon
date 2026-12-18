// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  const cryptoKeyName =
      'projects/flutter-dashboard/locations/global/'
      'keyRings/cocoon-jwks/cryptoKeys/pluggable-ci';
  const version1 = '$cryptoKeyName/cryptoKeyVersions/1';
  const version2 = '$cryptoKeyName/cryptoKeyVersions/2';
  const version10 = '$cryptoKeyName/cryptoKeyVersions/10';

  group('FakeCloudKmsService', () {
    test('constructor seeds valid initial versions', () async {
      final fake = FakeCloudKmsService(
        versions: const <String, FakeKmsKeyVersion>{
          version1: FakeKmsKeyVersion(pem: kTestEcP384PublicKeyPem),
        },
      );
      expect(
        await fake.listEnabledEcP384KeyVersionNames(cryptoKeyName),
        <String>[version1],
      );
      expect(await fake.getPublicKeyPem(version1), kTestEcP384PublicKeyPem);
      expect(fake.listCallCount, 1);
      expect(fake.getPublicKeyCallCount, 1);
    });

    test('rejects invalid version names in constructor and putKeyVersion', () {
      expect(
        () => FakeCloudKmsService(
          versions: const <String, FakeKmsKeyVersion>{
            '$cryptoKeyName/cryptoKeyVersions/0': FakeKmsKeyVersion(
              pem: kTestEcP384PublicKeyPem,
            ),
          },
        ),
        throwsFormatException,
      );

      final fake = FakeCloudKmsService();
      expect(
        () => fake.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/3/extra',
          pem: kTestEcP384PublicKeyPem,
        ),
        throwsFormatException,
      );
      expect(
        () => fake.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/abc',
          pem: kTestEcP384PublicKeyPem,
        ),
        throwsFormatException,
      );
    });

    test(
      'listEnabledEcP384KeyVersionNames filters and sorts versions numerically',
      () async {
        final fake = FakeCloudKmsService()
          ..putKeyVersion(version10, pem: kTestEcP384PublicKeyPem)
          ..putKeyVersion(version2, pem: kTestEcP384PublicKeyPem)
          ..putKeyVersion(version1, pem: kTestEcP384PublicKeyPem)
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/3',
            pem: kTestEcP384PublicKeyPem,
            state: 'DISABLED',
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/4',
            pem: kTestEcP384PublicKeyPem,
            algorithm: 'EC_SIGN_ED25519',
          )
          ..putKeyVersion(
            'projects/other/locations/global/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1',
            pem: kTestEcP384PublicKeyPem,
          );

        expect(
          await fake.listEnabledEcP384KeyVersionNames(cryptoKeyName),
          <String>[version1, version2, version10],
        );

        fake.removeKeyVersion(version2);
        expect(
          await fake.listEnabledEcP384KeyVersionNames(cryptoKeyName),
          <String>[version1, version10],
        );

        fake.clear();
        expect(
          await fake.listEnabledEcP384KeyVersionNames(cryptoKeyName),
          isEmpty,
        );

        await expectLater(
          fake.listEnabledEcP384KeyVersionNames('invalid/key'),
          throwsFormatException,
        );

        fake.listError = StateError('boom');
        await expectLater(
          fake.listEnabledEcP384KeyVersionNames(cryptoKeyName),
          throwsStateError,
        );
      },
    );

    test(
      'getPublicKeyPem validates version name, existence, state, algorithm, and non-blank PEM',
      () async {
        const disabledVersion = '$cryptoKeyName/cryptoKeyVersions/3';
        const destroyedVersion = '$cryptoKeyName/cryptoKeyVersions/4';
        const pendingVersion = '$cryptoKeyName/cryptoKeyVersions/5';
        final fake = FakeCloudKmsService()
          ..putKeyVersion(version1, pem: kTestEcP384PublicKeyPem)
          ..putKeyVersion(
            version2,
            pem: kTestEcP384PublicKeyPem,
            algorithm: 'EC_SIGN_ED25519',
          )
          ..putKeyVersion(
            disabledVersion,
            pem: kTestEcP384PublicKeyPem,
            state: 'DISABLED',
          )
          ..putKeyVersion(
            destroyedVersion,
            pem: kTestEcP384PublicKeyPem,
            state: 'DESTROYED',
          )
          ..putKeyVersion(
            pendingVersion,
            pem: kTestEcP384PublicKeyPem,
            state: 'PENDING_GENERATION',
          )
          ..putKeyVersion(version10, pem: '   ');

        expect(await fake.getPublicKeyPem(version1), kTestEcP384PublicKeyPem);
        expect(
          await fake.getPublicKeyPem(disabledVersion),
          kTestEcP384PublicKeyPem,
        );

        await expectLater(
          fake.getPublicKeyPem('invalid/version'),
          throwsFormatException,
        );
        await expectLater(
          fake.getPublicKeyPem('$cryptoKeyName/cryptoKeyVersions/99'),
          throwsStateError,
        );
        await expectLater(
          fake.getPublicKeyPem(destroyedVersion),
          throwsStateError,
        );
        await expectLater(
          fake.getPublicKeyPem(pendingVersion),
          throwsStateError,
        );
        await expectLater(
          fake.getPublicKeyPem(version2),
          throwsFormatException,
        );
        await expectLater(
          fake.getPublicKeyPem(version10),
          throwsFormatException,
        );

        fake.getPublicKeyError = StateError('boom');
        await expectLater(fake.getPublicKeyPem(version1), throwsStateError);
      },
    );

    test(
      'asymmetricSign enforces version state, algorithm, non-empty payload, and 96-byte signature length',
      () async {
        final fake = FakeCloudKmsService()
          ..putKeyVersion(
            version1,
            pem: kTestEcP384PublicKeyPem,
            state: 'DISABLED',
          )
          ..putKeyVersion(
            version2,
            pem: kTestEcP384PublicKeyPem,
            algorithm: 'EC_SIGN_ED25519',
          )
          ..putKeyVersion(version10, pem: kTestEcP384PublicKeyPem);

        await expectLater(
          fake.asymmetricSign('invalid/version', Uint8List.fromList(<int>[1])),
          throwsFormatException,
        );
        await expectLater(
          fake.asymmetricSign(version10, Uint8List(0)),
          throwsArgumentError,
        );
        await expectLater(
          fake.asymmetricSign(
            '$cryptoKeyName/cryptoKeyVersions/99',
            Uint8List.fromList(<int>[1, 2, 3]),
          ),
          throwsStateError,
        );
        await expectLater(
          fake.asymmetricSign(version1, Uint8List.fromList(<int>[1, 2, 3])),
          throwsStateError,
        );
        await expectLater(
          fake.asymmetricSign(version2, Uint8List.fromList(<int>[1, 2, 3])),
          throwsFormatException,
        );

        final defaultSig = await fake.asymmetricSign(
          version10,
          Uint8List.fromList(<int>[1, 2, 3]),
        );
        expect(defaultSig, hasLength(kEcP384SignatureLength));

        final expectedCustomSig = Uint8List.fromList(
          List<int>.generate(kEcP384SignatureLength, (int i) => i),
        );
        final customFake = FakeCloudKmsService(
          signHandler: (_, _) async => expectedCustomSig,
        )..putKeyVersion(version10, pem: kTestEcP384PublicKeyPem);
        expect(
          await customFake.asymmetricSign(
            version10,
            Uint8List.fromList(<int>[1]),
          ),
          expectedCustomSig,
        );
        expect(customFake.signCallCount, 1);

        final shortHandlerFake = FakeCloudKmsService(
          signHandler: (_, _) async => Uint8List(64),
        )..putKeyVersion(version10, pem: kTestEcP384PublicKeyPem);
        await expectLater(
          shortHandlerFake.asymmetricSign(
            version10,
            Uint8List.fromList(<int>[1]),
          ),
          throwsFormatException,
        );
      },
    );

    test(
      'tracks call counts for list, getPublicKey, and sign across calls',
      () async {
        final fake = FakeCloudKmsService()
          ..putKeyVersion(version1, pem: kTestEcP384PublicKeyPem);
        expect(fake.listCallCount, 0);
        expect(fake.getPublicKeyCallCount, 0);
        expect(fake.signCallCount, 0);

        await expectLater(
          fake.listEnabledEcP384KeyVersionNames('invalid/key'),
          throwsFormatException,
        );
        expect(fake.listCallCount, 1);
        await fake.listEnabledEcP384KeyVersionNames(cryptoKeyName);
        expect(fake.listCallCount, 2);

        await expectLater(
          fake.getPublicKeyPem('invalid/version'),
          throwsFormatException,
        );
        expect(fake.getPublicKeyCallCount, 1);
        await fake.getPublicKeyPem(version1);
        expect(fake.getPublicKeyCallCount, 2);

        await expectLater(
          fake.asymmetricSign('invalid/version', Uint8List.fromList(<int>[1])),
          throwsFormatException,
        );
        expect(fake.signCallCount, 1);
        await fake.asymmetricSign(version1, Uint8List.fromList(<int>[1]));
        expect(fake.signCallCount, 2);
      },
    );

    test(
      'signError throws on sign and close is idempotent and blocks RPCs',
      () async {
        final fake = FakeCloudKmsService()
          ..putKeyVersion(version1, pem: kTestEcP384PublicKeyPem)
          ..signError = StateError('kms sign down');

        await expectLater(
          fake.asymmetricSign(version1, Uint8List.fromList(<int>[1])),
          throwsStateError,
        );
        expect(fake.signCallCount, 1);
        fake.signError = null;

        fake
          ..close()
          ..close();
        expect(fake.closed, isTrue);
        await expectLater(
          fake.listEnabledEcP384KeyVersionNames(cryptoKeyName),
          throwsStateError,
        );
        await expectLater(fake.getPublicKeyPem(version1), throwsStateError);
        await expectLater(
          fake.asymmetricSign(version1, Uint8List.fromList(<int>[1])),
          throwsStateError,
        );
        expect(fake.listCallCount, 0);
        expect(fake.getPublicKeyCallCount, 0);
        expect(fake.signCallCount, 1);
      },
    );
  });
}

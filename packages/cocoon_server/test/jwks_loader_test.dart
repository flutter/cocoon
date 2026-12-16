// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math';
import 'dart:typed_data';

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:cocoon_server/jwks_loader.dart';
import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:test/test.dart';

void main() {
  const cryptoKeyName =
      'projects/flutter-dashboard/locations/global/'
      'keyRings/cocoon-jwks/cryptoKeys/pluggable-ci';

  group('loadCloudKmsJwks', () {
    late FakeCloudKmsService cloudKms;
    late EcP384PublicJwk jwk1;
    late EcP384PublicJwk jwk2;

    setUp(() {
      cloudKms = FakeCloudKmsService();
      jwk1 = EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem);
      jwk2 = EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem2);
    });

    test(
      'returns null when no enabled EC_SIGN_P384_SHA384 versions exist',
      () async {
        cloudKms
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/1',
            pem: kTestEcP384PublicKeyPem,
            state: 'DISABLED',
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/2',
            pem: kTestEcP384PublicKeyPem,
            algorithm: 'EC_SIGN_ED25519',
          );

        final loaded = await loadCloudKmsJwks(
          cloudKms: cloudKms,
          cryptoKeyName: cryptoKeyName,
        );
        expect(loaded, isNull);
      },
    );

    test('loads, deduplicates, and preserves numeric version order', () async {
      cloudKms
        ..putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/10',
          pem: kTestEcP384PublicKeyPem2,
        )
        ..putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/1',
          pem: kTestEcP384PublicKeyPem,
        )
        ..putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/2',
          pem: kTestEcP384PublicKeyPem,
        );

      final loaded = await loadCloudKmsJwks(
        cloudKms: cloudKms,
        cryptoKeyName: cryptoKeyName,
      );
      expect(loaded, isNotNull);
      expect(loaded!.isComplete, isTrue);
      expect(loaded.failures, isEmpty);
      expect(loaded.keys, <EcP384PublicJwk>[jwk1, jwk2]);
      expect(loaded.toJson(), <String, Object>{
        'keys': <Map<String, Object>>[jwk1.toJson(), jwk2.toJson()],
      });
    });

    test(
      'bounds concurrent getPublicKeyPem fan-out to maxConcurrency',
      () async {
        for (var i = 1; i <= 12; i++) {
          cloudKms.putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/$i',
            pem: i.isOdd ? kTestEcP384PublicKeyPem : kTestEcP384PublicKeyPem2,
          );
        }
        final trackingKms = _TrackingCloudKmsService(
          cloudKms,
          onGetPublicKey: (_) =>
              Future<void>.delayed(const Duration(milliseconds: 5)),
        );

        final loaded = await loadCloudKmsJwks(
          cloudKms: trackingKms,
          cryptoKeyName: cryptoKeyName,
          maxConcurrency: 4,
        );
        expect(loaded, isNotNull);
        expect(loaded!.isComplete, isTrue);
        expect(trackingKms.getPublicKeyCalls, 12);
        expect(trackingKms.maxInFlightGetPublicKey, equals(4));
      },
    );

    test('strict mode propagates individual version failures', () async {
      cloudKms
        ..putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/1',
          pem: kTestEcP384PublicKeyPem,
        )
        ..putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/2',
          pem: 'not-a-valid-pem',
        );

      await expectLater(
        loadCloudKmsJwks(
          cloudKms: cloudKms,
          cryptoKeyName: cryptoKeyName,
          allowPartialResults: false,
        ),
        throwsFormatException,
      );
    });

    test(
      'partial mode serves healthy keys with isComplete=false and throws when all fail',
      () async {
        cloudKms
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/1',
            pem: kTestEcP384PublicKeyPem,
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/2',
            pem: 'not-a-valid-pem',
          );

        final reported = <JwksKeyLoadFailure>[];
        final partial = await loadCloudKmsJwks(
          cloudKms: cloudKms,
          cryptoKeyName: cryptoKeyName,
          allowPartialResults: true,
          onFailure: reported.add,
        );
        expect(partial, isNotNull);
        expect(partial!.isComplete, isFalse);
        expect(partial.keys, <EcP384PublicJwk>[jwk1]);
        expect(partial.failures, hasLength(1));
        expect(reported, hasLength(1));
        expect(
          partial.failures.single,
          isA<JwksKeyLoadFailure>()
              .having(
                (JwksKeyLoadFailure f) => f.versionName,
                'versionName',
                '$cryptoKeyName/cryptoKeyVersions/2',
              )
              .having(
                (JwksKeyLoadFailure f) => f.error,
                'error',
                isA<FormatException>(),
              ),
        );

        reported.clear();
        cloudKms
          ..removeKeyVersion('$cryptoKeyName/cryptoKeyVersions/1')
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/3',
            pem: 'also-invalid',
          );
        await expectLater(
          loadCloudKmsJwks(
            cloudKms: cloudKms,
            cryptoKeyName: cryptoKeyName,
            allowPartialResults: true,
            onFailure: reported.add,
          ),
          throwsA(
            isA<StateError>().having(
              (StateError e) => e.message,
              'message',
              contains('$cryptoKeyName/cryptoKeyVersions/2'),
            ),
          ),
        );
        expect(reported.map((JwksKeyLoadFailure f) => f.versionName), <String>[
          '$cryptoKeyName/cryptoKeyVersions/2',
          '$cryptoKeyName/cryptoKeyVersions/3',
        ]);
      },
    );

    test('rejects maxConcurrency < 1', () async {
      await expectLater(
        loadCloudKmsJwks(
          cloudKms: cloudKms,
          cryptoKeyName: cryptoKeyName,
          maxConcurrency: 0,
        ),
        throwsRangeError,
      );
    });
  });
}

final class _TrackingCloudKmsService implements CloudKmsService {
  _TrackingCloudKmsService(this._inner, {this.onGetPublicKey});

  final CloudKmsService _inner;
  final Future<void> Function(String versionName)? onGetPublicKey;

  int getPublicKeyCalls = 0;
  int _inFlight = 0;
  int maxInFlightGetPublicKey = 0;

  @override
  Future<List<String>> listEnabledEcP384KeyVersionNames(String cryptoKeyName) =>
      _inner.listEnabledEcP384KeyVersionNames(cryptoKeyName);

  @override
  Future<String> getPublicKeyPem(String keyVersionName) async {
    getPublicKeyCalls++;
    _inFlight++;
    maxInFlightGetPublicKey = max(maxInFlightGetPublicKey, _inFlight);
    try {
      await onGetPublicKey?.call(keyVersionName);
      return await _inner.getPublicKeyPem(keyVersionName);
    } finally {
      _inFlight--;
    }
  }

  @override
  Future<Uint8List> asymmetricSign(String keyVersionName, Uint8List data) =>
      _inner.asymmetricSign(keyVersionName, data);

  @override
  void close() => _inner.close();
}

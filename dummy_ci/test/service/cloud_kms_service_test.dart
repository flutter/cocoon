// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:googleapis/cloudkms/v1.dart' as kms;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  const cryptoKeyName =
      'projects/flutter-dashboard-dev/locations/global/'
      'keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci';
  const version1 = '$cryptoKeyName/cryptoKeyVersions/1';
  const version2 = '$cryptoKeyName/cryptoKeyVersions/2';
  const version3 = '$cryptoKeyName/cryptoKeyVersions/3';
  const version10 = '$cryptoKeyName/cryptoKeyVersions/10';
  const rfcPublicPem = kTestEd25519PublicKeyPem;

  Matcher throwsFormatExceptionContaining(String substring) {
    return throwsA(
      isA<FormatException>().having(
        (FormatException e) => e.message,
        'message',
        contains(substring),
      ),
    );
  }

  Matcher throwsStateErrorContaining(String substring) {
    return throwsA(
      isA<StateError>().having(
        (StateError e) => e.message,
        'message',
        contains(substring),
      ),
    );
  }

  group('CloudKmsService', () {
    test('validates CryptoKey and CryptoKeyVersion resource names', () {
      expect(CloudKmsService.isValidCryptoKeyName(cryptoKeyName), isTrue);
      expect(CloudKmsService.isValidCryptoKeyName(version1), isFalse);
      expect(CloudKmsService.isValidCryptoKeyName(''), isFalse);
      expect(
        CloudKmsService.isValidCryptoKeyName('projects/../locations/global'),
        isFalse,
      );

      expect(CloudKmsService.isValidCryptoKeyVersionName(version1), isTrue);
      expect(
        CloudKmsService.isValidCryptoKeyVersionName(cryptoKeyName),
        isFalse,
      );
      expect(CloudKmsService.isValidCryptoKeyVersionName(''), isFalse);
      expect(
        CloudKmsService.isValidCryptoKeyVersionName(
          '$cryptoKeyName/cryptoKeyVersions/0',
        ),
        isFalse,
      );
      expect(
        CloudKmsService.isValidCryptoKeyVersionName(
          '$cryptoKeyName/cryptoKeyVersions/-1',
        ),
        isFalse,
      );
      expect(
        CloudKmsService.isValidCryptoKeyVersionName(
          '$cryptoKeyName/cryptoKeyVersions/abc',
        ),
        isFalse,
      );
    });

    test('selectLatestKeyVersionName compares version IDs numerically', () {
      expect(
        CloudKmsService.selectLatestKeyVersionName(<String>[
          version2,
          version10,
          version1,
          version3,
        ]),
        version10,
      );
      expect(
        CloudKmsService.selectLatestKeyVersionName(<String>[version2]),
        version2,
      );
      expect(
        () => CloudKmsService.selectLatestKeyVersionName(const <String>[]),
        throwsStateErrorContaining('No enabled'),
      );
      expect(
        () => CloudKmsService.selectLatestKeyVersionName(<String>[
          '$cryptoKeyName/cryptoKeyVersions/abc',
        ]),
        throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
      );
      expect(
        () => CloudKmsService.selectLatestKeyVersionName(<String>[
          '$cryptoKeyName/cryptoKeyVersions/999999999999999999999999999999',
        ]),
        throwsFormatExceptionContaining('expected positive integer'),
      );
      expect(
        () => CloudKmsService.selectLatestKeyVersionName(<String>[
          'invalid/version',
        ]),
        throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
      );
    });

    test('selectOldestKeyVersionName compares version IDs numerically', () {
      expect(
        CloudKmsService.selectOldestKeyVersionName(<String>[
          version2,
          version10,
          version1,
          version3,
        ]),
        version1,
      );
      expect(
        CloudKmsService.selectOldestKeyVersionName(<String>[
          version10,
          version2,
        ]),
        version2,
      );
      expect(
        () => CloudKmsService.selectOldestKeyVersionName(const <String>[]),
        throwsStateErrorContaining('No enabled'),
      );
      expect(
        () => CloudKmsService.selectOldestKeyVersionName(<String>[
          'invalid/version',
        ]),
        throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
      );
    });

    test(
      'listEnabledEd25519KeyVersionNames paginates and filters versions',
      () async {
        var requestCount = 0;
        final mockClient = MockClient((http.Request request) async {
          requestCount++;
          expect(request.method, 'GET');
          expect(request.url.path, '/v1/$cryptoKeyName/cryptoKeyVersions');
          expect(
            request.url.queryParameters['filter'],
            'state=ENABLED AND algorithm=EC_SIGN_ED25519',
          );

          if (request.url.queryParameters['pageToken'] == null) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'cryptoKeyVersions': <Map<String, Object?>>[
                  <String, Object?>{
                    'name': version1,
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_ED25519',
                  },
                  <String, Object?>{
                    'name': version2,
                    'state': 'DISABLED',
                    'algorithm': 'EC_SIGN_ED25519',
                  },
                ],
                'nextPageToken': 'page-2',
              }),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }

          expect(request.url.queryParameters['pageToken'], 'page-2');
          return http.Response(
            jsonEncode(<String, Object?>{
              'cryptoKeyVersions': <Map<String, Object?>>[
                <String, Object?>{
                  'name': version3,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_ED25519',
                },
                <String, Object?>{
                  'name': '$cryptoKeyName/cryptoKeyVersions/4',
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_P256_SHA256',
                },
              ],
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });

        final service = CloudKmsService.fromApi(kms.CloudKMSApi(mockClient));
        final versions = await service.listEnabledEd25519KeyVersionNames(
          cryptoKeyName,
        );

        expect(requestCount, 2);
        expect(versions, <String>[version1, version3]);
        service.close();
      },
    );

    test(
      'listEnabledEd25519KeyVersionNames rejects repeating or excessive pages',
      () async {
        final cyclicClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'cryptoKeyVersions': <Map<String, Object?>>[
                <String, Object?>{
                  'name': version1,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_ED25519',
                },
              ],
              'nextPageToken': 'stuck-token',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final cyclicService = CloudKmsService.fromApi(
          kms.CloudKMSApi(cyclicClient),
        );
        await expectLater(
          cyclicService.listEnabledEd25519KeyVersionNames(cryptoKeyName),
          throwsFormatExceptionContaining('repeated nextPageToken'),
        );

        var pageCounter = 0;
        final endlessClient = MockClient((_) async {
          pageCounter++;
          return http.Response(
            jsonEncode(<String, Object?>{
              'cryptoKeyVersions': const <Map<String, Object?>>[],
              'nextPageToken': 'page-$pageCounter',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final endlessService = CloudKmsService.fromApi(
          kms.CloudKMSApi(endlessClient),
        );
        await expectLater(
          endlessService.listEnabledEd25519KeyVersionNames(cryptoKeyName),
          throwsFormatExceptionContaining('exceeded'),
        );
      },
    );

    test(
      'listEnabledEd25519KeyVersionNames, getPublicKeyPem, and asymmetricSign '
      'reject invalid resource names',
      () async {
        final service = CloudKmsService.fromApi(
          kms.CloudKMSApi(
            MockClient((_) async => throw StateError('Unreachable')),
          ),
        );
        await expectLater(
          service.listEnabledEd25519KeyVersionNames('invalid/key'),
          throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKey'),
        );
        await expectLater(
          service.getPublicKeyPem('bad/name'),
          throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
        );
        await expectLater(
          service.asymmetricSign('bad/name', Uint8List(3)),
          throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
        );
      },
    );

    test('getPublicKeyPem returns SPKI PEM for Ed25519 key version', () async {
      final mockClient = MockClient((http.Request request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/v1/$version1/publicKey');
        return http.Response(
          jsonEncode(<String, Object?>{
            'name': version1,
            'pem': rfcPublicPem,
            'algorithm': 'EC_SIGN_ED25519',
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final service = CloudKmsService.fromApi(kms.CloudKMSApi(mockClient));
      final pem = await service.getPublicKeyPem(version1);
      expect(pem, rfcPublicPem);
    });

    test(
      'getPublicKeyPem rejects mismatched name, wrong algorithm, or empty PEM',
      () async {
        final mismatchClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'name': version2,
              'pem': rfcPublicPem,
              'algorithm': 'EC_SIGN_ED25519',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final mismatchService = CloudKmsService.fromApi(
          kms.CloudKMSApi(mismatchClient),
        );
        await expectLater(
          mismatchService.getPublicKeyPem(version1),
          throwsFormatExceptionContaining('mismatched key version'),
        );

        final nonEdClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'pem': rfcPublicPem,
              'algorithm': 'EC_SIGN_P256_SHA256',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final nonEdService = CloudKmsService.fromApi(
          kms.CloudKMSApi(nonEdClient),
        );
        await expectLater(
          nonEdService.getPublicKeyPem(version1),
          throwsFormatExceptionContaining('EC_SIGN_ED25519'),
        );

        final emptyPemClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'pem': '',
              'algorithm': 'EC_SIGN_ED25519',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final emptyPemService = CloudKmsService.fromApi(
          kms.CloudKMSApi(emptyPemClient),
        );
        await expectLater(
          emptyPemService.getPublicKeyPem(version1),
          throwsFormatExceptionContaining('empty public key PEM'),
        );
      },
    );

    test(
      'asymmetricSign sends raw base64 data and decodes 64-byte signature',
      () async {
        final expectedSig = Uint8List.fromList(
          List<int>.generate(64, (i) => i),
        );
        final payload = utf8.encode('header.payload');

        final mockClient = MockClient((http.Request request) async {
          expect(request.method, 'POST');
          expect(request.url.path, '/v1/$version1:asymmetricSign');
          final body = jsonDecode(request.body) as Map<String, Object?>;
          expect(body['data'], base64Encode(payload));
          expect(body.containsKey('digest'), isFalse);

          return http.Response(
            jsonEncode(<String, Object?>{
              'name': version1,
              'signature': base64Encode(expectedSig),
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });

        final service = CloudKmsService.fromApi(kms.CloudKMSApi(mockClient));
        final sig = await service.asymmetricSign(version1, payload);
        expect(sig, expectedSig);
      },
    );

    test(
      'asymmetricSign rejects mismatched name, empty signature, and bad length',
      () async {
        final mismatchClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'name': version2,
              'signature': base64Encode(Uint8List(64)),
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final mismatchService = CloudKmsService.fromApi(
          kms.CloudKMSApi(mismatchClient),
        );
        await expectLater(
          mismatchService.asymmetricSign(
            version1,
            utf8.encode('header.payload'),
          ),
          throwsFormatExceptionContaining('mismatched key version'),
        );

        final emptySigClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{'signature': ''}),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final emptySigService = CloudKmsService.fromApi(
          kms.CloudKMSApi(emptySigClient),
        );
        await expectLater(
          emptySigService.asymmetricSign(version1, Uint8List(3)),
          throwsFormatExceptionContaining('empty signature'),
        );

        final badLenClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'signature': base64Encode(Uint8List(32)),
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final badLenService = CloudKmsService.fromApi(
          kms.CloudKMSApi(badLenClient),
        );
        await expectLater(
          badLenService.asymmetricSign(version1, Uint8List(3)),
          throwsFormatExceptionContaining('64-byte'),
        );
      },
    );

    test('ADC-backed CloudKmsService.close() is idempotent', () async {
      final mockClient = MockClient((http.Request request) async {
        if (request.url.path.endsWith('/scopes')) {
          return http.Response(kms.CloudKMSApi.cloudkmsScope, 200);
        }
        if (request.url.path.endsWith('/universe-domain')) {
          return http.Response('googleapis.com', 200);
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'access_token': 'fake-token',
            'expires_in': 3600,
            'token_type': 'Bearer',
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });
      final service = await CloudKmsService.fromApplicationDefaultCredentials(
        baseClient: mockClient,
      );
      service.close();
      expect(service.close, returnsNormally);
    });
  });

  group('FakeCloudKmsService', () {
    test('lists enabled Ed25519 keys, fetches PEM, and signs', () async {
      final fake = FakeCloudKmsService()
        ..putKeyVersion(version1, pem: rfcPublicPem)
        ..putKeyVersion(version2, pem: rfcPublicPem, state: 'DISABLED')
        ..putKeyVersion(
          version3,
          pem: rfcPublicPem,
          algorithm: 'EC_SIGN_P256_SHA256',
        )
        ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/0', pem: rfcPublicPem)
        ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/4', pem: '   ');

      expect(
        await fake.listEnabledEd25519KeyVersionNames(cryptoKeyName),
        <String>[version1, '$cryptoKeyName/cryptoKeyVersions/4'],
      );
      expect(await fake.getPublicKeyPem(version1), rfcPublicPem);

      // Empty PEM and non-Ed25519 algorithm are rejected by getPublicKeyPem.
      await expectLater(
        fake.getPublicKeyPem('$cryptoKeyName/cryptoKeyVersions/4'),
        throwsFormatExceptionContaining('empty public key PEM'),
      );
      await expectLater(
        fake.getPublicKeyPem(version3),
        throwsFormatExceptionContaining('EC_SIGN_ED25519'),
      );
      await expectLater(
        fake.getPublicKeyPem('$cryptoKeyName/cryptoKeyVersions/99'),
        throwsStateErrorContaining('not found'),
      );

      final defaultSig = await fake.asymmetricSign(version1, Uint8List(3));
      expect(defaultSig, hasLength(kEd25519SignatureLength));

      // Custom signHandler is invoked for valid enabled Ed25519 versions.
      final customSig = Uint8List.fromList(List<int>.filled(64, 7));
      fake.signHandler = (_, _) async => customSig;
      expect(await fake.asymmetricSign(version1, Uint8List(3)), customSig);

      // Signing rejects DISABLED, non-Ed25519, and unregistered versions.
      await expectLater(
        fake.asymmetricSign(version2, Uint8List(3)),
        throwsStateErrorContaining('DISABLED'),
      );
      await expectLater(
        fake.asymmetricSign(version3, Uint8List(3)),
        throwsFormatExceptionContaining('EC_SIGN_ED25519'),
      );
      await expectLater(
        fake.asymmetricSign(
          '$cryptoKeyName/cryptoKeyVersions/99',
          Uint8List(3),
        ),
        throwsStateErrorContaining('not found'),
      );

      expect(fake.listCallCount, 1);
      expect(fake.getPublicKeyCallCount, 4);
      expect(fake.signCallCount, 5);
    });

    test(
      'validates names, injects errors, and supports removal/clear/close',
      () async {
        final fake = FakeCloudKmsService()
          ..putKeyVersion(version1, pem: rfcPublicPem)
          ..putKeyVersion(version2, pem: rfcPublicPem);

        await expectLater(
          fake.listEnabledEd25519KeyVersionNames('bad/key'),
          throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKey'),
        );
        await expectLater(
          fake.getPublicKeyPem('bad/version'),
          throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
        );
        await expectLater(
          fake.asymmetricSign('bad/version', Uint8List(3)),
          throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
        );

        fake.listError = StateError('list boom');
        await expectLater(
          fake.listEnabledEd25519KeyVersionNames(cryptoKeyName),
          throwsStateErrorContaining('list boom'),
        );
        fake.listError = null;

        fake.getPublicKeyError = StateError('get boom');
        await expectLater(
          fake.getPublicKeyPem(version1),
          throwsStateErrorContaining('get boom'),
        );
        fake.getPublicKeyError = null;

        fake.signError = StateError('sign boom');
        await expectLater(
          fake.asymmetricSign(version1, Uint8List(3)),
          throwsStateErrorContaining('sign boom'),
        );
        fake.signError = null;

        fake.removeKeyVersion(version1);
        expect(
          await fake.listEnabledEd25519KeyVersionNames(cryptoKeyName),
          <String>[version2],
        );

        fake.clear();
        expect(
          await fake.listEnabledEd25519KeyVersionNames(cryptoKeyName),
          isEmpty,
        );
        expect(fake.close, returnsNormally);
      },
    );
  });
}

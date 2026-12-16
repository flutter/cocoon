// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server_test/google_auth_provider.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:googleapis/cloudkms/v1.dart' as kms;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  const cryptoKeyName =
      'projects/flutter-dashboard/locations/global/keyRings/cocoon-jwks/cryptoKeys/pluggable-ci';
  const version1 = '$cryptoKeyName/cryptoKeyVersions/1';
  const version2 = '$cryptoKeyName/cryptoKeyVersions/2';
  const version3 = '$cryptoKeyName/cryptoKeyVersions/3';

  const rfcPublicPem =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
      '-----END PUBLIC KEY-----';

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
        CloudKmsService.isValidCryptoKeyVersionName(
          '$cryptoKeyName/cryptoKeyVersions/10',
        ),
        isTrue,
      );
      expect(
        CloudKmsService.isValidCryptoKeyVersionName(cryptoKeyName),
        isFalse,
      );
      expect(
        CloudKmsService.isValidCryptoKeyVersionName(
          '$cryptoKeyName/cryptoKeyVersions/abc',
        ),
        isFalse,
      );
      expect(
        CloudKmsService.isValidCryptoKeyVersionName(
          '$cryptoKeyName/cryptoKeyVersions/0',
        ),
        isFalse,
      );
      expect(CloudKmsService.isValidCryptoKeyVersionName(''), isFalse);
    });

    test('from wires Cloud KMS OAuth scope and baseClient', () async {
      List<String>? capturedScopes;
      http.Client? capturedBaseClient;
      final sentinelBase = _CountingHttpClient(
        MockClient((_) async => http.Response('{}', 200)),
      );
      final ownedClient = _CountingHttpClient(
        MockClient(
          (_) async => http.Response(
            jsonEncode(<String, Object?>{
              'name': version1,
              'pem': rfcPublicPem,
              'algorithm': 'EC_SIGN_ED25519',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          ),
        ),
      );
      final auth = FakeGoogleAuthProvider.withCreateClient(({
        required List<String> scopes,
        http.Client? baseClient,
      }) {
        capturedScopes = scopes;
        capturedBaseClient = baseClient;
        return ownedClient;
      });

      final service = await CloudKmsService.from(
        auth,
        baseClient: sentinelBase,
      );
      expect(await service.getPublicKeyPem(version1), rfcPublicPem);
      expect(capturedScopes, const <String>[kms.CloudKMSApi.cloudkmsScope]);
      expect(capturedBaseClient, same(sentinelBase));
      service
        ..close()
        ..close();
      expect(ownedClient.closeCount, 1);
      expect(sentinelBase.closeCount, 0);
      await expectLater(
        service.listEnabledEd25519KeyVersionNames(cryptoKeyName),
        throwsStateError,
      );
      await expectLater(service.getPublicKeyPem(version1), throwsStateError);
      await expectLater(
        service.asymmetricSign(version1, Uint8List.fromList(<int>[1])),
        throwsStateError,
      );
    });

    test(
      'listEnabledEd25519KeyVersionNames paginates and filters to enabled Ed25519 versions',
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
      },
    );

    test(
      'listEnabledEd25519KeyVersionNames stops on repeated pageToken or page cap, deduplicates, filters foreign names, and sorts numerically',
      () async {
        final loopClient = MockClient(
          (_) async => http.Response(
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
          ),
        );
        final loopService = CloudKmsService.fromApi(
          kms.CloudKMSApi(loopClient),
        );
        await expectLater(
          loopService.listEnabledEd25519KeyVersionNames(cryptoKeyName),
          throwsFormatException,
        );

        var overflowPage = 0;
        final overflowClient = MockClient((_) async {
          overflowPage++;
          return http.Response(
            jsonEncode(<String, Object?>{
              'cryptoKeyVersions': <Map<String, Object?>>[
                <String, Object?>{
                  'name': version1,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_ED25519',
                },
              ],
              'nextPageToken': 'page-$overflowPage',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final overflowService = CloudKmsService.fromApi(
          kms.CloudKMSApi(overflowClient),
        );
        await expectLater(
          overflowService.listEnabledEd25519KeyVersionNames(cryptoKeyName),
          throwsFormatException,
        );
        expect(overflowPage, 100);

        const version10 = '$cryptoKeyName/cryptoKeyVersions/10';
        var page = 0;
        final dupClient = MockClient((_) async {
          page++;
          return http.Response(
            jsonEncode(<String, Object?>{
              'cryptoKeyVersions': <Map<String, Object?>>[
                <String, Object?>{
                  'name': version10,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_ED25519',
                },
                <String, Object?>{
                  'name': version2,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_ED25519',
                },
                <String, Object?>{
                  'name': version1,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_ED25519',
                },
                if (page == 1) ...<Map<String, Object?>>[
                  <String, Object?>{
                    'name': '',
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_ED25519',
                  },
                  <String, Object?>{
                    'name': '$cryptoKeyName/cryptoKeyVersions/abc',
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_ED25519',
                  },
                  <String, Object?>{
                    'name': '$cryptoKeyName/cryptoKeyVersions/0',
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_ED25519',
                  },
                  <String, Object?>{
                    'name':
                        'projects/other/locations/global/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1',
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_ED25519',
                  },
                ],
              ],
              'nextPageToken': page == 1 ? 'p2' : '',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final dupService = CloudKmsService.fromApi(kms.CloudKMSApi(dupClient));
        expect(
          await dupService.listEnabledEd25519KeyVersionNames(cryptoKeyName),
          <String>[version1, version2, version10],
        );
      },
    );

    test(
      'listEnabledEd25519KeyVersionNames rejects invalid CryptoKey name',
      () async {
        final service = CloudKmsService.fromApi(
          kms.CloudKMSApi(
            MockClient((_) async => throw StateError('Unreachable')),
          ),
        );
        await expectLater(
          service.listEnabledEd25519KeyVersionNames('invalid/key'),
          throwsFormatException,
        );
      },
    );

    test('getPublicKeyPem returns SPKI PEM for Ed25519 key version', () async {
      final mockClient = MockClient((http.Request request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/v1/$version1/publicKey');
        return http.Response(
          jsonEncode(<String, Object?>{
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
      'getPublicKeyPem rejects non-Ed25519 algorithm or empty PEM',
      () async {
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
          throwsFormatException,
        );

        for (final badBody in <Map<String, Object?>>[
          const <String, Object?>{'algorithm': 'EC_SIGN_ED25519'},
          const <String, Object?>{'pem': '', 'algorithm': 'EC_SIGN_ED25519'},
          const <String, Object?>{
            'pem': '   \n\t',
            'algorithm': 'EC_SIGN_ED25519',
          },
        ]) {
          final emptyPemClient = MockClient((_) async {
            return http.Response(
              jsonEncode(badBody),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          });
          final emptyPemService = CloudKmsService.fromApi(
            kms.CloudKMSApi(emptyPemClient),
          );
          await expectLater(
            emptyPemService.getPublicKeyPem(version1),
            throwsFormatException,
          );
        }
      },
    );

    test(
      'asymmetricSign sends raw base64 data for PureEdDSA and decodes 64-byte signature',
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

        final maxPayloadClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'name': version1,
              'signature': base64Encode(expectedSig),
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final maxPayloadService = CloudKmsService.fromApi(
          kms.CloudKMSApi(maxPayloadClient),
        );
        expect(
          await maxPayloadService.asymmetricSign(
            version1,
            Uint8List(CloudKmsService.maxPureEdDsaDataLength),
          ),
          expectedSig,
        );
      },
    );

    test(
      'getPublicKeyPem and asymmetricSign reject invalid inputs, payload bounds, and response name mismatch',
      () async {
        final unreachable = CloudKmsService.fromApi(
          kms.CloudKMSApi(
            MockClient((_) async => throw StateError('Unreachable')),
          ),
        );
        await expectLater(
          unreachable.getPublicKeyPem('invalid/version'),
          throwsFormatException,
        );
        await expectLater(
          unreachable.asymmetricSign('invalid/version', Uint8List(3)),
          throwsFormatException,
        );
        await expectLater(
          unreachable.asymmetricSign(version1, Uint8List(0)),
          throwsRangeError,
        );
        await expectLater(
          unreachable.asymmetricSign(
            version1,
            Uint8List(CloudKmsService.maxPureEdDsaDataLength + 1),
          ),
          throwsRangeError,
        );

        final wrongNameClient = MockClient(
          (_) async => http.Response(
            jsonEncode(<String, Object?>{
              'name': version2,
              'pem': rfcPublicPem,
              'algorithm': 'EC_SIGN_ED25519',
              'signature': base64Encode(Uint8List(64)),
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          ),
        );
        final wrongNameService = CloudKmsService.fromApi(
          kms.CloudKMSApi(wrongNameClient),
        );
        await expectLater(
          wrongNameService.getPublicKeyPem(version1),
          throwsFormatException,
        );
        await expectLater(
          wrongNameService.asymmetricSign(version1, Uint8List(3)),
          throwsFormatException,
        );
      },
    );

    test(
      'asymmetricSign rejects malformed signatures or missing name',
      () async {
        for (final payload in <Map<String, Object?>>[
          <String, Object?>{'signature': base64Encode(Uint8List(64))},
          const <String, Object?>{'name': version1},
          const <String, Object?>{'name': version1, 'signature': ''},
          const <String, Object?>{
            'name': version1,
            'signature': '!!!not-base64!!!',
          },
          <String, Object?>{
            'name': version1,
            'signature': base64Encode(Uint8List(32)),
          },
          <String, Object?>{
            'name': version1,
            'signature': base64Encode(Uint8List(65)),
          },
        ]) {
          final mockClient = MockClient((_) async {
            return http.Response(
              jsonEncode(payload),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          });

          final service = CloudKmsService.fromApi(kms.CloudKMSApi(mockClient));
          await expectLater(
            service.asymmetricSign(
              version1,
              Uint8List.fromList(<int>[1, 2, 3]),
            ),
            throwsFormatException,
          );
        }
      },
    );

    test('selectOldestKeyVersionName picks smallest numeric version and '
        'rejects empty or invalid names', () {
      expect(
        CloudKmsService.selectOldestKeyVersionName(<String>[
          '$cryptoKeyName/cryptoKeyVersions/10',
          version2,
          version1,
        ]),
        version1,
      );
      expect(
        () => CloudKmsService.selectOldestKeyVersionName(const <String>[]),
        throwsA(
          isA<StateError>().having(
            (StateError e) => e.message,
            'message',
            'No enabled Cloud KMS key versions available.',
          ),
        ),
      );
      expect(
        () => CloudKmsService.selectOldestKeyVersionName(const <String>[
          'bad/version',
        ]),
        throwsFormatException,
      );
    });

    test('close is idempotent and blocks subsequent RPCs', () async {
      final service = CloudKmsService.fromApi(
        kms.CloudKMSApi(MockClient((_) async => http.Response('{}', 200))),
      );
      service
        ..close()
        ..close();
      await expectLater(
        service.listEnabledEd25519KeyVersionNames(cryptoKeyName),
        throwsStateError,
      );
    });
  });
}

final class _CountingHttpClient extends http.BaseClient {
  _CountingHttpClient(this._inner);

  final http.Client _inner;
  int closeCount = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    closeCount++;
    _inner.close();
  }
}

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:cocoon_server/src/crc32c.dart';
import 'package:cocoon_server_test/google_auth_provider.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:crypto/crypto.dart';
import 'package:googleapis/cloudkms/v1.dart' as kms;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  const cryptoKeyName =
      'projects/flutter-dashboard/locations/global/'
      'keyRings/cocoon-jwks/cryptoKeys/pluggable-ci';
  const version1 = '$cryptoKeyName/cryptoKeyVersions/1';
  const version2 = '$cryptoKeyName/cryptoKeyVersions/2';
  const version3 = '$cryptoKeyName/cryptoKeyVersions/3';
  const version10 = '$cryptoKeyName/cryptoKeyVersions/10';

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
      expect(CloudKmsService.isValidCryptoKeyVersionName(version10), isTrue);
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
      expect(
        CloudKmsService.isValidCryptoKeyVersionName(
          '$cryptoKeyName/cryptoKeyVersions/-1',
        ),
        isFalse,
      );
      expect(CloudKmsService.isValidCryptoKeyVersionName(''), isFalse);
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
        CloudKmsService.selectOldestKeyVersionName(<String>[version2]),
        version2,
      );
      // Supports arbitrarily large positive version IDs via BigInt.
      const hugeVersion =
          '$cryptoKeyName/cryptoKeyVersions/999999999999999999999999999999';
      expect(
        CloudKmsService.selectOldestKeyVersionName(<String>[
          hugeVersion,
          version10,
        ]),
        version10,
      );
      expect(
        () => CloudKmsService.selectOldestKeyVersionName(const <String>[]),
        throwsStateErrorContaining('No enabled'),
      );
      expect(
        () => CloudKmsService.selectOldestKeyVersionName(<String>[
          '$cryptoKeyName/cryptoKeyVersions/abc',
        ]),
        throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
      );
      expect(
        () => CloudKmsService.selectOldestKeyVersionName(<String>[
          'invalid/version',
        ]),
        throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKeyVersion'),
      );
    });

    test('from wires Cloud KMS OAuth scope, baseClient, and close()', () async {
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
              'pem': kTestEcP384PublicKeyPem,
              'pemCrc32c': crc32c(
                utf8.encode(kTestEcP384PublicKeyPem),
              ).toString(),
              'algorithm': CloudKmsService.ecP384Sha384Algorithm,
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
      expect(await service.getPublicKeyPem(version1), kTestEcP384PublicKeyPem);
      expect(capturedScopes, const <String>[kms.CloudKMSApi.cloudkmsScope]);
      expect(capturedBaseClient, same(sentinelBase));
      service
        ..close()
        ..close();
      expect(ownedClient.closeCount, 1);
      expect(sentinelBase.closeCount, 0);
      await expectLater(
        service.listEnabledEcP384KeyVersionNames(cryptoKeyName),
        throwsStateError,
      );
      await expectLater(service.getPublicKeyPem(version1), throwsStateError);
      await expectLater(
        service.asymmetricSign(version1, Uint8List.fromList(<int>[1])),
        throwsStateError,
      );
    });

    test(
      'listEnabledEcP384KeyVersionNames paginates and filters to enabled P-384 versions',
      () async {
        var requestCount = 0;
        final mockClient = MockClient((http.Request request) async {
          requestCount++;
          expect(request.method, 'GET');
          expect(request.url.path, '/v1/$cryptoKeyName/cryptoKeyVersions');
          expect(
            request.url.queryParameters['filter'],
            'state=ENABLED AND algorithm=EC_SIGN_P384_SHA384',
          );

          if (request.url.queryParameters['pageToken'] == null) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'cryptoKeyVersions': <Map<String, Object?>>[
                  <String, Object?>{
                    'name': version1,
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_P384_SHA384',
                  },
                  <String, Object?>{
                    'name': version2,
                    'state': 'DISABLED',
                    'algorithm': 'EC_SIGN_P384_SHA384',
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
                  'algorithm': 'EC_SIGN_P384_SHA384',
                },
                <String, Object?>{
                  'name': '$cryptoKeyName/cryptoKeyVersions/4',
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_ED25519',
                },
              ],
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });

        final service = CloudKmsService.fromApi(kms.CloudKMSApi(mockClient));
        final versions = await service.listEnabledEcP384KeyVersionNames(
          cryptoKeyName,
        );

        expect(requestCount, 2);
        expect(versions, <String>[version1, version3]);
        service.close();
      },
    );

    test(
      'listEnabledEcP384KeyVersionNames stops on repeated pageToken or page cap, deduplicates, filters foreign names, and sorts numerically',
      () async {
        final loopClient = MockClient(
          (_) async => http.Response(
            jsonEncode(<String, Object?>{
              'cryptoKeyVersions': <Map<String, Object?>>[
                <String, Object?>{
                  'name': version1,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_P384_SHA384',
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
          loopService.listEnabledEcP384KeyVersionNames(cryptoKeyName),
          throwsFormatExceptionContaining('repeated pagination token'),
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
                  'algorithm': 'EC_SIGN_P384_SHA384',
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
          overflowService.listEnabledEcP384KeyVersionNames(cryptoKeyName),
          throwsFormatExceptionContaining('exceeded'),
        );
        expect(overflowPage, 100);

        var page = 0;
        final dupClient = MockClient((_) async {
          page++;
          return http.Response(
            jsonEncode(<String, Object?>{
              'cryptoKeyVersions': <Map<String, Object?>>[
                <String, Object?>{
                  'name': version10,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_P384_SHA384',
                },
                <String, Object?>{
                  'name': version2,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_P384_SHA384',
                },
                <String, Object?>{
                  'name': version1,
                  'state': 'ENABLED',
                  'algorithm': 'EC_SIGN_P384_SHA384',
                },
                if (page == 1) ...<Map<String, Object?>>[
                  <String, Object?>{
                    'name': '',
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_P384_SHA384',
                  },
                  <String, Object?>{
                    'name': '$cryptoKeyName/cryptoKeyVersions/abc',
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_P384_SHA384',
                  },
                  <String, Object?>{
                    'name': '$cryptoKeyName/cryptoKeyVersions/0',
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_P384_SHA384',
                  },
                  <String, Object?>{
                    'name':
                        'projects/other/locations/global/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1',
                    'state': 'ENABLED',
                    'algorithm': 'EC_SIGN_P384_SHA384',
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
          await dupService.listEnabledEcP384KeyVersionNames(cryptoKeyName),
          <String>[version1, version2, version10],
        );
      },
    );

    test(
      'listEnabledEcP384KeyVersionNames rejects invalid CryptoKey name',
      () async {
        final service = CloudKmsService.fromApi(
          kms.CloudKMSApi(
            MockClient((_) async => throw StateError('Unreachable')),
          ),
        );
        await expectLater(
          service.listEnabledEcP384KeyVersionNames('invalid/key'),
          throwsFormatExceptionContaining('Invalid Cloud KMS CryptoKey'),
        );
      },
    );

    test('getPublicKeyPem returns SPKI PEM for P-384 key version', () async {
      final mockClient = MockClient((http.Request request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/v1/$version1/publicKey');
        return http.Response(
          jsonEncode(<String, Object?>{
            'name': version1,
            'pem': kTestEcP384PublicKeyPem,
            'pemCrc32c': crc32c(
              utf8.encode(kTestEcP384PublicKeyPem),
            ).toString(),
            'algorithm': 'EC_SIGN_P384_SHA384',
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final service = CloudKmsService.fromApi(kms.CloudKMSApi(mockClient));
      final pem = await service.getPublicKeyPem(version1);
      expect(pem, kTestEcP384PublicKeyPem);
    });

    test(
      'getPublicKeyPem rejects non-P-384 algorithm, empty PEM, or invalid CRC32C',
      () async {
        final wrongAlgClient = MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'pem': kTestEcP384PublicKeyPem,
              'algorithm': 'EC_SIGN_ED25519',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final wrongAlgService = CloudKmsService.fromApi(
          kms.CloudKMSApi(wrongAlgClient),
        );
        await expectLater(
          wrongAlgService.getPublicKeyPem(version1),
          throwsFormatExceptionContaining('EC_SIGN_P384_SHA384'),
        );

        for (final badBody in <Map<String, Object?>>[
          const <String, Object?>{'algorithm': 'EC_SIGN_P384_SHA384'},
          const <String, Object?>{
            'pem': '',
            'algorithm': 'EC_SIGN_P384_SHA384',
          },
          const <String, Object?>{
            'pem': '   \n\t',
            'algorithm': 'EC_SIGN_P384_SHA384',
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
            throwsFormatExceptionContaining('empty public key PEM'),
          );
        }

        for (final badCrc in const <String?>[null, '0']) {
          final badCrcClient = MockClient(
            (_) async => http.Response(
              jsonEncode(<String, Object?>{
                'pem': kTestEcP384PublicKeyPem,
                'pemCrc32c': ?badCrc,
                'algorithm': 'EC_SIGN_P384_SHA384',
              }),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            ),
          );
          await expectLater(
            CloudKmsService.fromApi(
              kms.CloudKMSApi(badCrcClient),
            ).getPublicKeyPem(version1),
            throwsFormatExceptionContaining('CRC32C'),
          );
        }
      },
    );

    test('crc32c matches standard Castagnoli check value', () {
      expect(crc32c(ascii.encode('123456789')), 0xE3069283);
    });

    test(
      'asymmetricSign sends SHA-384 digest, supports large payloads, and converts DER signature to verifiable 96-byte ES384 raw R||S',
      () async {
        final key = TestEcP384KeyPair.testKey1();
        final payload = Uint8List.fromList(utf8.encode('header.payload'));
        final expectedDigest = sha384.convert(payload).bytes;
        final expectedRawSig = key.signBytes(payload);
        final derSig = ecdsaP384RawSignatureToDer(expectedRawSig);

        final mockClient = MockClient((http.Request request) async {
          expect(request.method, 'POST');
          expect(request.url.path, '/v1/$version1:asymmetricSign');
          final body = jsonDecode(request.body) as Map<String, Object?>;
          expect(body.containsKey('data'), isFalse);
          expect(body['digest'], <String, Object?>{
            'sha384': base64Encode(expectedDigest),
          });
          expect(body['digestCrc32c'], crc32c(expectedDigest).toString());

          return http.Response(
            jsonEncode(<String, Object?>{
              'name': version1,
              'signature': base64Encode(derSig),
              'verifiedDigestCrc32c': true,
              'signatureCrc32c': crc32c(derSig).toString(),
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });

        final service = CloudKmsService.fromApi(kms.CloudKMSApi(mockClient));
        final sig = await service.asymmetricSign(version1, payload);
        expect(sig, hasLength(kEcP384SignatureLength));
        expect(sig, expectedRawSig);

        // Verify the converted raw signature verifies with jose_plus.
        expect(
          key.publicJwk.toJoseKey().verify(payload, sig, algorithm: 'ES384'),
          isTrue,
        );

        // Payloads larger than 64 KB work seamlessly because only the 48-byte
        // SHA-384 digest is transmitted to Cloud KMS.
        final largePayload = Uint8List(128 * 1024);
        final largeDigest = sha384.convert(largePayload).bytes;
        final largeDerSig = key.signDerBytes(largePayload);
        final largeClient = MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          expect(body['digest'], <String, Object?>{
            'sha384': base64Encode(largeDigest),
          });
          expect(body['digestCrc32c'], crc32c(largeDigest).toString());
          return http.Response(
            jsonEncode(<String, Object?>{
              'name': version1,
              'signature': base64Encode(largeDerSig),
              'verifiedDigestCrc32c': true,
              'signatureCrc32c': crc32c(largeDerSig).toString(),
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });
        final largeService = CloudKmsService.fromApi(
          kms.CloudKMSApi(largeClient),
        );
        final largeSig = await largeService.asymmetricSign(
          version1,
          largePayload,
        );
        expect(largeSig, hasLength(kEcP384SignatureLength));
        expect(
          key.publicJwk.toJoseKey().verify(
            largePayload,
            largeSig,
            algorithm: 'ES384',
          ),
          isTrue,
        );
      },
    );

    test(
      'getPublicKeyPem and asymmetricSign reject invalid inputs and response name mismatch',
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
          throwsArgumentError,
        );

        final key = TestEcP384KeyPair.testKey1();
        final validDer = key.signDerBytes(Uint8List(3));
        final wrongNameClient = MockClient(
          (_) async => http.Response(
            jsonEncode(<String, Object?>{
              'name': version2,
              'pem': kTestEcP384PublicKeyPem,
              'pemCrc32c': crc32c(
                utf8.encode(kTestEcP384PublicKeyPem),
              ).toString(),
              'algorithm': 'EC_SIGN_P384_SHA384',
              'signature': base64Encode(validDer),
              'verifiedDigestCrc32c': true,
              'signatureCrc32c': crc32c(validDer).toString(),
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
          throwsFormatExceptionContaining('returned public key for'),
        );
        await expectLater(
          wrongNameService.asymmetricSign(version1, Uint8List(3)),
          throwsFormatExceptionContaining('signed with'),
        );
      },
    );

    test(
      'asymmetricSign rejects malformed DER signatures or missing name',
      () async {
        final key = TestEcP384KeyPair.testKey1();
        final validDer = key.signDerBytes(Uint8List.fromList(<int>[1, 2, 3]));
        final rawNotDer = key.signBytes(Uint8List.fromList(<int>[1, 2, 3]));
        final shortSig = Uint8List(32);
        Map<String, Object?> ok(List<int> s) => <String, Object?>{
          'name': version1,
          'signature': base64Encode(s),
          'verifiedDigestCrc32c': true,
          'signatureCrc32c': crc32c(s).toString(),
        };

        for (final (payload, msg) in <(Map<String, Object?>, String)>[
          (<String, Object?>{'signature': base64Encode(validDer)}, 'signed'),
          ({...ok(validDer)..remove('verifiedDigestCrc32c')}, 'digest CRC32C'),
          ({...ok(validDer), 'verifiedDigestCrc32c': false}, 'digest CRC32C'),
          ({...ok(validDer)..remove('signature')}, 'empty signature'),
          ({...ok(validDer), 'signature': ''}, 'empty signature'),
          ({...ok(validDer), 'signature': '!!!not-base64!!!'}, 'Invalid'),
          ({...ok(validDer)..remove('signatureCrc32c')}, 'signature CRC32C'),
          ({...ok(validDer), 'signatureCrc32c': '0'}, 'signature CRC32C'),
          (ok(shortSig), 'DER'),
          // Raw 96-byte signature instead of ASN.1 DER must be rejected.
          (ok(rawNotDer), 'DER'),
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
            throwsFormatExceptionContaining(msg),
          );
        }
      },
    );

    test('close is idempotent and blocks subsequent RPCs', () async {
      final service = CloudKmsService.fromApi(
        kms.CloudKMSApi(MockClient((_) async => http.Response('{}', 200))),
      );
      service
        ..close()
        ..close();
      await expectLater(
        service.listEnabledEcP384KeyVersionNames(cryptoKeyName),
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

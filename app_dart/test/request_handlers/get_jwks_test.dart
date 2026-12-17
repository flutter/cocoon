// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cocoon_common/core_extensions.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/request_handling/http_io.dart';
import 'package:test/test.dart';

import '../src/request_handling/request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  const cryptoKeyName =
      'projects/flutter-dashboard/locations/global/keyRings/cocoon-jwks/cryptoKeys/pluggable-ci';
  const rotatedCryptoKeyName =
      'projects/flutter-dashboard/locations/global/keyRings/cocoon-jwks/cryptoKeys/pluggable-ci-v2';

  // RFC 8037 Appendix A.1 Ed25519 public key PEM.
  const pem1 =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
      '-----END PUBLIC KEY-----';
  // RFC 8410 Section 4 Ed25519 public key PEM.
  const pem2 =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEAGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE=\n'
      '-----END PUBLIC KEY-----';

  group('GetJwks', () {
    late CacheService cache;
    late FakeCloudKmsService cloudKms;
    late RequestHandlerTester tester;
    late Ed25519PublicJwk jwk1;
    late Ed25519PublicJwk jwk2;

    setUp(() {
      cache = CacheService.inMemory();
      cloudKms = FakeCloudKmsService();
      tester = RequestHandlerTester();
      jwk1 = Ed25519PublicJwk.fromPublicKeyPem(pem1);
      jwk2 = Ed25519PublicJwk.fromPublicKeyPem(pem2);
    });

    Future<Map<String, Object?>> decodeJsonResponse(Response response) async {
      final bytes = await response.body.collectBytes();
      return bytes.parseAsJsonObject();
    }

    test(
      'returns 200 OK with all ENABLED Ed25519 JWKS versions from Cloud KMS',
      () async {
        cloudKms
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1)
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/2', pem: pem2)
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/3',
            pem: pem2,
            state: 'DISABLED',
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/4',
            pem: pem2,
            algorithm: 'EC_SIGN_P256_SHA256',
          );

        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        );
        final handler = GetJwks(
          config: config,
          cache: cache,
          cloudKms: cloudKms,
        );

        final response = await tester.get(handler);
        expect(response.statusCode, HttpStatus.ok);
        expect(response.contentType, kContentTypeJson);
        expect(
          response.headers[HttpHeaders.cacheControlHeader],
          'public, max-age=300',
        );

        final body = await decodeJsonResponse(response);
        expect(body, <String, Object?>{
          'keys': <Map<String, Object?>>[
            <String, Object?>{
              'kty': 'OKP',
              'crv': 'Ed25519',
              'use': 'sig',
              'alg': 'EdDSA',
              'kid': jwk1.kid,
              'x': jwk1.x,
            },
            <String, Object?>{
              'kty': 'OKP',
              'crv': 'Ed25519',
              'use': 'sig',
              'alg': 'EdDSA',
              'kid': jwk2.kid,
              'x': jwk2.x,
            },
          ],
        });
      },
    );

    test(
      'caches JWKS response and ignores query parameters including flushCache',
      () async {
        cloudKms.putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1);
        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        );
        final handler = GetJwks(
          config: config,
          cache: cache,
          cloudKms: cloudKms,
        );

        // Populate cache on first request.
        final firstResponse = await tester.get(handler);
        expect(firstResponse.statusCode, HttpStatus.ok);

        // Remove key from KMS to prove GetJwks serves its own fixed-key cache
        // and ignores ?flushCache=true / arbitrary query params.
        cloudKms.clear();

        tester.request = FakeHttpRequest(
          queryParametersValue: <String, String>{
            'flushCache': 'true',
            'buster': '12345',
          },
        );
        final cachedResponse = await tester.get(handler);
        expect(cachedResponse.statusCode, HttpStatus.ok);
        final body = await decodeJsonResponse(cachedResponse);
        expect((body['keys'] as List<Object?>).single, jwk1.toJson());
      },
    );

    test(
      'serves updated JWKS immediately when DynamicConfig jwksKmsKeyName changes',
      () async {
        cloudKms
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1)
          ..putKeyVersion(
            '$rotatedCryptoKeyName/cryptoKeyVersions/1',
            pem: pem2,
          );
        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        );
        final handler = GetJwks(
          config: config,
          cache: cache,
          cloudKms: cloudKms,
        );

        final before = await decodeJsonResponse(await tester.get(handler));
        expect(before['keys'], <Object>[jwk1.toJson()]);

        config.dynamicConfig = DynamicConfig(
          jwksKmsKeyName: rotatedCryptoKeyName,
        );

        final after = await decodeJsonResponse(await tester.get(handler));
        expect(after['keys'], <Object>[jwk2.toJson()]);
      },
    );

    test(
      'returns 503 with message when jwksKmsKeyName is not configured',
      () async {
        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: null),
        );
        final handler = GetJwks(
          config: config,
          cache: cache,
          cloudKms: cloudKms,
        );

        final response = await tester.get(handler);
        expect(response.statusCode, HttpStatus.serviceUnavailable);
        expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
        expect(await decodeJsonResponse(response), <String, Object?>{
          'message': 'No active JWKS public keys configured.',
        });
      },
    );

    test(
      'returns 503 and does not cache when KMS has no ENABLED Ed25519 versions',
      () async {
        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        );
        final handler = GetJwks(
          config: config,
          cache: cache,
          cloudKms: cloudKms,
        );

        final emptyResponse = await tester.get(handler);
        expect(emptyResponse.statusCode, HttpStatus.serviceUnavailable);
        expect(
          emptyResponse.headers[HttpHeaders.cacheControlHeader],
          'no-store',
        );
        expect(await decodeJsonResponse(emptyResponse), <String, Object?>{
          'message': 'No active JWKS public keys configured.',
        });

        // Verify empty result was not cached: enabling a key version now succeeds.
        cloudKms.putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1);
        final okResponse = await tester.get(handler);
        expect(okResponse.statusCode, HttpStatus.ok);
        expect(
          okResponse.headers[HttpHeaders.cacheControlHeader],
          'public, max-age=300',
        );
        final body = await decodeJsonResponse(okResponse);
        expect(body['keys'], <Object>[jwk1.toJson()]);
      },
    );

    test(
      'returns 500 with message and does not cache when Cloud KMS fails',
      () async {
        cloudKms
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1)
          ..listError = StateError('KMS unavailable');

        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        );
        final handler = GetJwks(
          config: config,
          cache: cache,
          cloudKms: cloudKms,
        );

        final errorResponse = await tester.get(handler);
        expect(errorResponse.statusCode, HttpStatus.internalServerError);
        expect(
          errorResponse.headers[HttpHeaders.cacheControlHeader],
          'no-store',
        );
        expect(await decodeJsonResponse(errorResponse), <String, Object?>{
          'message': 'Failed to load JWKS public keys.',
        });

        // Verify failure was not cached: recovering KMS now succeeds.
        cloudKms.listError = null;
        final okResponse = await tester.get(handler);
        expect(okResponse.statusCode, HttpStatus.ok);
      },
    );

    test('returns 500 when KMS returns invalid public key PEM', () async {
      cloudKms.putKeyVersion(
        '$cryptoKeyName/cryptoKeyVersions/1',
        pem: 'not-a-valid-pem',
      );
      final config = FakeConfig(
        dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
      );
      final handler = GetJwks(config: config, cache: cache, cloudKms: cloudKms);

      final response = await tester.get(handler);
      expect(response.statusCode, HttpStatus.internalServerError);
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
      expect(await decodeJsonResponse(response), <String, Object?>{
        'message': 'Failed to load JWKS public keys.',
      });
    });

    test('returns 500 when KMS getPublicKeyPem fails', () async {
      cloudKms
        ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1)
        ..getPublicKeyError = StateError('KMS public key unavailable');
      final config = FakeConfig(
        dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
      );
      final handler = GetJwks(config: config, cache: cache, cloudKms: cloudKms);

      final response = await tester.get(handler);
      expect(response.statusCode, HttpStatus.internalServerError);
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
      expect(await decodeJsonResponse(response), <String, Object?>{
        'message': 'Failed to load JWKS public keys.',
      });
    });

    test(
      'returns 405 with {"message": ...} and no-store on non-GET requests',
      () async {
        cloudKms.putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1);
        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        );
        final handler = GetJwks(
          config: config,
          cache: cache,
          cloudKms: cloudKms,
        );

        for (final method in const ['POST', 'PUT', 'DELETE']) {
          final request = FakeHttpRequest(method: method, path: '/api/v1/jwks');
          await handler.service(request.toRequest());

          expect(request.response.statusCode, HttpStatus.methodNotAllowed);
          expect(
            request.response.headers.value(HttpHeaders.cacheControlHeader),
            'no-store',
          );
          expect(jsonDecode(request.response.body), <String, Object?>{
            'message': 'Unsupported method: $method',
          });
        }
      },
    );

    test(
      'writes Cache-Control: public, max-age=300 on GET through service()',
      () async {
        cloudKms.putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1);
        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        );
        final handler = GetJwks(
          config: config,
          cache: cache,
          cloudKms: cloudKms,
        );

        final request = FakeHttpRequest(path: '/api/v1/jwks');
        await handler.service(request.toRequest());

        expect(request.response.statusCode, HttpStatus.ok);
        expect(
          request.response.headers.value(HttpHeaders.cacheControlHeader),
          'public, max-age=300',
        );
        expect(jsonDecode(request.response.body), <String, Object?>{
          'keys': <Map<String, Object?>>[jwk1.toJson()],
        });
      },
    );

    test('deduplicates identical kids across enabled key versions', () async {
      cloudKms
        ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1)
        ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/2', pem: pem1)
        ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/3', pem: pem2);
      final config = FakeConfig(
        dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
      );
      final handler = GetJwks(config: config, cache: cache, cloudKms: cloudKms);

      final response = await tester.get(handler);
      expect(response.statusCode, HttpStatus.ok);
      final body = await decodeJsonResponse(response);
      expect(body['keys'], <Object>[jwk1.toJson(), jwk2.toJson()]);
    });

    test(
      'coalesces concurrent cold-cache requests into one KMS fetch',
      () async {
        final enteredKms = Completer<void>();
        final releaseKms = Completer<void>();
        final innerKms = FakeCloudKmsService()
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1);
        final countingKms = _CountingCloudKmsService(
          innerKms,
          onList: () async {
            if (!enteredKms.isCompleted) {
              enteredKms.complete();
            }
            await releaseKms.future;
          },
        );
        final handler = GetJwks(
          config: FakeConfig(
            dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
          ),
          cache: cache,
          cloudKms: countingKms,
        );

        final firstFuture = RequestHandlerTester().get(handler);
        await enteredKms.future;

        final secondFuture = RequestHandlerTester().get(handler);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        releaseKms.complete();

        final responses = await [firstFuture, secondFuture].wait;
        expect(countingKms.listCalls, 1);
        for (final response in responses) {
          expect(response.statusCode, HttpStatus.ok);
          final body = await decodeJsonResponse(response);
          expect(body['keys'], <Object>[jwk1.toJson()]);
        }
      },
    );

    test(
      're-checks cache after tryLock contention timeout before calling KMS',
      () async {
        final warmBytes = utf8.encode(
          jsonEncode(<String, Object>{
            'keys': <Map<String, Object>>[jwk1.toJson()],
          }),
        );
        final contendedCache = _ContendedCacheService(
          onTryLockContended: (c) async {
            await c.set(
              GetJwks.subcacheName,
              GetJwks.cacheKeyForCryptoKey(cryptoKeyName),
              warmBytes,
            );
          },
        );
        final countingKms = _CountingCloudKmsService(
          FakeCloudKmsService()
            ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1),
        );
        final handler = GetJwks(
          config: FakeConfig(
            dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
          ),
          cache: contendedCache,
          cloudKms: countingKms,
        );

        final response = await tester.get(handler);
        expect(response.statusCode, HttpStatus.ok);
        expect(countingKms.listCalls, 0);
        final body = await decodeJsonResponse(response);
        expect(body['keys'], <Object>[jwk1.toJson()]);
      },
    );

    test(
      'falls back to KMS after tryLock contention timeout when cache stays empty',
      () async {
        final contendedCache = _ContendedCacheService();
        final config = FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        );
        final handler = GetJwks(
          config: config,
          cache: contendedCache,
          cloudKms: cloudKms,
        );

        // No enabled keys -> 503 and nothing cached.
        final emptyResponse = await tester.get(handler);
        expect(emptyResponse.statusCode, HttpStatus.serviceUnavailable);
        expect(
          emptyResponse.headers[HttpHeaders.cacheControlHeader],
          'no-store',
        );

        // Enabled key present -> 200 OK and cached.
        cloudKms.putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1);
        final okResponse = await tester.get(handler);
        expect(okResponse.statusCode, HttpStatus.ok);
        final body = await decodeJsonResponse(okResponse);
        expect(body['keys'], <Object>[jwk1.toJson()]);
      },
    );

    test('bounds concurrent getPublicKeyPem fan-out to 8', () async {
      final innerKms = FakeCloudKmsService();
      for (var i = 1; i <= 12; i++) {
        innerKms.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/$i',
          pem: i.isOdd ? pem1 : pem2,
        );
      }
      final countingKms = _CountingCloudKmsService(
        innerKms,
        onGetPublicKey: () =>
            Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      final handler = GetJwks(
        config: FakeConfig(
          dynamicConfig: DynamicConfig(jwksKmsKeyName: cryptoKeyName),
        ),
        cache: cache,
        cloudKms: countingKms,
      );

      final response = await tester.get(handler);
      expect(response.statusCode, HttpStatus.ok);
      expect(countingKms.getPublicKeyCalls, 12);
      expect(countingKms.maxInFlightGetPublicKey, lessThanOrEqualTo(8));
    });
  });
}

final class _ContendedCacheService extends InMemoryCacheService {
  _ContendedCacheService({this.onTryLockContended});

  final Future<void> Function(CacheService cache)? onTryLockContended;

  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) async {
    await onTryLockContended?.call(this);
    return false;
  }
}

final class _CountingCloudKmsService implements CloudKmsService {
  _CountingCloudKmsService(this._inner, {this.onList, this.onGetPublicKey});

  final CloudKmsService _inner;
  final Future<void> Function()? onList;
  final Future<void> Function()? onGetPublicKey;

  int listCalls = 0;
  int getPublicKeyCalls = 0;
  int _inFlightGetPublicKey = 0;
  int maxInFlightGetPublicKey = 0;

  @override
  Future<List<String>> listEnabledEd25519KeyVersionNames(
    String cryptoKeyName,
  ) async {
    listCalls++;
    await onList?.call();
    return _inner.listEnabledEd25519KeyVersionNames(cryptoKeyName);
  }

  @override
  Future<String> getPublicKeyPem(String keyVersionName) async {
    getPublicKeyCalls++;
    _inFlightGetPublicKey++;
    maxInFlightGetPublicKey = max(
      maxInFlightGetPublicKey,
      _inFlightGetPublicKey,
    );
    try {
      await onGetPublicKey?.call();
      return await _inner.getPublicKeyPem(keyVersionName);
    } finally {
      _inFlightGetPublicKey--;
    }
  }

  @override
  Future<Uint8List> asymmetricSign(String keyVersionName, Uint8List data) =>
      _inner.asymmetricSign(keyVersionName, data);

  @override
  void close() => _inner.close();
}

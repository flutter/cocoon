// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  const cryptoKeyName =
      'projects/flutter-dashboard-dev/locations/global/'
      'keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci';

  // Official RFC 8037 Appendix A.1 Ed25519 public key PEM.
  const pem1 =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
      '-----END PUBLIC KEY-----\n';

  // Official RFC 8410 Section 4 Ed25519 public key PEM.
  const pem2 =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEAGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE=\n'
      '-----END PUBLIC KEY-----\n';

  DummyCiConfig makeConfig({
    String jwksKmsKeyName = cryptoKeyName,
    int jwksCacheTtlSeconds = 300,
  }) {
    return DummyCiConfig(
      jwksKmsKeyName: jwksKmsKeyName,
      jwksCacheTtlSeconds: jwksCacheTtlSeconds,
      serviceBaseUrl: 'https://dummy-ci.example.run.app',
      cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
      cocoonCallbackUrl: 'https://cocoon.example.com/api/v1/partner/callback',
    );
  }

  group('JwksHandler', () {
    late FakeCloudKmsService cloudKms;
    late Ed25519PublicJwk jwk1;
    late Ed25519PublicJwk jwk2;

    setUp(() {
      cloudKms = FakeCloudKmsService();
      jwk1 = Ed25519PublicJwk.fromPublicKeyPem(pem1);
      jwk2 = Ed25519PublicJwk.fromPublicKeyPem(pem2);
    });

    test(
      'returns 200 OK with deduplicated ENABLED Ed25519 JWKS versions',
      () async {
        cloudKms
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1)
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/2', pem: pem2)
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/3', pem: pem1)
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/4',
            pem: pem2,
            state: 'DISABLED',
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/5',
            pem: pem2,
            algorithm: 'EC_SIGN_P256_SHA256',
          );

        final handler = JwksHandler(config: makeConfig(), cloudKms: cloudKms);
        final response = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );

        expect(response.statusCode, HttpStatus.ok);
        expect(
          response.headers[HttpHeaders.contentTypeHeader],
          'application/json',
        );
        expect(
          response.headers[HttpHeaders.cacheControlHeader],
          'public, max-age=300',
        );

        final body =
            jsonDecode(await response.readAsString()) as Map<String, Object?>;
        expect(body, <String, Object?>{
          'keys': <Map<String, Object?>>[jwk1.toJson(), jwk2.toJson()],
        });
      },
    );

    test(
      'caches response across query params and refreshes after TTL expires',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        cloudKms.putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1);

        final handler = JwksHandler(
          config: makeConfig(jwksCacheTtlSeconds: 300),
          cloudKms: cloudKms,
          clock: () => now,
        );

        final first = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(first.statusCode, HttpStatus.ok);
        expect(cloudKms.listCallCount, 1);

        // Rotate key in KMS; cache should still serve previous response before
        // TTL even with arbitrary query parameters.
        cloudKms.putKeyVersion('$cryptoKeyName/cryptoKeyVersions/2', pem: pem2);
        now = now.add(const Duration(seconds: 299));

        final cached = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/api/v1/jwks?flushCache=true&v=2'),
          ),
        );
        expect(cached.statusCode, HttpStatus.ok);
        expect(cloudKms.listCallCount, 1);
        final cachedBody =
            jsonDecode(await cached.readAsString()) as Map<String, Object?>;
        expect(cachedBody['keys'], <Object>[jwk1.toJson()]);

        // Advance past TTL: handler fetches the rotated keys.
        now = now.add(const Duration(seconds: 2));
        final refreshed = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(refreshed.statusCode, HttpStatus.ok);
        expect(cloudKms.listCallCount, 2);
        final refreshedBody =
            jsonDecode(await refreshed.readAsString()) as Map<String, Object?>;
        expect(refreshedBody['keys'], <Object>[jwk1.toJson(), jwk2.toJson()]);
      },
    );

    test('coalesces concurrent cache misses into one KMS fetch', () async {
      final gate = Completer<void>();
      var listCalls = 0;
      final slowKms = _DelayedListKmsService(
        delegate: cloudKms
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1),
        onList: () async {
          listCalls++;
          await gate.future;
        },
      );

      final handler = JwksHandler(config: makeConfig(), cloudKms: slowKms);
      final futures = List<Future<Response>>.generate(
        5,
        (_) =>
            handler(Request('GET', Uri.parse('http://localhost/api/v1/jwks'))),
      );

      await Future<void>.delayed(Duration.zero);
      expect(listCalls, 1);
      gate.complete();

      final responses = await Future.wait(futures);
      for (final response in responses) {
        expect(response.statusCode, HttpStatus.ok);
        final body =
            jsonDecode(await response.readAsString()) as Map<String, Object?>;
        expect(body['keys'], <Object>[jwk1.toJson()]);
      }
      expect(listCalls, 1);
    });

    test('returns 503 when JWKS_KMS_KEY_NAME is empty', () async {
      final handler = JwksHandler(
        config: makeConfig(jwksKmsKeyName: ''),
        cloudKms: cloudKms,
      );

      final response = await handler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );
      expect(response.statusCode, HttpStatus.serviceUnavailable);
      expect(jsonDecode(await response.readAsString()), <String, Object?>{
        'message': 'No active JWKS public keys configured.',
      });
    });

    test(
      'returns 503 and does not cache when no ENABLED versions exist',
      () async {
        final handler = JwksHandler(config: makeConfig(), cloudKms: cloudKms);

        final empty = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(empty.statusCode, HttpStatus.serviceUnavailable);
        expect(jsonDecode(await empty.readAsString()), <String, Object?>{
          'message': 'No active JWKS public keys configured.',
        });

        cloudKms.putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1);
        final ok = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(ok.statusCode, HttpStatus.ok);
      },
    );

    test('returns 500 and does not cache on Cloud KMS error', () async {
      cloudKms
        ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1)
        ..listError = StateError('KMS unavailable');

      final handler = JwksHandler(config: makeConfig(), cloudKms: cloudKms);

      final failed = await handler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );
      expect(failed.statusCode, HttpStatus.internalServerError);
      expect(jsonDecode(await failed.readAsString()), <String, Object?>{
        'message': 'Failed to load JWKS public keys.',
      });

      cloudKms.listError = null;
      final recovered = await handler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );
      expect(recovered.statusCode, HttpStatus.ok);
    });

    test(
      'serves healthy keys when another enabled key version fails to load',
      () async {
        cloudKms
          ..putKeyVersion('$cryptoKeyName/cryptoKeyVersions/1', pem: pem1)
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/2',
            pem: 'not-a-pem',
          );
        final handler = JwksHandler(config: makeConfig(), cloudKms: cloudKms);
        final response = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(response.statusCode, HttpStatus.ok);
        final body =
            jsonDecode(await response.readAsString()) as Map<String, Object?>;
        expect(body['keys'], <Object>[jwk1.toJson()]);
      },
    );

    test('returns 500 when KMS returns invalid PEM or key name', () async {
      cloudKms.putKeyVersion(
        '$cryptoKeyName/cryptoKeyVersions/1',
        pem: 'not-a-pem',
      );
      final badPemHandler = JwksHandler(
        config: makeConfig(),
        cloudKms: cloudKms,
      );
      final badPemResponse = await badPemHandler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );
      expect(badPemResponse.statusCode, HttpStatus.internalServerError);

      final badKeyHandler = JwksHandler(
        config: makeConfig(jwksKmsKeyName: '../bad/key'),
        cloudKms: cloudKms,
      );
      final badKeyResponse = await badKeyHandler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );
      expect(badKeyResponse.statusCode, HttpStatus.internalServerError);
    });
  });
}

final class _DelayedListKmsService implements CloudKmsService {
  _DelayedListKmsService({required this.delegate, required this.onList});

  final FakeCloudKmsService delegate;
  final Future<void> Function() onList;

  @override
  Future<List<String>> listEnabledEd25519KeyVersionNames(
    String cryptoKeyName,
  ) async {
    await onList();
    return delegate.listEnabledEd25519KeyVersionNames(cryptoKeyName);
  }

  @override
  Future<String> getPublicKeyPem(String keyVersionName) =>
      delegate.getPublicKeyPem(keyVersionName);

  @override
  Future<Uint8List> asymmetricSign(String keyVersionName, Uint8List data) =>
      delegate.asymmetricSign(keyVersionName, data);

  @override
  void close() => delegate.close();
}

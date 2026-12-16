// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  const cryptoKeyName =
      'projects/flutter-dashboard-dev/locations/global/'
      'keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci';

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
    Matcher warningLog(String version, Matcher error) => isA<LogRecord>()
        .having((LogRecord r) => r.level, 'level', Level.WARNING)
        .having((LogRecord r) => r.message, 'message', contains(version))
        .having((LogRecord r) => r.error, 'error', error)
        .having((LogRecord r) => r.stackTrace, 'stackTrace', isNotNull);

    late FakeCloudKmsService cloudKms;
    late EcP384PublicJwk jwk1;
    late EcP384PublicJwk jwk2;

    setUp(() {
      cloudKms = FakeCloudKmsService();
      jwk1 = EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem);
      jwk2 = EcP384PublicJwk.fromPublicKeyPem(kTestEcP384PublicKeyPem2);
    });

    test(
      'returns 200 OK with deduplicated ENABLED ECDSA P-384 JWKS versions',
      () async {
        cloudKms
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/1',
            pem: kTestEcP384PublicKeyPem,
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/2',
            pem: kTestEcP384PublicKeyPem2,
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/3',
            pem: kTestEcP384PublicKeyPem,
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/4',
            pem: kTestEcP384PublicKeyPem2,
            state: 'DISABLED',
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/5',
            pem: kTestEcP384PublicKeyPem2,
            algorithm: 'EC_SIGN_ED25519',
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

    test('caches response with remaining-TTL Cache-Control and refreshes after '
        'TTL expires', () async {
      var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      await withClock(Clock(() => now), () async {
        cloudKms.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/1',
          pem: kTestEcP384PublicKeyPem,
        );

        final handler = JwksHandler(
          config: makeConfig(jwksCacheTtlSeconds: 300),
          cloudKms: cloudKms,
        );

        final first = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(first.statusCode, HttpStatus.ok);
        expect(
          first.headers[HttpHeaders.cacheControlHeader],
          'public, max-age=300',
        );
        expect(cloudKms.listCallCount, 1);

        // Rotate key in KMS; cache should still serve previous response
        // before TTL even with arbitrary query parameters, with remaining
        // max-age.
        cloudKms.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/2',
          pem: kTestEcP384PublicKeyPem2,
        );
        now = now.add(const Duration(seconds: 299));

        final cached = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/api/v1/jwks?flushCache=true&v=2'),
          ),
        );
        expect(cached.statusCode, HttpStatus.ok);
        expect(
          cached.headers[HttpHeaders.cacheControlHeader],
          'public, max-age=1',
        );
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
        expect(
          refreshed.headers[HttpHeaders.cacheControlHeader],
          'public, max-age=300',
        );
        expect(cloudKms.listCallCount, 2);
        final refreshedBody =
            jsonDecode(await refreshed.readAsString()) as Map<String, Object?>;
        expect(refreshedBody['keys'], <Object>[jwk1.toJson(), jwk2.toJson()]);
      });
    });

    test(
      'emits no-store and skips caching when jwksCacheTtlSeconds is 0',
      () async {
        cloudKms.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/1',
          pem: kTestEcP384PublicKeyPem,
        );
        final handler = JwksHandler(
          config: makeConfig(jwksCacheTtlSeconds: 0),
          cloudKms: cloudKms,
        );

        final first = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(first.statusCode, HttpStatus.ok);
        expect(first.headers[HttpHeaders.cacheControlHeader], 'no-store');

        final second = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(second.statusCode, HttpStatus.ok);
        expect(second.headers[HttpHeaders.cacheControlHeader], 'no-store');
        expect(cloudKms.listCallCount, 2);
      },
    );

    test('coalesces concurrent cache misses into one KMS fetch', () async {
      final listStarted = Completer<void>();
      final gate = Completer<void>();
      var listCalls = 0;
      final slowKms = _DelayedListKmsService(
        delegate: cloudKms
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/1',
            pem: kTestEcP384PublicKeyPem,
          ),
        onList: () async {
          listCalls++;
          if (!listStarted.isCompleted) {
            listStarted.complete();
          }
          await gate.future;
        },
      );

      final handler = JwksHandler(config: makeConfig(), cloudKms: slowKms);
      final futures = List<Future<Response>>.generate(
        5,
        (_) =>
            handler(Request('GET', Uri.parse('http://localhost/api/v1/jwks'))),
      );

      await listStarted.future;
      expect(listCalls, 1);
      gate.complete();

      final responses = await futures.wait;
      for (final response in responses) {
        expect(response.statusCode, HttpStatus.ok);
        final body =
            jsonDecode(await response.readAsString()) as Map<String, Object?>;
        expect(body['keys'], <Object>[jwk1.toJson()]);
      }
      expect(listCalls, 1);
    });

    test('batches KMS getPublicKeyPem fetches across > 8 versions', () async {
      for (var i = 1; i <= 10; i++) {
        cloudKms.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/$i',
          pem: i.isOdd ? kTestEcP384PublicKeyPem : kTestEcP384PublicKeyPem2,
        );
      }

      final handler = JwksHandler(config: makeConfig(), cloudKms: cloudKms);
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );
      expect(response.statusCode, HttpStatus.ok);
      expect(cloudKms.getPublicKeyCallCount, 10);
      final body =
          jsonDecode(await response.readAsString()) as Map<String, Object?>;
      expect(body['keys'], <Object>[jwk1.toJson(), jwk2.toJson()]);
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
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'application/json',
      );
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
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
        expect(
          empty.headers[HttpHeaders.contentTypeHeader],
          'application/json',
        );
        expect(empty.headers[HttpHeaders.cacheControlHeader], 'no-store');
        expect(jsonDecode(await empty.readAsString()), <String, Object?>{
          'message': 'No active JWKS public keys configured.',
        });

        cloudKms.putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/1',
          pem: kTestEcP384PublicKeyPem,
        );
        final ok = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(ok.statusCode, HttpStatus.ok);
      },
    );

    test('returns 500 and does not cache on Cloud KMS error', () async {
      cloudKms
        ..putKeyVersion(
          '$cryptoKeyName/cryptoKeyVersions/1',
          pem: kTestEcP384PublicKeyPem,
        )
        ..listError = StateError('KMS unavailable');

      final handler = JwksHandler(config: makeConfig(), cloudKms: cloudKms);

      final failed = await handler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );
      expect(failed.statusCode, HttpStatus.internalServerError);
      expect(failed.headers[HttpHeaders.contentTypeHeader], 'application/json');
      expect(failed.headers[HttpHeaders.cacheControlHeader], 'no-store');
      expect(jsonDecode(await failed.readAsString()), <String, Object?>{
        'message': 'Failed to load JWKS public keys.',
      });

      cloudKms.listError = null;
      final recovered = await handler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );
      expect(recovered.statusCode, HttpStatus.ok);
    });

    test('serves healthy keys with no-store and does not cache partial JWKS on '
        'transient KMS error', () async {
      var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      await withClock(Clock(() => now), () async {
        cloudKms
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/1',
            pem: kTestEcP384PublicKeyPem,
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/2',
            pem: kTestEcP384PublicKeyPem2,
          );
        var failedVersion2Once = false;
        final flakyKms = _FlakyGetPublicKeyKmsService(
          delegate: cloudKms,
          onGetPublicKey: (String versionName) {
            if (!failedVersion2Once && versionName.endsWith('/2')) {
              failedVersion2Once = true;
              throw StateError('transient KMS error');
            }
          },
        );

        final handler = JwksHandler(
          config: makeConfig(jwksCacheTtlSeconds: 300),
          cloudKms: flakyKms,
        );

        final records = <LogRecord>[];
        final logSub = Logger('JwksHandler').onRecord.listen(records.add);
        addTearDown(logSub.cancel);

        final partial = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(partial.statusCode, HttpStatus.ok);
        expect(partial.headers[HttpHeaders.cacheControlHeader], 'no-store');
        final partialBody =
            jsonDecode(await partial.readAsString()) as Map<String, Object?>;
        expect(partialBody['keys'], <Object>[jwk1.toJson()]);
        expect(records, <Matcher>[
          warningLog('cryptoKeyVersions/2', isA<StateError>()),
        ]);

        // Next request 1s later must re-fetch rather than serve cached
        // partial keys.
        now = now.add(const Duration(seconds: 1));
        final recovered = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(recovered.statusCode, HttpStatus.ok);
        expect(
          recovered.headers[HttpHeaders.cacheControlHeader],
          'public, max-age=300',
        );
        final recoveredBody =
            jsonDecode(await recovered.readAsString()) as Map<String, Object?>;
        expect(recoveredBody['keys'], <Object>[jwk1.toJson(), jwk2.toJson()]);
      });
    });

    test(
      'returns 500 with sanitized JSON body and no-store when all PEMs fail',
      () async {
        cloudKms
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/1',
            pem: 'not-a-pem',
          )
          ..putKeyVersion(
            '$cryptoKeyName/cryptoKeyVersions/2',
            pem: kTestEcP384PublicKeyPem2,
          );
        final flakyKms = _FlakyGetPublicKeyKmsService(
          delegate: cloudKms,
          onGetPublicKey: (String v) {
            if (v.endsWith('/2')) throw StateError('kms-v2-err');
          },
        );
        final records = <LogRecord>[];
        final logSub = Logger('JwksHandler').onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        final badPemHandler = JwksHandler(
          config: makeConfig(),
          cloudKms: flakyKms,
        );
        final badPemResponse = await badPemHandler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(badPemResponse.statusCode, HttpStatus.internalServerError);
        expect(
          badPemResponse.headers[HttpHeaders.contentTypeHeader],
          'application/json',
        );
        expect(
          badPemResponse.headers[HttpHeaders.cacheControlHeader],
          'no-store',
        );
        expect(
          jsonDecode(await badPemResponse.readAsString()),
          <String, Object?>{'message': 'Failed to load JWKS public keys.'},
        );
        expect(records, <Matcher>[
          warningLog('cryptoKeyVersions/1', isA<FormatException>()),
          warningLog(
            'cryptoKeyVersions/2',
            isA<StateError>().having(
              (StateError e) => e.message,
              'msg',
              'kms-v2-err',
            ),
          ),
          isA<LogRecord>().having(
            (LogRecord r) => r.level,
            'level',
            Level.SEVERE,
          ),
        ]);
      },
    );
  });
}

final class _DelayedListKmsService implements CloudKmsService {
  _DelayedListKmsService({required this.delegate, required this.onList});

  final FakeCloudKmsService delegate;
  final Future<void> Function() onList;

  @override
  Future<List<String>> listEnabledEcP384KeyVersionNames(
    String cryptoKeyName,
  ) async {
    await onList();
    return delegate.listEnabledEcP384KeyVersionNames(cryptoKeyName);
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

final class _FlakyGetPublicKeyKmsService implements CloudKmsService {
  _FlakyGetPublicKeyKmsService({
    required this.delegate,
    required this.onGetPublicKey,
  });

  final FakeCloudKmsService delegate;
  final void Function(String keyVersionName) onGetPublicKey;

  @override
  Future<List<String>> listEnabledEcP384KeyVersionNames(String cryptoKeyName) =>
      delegate.listEnabledEcP384KeyVersionNames(cryptoKeyName);

  @override
  Future<String> getPublicKeyPem(String keyVersionName) async {
    onGetPublicKey(keyVersionName);
    return delegate.getPublicKeyPem(keyVersionName);
  }

  @override
  Future<Uint8List> asymmetricSign(String keyVersionName, Uint8List data) =>
      delegate.asymmetricSign(keyVersionName, data);

  @override
  void close() => delegate.close();
}

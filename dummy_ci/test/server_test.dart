// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  group('createDummyCiHandler', () {
    late DateTime now;
    late DummyCiConfig config;
    late FakeCloudKmsService cloudKms;
    late FakeTaskStore taskStore;
    late FakeTaskScheduler taskScheduler;
    late TestEcP384KeyPair cocoonKey;
    late Handler handler;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      cocoonKey = TestEcP384KeyPair.testKey1();
      config = DummyCiConfig(
        serviceBaseUrl: 'https://dummy-ci.example.run.app',
        cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
        cocoonCallbackUrl: 'https://cocoon.example.com/api/v1/partner/callback',
      );
      cloudKms = FakeCloudKmsService()
        ..putKeyVersion(
          '${config.jwksKmsKeyName}/cryptoKeyVersions/1',
          pem: kTestEcP384PublicKeyPem2,
        );
      taskStore = FakeTaskStore();
      taskScheduler = FakeTaskScheduler();

      final mockHttp = MockClient((_) async {
        return http.Response(
          jsonEncode(<String, Object>{
            'keys': <Map<String, Object>>[cocoonKey.publicJwk.toJson()],
          }),
          200,
        );
      });

      handler = createDummyCiHandler(
        config: config,
        cloudKms: cloudKms,
        taskStore: taskStore,
        taskScheduler: taskScheduler,
        httpClient: mockHttp,
      );
    });

    test('GET / returns 200 OK with minimal blank HTML document', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/')),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'text/html; charset=utf-8',
      );
      expect(await response.readAsString(), kBlankRootHtml);
    });

    test('GET /healthz returns 200 OK with status ok JSON', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/healthz')),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'application/json',
      );
      expect(jsonDecode(await response.readAsString()), <String, Object?>{
        'status': 'ok',
      });
    });

    test('GET /api/v1/jwks serves active ECDSA P-384 JWKS', () async {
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
      final expectedJwk = EcP384PublicJwk.fromPublicKeyPem(
        kTestEcP384PublicKeyPem2,
      );
      expect(jsonDecode(await response.readAsString()), <String, Object?>{
        'keys': <Map<String, Object>>[expectedJwk.toJson()],
      });
    });

    test(
      'routes POST /webhook, GET /status, and encoded GET /logs end to end',
      () async {
        await withClock(Clock.fixed(now), () async {
          const uid = 'routed.uid:1';
          final nowSec = now.millisecondsSinceEpoch ~/ 1000;
          final token = cocoonKey.signJwt(<String, Object?>{
            'iss': config.cocoonIssuer,
            'aud': config.webhookUrl,
            'iat': nowSec,
            'exp': nowSec + 300,
            'version': 'v1',
            'data': <String, Object?>{
              'uid': uid,
              'slug': 'flutter/flutter',
              'branch': 'main',
              'pr': 7,
              'sha': 'abc123',
            },
          });

          final response = await handler(
            Request(
              'POST',
              Uri.parse('http://localhost/webhook'),
              body: token,
              headers: const <String, String>{
                HttpHeaders.contentTypeHeader: 'application/jwt',
              },
            ),
          );

          expect(response.statusCode, HttpStatus.ok);
          expect(await taskStore.get(uid), isNotNull);
          expect(taskScheduler.scheduledTasks, hasLength(1));

          // Verify GET /status returns the persisted task and log URLs.
          final statusToken = cocoonKey.signJwt(<String, Object?>{
            'iss': config.cocoonIssuer,
            'aud': config.statusUrl,
            'iat': nowSec,
            'exp': nowSec + 300,
            'version': 'v1',
            'data': <String, Object?>{'uid': uid},
          });
          final statusResponse = await handler(
            Request(
              'GET',
              Uri.parse(
                'http://localhost/status?uid=${Uri.encodeQueryComponent(uid)}',
              ),
              headers: <String, String>{
                HttpHeaders.authorizationHeader: 'Bearer $statusToken',
              },
            ),
          );
          expect(statusResponse.statusCode, HttpStatus.ok);
          final statusJson =
              jsonDecode(await statusResponse.readAsString())
                  as Map<String, Object?>;
          expect(statusJson['status'], 'in_progress');
          final details = (statusJson['details'] as List<Object?>)
              .cast<Map<String, Object?>>();
          final emittedLogPath = Uri.parse(details.first['url'] as String).path;
          expect(emittedLogPath, contains('routed.uid%3A1'));

          // Follow the emitted percent-encoded log URL through shelf_router.
          final logsResponse = await handler(
            Request('GET', Uri.parse('http://localhost$emittedLogPath')),
          );
          expect(logsResponse.statusCode, HttpStatus.ok);
          expect(
            logsResponse.headers[HttpHeaders.contentTypeHeader],
            'text/plain; charset=utf-8',
          );
          expect(await logsResponse.readAsString(), contains(uid));
        });
      },
    );

    test('unknown route returns 404 Not Found', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/does-not-exist')),
      );

      expect(response.statusCode, HttpStatus.notFound);
    });

    test(
      'works with Cloud Logging middleware when loggingProjectId is set',
      () async {
        final cloudHandler = createDummyCiHandler(
          config: config,
          cloudKms: cloudKms,
          taskStore: taskStore,
          taskScheduler: taskScheduler,
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          loggingProjectId: 'flutter-dashboard-dev',
        );
        final response = await cloudHandler(
          Request('GET', Uri.parse('http://localhost/healthz')),
        );

        expect(response.statusCode, HttpStatus.ok);
        expect(jsonDecode(await response.readAsString()), <String, Object?>{
          'status': 'ok',
        });
      },
    );
  });
}

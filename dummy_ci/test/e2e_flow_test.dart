// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jose_plus/jose.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_keys.dart';

void main() {
  test(
    'end-to-end Pluggable CI flow: JWKS -> webhook -> status (in_progress) '
    '-> complete-run -> verified callback JWT -> status (terminal) -> logs',
    () async {
      var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      const taskUid = 'e2e:task-001';
      const serviceBaseUrl = 'https://dummy-ci.example.run.app';
      const cocoonJwksUrl = 'https://cocoon.example.com/api/v1/jwks';
      const cocoonCallbackUrl =
          'https://cocoon.example.com/api/v1/partner/callback';

      final cocoonKey = TestEcP384KeyPair.generate();
      final dummyCiKey = TestEcP384KeyPair.testKey1();
      final googleOidcKey = TestRsaKeyPair.generate(kid: 'google-e2e-kid');

      final config = DummyCiConfig(
        serviceBaseUrl: serviceBaseUrl,
        cocoonJwksUrl: cocoonJwksUrl,
        cocoonCallbackUrl: cocoonCallbackUrl,
        taskDelaySeconds: 300,
      );

      final cloudKms =
          FakeCloudKmsService(
            signHandler: (String versionName, Uint8List data) async =>
                dummyCiKey.signBytes(data),
          )..putKeyVersion(
            '${config.jwksKmsKeyName}/cryptoKeyVersions/1',
            pem: dummyCiKey.publicJwk.toPublicKeyPem(),
          );
      final taskStore = FakeTaskStore();
      final taskScheduler = FakeTaskScheduler();

      String? capturedCallbackJwt;
      String? capturedCallbackContentType;

      // Single MockClient simulating Cocoon JWKS, Google OIDC certs, and
      // Cocoon's callback endpoint.
      final mockHttp = MockClient((http.Request request) async {
        if (request.url.toString() == cocoonJwksUrl) {
          return http.Response(
            jsonEncode(<String, Object>{
              'keys': <Map<String, Object>>[cocoonKey.publicJwk.toJson()],
            }),
            200,
          );
        }
        if (request.url == GoogleOidcVerifier.defaultGoogleCertsUri) {
          return http.Response(
            jsonEncode(<String, Object>{
              'keys': <Map<String, Object>>[googleOidcKey.publicJwkJson],
            }),
            200,
          );
        }
        if (request.url.toString() == cocoonCallbackUrl) {
          capturedCallbackJwt = request.body;
          capturedCallbackContentType =
              request.headers[HttpHeaders.contentTypeHeader];
          return http.Response('{}', 200);
        }
        return http.Response('unexpected url: ${request.url}', 404);
      });

      final handler = createDummyCiHandler(
        config: config,
        cloudKms: cloudKms,
        taskStore: taskStore,
        taskScheduler: taskScheduler,
        httpClient: mockHttp,
        random: Random(7),
      );

      await withClock(Clock(() => now), () async {
        // Step 1: Cocoon fetches dummy_ci's public JWKS.
        final jwksResponse = await handler(
          Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
        );
        expect(jwksResponse.statusCode, HttpStatus.ok);
        final jwksJson =
            jsonDecode(await jwksResponse.readAsString())
                as Map<String, Object?>;
        final publishedKeys = (jwksJson['keys'] as List<Object?>)
            .cast<Map<String, dynamic>>();
        expect(publishedKeys, hasLength(1));

        // Step 2: Cocoon sends a signed POST /webhook dispatch.
        final nowSec = now.millisecondsSinceEpoch ~/ 1000;
        final webhookJwt = cocoonKey.signJwt(<String, Object?>{
          'iss': config.cocoonIssuer,
          'aud': config.webhookUrl,
          'iat': nowSec,
          'exp': nowSec + 300,
          'version': 'v1',
          'data': <String, Object?>{
            'uid': taskUid,
            'slug': 'flutter/flutter',
            'branch': 'main',
            'pr': 555,
            'sha': '1234567890abcdef',
          },
        });
        final webhookResponse = await handler(
          Request(
            'POST',
            Uri.parse('http://localhost/webhook'),
            body: webhookJwt,
            headers: const <String, String>{
              HttpHeaders.contentTypeHeader: 'application/jwt',
            },
          ),
        );
        expect(webhookResponse.statusCode, HttpStatus.ok);
        expect(jsonDecode(await webhookResponse.readAsString()), isEmpty);
        expect(capturedCallbackJwt, isNull);
        expect(taskScheduler.scheduledTasks, hasLength(1));
        expect(taskScheduler.scheduledTasks.single.uid, taskUid);

        // Step 3: Cocoon reconciles via GET /status?uid=... (in_progress).
        final statusUri = Uri(
          scheme: 'http',
          host: 'localhost',
          path: '/status',
          queryParameters: const <String, String>{'uid': taskUid},
        );
        final statusJwt1 = cocoonKey.signJwt(<String, Object?>{
          'iss': config.cocoonIssuer,
          'aud': config.statusUrl,
          'iat': nowSec,
          'exp': nowSec + 300,
          'version': 'v1',
          'data': <String, Object?>{'uid': taskUid},
        });
        final statusResponse1 = await handler(
          Request(
            'GET',
            statusUri,
            headers: <String, String>{
              HttpHeaders.authorizationHeader: 'Bearer $statusJwt1',
            },
          ),
        );
        expect(statusResponse1.statusCode, HttpStatus.ok);
        final statusBody1 =
            jsonDecode(await statusResponse1.readAsString())
                as Map<String, Object?>;
        expect(statusBody1['status'], 'in_progress');
        expect(statusBody1.containsKey('message'), isFalse);
        expect(statusBody1['details'], hasLength(4));

        // Step 4: 5 minutes later, Cloud Tasks invokes POST /complete-run with a
        // real RS256 Google OIDC token.
        now = now.add(const Duration(seconds: 300));
        final completeNowSec = now.millisecondsSinceEpoch ~/ 1000;
        final oidcToken = googleOidcKey.signJwt(<String, Object?>{
          'iss': 'https://accounts.google.com',
          'aud': config.completeRunUrl,
          'email': config.cloudTasksServiceAccountEmail,
          'email_verified': true,
          'iat': completeNowSec,
          'exp': completeNowSec + 3600,
        });

        final completeResponse = await handler(
          Request(
            'POST',
            Uri.parse('http://localhost/complete-run'),
            body: jsonEncode(<String, String>{'uid': taskUid}),
            headers: <String, String>{
              HttpHeaders.contentTypeHeader: 'application/json',
              HttpHeaders.authorizationHeader: 'Bearer $oidcToken',
            },
          ),
        );
        expect(completeResponse.statusCode, HttpStatus.ok);
        expect(capturedCallbackJwt, isNotNull);
        expect(capturedCallbackContentType, startsWith('application/jwt'));

        // Step 5: Verify outbound callback JWT against dummy_ci's own published
        // /api/v1/jwks!
        final partnerKeyStore = JsonWebKeyStore()
          ..addKey(JsonWebKey.fromJson(publishedKeys.single)!);
        final callbackJws = JsonWebSignature.fromCompactSerialization(
          capturedCallbackJwt!,
        );
        final callbackPayload = await callbackJws.getPayload(
          partnerKeyStore,
          allowedAlgorithms: const <String>['ES384'],
        );
        final callbackClaims =
            jsonDecode(callbackPayload.stringContent) as Map<String, Object?>;

        expect(callbackClaims.containsKey('version'), isFalse);
        expect(callbackClaims['iss'], config.partnerIssuer);
        expect(callbackClaims['aud'], config.cocoonCallbackUrl);
        expect(callbackClaims['iat'], completeNowSec);
        expect(callbackClaims['exp'], completeNowSec + 300);

        final callbackData = callbackClaims['data'] as Map<String, Object?>;
        expect(callbackData['uid'], taskUid);
        final terminalStatus = TaskStatus.fromWireValue(
          callbackData['status'] as String,
        );
        expect(terminalStatus.isTerminal, isTrue);
        expect(callbackData['message'], isA<String>());
        final callbackDetails = (callbackData['details'] as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(callbackDetails, hasLength(4));
        for (final detail in callbackDetails) {
          final detailStatus = TaskStatus.fromWireValue(
            detail['status'] as String,
          );
          expect(detailStatus.isTerminal, isTrue);
          expect(
            detail['url'],
            config.logUrl(taskUid, detail['name'] as String),
          );
        }

        // Step 6: GET /status now reflects the exact same terminal outcome.
        final statusJwt2 = cocoonKey.signJwt(<String, Object?>{
          'iss': config.cocoonIssuer,
          'aud': config.statusUrl,
          'iat': completeNowSec,
          'exp': completeNowSec + 300,
          'version': 'v1',
          'data': <String, Object?>{'uid': taskUid},
        });
        final statusResponse2 = await handler(
          Request(
            'GET',
            statusUri,
            headers: <String, String>{
              HttpHeaders.authorizationHeader: 'Bearer $statusJwt2',
            },
          ),
        );
        expect(statusResponse2.statusCode, HttpStatus.ok);
        final statusBody2 =
            jsonDecode(await statusResponse2.readAsString())
                as Map<String, Object?>;
        expect(statusBody2['status'], terminalStatus.wireValue);
        expect(statusBody2['message'], callbackData['message']);
        expect(statusBody2['details'], callbackDetails);

        // Step 7: Follow the exact emitted log URL path from the callback JWT
        // (validating route and percent-encoding alignment end-to-end).
        final emittedLogUri = Uri.parse(callbackDetails.first['url'] as String);
        final firstSuiteStatus = callbackDetails.first['status'] as String;
        final logsResponse = await handler(
          Request('GET', Uri.parse('http://localhost${emittedLogUri.path}')),
        );
        expect(logsResponse.statusCode, HttpStatus.ok);
        final logText = await logsResponse.readAsString();
        expect(logText, contains('Task UID:     $taskUid'));
        expect(logText, contains('Suite Status: $firstSuiteStatus'));
        expect(logText, contains('Task Status:  ${terminalStatus.wireValue}'));
      });
    },
  );
}

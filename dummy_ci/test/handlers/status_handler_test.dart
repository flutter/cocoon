// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:cocoon_server/es384_jwt_verifier.dart';
import 'package:cocoon_server/jwks_client.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  const serviceBaseUrl = 'https://dummy-ci.example.run.app';
  const cocoonJwksUrl = 'https://cocoon.example.com/api/v1/jwks';
  const cocoonCallbackUrl =
      'https://cocoon.example.com/api/v1/partner/callback';

  group('StatusHandler', () {
    late DateTime now;
    late TestEcP384KeyPair cocoonKey;
    late DummyCiConfig config;
    late FakeTaskStore taskStore;
    late StatusHandler handler;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      cocoonKey = TestEcP384KeyPair.testKey1();
      config = DummyCiConfig(
        serviceBaseUrl: serviceBaseUrl,
        cocoonJwksUrl: cocoonJwksUrl,
        cocoonCallbackUrl: cocoonCallbackUrl,
      );
      taskStore = FakeTaskStore();

      final jwksClient = JwksClient(
        jwksUri: Uri.parse(cocoonJwksUrl),
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object>{
              'keys': <Map<String, Object>>[cocoonKey.publicJwk.toJson()],
            }),
            200,
          );
        }),
      );
      final verifier = Es384JwtVerifier(
        jwksClient: jwksClient,
        expectedIssuer: config.cocoonIssuer,
        clockSkew: config.jwtClockSkew,
      );

      handler = StatusHandler(
        config: config,
        jwtVerifier: verifier,
        taskStore: taskStore,
      );
    });

    String makeStatusJwt({
      Object? uid = 'task-uid-1',
      String? version = 'v1',
      bool omitVersion = false,
      String? audOverride,
      int? expOverride,
      bool omitData = false,
    }) {
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      return cocoonKey.signJwt(<String, Object?>{
        'iss': config.cocoonIssuer,
        'aud': audOverride ?? config.statusUrl,
        'iat': nowSec,
        'exp': expOverride ?? (nowSec + 300),
        if (!omitVersion) 'version': version,
        if (!omitData) 'data': <String, Object?>{'uid': uid},
      });
    }

    TaskRecord makeTask({
      String uid = 'task-uid-1',
      TaskStatus status = TaskStatus.inProgress,
      String? message,
    }) {
      return TaskRecord(
        uid: uid,
        slug: 'flutter/flutter',
        branch: 'main',
        pr: 42,
        sha: 'abcdef1234',
        status: status,
        message: message,
        details: <TaskDetail>[
          TaskDetail(
            name: 'device_1_test_suite_1',
            status: status,
            url: config.logUrl(uid, 'device_1_test_suite_1'),
          ),
        ],
        taskScheduled: true,
        callbackDelivered: status.isTerminal,
        createdAt: now,
        updatedAt: now,
        completedAt: status.isTerminal ? now : null,
      );
    }

    Future<Response> callAtNow(Request request) =>
        withClock(Clock.fixed(now), () => handler(request));

    Future<void> expectJsonError(
      Response response,
      int statusCode,
      String expectedMessageSubstring, {
      bool expectBearerChallenge = false,
    }) async {
      expect(response.statusCode, statusCode);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'application/json',
      );
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
      if (expectBearerChallenge) {
        expect(response.headers[HttpHeaders.wwwAuthenticateHeader], 'Bearer');
      }
      final body =
          jsonDecode(await response.readAsString()) as Map<String, Object?>;
      expect(body['message'], contains(expectedMessageSubstring));
    }

    test('returns 200 for in_progress task without message field', () async {
      taskStore.put(makeTask());

      final response = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader: 'Bearer ${makeStatusJwt()}',
          },
        ),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'application/json',
      );
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
      final body =
          jsonDecode(await response.readAsString()) as Map<String, Object?>;
      expect(body.containsKey('message'), isFalse);
      expect(body, <String, Object?>{
        'status': 'in_progress',
        'details': <Map<String, Object>>[
          <String, Object>{
            'name': 'device_1_test_suite_1',
            'status': 'in_progress',
            'url': '$serviceBaseUrl/logs/task-uid-1/device_1_test_suite_1',
          },
        ],
      });
    });

    test('returns 200 for terminal task including message', () async {
      taskStore.put(
        makeTask(status: TaskStatus.failed, message: '1 of 4 suites failed.'),
      );

      final response = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader: 'bearer ${makeStatusJwt()}',
          },
        ),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
      final body =
          jsonDecode(await response.readAsString()) as Map<String, Object?>;
      expect(body['status'], 'failed');
      expect(body['message'], '1 of 4 suites failed.');
    });

    test('returns 401 with WWW-Authenticate: Bearer when Authorization header '
        'or JWT is invalid', () async {
      final missing = await callAtNow(
        Request('GET', Uri.parse('http://localhost/status?uid=task-uid-1')),
      );
      await expectJsonError(
        missing,
        HttpStatus.unauthorized,
        'Missing or malformed Authorization Bearer token',
        expectBearerChallenge: true,
      );

      final basic = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: const <String, String>{
            HttpHeaders.authorizationHeader: 'Basic dXNlcjpwYXNz',
          },
        ),
      );
      await expectJsonError(
        basic,
        HttpStatus.unauthorized,
        'Missing or malformed Authorization Bearer token',
        expectBearerChallenge: true,
      );

      final wrongAud = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(audOverride: config.webhookUrl)}',
          },
        ),
      );
      await expectJsonError(
        wrongAud,
        HttpStatus.unauthorized,
        'Invalid status JWT',
        expectBearerChallenge: true,
      );

      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      final expired = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(expOverride: nowSec - 120)}',
          },
        ),
      );
      await expectJsonError(
        expired,
        HttpStatus.unauthorized,
        'Invalid status JWT',
        expectBearerChallenge: true,
      );
    });

    test('returns 503 on transient JWKS fetch failure and 500 on unexpected '
        'verifier error', () async {
      final outageVerifier = Es384JwtVerifier(
        jwksClient: JwksClient(
          jwksUri: Uri.parse(cocoonJwksUrl),
          httpClient: MockClient((_) async => http.Response('{}', 503)),
        ),
        expectedIssuer: config.cocoonIssuer,
        clockSkew: config.jwtClockSkew,
      );
      final outageHandler = StatusHandler(
        config: config,
        jwtVerifier: outageVerifier,
        taskStore: taskStore,
      );
      final outageResponse = await withClock(
        Clock.fixed(now),
        () => outageHandler(
          Request(
            'GET',
            Uri.parse('http://localhost/status?uid=task-uid-1'),
            headers: <String, String>{
              HttpHeaders.authorizationHeader: 'Bearer ${makeStatusJwt()}',
            },
          ),
        ),
      );
      await expectJsonError(
        outageResponse,
        HttpStatus.serviceUnavailable,
        'JWKS unavailable',
      );

      // Missing serviceBaseUrl makes config.statusUrl throw StateError inside
      // the verify try/catch block, verifying the JSON 500 fallback.
      final badConfigHandler = StatusHandler(
        config: DummyCiConfig(
          serviceBaseUrl: '',
          cocoonJwksUrl: cocoonJwksUrl,
          cocoonCallbackUrl: cocoonCallbackUrl,
        ),
        jwtVerifier: outageVerifier,
        taskStore: taskStore,
      );
      final unexpectedResponse = await withClock(
        Clock.fixed(now),
        () => badConfigHandler(
          Request(
            'GET',
            Uri.parse('http://localhost/status?uid=task-uid-1'),
            headers: <String, String>{
              HttpHeaders.authorizationHeader: 'Bearer ${makeStatusJwt()}',
            },
          ),
        ),
      );
      await expectJsonError(
        unexpectedResponse,
        HttpStatus.internalServerError,
        'Failed to verify status JWT',
      );
    });

    test('returns 400 when uid query param, version, or data claim is '
        'invalid', () async {
      final missingUid = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader: 'Bearer ${makeStatusJwt()}',
          },
        ),
      );
      await expectJsonError(
        missingUid,
        HttpStatus.badRequest,
        'Missing or invalid "uid" query parameter',
      );

      final traversalUid = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=../escape'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(uid: '../escape')}',
          },
        ),
      );
      await expectJsonError(
        traversalUid,
        HttpStatus.badRequest,
        'Missing or invalid "uid" query parameter',
      );

      final duplicateUid = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=other&uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader: 'Bearer ${makeStatusJwt()}',
          },
        ),
      );
      await expectJsonError(
        duplicateUid,
        HttpStatus.badRequest,
        'Missing or invalid "uid" query parameter',
      );

      final paddedUid = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=%20task-uid-1%20'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader: 'Bearer ${makeStatusJwt()}',
          },
        ),
      );
      await expectJsonError(
        paddedUid,
        HttpStatus.badRequest,
        'Missing or invalid "uid" query parameter',
      );

      final missingVersion = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(omitVersion: true)}',
          },
        ),
      );
      await expectJsonError(
        missingVersion,
        HttpStatus.badRequest,
        'Unsupported status payload version',
      );

      final badVersion = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(version: 'v2')}',
          },
        ),
      );
      await expectJsonError(
        badVersion,
        HttpStatus.badRequest,
        'Unsupported status payload version',
      );

      final missingData = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(omitData: true)}',
          },
        ),
      );
      await expectJsonError(
        missingData,
        HttpStatus.badRequest,
        '"data" must be a JSON map',
      );

      final nonStringDataUid = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(uid: 12345)}',
          },
        ),
      );
      await expectJsonError(
        nonStringDataUid,
        HttpStatus.badRequest,
        'does not match JWT "data.uid"',
      );

      final mismatched = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=other-uid'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(uid: 'task-uid-1')}',
          },
        ),
      );
      await expectJsonError(
        mismatched,
        HttpStatus.badRequest,
        'does not match JWT "data.uid"',
      );
    });

    test('returns 404 when task does not exist', () async {
      final response = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=missing-uid'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader:
                'Bearer ${makeStatusJwt(uid: 'missing-uid')}',
          },
        ),
      );
      await expectJsonError(response, HttpStatus.notFound, 'Task not found.');
    });

    test('returns 500 JSON error on TaskStore failure', () async {
      taskStore.getError = StateError('Firestore unavailable');

      final response = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: <String, String>{
            HttpHeaders.authorizationHeader: 'Bearer ${makeStatusJwt()}',
          },
        ),
      );
      await expectJsonError(
        response,
        HttpStatus.internalServerError,
        'Failed to fetch task status.',
      );
    });
  });
}

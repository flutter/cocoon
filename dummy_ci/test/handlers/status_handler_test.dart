// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_keys.dart';

void main() {
  const serviceBaseUrl = 'https://dummy-ci.example.run.app';
  const cocoonJwksUrl = 'https://cocoon.example.com/api/v1/jwks';
  const cocoonCallbackUrl =
      'https://cocoon.example.com/api/v1/partner/callback';

  group('StatusHandler', () {
    late DateTime now;
    late TestEd25519KeyPair cocoonKey;
    late DummyCiConfig config;
    late FakeTaskStore taskStore;
    late StatusHandler handler;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      cocoonKey = TestEd25519KeyPair.rfc8037();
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
      final verifier = CocoonJwtVerifier(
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
      String uid = 'task-uid-1',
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
      final body =
          jsonDecode(await response.readAsString()) as Map<String, Object?>;
      expect(body['status'], 'failed');
      expect(body['message'], '1 of 4 suites failed.');
    });

    test('returns 401 when Authorization header or JWT is invalid', () async {
      final missing = await callAtNow(
        Request('GET', Uri.parse('http://localhost/status?uid=task-uid-1')),
      );
      expect(missing.statusCode, HttpStatus.unauthorized);

      final basic = await callAtNow(
        Request(
          'GET',
          Uri.parse('http://localhost/status?uid=task-uid-1'),
          headers: const <String, String>{
            HttpHeaders.authorizationHeader: 'Basic dXNlcjpwYXNz',
          },
        ),
      );
      expect(basic.statusCode, HttpStatus.unauthorized);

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
      expect(wrongAud.statusCode, HttpStatus.unauthorized);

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
      expect(expired.statusCode, HttpStatus.unauthorized);
    });

    test(
      'returns 400 when uid query param is missing, invalid, or mismatched',
      () async {
        final missingUid = await callAtNow(
          Request(
            'GET',
            Uri.parse('http://localhost/status'),
            headers: <String, String>{
              HttpHeaders.authorizationHeader: 'Bearer ${makeStatusJwt()}',
            },
          ),
        );
        expect(missingUid.statusCode, HttpStatus.badRequest);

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
        expect(mismatched.statusCode, HttpStatus.badRequest);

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
        expect(missingData.statusCode, HttpStatus.badRequest);
      },
    );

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
      expect(response.statusCode, HttpStatus.notFound);
    });
  });
}

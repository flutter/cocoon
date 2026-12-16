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

  group('WebhookHandler', () {
    late DateTime now;
    late TestEcP384KeyPair cocoonKey;
    late DummyCiConfig config;
    late FakeTaskStore taskStore;
    late FakeTaskScheduler taskScheduler;
    late WebhookHandler handler;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      cocoonKey = TestEcP384KeyPair.testKey1();
      config = DummyCiConfig(
        serviceBaseUrl: serviceBaseUrl,
        cocoonJwksUrl: cocoonJwksUrl,
        cocoonCallbackUrl: cocoonCallbackUrl,
        taskDelaySeconds: 300,
      );
      taskStore = FakeTaskStore();
      taskScheduler = FakeTaskScheduler();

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

      handler = WebhookHandler(
        config: config,
        jwtVerifier: verifier,
        taskStore: taskStore,
        taskScheduler: taskScheduler,
      );
    });

    String makeSignedWebhookJwt({
      String uid = 'task-uid-1',
      String version = 'v1',
      Map<String, Object?>? dataOverride,
      String? audOverride,
      int? expOverride,
    }) {
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      return cocoonKey.signJwt(<String, Object?>{
        'iss': config.cocoonIssuer,
        'aud': audOverride ?? config.webhookUrl,
        'iat': nowSec,
        'exp': expOverride ?? (nowSec + 300),
        'version': version,
        'extra_claim': 'ignored',
        'data':
            dataOverride ??
            <String, Object?>{
              'uid': uid,
              'slug': 'flutter/flutter',
              'branch': 'main',
              'pr': 99,
              'sha': '0123456789abcdef',
              'unknown_future_field': 123,
            },
      });
    }

    Request makeWebhookRequest(
      String body, {
      String? contentType = 'application/jwt; charset=utf-8',
    }) {
      return Request(
        'POST',
        Uri.parse('http://localhost/webhook'),
        body: body,
        headers: <String, String>{HttpHeaders.contentTypeHeader: ?contentType},
      );
    }

    Future<Response> callAtNow(Request request) =>
        withClock(Clock.fixed(now), () => handler(request));

    test('accepts valid JWT, persists task, schedules delayed run, '
        'and returns 200 {}', () async {
      final response = await callAtNow(
        makeWebhookRequest(makeSignedWebhookJwt()),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'application/json',
      );
      expect(jsonDecode(await response.readAsString()), <String, Object?>{});

      final stored = await taskStore.get('task-uid-1');
      expect(stored, isNotNull);
      expect(stored!.status, TaskStatus.inProgress);
      expect(stored.slug, 'flutter/flutter');
      expect(stored.branch, 'main');
      expect(stored.pr, 99);
      expect(stored.sha, '0123456789abcdef');
      expect(stored.taskScheduled, isTrue);
      expect(stored.callbackDelivered, isFalse);
      expect(stored.message, isNull);
      expect(stored.completedAt, isNull);
      expect(stored.details, hasLength(4));
      expect(
        stored.details.first.url,
        '$serviceBaseUrl/logs/task-uid-1/device_1_test_suite_1',
      );

      expect(taskScheduler.scheduledTasks, hasLength(1));
      expect(taskScheduler.scheduledTasks.single.uid, 'task-uid-1');
      expect(
        taskScheduler.scheduledTasks.single.scheduleTime,
        now.add(const Duration(seconds: 300)),
      );
    });

    test('rejects missing or wrong Content-Type with 400', () async {
      final missing = await handler(
        makeWebhookRequest(makeSignedWebhookJwt(), contentType: null),
      );
      expect(missing.statusCode, HttpStatus.badRequest);
      expect(missing.headers[HttpHeaders.cacheControlHeader], 'no-store');

      final wrong = await handler(
        makeWebhookRequest(
          makeSignedWebhookJwt(),
          contentType: 'application/json',
        ),
      );
      expect(wrong.statusCode, HttpStatus.badRequest);
    });

    test('rejects bodies exceeding 64 KB with 413 (Content-Length and '
        'chunked stream)', () async {
      final oversized = 'a' * (kMaxWebhookBodyBytes + 1);
      final withContentLength = await handler(makeWebhookRequest(oversized));
      expect(withContentLength.statusCode, HttpStatus.requestEntityTooLarge);

      final chunk = List<int>.filled(32 * 1024, 0x61);
      final chunkedRequest = Request(
        'POST',
        Uri.parse('http://localhost/webhook'),
        body: Stream<List<int>>.fromIterable(<List<int>>[
          chunk,
          chunk,
          <int>[0x61],
        ]),
        headers: const <String, String>{
          HttpHeaders.contentTypeHeader: 'application/jwt',
        },
      );
      expect(chunkedRequest.contentLength, isNull);
      final chunkedResponse = await handler(chunkedRequest);
      expect(chunkedResponse.statusCode, HttpStatus.requestEntityTooLarge);
    });

    test('rejects malformed UTF-8 body stream with 401', () async {
      final malformedRequest = Request(
        'POST',
        Uri.parse('http://localhost/webhook'),
        body: Stream<List<int>>.value(const <int>[0xFF, 0xFE]),
        headers: const <String, String>{
          HttpHeaders.contentTypeHeader: 'application/jwt',
        },
      );
      final response = await handler(malformedRequest);
      expect(response.statusCode, HttpStatus.unauthorized);
      expect(jsonDecode(await response.readAsString()), <String, Object?>{
        'message': 'Invalid JWT encoding.',
      });
    });

    test('returns 503 Service Unavailable on transient JWKS outage', () async {
      final outageVerifier = Es384JwtVerifier(
        jwksClient: JwksClient(
          jwksUri: Uri.parse(cocoonJwksUrl),
          httpClient: MockClient(
            (_) async => http.Response('unavailable', 503),
          ),
        ),
        expectedIssuer: config.cocoonIssuer,
        clockSkew: config.jwtClockSkew,
      );
      final outageHandler = WebhookHandler(
        config: config,
        jwtVerifier: outageVerifier,
        taskStore: taskStore,
        taskScheduler: taskScheduler,
      );

      final response = await withClock(
        Clock.fixed(now),
        () => outageHandler(makeWebhookRequest(makeSignedWebhookJwt())),
      );
      expect(response.statusCode, HttpStatus.serviceUnavailable);
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
      expect(taskScheduler.scheduledTasks, isEmpty);
    });

    test('rejects invalid or expired JWT with 401', () async {
      final badSig = await callAtNow(makeWebhookRequest('not.a.jwt'));
      expect(badSig.statusCode, HttpStatus.unauthorized);

      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      final expired = await callAtNow(
        makeWebhookRequest(makeSignedWebhookJwt(expOverride: nowSec - 120)),
      );
      expect(expired.statusCode, HttpStatus.unauthorized);

      final wrongAud = await callAtNow(
        makeWebhookRequest(
          makeSignedWebhookJwt(audOverride: '$serviceBaseUrl/status'),
        ),
      );
      expect(wrongAud.statusCode, HttpStatus.unauthorized);
    });

    test('rejects invalid payload schema with 400', () async {
      final badVersion = await callAtNow(
        makeWebhookRequest(makeSignedWebhookJwt(version: 'v2')),
      );
      expect(badVersion.statusCode, HttpStatus.badRequest);

      final badUid = await callAtNow(
        makeWebhookRequest(makeSignedWebhookJwt(uid: '../escape')),
      );
      expect(badUid.statusCode, HttpStatus.badRequest);
    });

    test('returns 409 Conflict for duplicate scheduled uid', () async {
      final jwt = makeSignedWebhookJwt();
      final first = await callAtNow(makeWebhookRequest(jwt));
      expect(first.statusCode, HttpStatus.ok);

      final duplicate = await callAtNow(makeWebhookRequest(jwt));
      expect(duplicate.statusCode, HttpStatus.conflict);
      expect(jsonDecode(await duplicate.readAsString()), <String, Object?>{
        'message': 'Task already exists.',
      });
      expect(taskScheduler.scheduledTasks, hasLength(1));
    });

    test(
      'recovery branch rejects terminal tasks and conflicting metadata',
      () async {
        final terminal = TaskRecord.initialFromWebhook(
          const WebhookPayload(
            uid: 'task-uid-1',
            slug: 'flutter/flutter',
            branch: 'main',
            pr: 99,
            sha: '0123456789abcdef',
          ),
          now: now,
          logUrlBuilder: config.logUrl,
        ).copyWith(status: TaskStatus.succeeded, completedAt: now);
        await taskStore.createIfAbsent(terminal);

        final terminalRetry = await callAtNow(
          makeWebhookRequest(makeSignedWebhookJwt()),
        );
        expect(terminalRetry.statusCode, HttpStatus.conflict);
        expect(taskScheduler.scheduledTasks, isEmpty);

        await taskStore.createIfAbsent(
          TaskRecord.initialFromWebhook(
            const WebhookPayload(
              uid: 'task-uid-2',
              slug: 'flutter/flutter',
              branch: 'main',
              pr: 99,
              sha: 'aaaaaaaaaaaaaaaa',
            ),
            now: now,
            logUrlBuilder: config.logUrl,
          ),
        );

        final mismatches = <Map<String, Object?>>[
          <String, Object?>{
            'uid': 'task-uid-2',
            'slug': 'flutter/engine',
            'branch': 'main',
            'pr': 99,
            'sha': 'aaaaaaaaaaaaaaaa',
          },
          <String, Object?>{
            'uid': 'task-uid-2',
            'slug': 'flutter/flutter',
            'branch': 'beta',
            'pr': 99,
            'sha': 'aaaaaaaaaaaaaaaa',
          },
          <String, Object?>{
            'uid': 'task-uid-2',
            'slug': 'flutter/flutter',
            'branch': 'main',
            'pr': 100,
            'sha': 'aaaaaaaaaaaaaaaa',
          },
          <String, Object?>{
            'uid': 'task-uid-2',
            'slug': 'flutter/flutter',
            'branch': 'main',
            'pr': 99,
            'sha': 'bbbbbbbbbbbbbbbb',
          },
        ];

        for (final data in mismatches) {
          final response = await callAtNow(
            makeWebhookRequest(makeSignedWebhookJwt(dataOverride: data)),
          );
          expect(response.statusCode, HttpStatus.conflict);
        }
        expect(taskScheduler.scheduledTasks, isEmpty);
      },
    );

    test('returns 500 on enqueue failure and recovers on retry when '
        'task_scheduled is false', () async {
      final jwt = makeSignedWebhookJwt();
      taskScheduler.scheduleError = StateError('Cloud Tasks transient error');

      final first = await callAtNow(makeWebhookRequest(jwt));
      expect(first.statusCode, HttpStatus.internalServerError);

      final afterFailure = await taskStore.get('task-uid-1');
      expect(afterFailure, isNotNull);
      expect(afterFailure!.taskScheduled, isFalse);

      // Retry after Cloud Tasks recovers: should enqueue and mark scheduled.
      taskScheduler.scheduleError = null;
      final retry = await callAtNow(makeWebhookRequest(jwt));
      expect(retry.statusCode, HttpStatus.ok);

      final afterRecovery = await taskStore.get('task-uid-1');
      expect(afterRecovery!.taskScheduled, isTrue);
      expect(taskScheduler.scheduledTasks, hasLength(1));
    });

    test(
      'returns 500 JSON error when reading request body fails with IOException',
      () async {
        final request = Request(
          'POST',
          Uri.parse('http://localhost/webhook'),
          body: Stream<List<int>>.error(const SocketException('reset by peer')),
          headers: const <String, String>{
            HttpHeaders.contentTypeHeader: 'application/jwt',
          },
        );
        final response = await callAtNow(request);
        expect(response.statusCode, HttpStatus.internalServerError);
        expect(
          response.headers[HttpHeaders.contentTypeHeader],
          'application/json',
        );
        expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
        expect(jsonDecode(await response.readAsString()), <String, Object?>{
          'message': 'Failed to read request body.',
        });
      },
    );
  });
}

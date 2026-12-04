// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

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

  group('CompleteRunHandler', () {
    late DateTime now;
    late DummyCiConfig config;
    late FakeOidcVerifier oidcVerifier;
    late FakeTaskStore taskStore;
    late TestEd25519KeyPair partnerKey;
    late FakeCloudKmsService cloudKms;
    late int callbackStatusCode;
    late List<String> sentCallbacks;

    CompleteRunHandler buildHandler({Random? random}) {
      return CompleteRunHandler(
        config: config,
        oidcVerifier: oidcVerifier,
        taskStore: taskStore,
        outcomeGenerator: OutcomeGenerator(random: random ?? Random(42)),
        jwtSigner: Ed25519JwtSigner(
          cloudKms: cloudKms,
          cryptoKeyName: config.jwksKmsKeyName,
        ),
        callbackClient: CocoonCallbackClient(
          callbackUri: Uri.parse(cocoonCallbackUrl),
          httpClient: MockClient((http.Request request) async {
            sentCallbacks.add(request.body);
            return http.Response('{"ok":true}', callbackStatusCode);
          }),
        ),
      );
    }

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 5, 0);
      config = DummyCiConfig(
        serviceBaseUrl: serviceBaseUrl,
        cocoonJwksUrl: cocoonJwksUrl,
        cocoonCallbackUrl: cocoonCallbackUrl,
      );
      oidcVerifier = FakeOidcVerifier(expectedToken: 'valid-oidc-token');
      taskStore = FakeTaskStore();
      partnerKey = TestEd25519KeyPair.rfc8037();
      cloudKms =
          FakeCloudKmsService(
            signHandler: (String version, Uint8List data) async =>
                partnerKey.signBytes(data),
          )..putKeyVersion(
            '${config.jwksKmsKeyName}/cryptoKeyVersions/1',
            pem: partnerKey.publicJwk.toPublicKeyPem(),
          );
      callbackStatusCode = 200;
      sentCallbacks = <String>[];
    });

    TaskRecord seedInProgressTask(String uid) {
      final task = TaskRecord.initialFromWebhook(
        WebhookPayload(
          uid: uid,
          slug: 'flutter/flutter',
          branch: 'main',
          pr: 123,
          sha: 'abcdef',
        ),
        now: now.subtract(const Duration(minutes: 5)),
        logUrlBuilder: config.logUrl,
      ).copyWith(taskScheduled: true);
      taskStore.put(task);
      return task;
    }

    Request makeRequest(
      Object body, {
      String? authHeader = 'Bearer valid-oidc-token',
    }) {
      return Request(
        'POST',
        Uri.parse('http://localhost/complete-run'),
        body: body is String ? body : jsonEncode(body),
        headers: <String, String>{
          HttpHeaders.contentTypeHeader: 'application/json',
          HttpHeaders.authorizationHeader: ?authHeader,
        },
      );
    }

    test('returns 401 when OIDC Bearer token is missing or rejected', () async {
      final handler = buildHandler();

      final missing = await handler(
        makeRequest(<String, String>{'uid': 'task-1'}, authHeader: null),
      );
      expect(missing.statusCode, HttpStatus.unauthorized);

      final wrongToken = await handler(
        makeRequest(<String, String>{
          'uid': 'task-1',
        }, authHeader: 'Bearer wrong-token'),
      );
      expect(wrongToken.statusCode, HttpStatus.unauthorized);
    });

    test('returns 400 on invalid JSON or missing/invalid uid', () async {
      final handler = buildHandler();

      expect(
        (await handler(makeRequest('not-json'))).statusCode,
        HttpStatus.badRequest,
      );
      expect(
        (await handler(makeRequest(<String, Object>{}))).statusCode,
        HttpStatus.badRequest,
      );
      expect(
        (await handler(
          makeRequest(<String, String>{'uid': '../bad'}),
        )).statusCode,
        HttpStatus.badRequest,
      );
    });

    test('returns 200 without callback when task does not exist', () async {
      final handler = buildHandler();
      final response = await handler(
        makeRequest(<String, String>{'uid': 'missing-uid'}),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(sentCallbacks, isEmpty);
    });

    test(
      'persists terminal outcome, delivers signed callback, and is idempotent',
      () async {
        await withClock(Clock.fixed(now), () async {
          seedInProgressTask('task-1');
          final handler = buildHandler();

          final first = await handler(
            makeRequest(<String, String>{'uid': 'task-1'}),
          );
          expect(first.statusCode, HttpStatus.ok);
          expect(sentCallbacks, hasLength(1));

          final stored = await taskStore.get('task-1');
          expect(stored!.status.isTerminal, isTrue);
          expect(stored.message, isNotNull);
          expect(stored.completedAt, now);
          expect(stored.callbackDelivered, isTrue);

          // Duplicate delivery is a no-op 200 OK.
          final second = await handler(
            makeRequest(<String, String>{'uid': 'task-1'}),
          );
          expect(second.statusCode, HttpStatus.ok);
          expect(sentCallbacks, hasLength(1));
        });
      },
    );

    test(
      'persists outcome before callback so 503 retries never re-roll status',
      () async {
        seedInProgressTask('task-retry');
        callbackStatusCode = 503;

        // Distinct sequence random: if re-rolled on retry, status would change!
        final handler = buildHandler(random: _IncrementingRandom());

        final attempt1 = await handler(
          makeRequest(<String, String>{'uid': 'task-retry'}),
        );
        expect(attempt1.statusCode, HttpStatus.serviceUnavailable);
        expect(sentCallbacks, hasLength(1));

        final afterAttempt1 = await taskStore.get('task-retry');
        expect(afterAttempt1!.status.isTerminal, isTrue);
        expect(afterAttempt1.callbackDelivered, isFalse);

        // Retry now succeeds and must send the EXACT same persisted outcome.
        callbackStatusCode = 200;
        final attempt2 = await handler(
          makeRequest(<String, String>{'uid': 'task-retry'}),
        );
        expect(attempt2.statusCode, HttpStatus.ok);
        expect(sentCallbacks, hasLength(2));

        final afterAttempt2 = await taskStore.get('task-retry');
        expect(afterAttempt2!.status, afterAttempt1.status);
        expect(afterAttempt2.message, afterAttempt1.message);
        expect(afterAttempt2.details, afterAttempt1.details);
        expect(afterAttempt2.callbackDelivered, isTrue);
      },
    );

    test(
      'returns 200 and marks callback_delivered on permanent 409/4xx rejection',
      () async {
        seedInProgressTask('task-409');
        callbackStatusCode = 409;
        final handler = buildHandler();

        final response = await handler(
          makeRequest(<String, String>{'uid': 'task-409'}),
        );
        expect(response.statusCode, HttpStatus.ok);

        final stored = await taskStore.get('task-409');
        expect(stored!.status.isTerminal, isTrue);
        expect(stored.callbackDelivered, isTrue);
      },
    );

    test('returns 503 when markCallbackDelivered fails after delivered or '
        'permanent failure', () async {
      // Seed an already-terminal task so saveTerminalOutcome is skipped and
      // updateError specifically hits markCallbackDelivered.
      final terminalTask = TaskRecord(
        uid: 'task-db-fail',
        slug: 'flutter/flutter',
        branch: 'main',
        pr: 1,
        sha: 'abc',
        status: TaskStatus.succeeded,
        message: 'All succeeded.',
        details: <TaskDetail>[
          TaskDetail(
            name: 'device_1_test_suite_1',
            status: TaskStatus.succeeded,
            url: config.logUrl('task-db-fail', 'device_1_test_suite_1'),
          ),
        ],
        taskScheduled: true,
        callbackDelivered: false,
        createdAt: now,
        updatedAt: now,
        completedAt: now,
      );
      taskStore
        ..put(terminalTask)
        ..updateError = StateError('Firestore unavailable');

      final handler = buildHandler();

      // Delivered (200) followed by DB error -> 503 retryable.
      callbackStatusCode = 200;
      final deliveredDbFail = await handler(
        makeRequest(<String, String>{'uid': 'task-db-fail'}),
      );
      expect(deliveredDbFail.statusCode, HttpStatus.serviceUnavailable);

      // Permanent failure (409) followed by DB error -> 503 retryable.
      callbackStatusCode = 409;
      final permanentDbFail = await handler(
        makeRequest(<String, String>{'uid': 'task-db-fail'}),
      );
      expect(permanentDbFail.statusCode, HttpStatus.serviceUnavailable);
    });
  });
}

final class _IncrementingRandom implements Random {
  int _counter = 0;

  @override
  int nextInt(int max) => (_counter++) % max;

  @override
  bool nextBool() => nextInt(2) == 1;

  @override
  double nextDouble() => nextInt(100) / 100.0;
}

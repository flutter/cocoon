// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/es384_jwt_signer.dart';
import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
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

  Map<String, Object?> decodeJwtPayload(String jwt) =>
      jsonDecode(
            utf8.decode(
              base64Url.decode(base64Url.normalize(jwt.split('.')[1])),
            ),
          )
          as Map<String, Object?>;

  group('CompleteRunHandler', () {
    late DateTime now;
    late DummyCiConfig config;
    late FakeOidcVerifier oidcVerifier;
    late FakeTaskStore taskStore;
    late TestEcP384KeyPair partnerKey;
    late FakeCloudKmsService cloudKms;
    late int callbackStatusCode;
    late List<String> sentCallbacks;

    CompleteRunHandler buildHandler({
      Random? random,
      OidcVerifier? verifier,
      TaskStore? store,
      CloudKmsService? kms,
      http.Client? callbackHttpClient,
    }) {
      return CompleteRunHandler(
        config: config,
        oidcVerifier: verifier ?? oidcVerifier,
        taskStore: store ?? taskStore,
        outcomeGenerator: OutcomeGenerator(random: random ?? Random(42)),
        jwtSigner: Es384JwtSigner(
          cloudKms: kms ?? cloudKms,
          cryptoKeyName: config.jwksKmsKeyName,
        ),
        callbackClient: CocoonCallbackClient(
          callbackUri: Uri.parse(cocoonCallbackUrl),
          httpClient:
              callbackHttpClient ??
              MockClient((http.Request request) async {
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
      partnerKey = TestEcP384KeyPair.testKey1();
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

    test('returns 401 with WWW-Authenticate and Cache-Control no-store when '
        'OIDC Bearer token is missing or rejected', () async {
      final handler = buildHandler();

      final missing = await handler(
        makeRequest(<String, String>{'uid': 'task-1'}, authHeader: null),
      );
      expect(missing.statusCode, HttpStatus.unauthorized);
      expect(missing.headers[HttpHeaders.wwwAuthenticateHeader], 'Bearer');
      expect(missing.headers[HttpHeaders.cacheControlHeader], 'no-store');

      final wrongToken = await handler(
        makeRequest(<String, String>{
          'uid': 'task-1',
        }, authHeader: 'Bearer wrong-token'),
      );
      expect(wrongToken.statusCode, HttpStatus.unauthorized);
      expect(wrongToken.headers[HttpHeaders.wwwAuthenticateHeader], 'Bearer');
      expect(wrongToken.headers[HttpHeaders.cacheControlHeader], 'no-store');
    });

    test(
      'returns 503 when Google OIDC certs endpoint is unavailable',
      () async {
        await withClock(Clock.fixed(now), () async {
          final handler = buildHandler(
            verifier: GoogleOidcVerifier(
              httpClient: MockClient((_) async => http.Response('down', 503)),
            ),
          );
          final key = TestRsaKeyPair.generate(kid: 'k1');
          final nowSec = now.millisecondsSinceEpoch ~/ 1000;
          final token = key.signJwt(<String, Object?>{
            'iss': 'https://accounts.google.com',
            'aud': config.completeRunUrl,
            'email': config.cloudTasksServiceAccountEmail,
            'email_verified': true,
            'iat': nowSec,
            'exp': nowSec + 3600,
          });

          final response = await handler(
            makeRequest(<String, String>{
              'uid': 'task-1',
            }, authHeader: 'Bearer $token'),
          );
          expect(response.statusCode, HttpStatus.serviceUnavailable);
          expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
        });
      },
    );

    test(
      'returns 413 when /complete-run request body exceeds 4 KB limit',
      () async {
        seedInProgressTask('task-big');
        final handler = buildHandler();
        final hugeBody = jsonEncode(<String, String>{
          'uid': 'task-big',
          'pad': 'a' * (1024 * 1024),
        });

        final response = await handler(makeRequest(hugeBody));
        expect(response.statusCode, HttpStatus.requestEntityTooLarge);

        // Chunked stream without Content-Length header exceeding 4 KB.
        final chunkedRequest = Request(
          'POST',
          Uri.parse('http://localhost/complete-run'),
          body: Stream<List<int>>.fromIterable(<List<int>>[
            utf8.encode('{"uid":"task-big","pad":"'),
            utf8.encode('b' * (kMaxCompleteRunBodyBytes + 1)),
            utf8.encode('"}'),
          ]),
          headers: const <String, String>{
            HttpHeaders.contentTypeHeader: 'application/json',
            HttpHeaders.authorizationHeader: 'Bearer valid-oidc-token',
          },
        );
        final chunkedResponse = await handler(chunkedRequest);
        expect(chunkedResponse.statusCode, HttpStatus.requestEntityTooLarge);
      },
    );

    test('returns 400 on body read IOException, invalid JSON, non-map JSON, or '
        'missing/invalid uid', () async {
      final handler = buildHandler();

      final failingStreamRequest = Request(
        'POST',
        Uri.parse('http://localhost/complete-run'),
        body: Stream<List<int>>.error(const SocketException('broken pipe')),
        headers: const <String, String>{
          HttpHeaders.contentTypeHeader: 'application/json',
          HttpHeaders.authorizationHeader: 'Bearer valid-oidc-token',
        },
      );
      expect(
        (await handler(failingStreamRequest)).statusCode,
        HttpStatus.badRequest,
      );

      expect(
        (await handler(makeRequest('not-json'))).statusCode,
        HttpStatus.badRequest,
      );
      expect(
        (await handler(makeRequest('[1,2,3]'))).statusCode,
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

    test(
      'returns 503 on store get/save failures or KMS signing failure',
      () async {
        final handler = buildHandler();

        taskStore.getError = StateError('boom');
        expect(
          (await handler(
            makeRequest(<String, String>{'uid': 't1'}),
          )).statusCode,
          HttpStatus.serviceUnavailable,
        );
        taskStore.getError = null;

        seedInProgressTask('t1');
        taskStore.updateError = StateError('save failed');
        expect(
          (await handler(
            makeRequest(<String, String>{'uid': 't1'}),
          )).statusCode,
          HttpStatus.serviceUnavailable,
        );
        taskStore.updateError = null;

        final noKeysHandler = buildHandler(kms: FakeCloudKmsService());
        expect(
          (await noKeysHandler(
            makeRequest(<String, String>{'uid': 't1'}),
          )).statusCode,
          HttpStatus.serviceUnavailable,
        );
      },
    );

    test('returns 200 without callback when task does not exist', () async {
      final handler = buildHandler();
      final response = await handler(
        makeRequest(<String, String>{'uid': 'missing-uid'}),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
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
          expect(first.headers[HttpHeaders.cacheControlHeader], 'no-store');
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
      'persists outcome before callback so 503 retries send identical payload',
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

        // Decode both sent callback JWTs and assert identical `data` payloads.
        final data1 = decodeJwtPayload(sentCallbacks[0])['data'];
        final data2 = decodeJwtPayload(sentCallbacks[1])['data'];
        expect(data2, data1);

        final afterAttempt2 = await taskStore.get('task-retry');
        expect(afterAttempt2!.status, afterAttempt1.status);
        expect(afterAttempt2.message, afterAttempt1.message);
        expect(afterAttempt2.details, afterAttempt1.details);
        expect(afterAttempt2.callbackDelivered, isTrue);
      },
    );

    test('concurrent /complete-run deliveries persist and send one winning '
        'outcome', () async {
      await withClock(Clock.fixed(now), () async {
        seedInProgressTask('task-race');
        final readBarrier = Completer<void>();
        var reads = 0;
        final racingStore = _BarrierTaskStore(
          taskStore,
          onGet: () async {
            if (++reads == 2) {
              readBarrier.complete();
            }
            await readBarrier.future;
          },
        );

        final sentStatuses = <String>[];
        final handler = buildHandler(
          store: racingStore,
          random: _IncrementingRandom(),
          callbackHttpClient: MockClient((http.Request req) async {
            final claims = decodeJwtPayload(req.body);
            final status =
                (claims['data'] as Map<String, Object?>)['status'] as String;
            sentStatuses.add(status);
            return http.Response('{}', sentStatuses.length == 1 ? 200 : 409);
          }),
        );

        final responses = await Future.wait(<Future<Response>>[
          handler(makeRequest(<String, String>{'uid': 'task-race'})),
          handler(makeRequest(<String, String>{'uid': 'task-race'})),
        ]);
        expect(
          responses.map((Response r) => r.statusCode),
          everyElement(HttpStatus.ok),
        );

        final stored = await taskStore.get('task-race');
        expect(stored!.status.wireValue, sentStatuses.first);
        expect(sentStatuses.toSet(), hasLength(1));
      });
    });

    test(
      'acknowledges ignored or already_delivered if task state changes before '
      'saveTerminalOutcome commits',
      () async {
        await withClock(Clock.fixed(now), () async {
          // Case 1: task deleted between get() and saveTerminalOutcome().
          seedInProgressTask('task-vanished');
          final vanishStore = _BarrierTaskStore(
            taskStore,
            onBeforeSaveTerminal: () async => taskStore.clear(),
          );
          final vanishHandler = buildHandler(store: vanishStore);
          final vanishResp = await vanishHandler(
            makeRequest(<String, String>{'uid': 'task-vanished'}),
          );
          expect(vanishResp.statusCode, HttpStatus.ok);
          expect(jsonDecode(await vanishResp.readAsString()), <String, Object?>{
            'status': 'ignored',
          });
          expect(sentCallbacks, isEmpty);

          // Case 2: concurrent delivery already persisted AND settled task.
          final initial = seedInProgressTask('task-settled');
          final settledStore = _BarrierTaskStore(
            taskStore,
            onBeforeSaveTerminal: () async {
              taskStore.put(
                initial.copyWith(
                  status: TaskStatus.succeeded,
                  message: 'Done.',
                  callbackDelivered: true,
                  completedAt: now,
                ),
              );
            },
          );
          final settledHandler = buildHandler(store: settledStore);
          final settledResp = await settledHandler(
            makeRequest(<String, String>{'uid': 'task-settled'}),
          );
          expect(settledResp.statusCode, HttpStatus.ok);
          expect(
            jsonDecode(await settledResp.readAsString()),
            <String, Object?>{'status': 'already_delivered'},
          );
          expect(sentCallbacks, isEmpty);
        });
      },
    );

    test('returns 200 delivered on 409 Conflict and permanent_failure on 4xx '
        'rejection', () async {
      seedInProgressTask('task-409');
      callbackStatusCode = 409;
      final handler = buildHandler();

      final conflictResp = await handler(
        makeRequest(<String, String>{'uid': 'task-409'}),
      );
      expect(conflictResp.statusCode, HttpStatus.ok);
      final conflictJson =
          jsonDecode(await conflictResp.readAsString()) as Map<String, Object?>;
      expect(conflictJson['status'], 'delivered');
      expect((await taskStore.get('task-409'))!.callbackDelivered, isTrue);

      seedInProgressTask('task-400');
      callbackStatusCode = 400;
      final rejectedResp = await handler(
        makeRequest(<String, String>{'uid': 'task-400'}),
      );
      expect(rejectedResp.statusCode, HttpStatus.ok);
      final rejectedJson =
          jsonDecode(await rejectedResp.readAsString()) as Map<String, Object?>;
      expect(rejectedJson['status'], 'permanent_failure');
      expect(rejectedJson['http_status'], 400);

      final stored = await taskStore.get('task-400');
      expect(stored!.status.isTerminal, isTrue);
      expect(stored.callbackDelivered, isTrue);
    });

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

      // Permanent failure (400) followed by DB error -> 503 retryable.
      callbackStatusCode = 400;
      final permanentDbFail = await handler(
        makeRequest(<String, String>{'uid': 'task-db-fail'}),
      );
      expect(permanentDbFail.statusCode, HttpStatus.serviceUnavailable);
    });
  });
}

final class _BarrierTaskStore implements TaskStore {
  _BarrierTaskStore(this._delegate, {this.onGet, this.onBeforeSaveTerminal});

  final TaskStore _delegate;
  final Future<void> Function()? onGet;
  final Future<void> Function()? onBeforeSaveTerminal;

  @override
  Future<bool> createIfAbsent(TaskRecord task) =>
      _delegate.createIfAbsent(task);

  @override
  Future<TaskRecord?> get(String uid) async {
    final record = await _delegate.get(uid);
    if (onGet != null) {
      await onGet!();
    }
    return record;
  }

  @override
  Future<void> markTaskScheduled(String uid, {required DateTime updatedAt}) =>
      _delegate.markTaskScheduled(uid, updatedAt: updatedAt);

  @override
  Future<TaskRecord?> saveTerminalOutcome(
    String uid, {
    required TaskStatus status,
    required String? message,
    required List<TaskDetail> details,
    required DateTime completedAt,
    required DateTime updatedAt,
  }) async {
    if (onBeforeSaveTerminal != null) {
      await onBeforeSaveTerminal!();
    }
    return _delegate.saveTerminalOutcome(
      uid,
      status: status,
      message: message,
      details: details,
      completedAt: completedAt,
      updatedAt: updatedAt,
    );
  }

  @override
  Future<void> markCallbackDelivered(
    String uid, {
    required DateTime updatedAt,
  }) => _delegate.markCallbackDelivered(uid, updatedAt: updatedAt);

  @override
  Future<void> close() => _delegate.close();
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

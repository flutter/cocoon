// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:fake_async/fake_async.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  final callbackUri = Uri.parse(
    'https://cocoon.example.com/api/v1/partner/callback',
  );

  group('CocoonCallbackClient', () {
    test('sends POST application/jwt with followRedirects=false and classifies '
        '2xx as delivered', () async {
      final client = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient((http.Request request) async {
          expect(request.method, 'POST');
          expect(request.url, callbackUri);
          expect(request.followRedirects, isFalse);
          expect(
            request.headers[HttpHeaders.contentTypeHeader],
            'application/jwt',
          );
          expect(request.body, 'header.payload.signature');
          return http.Response('{}', 200);
        }),
      );

      final result = await client.sendCallback('header.payload.signature');
      expect(result.result, CallbackDeliveryResult.delivered);
      expect(result.statusCode, 200);
      expect(result.detail, '{}');
    });

    test('handles non-UTF-8 callback response bytes after HTTP 200 without '
        'throwing', () async {
      final client = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient(
          (_) async => http.Response.bytes(
            <int>[0xFF, 0xFE],
            200,
            headers: const <String, String>{
              HttpHeaders.contentTypeHeader: 'application/json; charset=utf-8',
            },
          ),
        ),
      );

      final result = await client.sendCallback('header.payload.signature');
      expect(result.result, CallbackDeliveryResult.delivered);
      expect(result.statusCode, 200);
      expect(result.detail, isNotEmpty);
    });

    test('does not follow 303 redirect as GET and classifies 3xx as '
        'retryableFailure', () async {
      var landingRequested = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((HttpRequest req) async {
        if (req.uri.path == '/callback') {
          req.response
            ..statusCode = HttpStatus.seeOther
            ..headers.set(HttpHeaders.locationHeader, '/landing');
          await req.response.close();
          return;
        }
        landingRequested = true;
        req.response
          ..statusCode = HttpStatus.ok
          ..write('landing page');
        await req.response.close();
      });

      final realClient = CocoonCallbackClient(
        callbackUri: Uri.parse('http://127.0.0.1:${server.port}/callback'),
      );
      addTearDown(realClient.close);

      final redirectResult = await realClient.sendCallback(
        'header.payload.signature',
      );
      expect(redirectResult.result, CallbackDeliveryResult.retryableFailure);
      expect(redirectResult.statusCode, HttpStatus.seeOther);
      expect(landingRequested, isFalse);

      for (final statusCode in <int>[301, 302, 307, 308]) {
        final client = CocoonCallbackClient(
          callbackUri: callbackUri,
          httpClient: MockClient(
            (_) async => http.Response('redirect', statusCode),
          ),
        );
        final result = await client.sendCallback('jwt');
        expect(
          result.result,
          CallbackDeliveryResult.retryableFailure,
          reason: 'statusCode=$statusCode',
        );
        expect(result.statusCode, statusCode);
      }
    });

    test('classifies 409 Conflict as idempotent delivered and other 4xx as '
        'permanentFailure', () async {
      final conflictClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient((_) async => http.Response('already done', 409)),
      );
      final conflictResult = await conflictClient.sendCallback('jwt');
      expect(conflictResult.result, CallbackDeliveryResult.delivered);
      expect(conflictResult.statusCode, HttpStatus.conflict);

      for (final statusCode in <int>[400, 401, 403, 404, 413]) {
        final client = CocoonCallbackClient(
          callbackUri: callbackUri,
          httpClient: MockClient(
            (_) async => http.Response('rejected', statusCode),
          ),
        );
        final result = await client.sendCallback('jwt');
        expect(
          result.result,
          CallbackDeliveryResult.permanentFailure,
          reason: 'statusCode=$statusCode',
        );
        expect(result.statusCode, statusCode);
      }
    });

    test('classifies 408, 429, 5xx, and network exceptions as retryableFailure '
        'while propagating programming Errors', () async {
      for (final statusCode in <int>[408, 429, 500, 502, 503, 504]) {
        final client = CocoonCallbackClient(
          callbackUri: callbackUri,
          httpClient: MockClient(
            (_) async => http.Response('transient', statusCode),
          ),
        );
        final result = await client.sendCallback('jwt');
        expect(
          result.result,
          CallbackDeliveryResult.retryableFailure,
          reason: 'statusCode=$statusCode',
        );
      }

      final netErrorClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient(
          (_) async => throw const SocketException('connection refused'),
        ),
      );
      final netResult = await netErrorClient.sendCallback('jwt');
      expect(netResult.result, CallbackDeliveryResult.retryableFailure);

      // Programming Errors must propagate rather than turn into 503 retries.
      final bugClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient((_) async => throw StateError('bug')),
      );
      await expectLater(bugClient.sendCallback('jwt'), throwsStateError);
    });

    test('rejects non-positive timeout in constructor', () {
      expect(
        () => CocoonCallbackClient(
          callbackUri: callbackUri,
          timeout: Duration.zero,
        ),
        throwsArgumentError,
      );
      expect(
        () => CocoonCallbackClient(
          callbackUri: callbackUri,
          timeout: const Duration(seconds: -1),
        ),
        throwsArgumentError,
      );
    });

    test('times out deterministically, cancels late response streams, '
        'bounds/truncates bodies, and closes owned client', () async {
      // Deterministic request timeout via fakeAsync + late response cleanup.
      fakeAsync((FakeAsync async) {
        final pending = Completer<http.StreamedResponse>();
        final timeoutClient = CocoonCallbackClient(
          callbackUri: callbackUri,
          timeout: const Duration(seconds: 5),
          httpClient: MockClient.streaming((_, _) => pending.future),
        );

        CallbackResponse? result;
        timeoutClient.sendCallback('jwt').then((CallbackResponse r) {
          result = r;
        });

        async.elapse(const Duration(seconds: 5));
        expect(result, isNotNull);
        expect(result!.result, CallbackDeliveryResult.retryableFailure);
        expect(result!.detail, contains('timed out'));

        // Late response arriving after timeout must have its stream canceled.
        var lateStreamCanceled = false;
        final lateController = StreamController<List<int>>(
          onCancel: () {
            lateStreamCanceled = true;
          },
        );
        pending.complete(http.StreamedResponse(lateController.stream, 200));
        async.flushMicrotasks();
        expect(lateStreamCanceled, isTrue);
      });

      // Truncates >256-char response body to exact 256 chars + ellipsis.
      final truncClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient((_) async => http.Response('x' * 300, 200)),
      );
      expect((await truncClient.sendCallback('jwt')).detail, '${'x' * 256}...');

      // Streams large response body up to byte cap and cancels remaining
      // chunks without buffering the entire response.
      var streamCanceled = false;
      final hugeClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient.streaming((_, _) async {
          final controller = StreamController<List<int>>(
            onCancel: () {
              streamCanceled = true;
            },
          );
          controller.add(utf8.encode('a' * 2048));
          return http.StreamedResponse(controller.stream, 200);
        }),
      );
      final hugeResult = await hugeClient.sendCallback('jwt');
      expect(hugeResult.result, CallbackDeliveryResult.delivered);
      expect(hugeResult.detail, '${'a' * 256}...');
      expect(streamCanceled, isTrue);

      // Body stream error after HTTP 200 still reports delivered.
      final streamErrClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient.streaming((_, _) async {
          return http.StreamedResponse(
            Stream<List<int>>.error(const SocketException('reset')),
            200,
          );
        }),
      );
      final streamErrResult = await streamErrClient.sendCallback('jwt');
      expect(streamErrResult.result, CallbackDeliveryResult.delivered);
      expect(streamErrResult.statusCode, 200);

      // Body stream timeout after HTTP 200 still reports delivered without
      // hanging.
      fakeAsync((FakeAsync async) {
        final hangingBody = StreamController<List<int>>();
        final bodyTimeoutClient = CocoonCallbackClient(
          callbackUri: callbackUri,
          timeout: const Duration(seconds: 2),
          httpClient: MockClient.streaming((_, _) async {
            return http.StreamedResponse(hangingBody.stream, 200);
          }),
        );
        CallbackResponse? result;
        bodyTimeoutClient.sendCallback('jwt').then((CallbackResponse r) {
          result = r;
        });
        async.elapse(const Duration(seconds: 2));
        expect(result, isNotNull);
        expect(result!.result, CallbackDeliveryResult.delivered);
        expect(result!.statusCode, 200);
      });

      // Remaining timeout already exhausted when response headers arrive ->
      // cancels stream cleanly and still classifies status.
      fakeAsync((FakeAsync async) {
        var canceledOnExhausted = false;
        final exhaustedClient = CocoonCallbackClient(
          callbackUri: callbackUri,
          timeout: const Duration(seconds: 2),
          httpClient: MockClient.streaming((_, _) async {
            await Future<void>.delayed(const Duration(seconds: 2));
            final controller = StreamController<List<int>>(
              onCancel: () {
                canceledOnExhausted = true;
              },
            );
            return http.StreamedResponse(controller.stream, 200);
          }),
        );
        CallbackResponse? result;
        exhaustedClient.sendCallback('jwt').then((CallbackResponse r) {
          result = r;
        });
        async.elapse(const Duration(seconds: 2));
        expect(result, isNotNull);
        expect(result!.result, CallbackDeliveryResult.delivered);
        expect(canceledOnExhausted, isTrue);
      });

      // Leading whitespace + text reaching the byte cap appends ellipsis.
      final paddedClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient(
          (_) async => http.Response('${' ' * 1000}${'z' * 50}', 200),
        ),
      );
      final paddedResult = await paddedClient.sendCallback('jwt');
      expect(paddedResult.result, CallbackDeliveryResult.delivered);
      expect(paddedResult.detail, endsWith('...'));

      // Owned default HTTP client closes cleanly.
      CocoonCallbackClient(callbackUri: callbackUri).close();
    });
  });
}

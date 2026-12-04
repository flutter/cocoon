// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  final callbackUri = Uri.parse(
    'https://cocoon.example.com/api/v1/partner/callback',
  );

  group('CocoonCallbackClient', () {
    test(
      'sends POST application/jwt and classifies 2xx as delivered',
      () async {
        final client = CocoonCallbackClient(
          callbackUri: callbackUri,
          httpClient: MockClient((http.Request request) async {
            expect(request.method, 'POST');
            expect(request.url, callbackUri);
            expect(
              request.headers[HttpHeaders.contentTypeHeader],
              startsWith('application/jwt'),
            );
            expect(request.body, 'header.payload.signature');
            return http.Response('{}', 200);
          }),
        );

        final result = await client.sendCallback('header.payload.signature');
        expect(result.result, CallbackDeliveryResult.delivered);
        expect(result.statusCode, 200);
      },
    );

    test('classifies 409 and non-retryable 4xx as permanentFailure', () async {
      for (final statusCode in <int>[400, 401, 403, 404, 409, 413]) {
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

    test('classifies 408, 429, 5xx, timeout, and network errors as '
        'retryableFailure', () async {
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

      final timeoutClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        timeout: const Duration(milliseconds: 20),
        httpClient: MockClient((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return http.Response('{}', 200);
        }),
      );
      final timeoutResult = await timeoutClient.sendCallback('jwt');
      expect(timeoutResult.result, CallbackDeliveryResult.retryableFailure);

      final netErrorClient = CocoonCallbackClient(
        callbackUri: callbackUri,
        httpClient: MockClient(
          (_) async => throw const SocketException('connection refused'),
        ),
      );
      final netResult = await netErrorClient.sendCallback('jwt');
      expect(netResult.result, CallbackDeliveryResult.retryableFailure);
    });
  });
}

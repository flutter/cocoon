// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../test_keys.dart';

void main() {
  final jwksUri = Uri.parse('https://cocoon.example.com/api/v1/jwks');

  group('JwksClient', () {
    test(
      'caches JWKS and handles key rotation with refresh cooldown',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final key1 = TestEd25519KeyPair.rfc8037();
        final key2 = TestEd25519KeyPair.generate();
        final key3 = TestEd25519KeyPair.generate();

        var activeKeys = <Ed25519PublicJwk>[key1.publicJwk];
        var fetchCount = 0;

        final mockClient = MockClient((http.Request request) async {
          fetchCount++;
          expect(request.url, jwksUri);
          return http.Response(
            jsonEncode(<String, Object>{
              'keys': activeKeys
                  .map((Ed25519PublicJwk k) => k.toJson())
                  .toList(),
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });

        final client = JwksClient(
          jwksUri: jwksUri,
          httpClient: mockClient,
          cacheTtl: const Duration(seconds: 300),
          refreshCooldown: const Duration(seconds: 30),
        );

        await withClock(Clock(() => now), () async {
          // 1. Initial cold fetch populates cache with key1.
          expect(await client.getKeyById(key1.kid), isNotNull);
          expect(fetchCount, 1);

          // 2. Subsequent hit uses cache.
          expect(await client.getKeyById(key1.kid), isNotNull);
          expect(fetchCount, 1);

          // 3. Rotate to key2; unknown kid triggers a forced refresh.
          activeKeys = <Ed25519PublicJwk>[key1.publicJwk, key2.publicJwk];
          now = now.add(const Duration(seconds: 5));
          expect(await client.getKeyById(key2.kid), isNotNull);
          expect(fetchCount, 2);

          // 4. Within 30s cooldown, another unknown kid does NOT refetch.
          activeKeys = <Ed25519PublicJwk>[key2.publicJwk, key3.publicJwk];
          now = now.add(const Duration(seconds: 10));
          expect(await client.getKeyById(key3.kid), isNull);
          expect(fetchCount, 2);

          // 5. After cooldown expires (30s after t+5s = t+35s), forced refresh
          // succeeds and returns key3.
          now = now.add(const Duration(seconds: 20));
          expect(await client.getKeyById(key3.kid), isNotNull);
          expect(fetchCount, 3);
        });
      },
    );

    test('does not double-fetch when cold cache misses unknown kid', () async {
      final key1 = TestEd25519KeyPair.rfc8037();
      var fetchCount = 0;

      final mockClient = MockClient((_) async {
        fetchCount++;
        return http.Response(
          jsonEncode(<String, Object>{
            'keys': <Map<String, Object>>[key1.publicJwk.toJson()],
          }),
          200,
        );
      });

      final client = JwksClient(jwksUri: jwksUri, httpClient: mockClient);
      expect(await client.getKeyById('unknown-kid'), isNull);
      expect(fetchCount, 1);
    });

    test('coalesces concurrent cold misses into one HTTP request', () async {
      final key1 = TestEd25519KeyPair.rfc8037();
      final gate = Completer<void>();
      var fetchCount = 0;

      final mockClient = MockClient((_) async {
        fetchCount++;
        await gate.future;
        return http.Response(
          jsonEncode(<String, Object>{
            'keys': <Map<String, Object>>[key1.publicJwk.toJson()],
          }),
          200,
        );
      });

      final client = JwksClient(jwksUri: jwksUri, httpClient: mockClient);
      final futures = List<Future<Object?>>.generate(
        5,
        (_) => client.getKeyById(key1.kid),
      );
      await Future<void>.delayed(Duration.zero);
      expect(fetchCount, 1);
      gate.complete();

      final results = await Future.wait(futures);
      expect(results, everyElement(isNotNull));
      expect(fetchCount, 1);
    });

    test('rejects JWKS responses exceeding 64 KB cap', () async {
      final oversizedBody = 'x' * (kDefaultJwksMaxResponseBytes + 1);
      final mockClient = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode(oversizedBody)),
          200,
        );
      });

      final client = JwksClient(jwksUri: jwksUri, httpClient: mockClient);
      await expectLater(
        client.getKeyById('any-kid'),
        throwsA(isA<JwksFetchException>()),
      );
    });

    test('rejects non-200 HTTP status and timeouts', () async {
      final errorClient = JwksClient(
        jwksUri: jwksUri,
        httpClient: MockClient((_) async => http.Response('error', 503)),
      );
      await expectLater(
        errorClient.getKeyById('any'),
        throwsA(isA<JwksFetchException>()),
      );

      final timeoutClient = JwksClient(
        jwksUri: jwksUri,
        requestTimeout: const Duration(milliseconds: 20),
        httpClient: MockClient((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return http.Response('{"keys":[]}', 200);
        }),
      );
      await expectLater(
        timeoutClient.getKeyById('any'),
        throwsA(isA<JwksFetchException>()),
      );
    });
  });
}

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

    test(
      'coalesces concurrent unknown-kid callers onto one forced refresh',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final key1 = TestEd25519KeyPair.rfc8037();
        final key2 = TestEd25519KeyPair.generate();
        final gate = Completer<void>();
        var fetchCount = 0;

        final client = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient((_) async {
            fetchCount++;
            if (fetchCount == 1) {
              return http.Response(
                jsonEncode(<String, Object>{
                  'keys': <Map<String, Object>>[key1.publicJwk.toJson()],
                }),
                200,
              );
            }
            await gate.future;
            return http.Response(
              jsonEncode(<String, Object>{
                'keys': <Map<String, Object>>[
                  key1.publicJwk.toJson(),
                  key2.publicJwk.toJson(),
                ],
              }),
              200,
            );
          }),
        );

        await withClock(Clock(() => now), () async {
          expect(await client.getKeyById(key1.kid), isNotNull);
          now = now.add(const Duration(seconds: 5));

          final first = client.getKeyById(key2.kid);
          await Future<void>.delayed(Duration.zero);
          final second = client.getKeyById(key2.kid);
          gate.complete();

          final (r1, r2) = await (first, second).wait;
          expect(r1, isNotNull);
          expect(r2, isNotNull);
          expect(fetchCount, 2);
        });
      },
    );

    test(
      'failed forced refresh does not lock out retries for cooldown',
      () async {
        var now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final key1 = TestEd25519KeyPair.rfc8037();
        final key2 = TestEd25519KeyPair.generate();
        var fetchCount = 0;

        final client = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient((_) async {
            fetchCount++;
            if (fetchCount == 1) {
              return http.Response(
                jsonEncode(<String, Object>{
                  'keys': <Map<String, Object>>[key1.publicJwk.toJson()],
                }),
                200,
              );
            }
            if (fetchCount == 2) {
              return http.Response('{"keys":[]}', 503);
            }
            return http.Response(
              jsonEncode(<String, Object>{
                'keys': <Map<String, Object>>[
                  key1.publicJwk.toJson(),
                  key2.publicJwk.toJson(),
                ],
              }),
              200,
            );
          }),
        );

        await withClock(Clock(() => now), () async {
          expect(await client.getKeyById(key1.kid), isNotNull);
          now = now.add(const Duration(seconds: 5));
          await expectLater(
            client.getKeyById(key2.kid),
            throwsA(
              isA<JwksFetchException>().having(
                (JwksFetchException e) => e.message,
                'message',
                contains('HTTP 503'),
              ),
            ),
          );

          now = now.add(const Duration(seconds: 1));
          expect(await client.getKeyById(key2.kid), isNotNull);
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

    test(
      'enforces 64 KB cap and HTTP 200 status on valid JSON bodies',
      () async {
        final validOversizedJson =
            '{"keys":[],"pad":"${'a' * kDefaultJwksMaxResponseBytes}"}';
        final oversizedClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient.streaming((_, _) async {
            return http.StreamedResponse(
              Stream<List<int>>.value(utf8.encode(validOversizedJson)),
              200,
            );
          }),
        );
        await expectLater(
          oversizedClient.getKeyById('any-kid'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('exceeds maximum size'),
            ),
          ),
        );

        final errorClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient(
            (_) async => http.Response('{"keys":[]}', 503),
          ),
        );
        await expectLater(
          errorClient.getKeyById('any-kid'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('HTTP 503'),
            ),
          ),
        );
      },
    );

    test(
      'cancels response stream on oversized Content-Length and non-200',
      () async {
        var oversizedCancelled = false;
        final oversizedController = StreamController<List<int>>(
          onCancel: () {
            oversizedCancelled = true;
          },
        );
        addTearDown(() {
          if (!oversizedController.isClosed) {
            unawaited(oversizedController.close());
          }
        });

        final oversizedClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient.streaming((_, _) async {
            return http.StreamedResponse(
              oversizedController.stream,
              200,
              contentLength: kDefaultJwksMaxResponseBytes + 1,
            );
          }),
        );

        await expectLater(
          oversizedClient.getKeyById('any'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('Content-Length'),
            ),
          ),
        );
        expect(oversizedCancelled, isTrue);

        var errorCancelled = false;
        final errorController = StreamController<List<int>>(
          onCancel: () {
            errorCancelled = true;
          },
        );
        addTearDown(() {
          if (!errorController.isClosed) {
            unawaited(errorController.close());
          }
        });

        final errorClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient.streaming((_, _) async {
            return http.StreamedResponse(errorController.stream, 502);
          }),
        );

        await expectLater(
          errorClient.getKeyById('any'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('HTTP 502'),
            ),
          ),
        );
        expect(errorCancelled, isTrue);
      },
    );

    test(
      'enforces requestTimeout on stalled send and slow-drip stream',
      () async {
        final stalledSendClient = JwksClient(
          jwksUri: jwksUri,
          requestTimeout: const Duration(milliseconds: 20),
          httpClient: MockClient((_) => Completer<http.Response>().future),
        );
        await expectLater(
          stalledSendClient.getKeyById('any'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('Timed out fetching JWKS'),
            ),
          ),
        );

        var streamCancelled = false;
        final controller = StreamController<List<int>>(
          onCancel: () {
            streamCancelled = true;
          },
        );
        addTearDown(() async {
          if (!controller.isClosed) {
            await controller.close();
          }
        });

        final slowDripClient = JwksClient(
          jwksUri: jwksUri,
          requestTimeout: const Duration(milliseconds: 50),
          httpClient: MockClient.streaming((_, _) async {
            unawaited(
              Future<void>.delayed(const Duration(milliseconds: 40), () {
                if (!controller.isClosed) {
                  controller.add(utf8.encode('{'));
                }
              }),
            );
            return http.StreamedResponse(controller.stream, 200);
          }),
        );

        final sw = Stopwatch()..start();
        await expectLater(
          slowDripClient.getKeyById('any'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('Timed out reading JWKS body'),
            ),
          ),
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(75));
        expect(streamCancelled, isTrue);
      },
    );

    test(
      'throws JwksFetchException on empty or invalid JWKS without caching',
      () async {
        final key1 = TestEd25519KeyPair.rfc8037();
        var calls = 0;
        final recoveringClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient((_) async {
            calls++;
            if (calls == 1) {
              return http.Response('{"keys":[]}', 200);
            }
            return http.Response(
              jsonEncode(<String, Object>{
                'keys': <Object?>[
                  'not-a-map',
                  <String, Object?>{'kty': 'OKP'}, // missing kid
                  <String, Object?>{'kid': 'bad-jwk', 'kty': 'UNKNOWN'},
                  key1.publicJwk.toJson(),
                ],
              }),
              200,
            );
          }),
        );

        await expectLater(
          recoveringClient.getKeyById(key1.kid),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('no usable keys'),
            ),
          ),
        );
        // Empty response was not cached; next attempt fetches and succeeds.
        expect(await recoveringClient.getKeyById(key1.kid), isNotNull);
        expect(calls, 2);

        final invalidJsonClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient((_) async => http.Response('not json', 200)),
        );
        await expectLater(
          invalidJsonClient.getKeyById('k'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('Invalid JWKS JSON'),
            ),
          ),
        );

        final nonObjectClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient((_) async => http.Response('[]', 200)),
        );
        await expectLater(
          nonObjectClient.getKeyById('k'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('Expected JSON object'),
            ),
          ),
        );

        final missingKeysClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        );
        await expectLater(
          missingKeysClient.getKeyById('k'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('Expected "keys" array'),
            ),
          ),
        );

        final transportErrorClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient((_) => Future<http.Response>.error('boom')),
        );
        await expectLater(
          transportErrorClient.getKeyById('k'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('Failed to fetch JWKS'),
            ),
          ),
        );

        final streamErrorClient = JwksClient(
          jwksUri: jwksUri,
          httpClient: MockClient.streaming((_, _) async {
            return http.StreamedResponse(
              Stream<List<int>>.error(StateError('reset by peer')),
              200,
            );
          }),
        );
        await expectLater(
          streamErrorClient.getKeyById('k'),
          throwsA(
            isA<JwksFetchException>().having(
              (JwksFetchException e) => e.message,
              'message',
              contains('Failed reading JWKS body'),
            ),
          ),
        );
      },
    );

    test('close releases owned httpClient without failing', () {
      final owned = JwksClient(jwksUri: jwksUri);
      expect(owned.close, returnsNormally);

      final injected = JwksClient(
        jwksUri: jwksUri,
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      expect(injected.close, returnsNormally);
      expect(
        const JwksFetchException('test error').toString(),
        'JwksFetchException: test error',
      );
    });
  });
}

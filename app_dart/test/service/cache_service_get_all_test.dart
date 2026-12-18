// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_server/logging.dart' show log;
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:test/test.dart';

import '../src/service/fake_redis.dart';

/// Stores [value] in [redis] under [key] as it is, and not encoded the way
/// [CacheService] encodes the values that it stores.
Future<void> _setAsIs(FakeRedis redis, String key, String value) async {
  final socket = await Socket.connect(redis.host, redis.port);
  socket.add(
    latin1.encode(
      '*3\r\n\$3\r\nSET\r\n'
      '\$${key.length}\r\n$key\r\n'
      '\$${value.length}\r\n$value\r\n',
    ),
  );
  await socket.flush();
  await socket.first;
  await socket.close();
}

void main() {
  useTestLoggerPerTest();

  Uint8List bytes(String value) => utf8.encode(value);

  group('CacheService.getAll', () {
    test('in memory, gets the values in the order of the keys', () async {
      final cache = CacheService.inMemory();
      await cache.set('test', 'a', bytes('value of a'));
      await cache.set('test', 'b', bytes('value of b'));
      await cache.set('other', 'c', bytes('value of c'));

      expect(await cache.getAll('test', ['b', 'c', 'a', 'b']), [
        bytes('value of b'),
        null,
        bytes('value of a'),
        bytes('value of b'),
      ]);
      expect(await cache.getAll('test', []), isEmpty);
    });

    group('from Redis', () {
      late FakeRedis redis;
      late Uri memorystoreUri;
      late CacheService cache;

      setUp(() async {
        redis = await FakeRedis.start();
        memorystoreUri = CacheService.memorystoreUri;
        CacheService.memorystoreUri = Uri.parse(
          'redis://${redis.host}:${redis.port}',
        );
        cache = CacheService.redis();
      });

      tearDown(() async {
        CacheService.memorystoreUri = memorystoreUri;
        await cache.dispose();
        await redis.stop();
      });

      test('gets the values in the order of the keys, with one '
          'command', () async {
        await cache.set('test', 'a', bytes('value of a'));
        await cache.set('test', 'b', bytes('value of b'));
        await cache.set('other', 'c', bytes('value of c'));
        redis.commands.clear();

        expect(await cache.getAll('test', ['b', 'c', 'a', 'b']), [
          bytes('value of b'),
          null,
          bytes('value of a'),
          bytes('value of b'),
        ]);
        expect(redis.commands, ['MGET test/b test/c test/a test/b']);
      });

      test('gets back the bytes that were set, whatever they are', () async {
        final all = Uint8List.fromList([for (var i = 0; i < 256; i++) i]);
        await cache.set('test', 'all', all);
        await cache.set('test', 'none', Uint8List(0));

        expect(await cache.getAll('test', ['all', 'none']), [
          all,
          Uint8List(0),
        ]);
      });

      test('gets one value', () async {
        await cache.set('test', 'a', bytes('value of a'));
        expect(await cache.getAll('test', ['a']), [bytes('value of a')]);
        expect(await cache.getAll('test', ['b']), [null]);
      });

      test('gets the other values when one value cannot be decoded, and '
          'removes that one', () async {
        await cache.set('test', 'a', bytes('value of a'));
        await _setAsIs(redis, 'test/b', 'not base64!');
        await cache.set('test', 'c', bytes('value of c'));
        redis.commands.clear();

        expect(await cache.getAll('test', ['a', 'b', 'c']), [
          bytes('value of a'),
          null,
          bytes('value of c'),
        ]);
        expect(redis.commands, ['MGET test/a test/b test/c', 'DEL test/b']);
        expect(
          log,
          bufferedLoggerOf(
            contains(
              logThat(
                message: contains('Unable to decode the value for b'),
                severity: atLeastWarning,
              ),
            ),
          ),
        );

        // Now that it is removed, the value can be stored again.
        expect(
          await cache.setIfNotExists('test', 'b', bytes('value of b')),
          isTrue,
        );
        expect(await cache.getAll('test', ['b']), [bytes('value of b')]);
      });

      test('asks Redis nothing when there are no keys', () async {
        expect(await cache.getAll('test', []), isEmpty);
        expect(redis.commands, isEmpty);
      });

      test('gets nothing, and does not fail, when Redis cannot be '
          'reached', () async {
        await redis.stop();

        expect(await cache.getAll('test', ['a', 'b']), [null, null]);
        expect(
          log,
          bufferedLoggerOf(
            contains(
              logThat(
                message: contains('Unable to retrieve 2 values'),
                severity: atLeastWarning,
              ),
            ),
          ),
        );
      });
    });
  });
}

// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math';
import 'dart:typed_data';

import 'package:cocoon_server/logging.dart';
import 'package:meta/meta.dart';
import 'package:mutex/mutex.dart';
import 'package:redis/redis.dart';

/// Service for reading and writing values to a cache for quick access of data.
abstract class CacheService {
  CacheService();

  /// Factory constructor that returns a [RedisCacheService].
  factory CacheService.redis() = RedisCacheService;

  /// Factory constructor that returns an [InMemoryCacheService].
  factory CacheService.inMemory({int maxEntries}) = InMemoryCacheService;

  /// Google Cloud Memorystore default url.
  static Uri memorystoreUri = Uri.parse('redis://10.0.0.4:6379');

  /// Get value of [key] from the subcache [subcacheName].
  Future<Uint8List?> get(String subcacheName, String key);

  /// Gets the values of [keys] from the subcache [subcacheName], in the order
  /// of [keys]. A key that has no value gets `null`.
  ///
  /// This is for a caller that needs many values at once: a cache can answer
  /// it in one round trip.
  Future<List<Uint8List?>> getAll(String subcacheName, List<String> keys) {
    return [for (final key in keys) get(subcacheName, key)].wait;
  }

  /// Set [value] for [key] in the subcache [subcacheName] with [ttl].
  Future<Uint8List?> set(
    String subcacheName,
    String key,
    Uint8List? value, {
    Duration ttl = const Duration(minutes: 1),
  });

  /// Sets the [value] for [key] in the subcache [subcacheName] with [ttl]
  /// if and only if the key does not already exist.
  ///
  /// Returns `true` if the key was successfully set, or `false` if the key
  /// already existed.
  Future<bool> setIfNotExists(
    String subcacheName,
    String key,
    Uint8List value, {
    Duration ttl = const Duration(minutes: 1),
  });

  /// Get value of [key] from the subcache [subcacheName]. If the key has no
  /// value, call [createFn] to create a value for it, set it, and return it.
  Future<Uint8List?> getOrCreate(
    String subcacheName,
    String key, {
    required Future<Uint8List> Function()? createFn,
    Duration ttl = const Duration(minutes: 1),
  }) async {
    var value = await get(subcacheName, key);

    if (createFn != null && value == null) {
      value = await createFn();
      await set(subcacheName, key, value, ttl: ttl);
    }

    return value;
  }

  /// Gets the value of [key] from [subcacheName], using a distributed lock to
  /// coalesce concurrent cold-cache misses.
  ///
  /// On a cache miss, acquires a distributed lock on [lockKey] (defaulting to
  /// `'$subcacheName:$key'`) for [lockTtl], re-checks the cache, and invokes
  /// [createFn] if still missing.
  ///
  /// If the lock cannot be acquired within [retries] attempts, somebody else
  /// is making the value: this waits for them to let go of the lock, which
  /// takes at most [lockTtl], takes the value they made, and only without
  /// one falls back to [createFn]. When nobody holds the lock and still it
  /// could not be acquired, as when the cache cannot be reached, it does not
  /// wait.
  ///
  /// When [createFn] returns `null`, nothing is written to the cache and `null`
  /// is returned without retrying [createFn].
  Future<Uint8List?> getOrCreateLocked(
    String subcacheName,
    String key, {
    required Future<Uint8List?> Function() createFn,
    Duration ttl = const Duration(minutes: 1),
    String? lockKey,
    Duration lockTtl = const Duration(seconds: 15),
    int retries = 5,
  }) async {
    final cached = await get(subcacheName, key);
    if (cached != null) {
      return cached;
    }

    lockKey ??= '$subcacheName:$key';
    Uint8List? value;
    Future<void> createUnderLock() async {
      value =
          await get(subcacheName, key) ??
          await _createAndCache(subcacheName, key, createFn, ttl);
    }

    if (await tryLock(lockKey, createUnderLock, lockTtl, retries)) {
      return value;
    }

    // The lock is still held, so the value is still being made. Making it
    // here as well would be the same work a second time, and every caller
    // that arrives before either is done would add another: when making the
    // value takes longer than the retries above wait for, that is exactly
    // what used to happen. Wait for the lock to be let go instead: its holder
    // stores the value before that.
    //
    // None of this applies when nobody holds the lock and still it could not
    // be had, which is how a cache that cannot be reached looks.
    final lock = _nameOfLock(lockKey);
    final waited = Stopwatch()..start();
    var held = await _isLocked(lock);
    while (held && waited.elapsed < lockTtl) {
      await Future<void>.delayed(_waitBetweenLooks);
      held = await _isLocked(lock);
      if (held) {
        continue;
      }
      final made = await get(subcacheName, key);
      if (made != null) {
        return made;
      }
      // The lock is free and there is no value: its holder finished without
      // one, or did not finish at all. Whoever gets the lock now makes it.
      if (await tryLock(lockKey, createUnderLock, lockTtl, 0)) {
        return value;
      }
      // Somebody else who was waiting got it: wait for them.
      held = await _isLocked(lock);
    }

    return await get(subcacheName, key) ??
        await _createAndCache(subcacheName, key, createFn, ttl);
  }

  /// How long [getOrCreateLocked] waits before it looks again at a lock that
  /// somebody else holds.
  static const _waitBetweenLooks = Duration(milliseconds: 100);

  Future<Uint8List?> _createAndCache(
    String subcacheName,
    String key,
    Future<Uint8List?> Function() createFn,
    Duration ttl,
  ) async {
    final created = await createFn();
    if (created != null) {
      await set(subcacheName, key, created, ttl: ttl);
    }
    return created;
  }

  /// Returns [value] in the form in which this cache would rather be given a
  /// large value to store; [decompress] turns it back.
  ///
  /// This is for callers with values that are large and compress well, where
  /// what it costs to move the value in and out of the cache matters more
  /// than what it costs to compress it. Whether anything is done at all is up
  /// to the cache: by default the value is kept as it is.
  ///
  /// The result starts with a byte that says what was done to the value, so
  /// [decompress] can turn it back whichever cache made it. The instances of
  /// the server share one cache, and while a new version is being rolled out
  /// they need not agree on whether to compress, or how.
  Uint8List compress(Uint8List value) => _marked(_uncompressed, value);

  /// Returns the value that a cache's [compress] was given to produce
  /// [compressed].
  ///
  /// Throws a [FormatException] if [compressed] is not something [compress]
  /// returns.
  static Uint8List decompress(Uint8List compressed) {
    if (compressed.isEmpty) {
      throw const FormatException('Nothing to decompress');
    }
    final value = Uint8List.sublistView(compressed, 1);
    return switch (compressed.first) {
      _uncompressed => value,
      _gzipped => switch (gzip.decode(value)) {
        final Uint8List bytes => bytes,
        final bytes => Uint8List.fromList(bytes),
      },
      final unknown => throw FormatException(
        'Compressed in an unknown way: $unknown',
      ),
    };
  }

  // What the first byte of a result of [compress] can be.
  static const int _uncompressed = 0;
  static const int _gzipped = 1;

  /// Returns [value] with [how] it is compressed in front of it.
  static Uint8List _marked(int how, List<int> value) {
    final marked = BytesBuilder(copy: false)
      ..addByte(how)
      ..add(value);
    return marked.takeBytes();
  }

  /// Clear the value stored in subcache [subcacheName] for key [key].
  Future<void> purge(String subcacheName, String key);

  /// Disposes of any resources held by the cache service.
  Future<void> dispose();

  /// Runs [block] under a distributed lock on [key] with [ttl].
  ///
  /// If the lock cannot be acquired immediately, it will retry up to [retries] times
  /// with exponential backoff and jitter.
  ///
  /// Returns `true` if the lock was successfully acquired and the block was executed,
  /// or `false` if the lock could not be acquired due to contention.
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) async {
    final lockKey = _nameOfLock(key);
    final token = _generateSecureToken();

    var acquired = false;
    var attempt = 0;

    while (attempt <= retries) {
      acquired = await _acquireLock(lockKey, token, ttl);
      if (acquired) {
        break;
      }
      if (attempt == retries) {
        break;
      }
      attempt++;
      final delay = _calculateBackoff(attempt);
      await Future<void>.delayed(delay);
    }

    if (!acquired) {
      return false;
    }

    try {
      await block();
      return true;
    } finally {
      await _releaseLock(lockKey, token);
    }
  }

  /// Runs [block] under a distributed lock on [key] with [ttl], like
  /// [tryLock] without retries, but throws if the lock could not be
  /// requested, for example because the cache cannot be reached.
  ///
  /// [tryLock] returns `false` in that case, the same as when the lock is
  /// held. This is for a caller that has to tell the two apart.
  ///
  /// Returns `true` if the lock was acquired and [block] was executed, or
  /// `false` if somebody else holds the lock.
  Future<bool> tryLockOrThrow(
    String key,
    FutureOr<void> Function() block,
    Duration ttl,
  ) async {
    final lockKey = 'lock:$key';
    final token = _generateSecureToken();
    if (!await _acquireLock(lockKey, token, ttl, throwOnError: true)) {
      return false;
    }
    try {
      await block();
      return true;
    } finally {
      await _releaseLock(lockKey, token);
    }
  }

  /// Low-level atomic lock acquisition primitive implemented by subclasses.
  ///
  /// Returns whether the lock was acquired. If the lock could not be
  /// requested at all, returns `false` too, or throws if [throwOnError].
  @protected
  Future<bool> _acquireLock(
    String lockKey,
    String token,
    Duration ttl, {
    bool throwOnError = false,
  });

  /// Low-level atomic lock release primitive implemented by subclasses.
  @protected
  Future<void> _releaseLock(String lockKey, String token);

  /// Whether somebody holds the lock. Also `false` when that cannot be found
  /// out.
  @protected
  Future<bool> _isLocked(String lockKey);

  /// What the lock on [key] is called where the locks are kept.
  static String _nameOfLock(String key) => 'lock:$key';

  static String _generateSecureToken() {
    final random = Random.secure();
    final values = List<int>.generate(16, (i) => random.nextInt(256));
    return base64Url.encode(values);
  }

  static Duration _calculateBackoff(int attempt) {
    final delay = 50 * pow(2, attempt - 1).toInt();
    final jitter = Random().nextInt(30);
    return Duration(milliseconds: delay + jitter);
  }
}

/// A [CacheService] implementation backed by Redis.
class RedisCacheService extends CacheService {
  RedisCacheService() : _client = null;

  Command? _client;

  /// The connection that is being made, while one is.
  Future<Command>? _connecting;

  Future<Command> _getClient() async {
    if (_client case final client?) {
      return client;
    }
    // However many commands find that there is no connection, one is made:
    // by the first of them, and the others wait for it. A connection that is
    // replaced is not closed, so each one too many would stay open for as
    // long as the server runs.
    if (_connecting case final connecting?) {
      return connecting;
    }
    final connecting = _connecting = _connect();
    try {
      final client = await connecting;
      // Only adopt the connection if this attempt is still the current one.
      // If dispose() ran while it was connecting, the callers that are
      // already waiting still get this connection, but it is not stored, and
      // a newer attempt is left untouched.
      if (identical(_connecting, connecting)) {
        _client = client;
      }
      return client;
    } finally {
      // Success or failure, this attempt is finished: the next command that
      // finds no connection starts a new one.
      if (identical(_connecting, connecting)) {
        _connecting = null;
      }
    }
  }

  /// Connects to Redis.
  Future<Command> _connect() {
    return RedisConnection().connect(
      CacheService.memorystoreUri.host,
      CacheService.memorystoreUri.port,
    );
  }

  Future<T> _runCommand<T>(Future<T> Function(Command client) action) async {
    var client = await _getClient();
    try {
      return await action(client);
    } catch (e) {
      log.warn('Redis command failed, attempting reconnect...', e);
      // Commands that were sent together fail together when the connection
      // breaks. The first of them to get here has the connection replaced;
      // the others must not throw away the new one.
      if (identical(_client, client)) {
        _client = null; // Force reconnect
      }
      client = await _getClient();
      return await action(client);
    }
  }

  // Every byte that goes through Redis is expensive here: values are sent as
  // base64 text, and the Redis client builds requests and reads replies one
  // byte at a time. Storing or fetching a few megabytes takes hundreds of
  // milliseconds, all of it on the one thread that serves every request.
  // Compressing first costs a fraction of what the smaller value saves.

  @override
  Uint8List compress(Uint8List value) =>
      CacheService._marked(CacheService._gzipped, gzip.encode(value));

  @override
  Future<Uint8List?> get(String subcacheName, String key) async {
    final redisKey = '$subcacheName/$key';
    try {
      final value = await _runCommand(
        (client) => client.send_object(['GET', redisKey]),
      );
      if (value == null) return null;
      return base64.decode(value as String);
    } catch (e) {
      log.warn('Unable to retrieve value for $key from cache.', e);
      return null;
    }
  }

  /// Decodes the [value] that `MGET` returned for [key].
  ///
  /// A value that cannot be decoded is purged and counts as missing. It
  /// must not make the other values of the same `MGET` count as missing
  /// too, and once it is purged it can be stored again.
  Future<Uint8List?> _decodedOrPurged(
    String subcacheName,
    String key,
    Object? value,
  ) async {
    if (value == null) {
      return null;
    }
    try {
      return base64.decode(value as String);
    } catch (e) {
      log.warn('Unable to decode the value for $key from cache.', e);
      await purge(subcacheName, key);
      return null;
    }
  }

  @override
  Future<List<Uint8List?>> getAll(
    String subcacheName,
    List<String> keys,
  ) async {
    if (keys.isEmpty) {
      return const [];
    }
    try {
      final values = await _runCommand(
        (client) => client.send_object([
          'MGET',
          for (final key in keys) '$subcacheName/$key',
        ]),
      );
      return [
        for (final (index, value) in (values as List<Object?>).indexed)
          await _decodedOrPurged(subcacheName, keys[index], value),
      ];
    } catch (e) {
      log.warn('Unable to retrieve ${keys.length} values from cache.', e);
      return List.filled(keys.length, null);
    }
  }

  @override
  Future<Uint8List?> set(
    String subcacheName,
    String key,
    Uint8List? value, {
    Duration ttl = const Duration(minutes: 1),
  }) async {
    if (value == null) {
      await purge(subcacheName, key);
      return null;
    }

    final redisKey = '$subcacheName/$key';
    final base64Value = base64.encode(value);
    try {
      await _runCommand(
        (client) => client.send_object([
          'SET',
          redisKey,
          base64Value,
          'PX',
          ttl.inMilliseconds,
        ]),
      );
      return value;
    } catch (e) {
      log.warn('Unable to set value for $key in cache.', e);
      return null;
    }
  }

  @override
  Future<bool> setIfNotExists(
    String subcacheName,
    String key,
    Uint8List value, {
    Duration ttl = const Duration(minutes: 1),
  }) async {
    final redisKey = '$subcacheName/$key';
    final base64Value = base64.encode(value);
    try {
      final response = await _runCommand(
        (client) => client.send_object([
          'SET',
          redisKey,
          base64Value,
          'NX',
          'PX',
          ttl.inMilliseconds,
        ]),
      );
      return response == 'OK';
    } catch (e) {
      log.warn('Unable to set value for $key in cache.', e);
      return false;
    }
  }

  @override
  Future<void> purge(String subcacheName, String key) async {
    final redisKey = '$subcacheName/$key';
    try {
      await _runCommand((client) => client.send_object(['DEL', redisKey]));
    } catch (e) {
      log.warn('Unable to purge value for $key from cache.', e);
    }
  }

  @override
  Future<void> dispose() async {
    _client = null;
    // Also drop a connection attempt that is in flight, so that its result
    // is not stored after dispose().
    _connecting = null;
  }

  @override
  Future<bool> _acquireLock(
    String lockKey,
    String token,
    Duration ttl, {
    bool throwOnError = false,
  }) async {
    try {
      final response = await _runCommand(
        (client) => client.send_object([
          'SET',
          lockKey,
          token,
          'NX',
          'PX',
          ttl.inMilliseconds,
        ]),
      );
      return response == 'OK';
    } catch (e) {
      if (throwOnError) {
        rethrow;
      }
      log.warn('Failed to acquire lock for $lockKey', e);
      return false;
    }
  }

  @override
  Future<bool> _isLocked(String lockKey) async {
    try {
      final response = await _runCommand(
        (client) => client.send_object(['EXISTS', lockKey]),
      );
      return response == 1;
    } catch (e) {
      log.warn('Failed to look at the lock for $lockKey', e);
      return false;
    }
  }

  @override
  Future<void> _releaseLock(String lockKey, String token) async {
    const releaseLockScript = '''
      if redis.call("get", KEYS[1]) == ARGV[1] then
          return redis.call("del", KEYS[1])
      else
          return 0
      end
    ''';

    try {
      await _runCommand(
        (client) => client.send_object([
          'EVAL',
          releaseLockScript,
          '1',
          lockKey,
          token,
        ]),
      );
    } catch (e) {
      log.warn('Failed to release lock for $lockKey', e);
    }
  }
}

/// A [CacheService] implementation backed by an in-memory thread-safe map.
class InMemoryCacheService extends CacheService {
  InMemoryCacheService({this.maxEntries = 256});

  final int maxEntries;
  final Map<String, _InMemoryCacheEntry> _entries = {};
  final Map<String, _InMemoryLock> _locks = {};
  final _mutex = Mutex();

  @override
  Future<Uint8List?> get(String subcacheName, String key) async {
    await _mutex.acquire();
    try {
      final cacheKey = '$subcacheName/$key';
      final entry = _entries[cacheKey];
      if (entry == null) return null;
      if (entry.isExpired) {
        _entries.remove(cacheKey);
        return null;
      }
      return entry.value;
    } finally {
      _mutex.release();
    }
  }

  @override
  Future<Uint8List?> set(
    String subcacheName,
    String key,
    Uint8List? value, {
    Duration ttl = const Duration(minutes: 1),
  }) async {
    if (value == null) {
      await purge(subcacheName, key);
      return null;
    }

    await _mutex.acquire();
    try {
      final cacheKey = '$subcacheName/$key';

      _entries.removeWhere((k, v) => v.isExpired);

      if (_entries.length >= maxEntries && !_entries.containsKey(cacheKey)) {
        _entries.remove(_entries.keys.first);
      }

      _entries[cacheKey] = _InMemoryCacheEntry(value, DateTime.now().add(ttl));
      return value;
    } finally {
      _mutex.release();
    }
  }

  @override
  Future<bool> setIfNotExists(
    String subcacheName,
    String key,
    Uint8List value, {
    Duration ttl = const Duration(minutes: 1),
  }) async {
    await _mutex.acquire();
    try {
      final cacheKey = '$subcacheName/$key';
      final existing = _entries[cacheKey];
      if (existing != null && !existing.isExpired) {
        return false;
      }

      _entries.removeWhere((k, v) => v.isExpired);

      if (_entries.length >= maxEntries && !_entries.containsKey(cacheKey)) {
        _entries.remove(_entries.keys.first);
      }

      _entries[cacheKey] = _InMemoryCacheEntry(value, DateTime.now().add(ttl));
      return true;
    } finally {
      _mutex.release();
    }
  }

  @override
  Future<void> purge(String subcacheName, String key) async {
    await _mutex.acquire();
    try {
      final cacheKey = '$subcacheName/$key';
      _entries.remove(cacheKey);
    } finally {
      _mutex.release();
    }
  }

  @override
  Future<void> dispose() async {}

  @override
  Future<bool> _acquireLock(
    String lockKey,
    String token,
    Duration ttl, {
    bool throwOnError = false,
  }) async {
    await _mutex.acquire();
    try {
      final existing = _locks[lockKey];
      final now = DateTime.now();
      if (existing != null && !existing.isExpired) {
        return false;
      }
      _locks[lockKey] = _InMemoryLock(token, now.add(ttl));
      return true;
    } finally {
      _mutex.release();
    }
  }

  @override
  Future<void> _releaseLock(String lockKey, String token) async {
    await _mutex.acquire();
    try {
      final existing = _locks[lockKey];
      if (existing != null && existing.token == token) {
        _locks.remove(lockKey);
      }
    } finally {
      _mutex.release();
    }
  }

  @override
  Future<bool> _isLocked(String lockKey) async {
    await _mutex.acquire();
    try {
      final existing = _locks[lockKey];
      return existing != null && !existing.isExpired;
    } finally {
      _mutex.release();
    }
  }
}

class _InMemoryCacheEntry {
  _InMemoryCacheEntry(this.value, this.expiresAt);

  final Uint8List value;
  final DateTime expiresAt;

  bool get isExpired => DateTime.now().isAfter(expiresAt);
}

class _InMemoryLock {
  _InMemoryLock(this.token, this.expiresAt);

  final String token;
  final DateTime expiresAt;

  bool get isExpired => DateTime.now().isAfter(expiresAt);
}

extension BoolToUint8List on bool {
  /// Converts this boolean to a [Uint8List] containing a single byte.
  ///
  /// Returns `[1]` for true and `[0]` for false.
  Uint8List toUint8List() {
    return Uint8List.fromList([this ? 1 : 0]);
  }
}

extension Uint8ListToBool on Uint8List {
  /// Converts a [Uint8List] to a boolean.
  ///
  /// Returns `true` if the first byte is non-zero (C-style).
  /// Returns `false` if the list is empty or the first byte is 0.
  bool toBool() {
    if (isEmpty) return false;
    return first != 0;
  }
}

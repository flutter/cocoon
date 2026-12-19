// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:clock/clock.dart';

/// Single-value in-memory TTL cache with single-flight coalescing.
///
/// Concurrent callers observing a cache miss share a single in-flight loader
/// invocation. Failed loads and values rejected by `shouldCache` are never
/// cached.
final class TtlValue<V> {
  /// Creates a [TtlValue] that loads values with [loader] and expires cached
  /// entries after [ttl].
  ///
  /// If [shouldCache] is provided and returns `false` for a loaded value, the
  /// value is returned to callers without storing it.
  TtlValue({
    required this.ttl,
    required Future<V> Function() loader,
    bool Function(V value)? shouldCache,
  }) : _loader = loader,
       _shouldCache = shouldCache;

  /// Duration for which a cached entry remains valid.
  final Duration ttl;

  final Future<V> Function() _loader;
  final bool Function(V value)? _shouldCache;

  V? _value;
  DateTime? _expiresAt;
  Future<V>? _inFlight;
  int _generation = 0;

  /// Returns the cached value if present and not expired, otherwise `null`.
  V? get peek => _isFresh ? _value : null;

  /// Remaining time until the cached entry expires, or `null` if no fresh
  /// entry is cached.
  Duration? get remainingTtl {
    if (_expiresAt case final expiresAt?) {
      final remaining = expiresAt.difference(clock.now().toUtc());
      if (remaining > Duration.zero) {
        return remaining;
      }
    }
    return null;
  }

  bool get _isFresh => switch (_expiresAt) {
    final expiresAt? when clock.now().toUtc().isBefore(expiresAt) => true,
    _ => false,
  };

  /// Clears any cached entry and detaches any in-flight load so the next
  /// [getOrLoad] invokes the loader without caching pre-invalidation results.
  void invalidate() {
    _generation++;
    _value = null;
    _expiresAt = null;
    _inFlight = null;
  }

  /// Returns the cached value if fresh, or invokes the configured loader to
  /// refresh it.
  ///
  /// When [forceRefresh] is `true`, bypasses a fresh cached entry and runs the
  /// loader (still coalescing if a load is already in flight).
  Future<V> getOrLoad({bool forceRefresh = false}) {
    if (!forceRefresh && _isFresh) {
      return Future<V>.value(_value as V);
    }

    final existing = _inFlight;
    if (existing != null) {
      return existing;
    }

    final generation = _generation;
    return _inFlight = _runLoader(generation);
  }

  Future<V> _runLoader(int generation) async {
    try {
      final loaded = await Future<V>.sync(_loader);
      final cacheIt =
          _generation == generation &&
          ttl > Duration.zero &&
          (_shouldCache?.call(loaded) ?? true);
      if (cacheIt) {
        _value = loaded;
        _expiresAt = clock.now().toUtc().add(ttl);
      }
      return loaded;
    } finally {
      if (_generation == generation) {
        _inFlight = null;
      }
    }
  }
}

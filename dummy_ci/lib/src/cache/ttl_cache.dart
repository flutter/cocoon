// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// Clock function returning the current UTC time.
typedef Clock = DateTime Function();

DateTime _defaultClock() => DateTime.now().toUtc();

/// Single-value in-memory TTL cache with single-flight coalescing.
///
/// Concurrent callers observing a cache miss share a single in-flight loader
/// invocation. Failed loads and values rejected by `shouldCache` are never
/// cached.
final class TtlCache<V> {
  /// Creates a [TtlCache] expiring entries after [ttl].
  TtlCache({required this.ttl, Clock? clock}) : _clock = clock ?? _defaultClock;

  /// Duration for which a cached entry remains valid.
  final Duration ttl;

  final Clock _clock;

  bool _hasValue = false;
  V? _value;
  DateTime? _expiresAt;
  Future<V>? _inFlight;

  /// Returns the cached value if present and not expired, otherwise `null`.
  V? get peek {
    if (_isFresh) {
      return _value;
    }
    return null;
  }

  bool get _isFresh =>
      _hasValue && _expiresAt != null && _clock().isBefore(_expiresAt!);

  /// Returns the cached value if fresh, or invokes [loader] to refresh it.
  ///
  /// When [forceRefresh] is `true`, bypasses a fresh cached entry and runs
  /// [loader] (still coalescing if a load is already in flight).
  ///
  /// If [shouldCache] is provided and returns `false` for the loaded value, the
  /// value is returned to callers without storing it in the cache.
  Future<V> getOrLoad(
    Future<V> Function() loader, {
    bool forceRefresh = false,
    bool Function(V value)? shouldCache,
  }) {
    if (!forceRefresh && _isFresh) {
      return Future<V>.value(_value as V);
    }

    final existing = _inFlight;
    if (existing != null) {
      return existing;
    }

    final future = _runLoader(loader, shouldCache: shouldCache);
    _inFlight = future;
    return future;
  }

  Future<V> _runLoader(
    Future<V> Function() loader, {
    bool Function(V value)? shouldCache,
  }) async {
    try {
      final loaded = await loader();
      final cacheIt =
          ttl > Duration.zero && (shouldCache?.call(loaded) ?? true);
      if (cacheIt) {
        _value = loaded;
        _hasValue = true;
        _expiresAt = _clock().add(ttl);
      }
      return loaded;
    } finally {
      _inFlight = null;
    }
  }

  /// Clears any cached value so the next read triggers a fresh load.
  void invalidate() {
    _hasValue = false;
    _value = null;
    _expiresAt = null;
  }
}

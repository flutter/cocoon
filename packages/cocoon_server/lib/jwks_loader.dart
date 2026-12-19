// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import 'cloud_kms_service.dart';
import 'ec_p384_jwk.dart';

/// Default maximum concurrent Cloud KMS `getPublicKey` RPCs when building a
/// JWKS response.
const int kDefaultMaxConcurrentKmsFetches = 8;

typedef _VersionLoadResult = ({
  EcP384PublicJwk? jwk,
  JwksKeyLoadFailure? failure,
});

/// Failure encountered while loading or parsing a single Cloud KMS key version.
@immutable
final class JwksKeyLoadFailure {
  /// Creates a [JwksKeyLoadFailure] for [versionName].
  const JwksKeyLoadFailure({
    required this.versionName,
    required this.error,
    required this.stackTrace,
  });

  /// Cloud KMS `CryptoKeyVersion` resource name that failed to load.
  final String versionName;

  /// Error thrown while fetching or parsing [versionName].
  final Object error;

  /// Stack trace captured when [error] was thrown.
  final StackTrace stackTrace;
}

/// Active ECDSA P-384 public keys loaded from Cloud KMS for JWKS publishing.
@immutable
final class LoadedJwks {
  /// Creates a [LoadedJwks] snapshot.
  LoadedJwks({
    required List<EcP384PublicJwk> keys,
    List<JwksKeyLoadFailure> failures = const <JwksKeyLoadFailure>[],
  }) : keys = List<EcP384PublicJwk>.unmodifiable(keys),
       failures = List<JwksKeyLoadFailure>.unmodifiable(failures);

  /// Deduplicated active ECDSA P-384 public keys in key-version order.
  final List<EcP384PublicJwk> keys;

  /// Per-version failures skipped when loading with
  /// `allowPartialResults: true`, in key-version order.
  final List<JwksKeyLoadFailure> failures;

  /// Whether every enabled key version was loaded successfully.
  ///
  /// When `false`, callers should avoid caching the partial response and serve
  /// it with `Cache-Control: no-store`.
  bool get isComplete => failures.isEmpty;

  /// Serializes this key set as an RFC 7517 JWKS JSON object (`{"keys": [...]}`).
  Map<String, Object> toJson() => <String, Object>{
    'keys': <Map<String, Object>>[for (final key in keys) key.toJson()],
  };

  /// Serializes this key set as a JSON string.
  String toJsonString() => jsonEncode(toJson());

  /// Serializes this key set as UTF-8 encoded JSON bytes.
  Uint8List toUtf8JsonBytes() => utf8.encode(toJsonString());
}

/// Loads all `ENABLED` ECDSA P-384 public keys for [cryptoKeyName] from
/// [cloudKms].
///
/// Returns `null` if [cryptoKeyName] has no enabled `EC_SIGN_P384_SHA384`
/// versions. Public key PEM fetches are bounded to [maxConcurrency] concurrent
/// RPCs and deduplicated by RFC 7638 `kid` preserving numeric version order.
///
/// When [allowPartialResults] is `false` (the default), any failure fetching
/// or parsing a key version propagates to the caller. When `true`, individual
/// version failures are skipped, passed to [onFailure] (if provided) in
/// key-version order, and returned on [LoadedJwks.failures] (making
/// [LoadedJwks.isComplete] `false`) so callers can log them with their own
/// logger; if every enabled version fails, [onFailure] is called for each
/// failed version before throwing a [StateError].
Future<LoadedJwks?> loadCloudKmsJwks({
  required CloudKmsService cloudKms,
  required String cryptoKeyName,
  bool allowPartialResults = false,
  int maxConcurrency = kDefaultMaxConcurrentKmsFetches,
  void Function(JwksKeyLoadFailure failure)? onFailure,
}) async {
  if (maxConcurrency < 1) {
    throw RangeError.value(
      maxConcurrency,
      'maxConcurrency',
      'Must be at least 1.',
    );
  }

  final versionNames = await cloudKms.listEnabledEcP384KeyVersionNames(
    cryptoKeyName,
  );
  if (versionNames.isEmpty) {
    return null;
  }

  final seenKids = <String>{};
  final keys = <EcP384PublicJwk>[];
  final failures = <JwksKeyLoadFailure>[];

  for (final batch in versionNames.slices(maxConcurrency)) {
    final batchResults =
        await Future.wait<_VersionLoadResult>(<Future<_VersionLoadResult>>[
          for (final versionName in batch)
            _loadSingleJwk(
              cloudKms: cloudKms,
              versionName: versionName,
              allowPartialResults: allowPartialResults,
            ),
        ]);

    for (final result in batchResults) {
      if (result.failure case final failure?) {
        failures.add(failure);
        onFailure?.call(failure);
        continue;
      }
      final jwk = result.jwk!;
      if (seenKids.add(jwk.kid)) {
        keys.add(jwk);
      }
    }
  }

  if (keys.isEmpty) {
    final first = failures.first;
    throw StateError(
      'Failed to load any valid ECDSA P-384 JWKS keys for "$cryptoKeyName" '
      '(${failures.length} failed; first: ${first.versionName}: '
      '${first.error}).',
    );
  }

  return LoadedJwks(keys: keys, failures: failures);
}

Future<_VersionLoadResult> _loadSingleJwk({
  required CloudKmsService cloudKms,
  required String versionName,
  required bool allowPartialResults,
}) async {
  try {
    final pem = await cloudKms.getPublicKeyPem(versionName);
    return (jwk: EcP384PublicJwk.fromPublicKeyPem(pem), failure: null);
  } catch (error, stackTrace) {
    if (!allowPartialResults) {
      rethrow;
    }
    return (
      jwk: null,
      failure: JwksKeyLoadFailure(
        versionName: versionName,
        error: error,
        stackTrace: stackTrace,
      ),
    );
  }
}

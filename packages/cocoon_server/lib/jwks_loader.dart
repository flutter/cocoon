// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import 'cloud_kms_service.dart';
import 'ec_p384_jwk.dart';
import 'logging.dart';

/// Default maximum concurrent Cloud KMS `getPublicKey` RPCs when building a
/// JWKS response.
const int kDefaultMaxConcurrentKmsFetches = 8;

/// Active ECDSA P-384 public keys loaded from Cloud KMS for JWKS publishing.
@immutable
final class LoadedJwks {
  /// Creates a [LoadedJwks] snapshot.
  LoadedJwks({required List<EcP384PublicJwk> keys, required this.isComplete})
    : keys = List<EcP384PublicJwk>.unmodifiable(keys);

  /// Deduplicated active ECDSA P-384 public keys in key-version order.
  final List<EcP384PublicJwk> keys;

  /// Whether every enabled key version was loaded successfully.
  ///
  /// When `false`, callers should avoid caching the partial response and serve
  /// it with `Cache-Control: no-store`.
  final bool isComplete;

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
/// version failures are logged and skipped while marking
/// [LoadedJwks.isComplete] as `false`; if every enabled version fails, throws
/// a [StateError].
Future<LoadedJwks?> loadCloudKmsJwks({
  required CloudKmsService cloudKms,
  required String cryptoKeyName,
  bool allowPartialResults = false,
  int maxConcurrency = kDefaultMaxConcurrentKmsFetches,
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
  var allSucceeded = true;

  for (final batch in versionNames.slices(maxConcurrency)) {
    final batchResults =
        await Future.wait<EcP384PublicJwk?>(<Future<EcP384PublicJwk?>>[
          for (final versionName in batch)
            _loadSingleJwk(
              cloudKms: cloudKms,
              versionName: versionName,
              allowPartialResults: allowPartialResults,
            ),
        ]);

    for (final jwk in batchResults) {
      if (jwk == null) {
        allSucceeded = false;
        continue;
      }
      if (seenKids.add(jwk.kid)) {
        keys.add(jwk);
      }
    }
  }

  if (keys.isEmpty) {
    throw StateError(
      'Failed to load any valid ECDSA P-384 JWKS keys for "$cryptoKeyName".',
    );
  }

  return LoadedJwks(keys: keys, isComplete: allSucceeded);
}

Future<EcP384PublicJwk?> _loadSingleJwk({
  required CloudKmsService cloudKms,
  required String versionName,
  required bool allowPartialResults,
}) async {
  if (!allowPartialResults) {
    final pem = await cloudKms.getPublicKeyPem(versionName);
    return EcP384PublicJwk.fromPublicKeyPem(pem);
  }
  try {
    final pem = await cloudKms.getPublicKeyPem(versionName);
    return EcP384PublicJwk.fromPublicKeyPem(pem);
  } catch (error, stackTrace) {
    log.warn(
      'Failed to load JWKS public key version "$versionName"',
      error,
      stackTrace,
    );
    return null;
  }
}

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/es384_jwt_signer.dart';

import '../model/task_record.dart';

/// Signs outbound Pluggable CI callback JWTs for terminal [TaskRecord]s using
/// [Es384JwtSigner] (RFC 610.0002 §§ 4.2, 8.1.2).
final class CallbackJwtSigner {
  /// Creates a [CallbackJwtSigner] wrapping [signer].
  CallbackJwtSigner({required Es384JwtSigner signer}) : _signer = signer;

  /// Creates a [CallbackJwtSigner] backed by [cloudKms] and [cryptoKeyName].
  factory CallbackJwtSigner.fromCloudKms({
    required CloudKmsService cloudKms,
    required String cryptoKeyName,
    Duration cacheTtl = const Duration(minutes: 5),
  }) {
    return CallbackJwtSigner(
      signer: Es384JwtSigner(
        cloudKms: cloudKms,
        cryptoKeyName: cryptoKeyName,
        cacheTtl: cacheTtl,
      ),
    );
  }

  final Es384JwtSigner _signer;

  /// Signs an outbound Pluggable CI callback JWT for terminal [task]
  /// (RFC 610.0002 §§ 4.2, 8.1.2).
  ///
  /// Intentionally omits any top-level `version` claim per RFC 4.2.1 / 8.1.2.
  Future<String> signCallbackJwt({
    required String issuer,
    required String audience,
    required Duration ttl,
    required TaskRecord task,
  }) {
    if (ttl < const Duration(seconds: 1)) {
      throw ArgumentError.value(ttl, 'ttl', 'Must be at least one second.');
    }
    if (!task.status.isTerminal) {
      throw StateError(
        'Cannot sign callback JWT for non-terminal task status '
        '"${task.status.wireValue}".',
      );
    }
    for (final detail in task.details) {
      if (!detail.status.isTerminal) {
        throw StateError(
          'Cannot sign callback JWT with non-terminal detail status '
          '"${detail.name}: ${detail.status.wireValue}".',
        );
      }
    }

    final data = <String, Object?>{
      'uid': task.uid,
      'status': task.status.wireValue,
      if (task.message != null) 'message': task.message,
      'details': <Map<String, Object>>[
        for (final detail in task.details) detail.toJson(),
      ],
    };

    return _signer.signJwt(
      issuer: issuer,
      audience: audience,
      ttl: ttl,
      data: data,
    );
  }
}

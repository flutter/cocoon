// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/jwks_loader.dart';
import 'package:cocoon_server/ttl_value.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../config/dummy_ci_config.dart';
import 'json_error_response.dart';

final Logger _log = Logger('JwksHandler');

typedef _JwksPayload = ({String json, bool isComplete});

/// Handles `GET /api/v1/jwks` by publishing all `ENABLED` ECDSA P-384 public
/// key versions from Cloud KMS as an RFC 7517 / RFC 7518 JWK Set.
final class JwksHandler {
  /// Creates a [JwksHandler] backed by [config] and [cloudKms].
  JwksHandler({
    required DummyCiConfig config,
    required CloudKmsService cloudKms,
  }) : _config = config,
       _cloudKms = cloudKms {
    _cache = TtlValue<_JwksPayload?>(
      ttl: config.jwksCacheTtl,
      loader: _fetchJwks,
      shouldCache: (_JwksPayload? value) => value != null && value.isComplete,
    );
  }

  final DummyCiConfig _config;
  final CloudKmsService _cloudKms;
  late final TtlValue<_JwksPayload?> _cache;

  /// Handles `GET /api/v1/jwks`.
  Future<Response> call(Request request) async {
    if (_config.jwksKmsKeyName.trim().isEmpty) {
      return jsonErrorResponse(
        HttpStatus.serviceUnavailable,
        'No active JWKS public keys configured.',
      );
    }

    try {
      final result = await _cache.getOrLoad();
      if (result == null) {
        return jsonErrorResponse(
          HttpStatus.serviceUnavailable,
          'No active JWKS public keys configured.',
        );
      }

      return Response.ok(
        result.json,
        headers: <String, String>{
          HttpHeaders.contentTypeHeader: 'application/json',
          HttpHeaders.cacheControlHeader: _cacheControlFor(result),
        },
      );
    } catch (error, stackTrace) {
      _log.severe(
        'Failed to load JWKS public keys from Cloud KMS',
        error,
        stackTrace,
      );
      return jsonErrorResponse(
        HttpStatus.internalServerError,
        'Failed to load JWKS public keys.',
      );
    }
  }

  String _cacheControlFor(_JwksPayload result) {
    if (!result.isComplete) {
      return 'no-store';
    }
    final remaining = _cache.remainingTtl;
    if (remaining == null) {
      return 'no-store';
    }
    final maxAgeSeconds =
        (remaining.inMicroseconds / Duration.microsecondsPerSecond).ceil();
    return 'public, max-age=$maxAgeSeconds';
  }

  Future<_JwksPayload?> _fetchJwks() async {
    final loaded = await loadCloudKmsJwks(
      cloudKms: _cloudKms,
      cryptoKeyName: _config.jwksKmsKeyName.trim(),
      allowPartialResults: true,
      onFailure: (JwksKeyLoadFailure failure) {
        _log.warning(
          'Failed to load JWKS public key version "${failure.versionName}"',
          failure.error,
          failure.stackTrace,
        );
      },
    );
    if (loaded == null) {
      return null;
    }
    return (json: loaded.toJsonString(), isComplete: loaded.isComplete);
  }
}

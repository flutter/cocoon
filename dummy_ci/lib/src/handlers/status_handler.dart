// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../auth/cocoon_jwt_verifier.dart';
import '../auth/jwks_client.dart';
import '../config/dummy_ci_config.dart';
import '../model/task_record.dart';
import '../service/task_store.dart';
import 'json_error_response.dart';

final Logger _log = Logger('StatusHandler');
final RegExp _whitespacePattern = RegExp(r'\s+');

/// Handles `GET /status?uid=<uid>` reconciliation requests from Cocoon
/// (RFC 610.0002 §§ 3.2.4, 4.1.3, 8.1.3).
final class StatusHandler {
  /// Creates a [StatusHandler].
  StatusHandler({
    required DummyCiConfig config,
    required CocoonJwtVerifier jwtVerifier,
    required TaskStore taskStore,
  }) : _config = config,
       _jwtVerifier = jwtVerifier,
       _taskStore = taskStore;

  final DummyCiConfig _config;
  final CocoonJwtVerifier _jwtVerifier;
  final TaskStore _taskStore;

  /// Handles `GET /status?uid=<uid>`.
  Future<Response> call(Request request) async {
    final token = _extractBearerToken(
      request.headers[HttpHeaders.authorizationHeader],
    );
    if (token == null) {
      return _unauthorized('Missing or malformed Authorization Bearer token.');
    }

    final Map<String, Object?> claims;
    try {
      claims = await _jwtVerifier.verify(
        token,
        expectedAudience: _config.statusUrl,
      );
    } on JwtVerificationException catch (error) {
      _log.warning('Rejected status JWT: ${error.message}');
      return _unauthorized('Invalid status JWT.');
    } on JwksFetchException catch (error) {
      _log.warning('Failed to fetch Cocoon JWKS during status auth: $error');
      return jsonErrorResponse(
        HttpStatus.serviceUnavailable,
        'Unable to verify status JWT; JWKS unavailable.',
      );
    } catch (error, stackTrace) {
      _log.severe('Unexpected error verifying status JWT', error, stackTrace);
      return jsonErrorResponse(
        HttpStatus.internalServerError,
        'Failed to verify status JWT.',
      );
    }

    final uidParams = request.url.queryParametersAll['uid'];
    final queryUid = uidParams != null && uidParams.length == 1
        ? uidParams.single
        : null;
    if (queryUid == null || !isValidTaskUid(queryUid)) {
      return jsonErrorResponse(
        HttpStatus.badRequest,
        'Missing or invalid "uid" query parameter.',
      );
    }

    final version = claims['version'];
    if (version != 'v1') {
      return jsonErrorResponse(
        HttpStatus.badRequest,
        'Unsupported status payload version: expected "v1", got "$version".',
      );
    }

    final rawData = claims['data'];
    if (rawData is! Map<Object?, Object?>) {
      return jsonErrorResponse(
        HttpStatus.badRequest,
        'Status JWT payload "data" must be a JSON map.',
      );
    }
    final claimUid = rawData['uid'];
    if (claimUid is! String || claimUid != queryUid) {
      return jsonErrorResponse(
        HttpStatus.badRequest,
        'Query parameter "uid" does not match JWT "data.uid".',
      );
    }

    final TaskRecord? task;
    try {
      task = await _taskStore.get(queryUid);
    } catch (error, stackTrace) {
      _log.severe(
        'Failed to read task "$queryUid" from store',
        error,
        stackTrace,
      );
      return jsonErrorResponse(
        HttpStatus.internalServerError,
        'Failed to fetch task status.',
      );
    }

    if (task == null) {
      return jsonErrorResponse(HttpStatus.notFound, 'Task not found.');
    }

    return Response.ok(
      jsonEncode(task.toStatusResponseJson()),
      headers: const <String, String>{
        HttpHeaders.contentTypeHeader: 'application/json',
        HttpHeaders.cacheControlHeader: 'no-store',
      },
    );
  }
}

Response _unauthorized(String message) => jsonErrorResponse(
  HttpStatus.unauthorized,
  message,
  headers: const <String, String>{HttpHeaders.wwwAuthenticateHeader: 'Bearer'},
);

String? _extractBearerToken(String? authorizationHeader) {
  if (authorizationHeader == null) {
    return null;
  }
  final parts = authorizationHeader.trim().split(_whitespacePattern);
  if (parts.length != 2 || parts[0].toLowerCase() != 'bearer') {
    return null;
  }
  final token = parts[1];
  return token.isEmpty ? null : token;
}

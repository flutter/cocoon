// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../auth/cocoon_jwt_verifier.dart';
import '../config/dummy_ci_config.dart';
import '../model/task_record.dart';
import '../service/task_store.dart';

final Logger _log = Logger('StatusHandler');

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
      return _jsonError(
        HttpStatus.unauthorized,
        'Missing or malformed Authorization Bearer token.',
      );
    }

    final Map<String, Object?> claims;
    try {
      claims = await _jwtVerifier.verify(
        token,
        expectedAudience: _config.statusUrl,
      );
    } on JwtVerificationException catch (error) {
      _log.warning('Rejected status JWT: ${error.message}');
      return _jsonError(HttpStatus.unauthorized, 'Invalid status JWT.');
    }

    final queryUid = request.url.queryParameters['uid']?.trim();
    if (queryUid == null || queryUid.isEmpty || !isValidTaskUid(queryUid)) {
      return _jsonError(
        HttpStatus.badRequest,
        'Missing or invalid "uid" query parameter.',
      );
    }

    final rawData = claims['data'];
    if (rawData is! Map<Object?, Object?>) {
      return _jsonError(
        HttpStatus.badRequest,
        'Status JWT payload "data" must be a JSON map.',
      );
    }
    final claimUid = rawData['uid'];
    if (claimUid is! String || claimUid != queryUid) {
      return _jsonError(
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
      return _jsonError(
        HttpStatus.internalServerError,
        'Failed to fetch task status.',
      );
    }

    if (task == null) {
      return _jsonError(HttpStatus.notFound, 'Task not found.');
    }

    return Response.ok(
      jsonEncode(task.toStatusResponseJson()),
      headers: const <String, String>{
        HttpHeaders.contentTypeHeader: 'application/json',
      },
    );
  }
}

String? _extractBearerToken(String? authorizationHeader) {
  if (authorizationHeader == null) {
    return null;
  }
  final parts = authorizationHeader.trim().split(RegExp(r'\s+'));
  if (parts.length != 2 || parts[0].toLowerCase() != 'bearer') {
    return null;
  }
  final token = parts[1];
  return token.isEmpty ? null : token;
}

Response _jsonError(int statusCode, String message) {
  return Response(
    statusCode,
    body: jsonEncode(<String, Object?>{'message': message}),
    headers: const <String, String>{
      HttpHeaders.contentTypeHeader: 'application/json',
    },
  );
}

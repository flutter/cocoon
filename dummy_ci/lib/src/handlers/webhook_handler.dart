// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../auth/cocoon_jwt_verifier.dart';
import '../cache/ttl_cache.dart';
import '../config/dummy_ci_config.dart';
import '../model/task_record.dart';
import '../service/task_scheduler.dart';
import '../service/task_store.dart';

final Logger _log = Logger('WebhookHandler');

/// Maximum request body size accepted by `POST /webhook` (64 KB).
const int kMaxWebhookBodyBytes = 64 * 1024;

/// Handles `POST /webhook` dispatches from Cocoon (RFC 610.0002 §§ 3.2.2,
/// 4.1.3–4.1.8, 8.1.1).
final class WebhookHandler {
  /// Creates a [WebhookHandler].
  WebhookHandler({
    required DummyCiConfig config,
    required CocoonJwtVerifier jwtVerifier,
    required TaskStore taskStore,
    required TaskScheduler taskScheduler,
    Clock? clock,
  }) : _config = config,
       _jwtVerifier = jwtVerifier,
       _taskStore = taskStore,
       _taskScheduler = taskScheduler,
       _clock = clock ?? _defaultClock;

  final DummyCiConfig _config;
  final CocoonJwtVerifier _jwtVerifier;
  final TaskStore _taskStore;
  final TaskScheduler _taskScheduler;
  final Clock _clock;

  /// Handles `POST /webhook`.
  Future<Response> call(Request request) async {
    if (!_isApplicationJwtContentType(
      request.headers[HttpHeaders.contentTypeHeader],
    )) {
      return _jsonError(
        HttpStatus.badRequest,
        'Content-Type must be application/jwt.',
      );
    }

    final contentLength = request.contentLength;
    if (contentLength != null && contentLength > kMaxWebhookBodyBytes) {
      return _jsonError(
        HttpStatus.requestEntityTooLarge,
        'Request body exceeds 64 KB limit.',
      );
    }

    final Uint8List bodyBytes;
    try {
      bodyBytes = await _readBoundedBody(request, kMaxWebhookBodyBytes);
    } on _PayloadTooLargeException {
      return _jsonError(
        HttpStatus.requestEntityTooLarge,
        'Request body exceeds 64 KB limit.',
      );
    }

    final String compactJwt;
    try {
      compactJwt = utf8.decode(bodyBytes);
    } on FormatException {
      return _jsonError(HttpStatus.unauthorized, 'Invalid JWT encoding.');
    }

    final Map<String, Object?> claims;
    try {
      claims = await _jwtVerifier.verify(
        compactJwt,
        expectedAudience: _config.webhookUrl,
      );
    } on JwtVerificationException catch (error) {
      _log.warning('Rejected webhook JWT: ${error.message}');
      return _jsonError(HttpStatus.unauthorized, 'Invalid webhook JWT.');
    }

    final WebhookPayload payload;
    try {
      payload = WebhookPayload.fromClaims(claims);
    } on FormatException catch (error) {
      _log.warning('Rejected invalid webhook payload: ${error.message}');
      return _jsonError(HttpStatus.badRequest, error.message);
    }

    try {
      final now = _clock().toUtc();
      final initialTask = TaskRecord.initialFromWebhook(
        payload,
        now: now,
        logUrlBuilder: _config.logUrl,
      );

      final created = await _taskStore.createIfAbsent(initialTask);
      if (!created) {
        final existing = await _taskStore.get(payload.uid);
        if (existing == null || existing.taskScheduled) {
          return _jsonError(HttpStatus.conflict, 'Task already exists.');
        }
        _log.info(
          'Recovering previously unscheduled task "${payload.uid}" by '
          're-enqueuing Cloud Task.',
        );
      }

      final scheduleTime = now.add(_config.taskDelay);
      await _taskScheduler.scheduleCompleteRun(
        uid: payload.uid,
        scheduleTime: scheduleTime,
      );
      await _taskStore.markTaskScheduled(
        payload.uid,
        updatedAt: _clock().toUtc(),
      );
    } catch (error, stackTrace) {
      _log.severe(
        'Failed to persist or schedule webhook task "${payload.uid}"',
        error,
        stackTrace,
      );
      return _jsonError(
        HttpStatus.internalServerError,
        'Failed to process webhook task.',
      );
    }

    return Response.ok(
      '{}',
      headers: const <String, String>{
        HttpHeaders.contentTypeHeader: 'application/json',
      },
    );
  }
}

bool _isApplicationJwtContentType(String? header) {
  if (header == null || header.isEmpty) {
    return false;
  }
  final mediaType = header.split(';').first.trim().toLowerCase();
  return mediaType == 'application/jwt';
}

Future<Uint8List> _readBoundedBody(Request request, int maxBytes) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in request.read()) {
    if (builder.length + chunk.length > maxBytes) {
      throw const _PayloadTooLargeException();
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}

final class _PayloadTooLargeException implements Exception {
  const _PayloadTooLargeException();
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

DateTime _defaultClock() => DateTime.now().toUtc();

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../auth/cocoon_jwt_verifier.dart';
import '../auth/jwks_client.dart';
import '../config/dummy_ci_config.dart';
import '../model/task_record.dart';
import '../service/task_scheduler.dart';
import '../service/task_store.dart';
import 'json_error_response.dart';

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
  }) : _config = config,
       _jwtVerifier = jwtVerifier,
       _taskStore = taskStore,
       _taskScheduler = taskScheduler;

  final DummyCiConfig _config;
  final CocoonJwtVerifier _jwtVerifier;
  final TaskStore _taskStore;
  final TaskScheduler _taskScheduler;

  /// Handles `POST /webhook`.
  Future<Response> call(Request request) async {
    if (!_isApplicationJwtContentType(
      request.headers[HttpHeaders.contentTypeHeader],
    )) {
      return jsonErrorResponse(
        HttpStatus.badRequest,
        'Content-Type must be application/jwt.',
      );
    }

    final contentLength = request.contentLength;
    if (contentLength != null && contentLength > kMaxWebhookBodyBytes) {
      return jsonErrorResponse(
        HttpStatus.requestEntityTooLarge,
        'Request body exceeds 64 KB limit.',
      );
    }

    final Uint8List bodyBytes;
    try {
      bodyBytes = await _readBoundedBody(request, kMaxWebhookBodyBytes);
    } on _PayloadTooLargeException {
      return jsonErrorResponse(
        HttpStatus.requestEntityTooLarge,
        'Request body exceeds 64 KB limit.',
      );
    }

    final String compactJwt;
    try {
      compactJwt = utf8.decode(bodyBytes);
    } on FormatException {
      return jsonErrorResponse(
        HttpStatus.unauthorized,
        'Invalid JWT encoding.',
      );
    }

    final Map<String, Object?> claims;
    try {
      claims = await _jwtVerifier.verify(
        compactJwt,
        expectedAudience: _config.webhookUrl,
      );
    } on JwtVerificationException catch (error) {
      _log.warning('Rejected webhook JWT: ${error.message}');
      return jsonErrorResponse(HttpStatus.unauthorized, 'Invalid webhook JWT.');
    } on JwksFetchException catch (error) {
      _log.warning('Failed to fetch Cocoon JWKS during webhook auth: $error');
      return jsonErrorResponse(
        HttpStatus.serviceUnavailable,
        'Unable to verify webhook JWT; JWKS unavailable.',
      );
    }

    final WebhookPayload payload;
    try {
      payload = WebhookPayload.fromClaims(claims);
    } on FormatException catch (error) {
      _log.warning('Rejected invalid webhook payload: ${error.message}');
      return jsonErrorResponse(HttpStatus.badRequest, error.message);
    }

    try {
      final now = clock.now().toUtc();
      final initialTask = TaskRecord.initialFromWebhook(
        payload,
        now: now,
        logUrlBuilder: _config.logUrl,
      );

      final created = await _taskStore.createIfAbsent(initialTask);
      if (!created) {
        final existing = await _taskStore.get(payload.uid);
        if (existing == null ||
            existing.taskScheduled ||
            existing.status.isTerminal ||
            !_matchesWebhookPayload(existing, payload)) {
          return jsonErrorResponse(HttpStatus.conflict, 'Task already exists.');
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
        updatedAt: clock.now().toUtc(),
      );
    } catch (error, stackTrace) {
      _log.severe(
        'Failed to persist or schedule webhook task "${payload.uid}"',
        error,
        stackTrace,
      );
      return jsonErrorResponse(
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

bool _matchesWebhookPayload(TaskRecord existing, WebhookPayload payload) {
  return existing.slug == payload.slug &&
      existing.branch == payload.branch &&
      existing.pr == payload.pr &&
      existing.sha == payload.sha;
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

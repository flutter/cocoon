// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../auth/ed25519_jwt_signer.dart';
import '../auth/oidc_verifier.dart';
import '../cache/ttl_cache.dart';
import '../config/dummy_ci_config.dart';
import '../model/task_record.dart';
import '../service/cocoon_callback_client.dart';
import '../service/outcome_generator.dart';
import '../service/task_store.dart';

final Logger _log = Logger('CompleteRunHandler');

/// Handles Cloud Tasks `POST /complete-run` callbacks (RFC 610.0002 §§ 3.2.5,
/// 4.2, 8.1.2).
final class CompleteRunHandler {
  /// Creates a [CompleteRunHandler].
  CompleteRunHandler({
    required DummyCiConfig config,
    required OidcVerifier oidcVerifier,
    required TaskStore taskStore,
    required OutcomeGenerator outcomeGenerator,
    required Ed25519JwtSigner jwtSigner,
    required CocoonCallbackClient callbackClient,
    Clock? clock,
  }) : _config = config,
       _oidcVerifier = oidcVerifier,
       _taskStore = taskStore,
       _outcomeGenerator = outcomeGenerator,
       _jwtSigner = jwtSigner,
       _callbackClient = callbackClient,
       _clock = clock ?? _defaultClock;

  final DummyCiConfig _config;
  final OidcVerifier _oidcVerifier;
  final TaskStore _taskStore;
  final OutcomeGenerator _outcomeGenerator;
  final Ed25519JwtSigner _jwtSigner;
  final CocoonCallbackClient _callbackClient;
  final Clock _clock;

  /// Handles `POST /complete-run`.
  Future<Response> call(Request request) async {
    final token = _extractBearerToken(
      request.headers[HttpHeaders.authorizationHeader],
    );
    if (token == null) {
      return _jsonResponse(HttpStatus.unauthorized, const <String, Object?>{
        'message': 'Missing or malformed Authorization Bearer token.',
      });
    }

    try {
      await _oidcVerifier.verify(
        token,
        expectedAudience: _config.completeRunUrl,
        expectedEmail: _config.cloudTasksServiceAccountEmail,
      );
    } on OidcVerificationException catch (error) {
      _log.warning('Rejected complete-run OIDC token: ${error.message}');
      return _jsonResponse(HttpStatus.unauthorized, const <String, Object?>{
        'message': 'Invalid OIDC token.',
      });
    }

    final String uid;
    try {
      final rawBody = await request.readAsString();
      final decoded = jsonDecode(rawBody);
      if (decoded is! Map<String, Object?>) {
        return _jsonResponse(HttpStatus.badRequest, const <String, Object?>{
          'message': 'Request body must be a JSON map.',
        });
      }
      final rawUid = decoded['uid'];
      if (rawUid is! String || !isValidTaskUid(rawUid)) {
        return _jsonResponse(HttpStatus.badRequest, const <String, Object?>{
          'message': 'Field "uid" must be a valid non-empty task ID.',
        });
      }
      uid = rawUid;
    } on FormatException {
      return _jsonResponse(HttpStatus.badRequest, const <String, Object?>{
        'message': 'Invalid JSON request body.',
      });
    }

    TaskRecord? task;
    try {
      task = await _taskStore.get(uid);
    } catch (error, stackTrace) {
      _log.severe('Failed to load task "$uid" from store', error, stackTrace);
      return _jsonResponse(
        HttpStatus.serviceUnavailable,
        const <String, Object?>{'message': 'Transient storage failure.'},
      );
    }

    if (task == null) {
      _log.warning(
        'Task "$uid" not found in store during complete-run; acknowledging to '
        'stop retries.',
      );
      return _jsonResponse(HttpStatus.ok, const <String, Object?>{
        'status': 'ignored',
      });
    }

    if (task.callbackDelivered) {
      _log.info(
        'Callback for task "$uid" already delivered; acknowledging duplicate.',
      );
      return _jsonResponse(HttpStatus.ok, const <String, Object?>{
        'status': 'already_delivered',
      });
    }

    // Generate and persist terminal outcome BEFORE invoking Cocoon so retries
    // reuse the exact same outcome and never re-roll a different status.
    if (!task.status.isTerminal) {
      final outcome = _outcomeGenerator.generate(
        uid: task.uid,
        logUrlBuilder: _config.logUrl,
      );
      final completedAt = _clock().toUtc();
      try {
        await _taskStore.saveTerminalOutcome(
          task.uid,
          status: outcome.status,
          message: outcome.message,
          details: outcome.details,
          completedAt: completedAt,
          updatedAt: completedAt,
        );
      } catch (error, stackTrace) {
        _log.severe(
          'Failed to persist terminal outcome for "$uid"',
          error,
          stackTrace,
        );
        return _jsonResponse(
          HttpStatus.serviceUnavailable,
          const <String, Object?>{'message': 'Failed to persist task outcome.'},
        );
      }
      task = task.copyWith(
        status: outcome.status,
        message: outcome.message,
        details: outcome.details,
        completedAt: completedAt,
        updatedAt: completedAt,
      );
    }

    final String signedJwt;
    try {
      signedJwt = await _jwtSigner.signCallbackJwt(
        issuer: _config.partnerIssuer,
        audience: _config.cocoonCallbackUrl,
        ttl: _config.jwtOutboundTtl,
        task: task,
      );
    } catch (error, stackTrace) {
      _log.warning(
        'Failed to sign outbound callback JWT for "$uid"',
        error,
        stackTrace,
      );
      return _jsonResponse(
        HttpStatus.serviceUnavailable,
        const <String, Object?>{'message': 'Failed to sign callback JWT.'},
      );
    }

    final callbackResult = await _callbackClient.sendCallback(signedJwt);
    switch (callbackResult.result) {
      case CallbackDeliveryResult.delivered:
        try {
          await _taskStore.markCallbackDelivered(
            task.uid,
            updatedAt: _clock().toUtc(),
          );
        } catch (error, stackTrace) {
          _log.severe(
            'Callback delivered for "$uid" but failed to mark delivered in '
            'store',
            error,
            stackTrace,
          );
          return _jsonResponse(
            HttpStatus.serviceUnavailable,
            const <String, Object?>{
              'message':
                  'Callback delivered but failed to update local status.',
            },
          );
        }
        return _jsonResponse(HttpStatus.ok, <String, Object?>{
          'status': 'delivered',
          'outcome': task.status.wireValue,
        });

      case CallbackDeliveryResult.permanentFailure:
        _log.warning(
          'Cocoon permanently rejected callback for "$uid" '
          '(HTTP ${callbackResult.statusCode}): ${callbackResult.detail}',
        );
        try {
          await _taskStore.markCallbackDelivered(
            task.uid,
            updatedAt: _clock().toUtc(),
          );
        } catch (error, stackTrace) {
          _log.severe(
            'Failed to mark permanently rejected callback "$uid" as settled '
            'in store',
            error,
            stackTrace,
          );
          return _jsonResponse(
            HttpStatus.serviceUnavailable,
            const <String, Object?>{
              'message': 'Callback settled but failed to update local status.',
            },
          );
        }
        return _jsonResponse(HttpStatus.ok, <String, Object?>{
          'status': 'permanent_failure',
          'http_status': callbackResult.statusCode,
        });

      case CallbackDeliveryResult.retryableFailure:
        _log.warning(
          'Retryable callback failure for "$uid" '
          '(HTTP ${callbackResult.statusCode}): ${callbackResult.detail}',
        );
        return _jsonResponse(
          HttpStatus.serviceUnavailable,
          const <String, Object?>{
            'message': 'Callback delivery failed; retryable.',
          },
        );
    }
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

Response _jsonResponse(int statusCode, Map<String, Object?> body) {
  return Response(
    statusCode,
    body: jsonEncode(body),
    headers: const <String, String>{
      HttpHeaders.contentTypeHeader: 'application/json',
    },
  );
}

DateTime _defaultClock() => DateTime.now().toUtc();

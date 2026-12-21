// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:cocoon_server/es384_jwt_signer.dart';
import 'package:cocoon_server/jwks_client.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../auth/oidc_verifier.dart';
import '../config/dummy_ci_config.dart';
import '../model/task_record.dart';
import '../service/cocoon_callback_client.dart';
import '../service/outcome_generator.dart';
import '../service/task_store.dart';
import 'http_helpers.dart';
import 'json_error_response.dart';

final Logger _log = Logger('CompleteRunHandler');

/// Maximum request body size accepted by `POST /complete-run` (4 KB).
const int kMaxCompleteRunBodyBytes = 4 * 1024;

/// Handles Cloud Tasks `POST /complete-run` callbacks (RFC 610.0002 §§ 3.2.5,
/// 4.2, 8.1.2).
final class CompleteRunHandler {
  /// Creates a [CompleteRunHandler].
  CompleteRunHandler({
    required DummyCiConfig config,
    required OidcVerifier oidcVerifier,
    required TaskStore taskStore,
    required OutcomeGenerator outcomeGenerator,
    required Es384JwtSigner jwtSigner,
    required CocoonCallbackClient callbackClient,
  }) : _config = config,
       _oidcVerifier = oidcVerifier,
       _taskStore = taskStore,
       _outcomeGenerator = outcomeGenerator,
       _jwtSigner = jwtSigner,
       _callbackClient = callbackClient;

  final DummyCiConfig _config;
  final OidcVerifier _oidcVerifier;
  final TaskStore _taskStore;
  final OutcomeGenerator _outcomeGenerator;
  final Es384JwtSigner _jwtSigner;
  final CocoonCallbackClient _callbackClient;

  /// Handles `POST /complete-run`.
  Future<Response> call(Request request) async {
    final authError = await _authenticate(request);
    if (authError != null) {
      return authError;
    }

    final (:uid, error: parseError) = await _parseUid(request);
    if (parseError != null) {
      return parseError;
    }

    final (:task, error: loadError) = await _loadTask(uid!);
    if (loadError != null) {
      return loadError;
    }
    if (task == null) {
      _log.warning(
        'Task "$uid" not found in store during complete-run; acknowledging to '
        'stop retries.',
      );
      return _okJson(const <String, Object?>{'status': 'ignored'});
    }
    if (task.callbackDelivered) {
      _log.info(
        'Callback for task "$uid" already delivered; acknowledging duplicate.',
      );
      return _okJson(const <String, Object?>{'status': 'already_delivered'});
    }

    final (:terminalTask, error: outcomeError) = await _ensureTerminalOutcome(
      task,
    );
    if (outcomeError != null) {
      return outcomeError;
    }
    if (terminalTask == null) {
      _log.warning(
        'Task "$uid" disappeared before outcome persistence; acknowledging to '
        'stop retries.',
      );
      return _okJson(const <String, Object?>{'status': 'ignored'});
    }
    if (terminalTask.callbackDelivered) {
      _log.info(
        'Callback for task "$uid" already delivered; acknowledging duplicate.',
      );
      return _okJson(const <String, Object?>{'status': 'already_delivered'});
    }

    return _signAndDeliver(terminalTask);
  }

  Future<Response?> _authenticate(Request request) async {
    final token = extractBearerToken(
      request.headers[HttpHeaders.authorizationHeader],
    );
    if (token == null) {
      return unauthorizedBearerResponse(
        'Missing or malformed Authorization Bearer token.',
      );
    }

    try {
      await _oidcVerifier.verify(
        token,
        expectedAudience: _config.completeRunUrl,
        expectedEmail: _config.cloudTasksServiceAccountEmail,
      );
      return null;
    } on OidcVerificationException catch (error) {
      _log.warning('Rejected complete-run OIDC token: ${error.message}');
      return unauthorizedBearerResponse('Invalid OIDC token.');
    } on JwksFetchException catch (error) {
      _log.warning(
        'Failed to fetch Google OIDC certs during complete-run auth: $error',
      );
      return jsonErrorResponse(
        HttpStatus.serviceUnavailable,
        'Unable to verify OIDC token; Google certs unavailable.',
      );
    }
  }

  Future<({String? uid, Response? error})> _parseUid(Request request) async {
    final Uint8List bodyBytes;
    try {
      bodyBytes = await readBoundedBody(request, kMaxCompleteRunBodyBytes);
    } on PayloadTooLargeException {
      return (
        uid: null,
        error: jsonErrorResponse(
          HttpStatus.requestEntityTooLarge,
          'Request body exceeds 4 KB limit.',
        ),
      );
    } on IOException catch (error) {
      _log.warning('Failed reading complete-run request body: $error');
      return (
        uid: null,
        error: jsonErrorResponse(
          HttpStatus.badRequest,
          'Failed to read request body.',
        ),
      );
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bodyBytes));
    } on FormatException {
      return (
        uid: null,
        error: jsonErrorResponse(
          HttpStatus.badRequest,
          'Invalid JSON request body.',
        ),
      );
    }

    if (decoded is! Map<String, Object?>) {
      return (
        uid: null,
        error: jsonErrorResponse(
          HttpStatus.badRequest,
          'Request body must be a JSON map.',
        ),
      );
    }

    final rawUid = decoded['uid'];
    if (rawUid is! String || !isValidTaskUid(rawUid)) {
      return (
        uid: null,
        error: jsonErrorResponse(
          HttpStatus.badRequest,
          'Field "uid" must be a valid non-empty task ID.',
        ),
      );
    }
    return (uid: rawUid, error: null);
  }

  Future<({TaskRecord? task, Response? error})> _loadTask(String uid) async {
    try {
      return (task: await _taskStore.get(uid), error: null);
    } catch (error, stackTrace) {
      _log.severe('Failed to load task "$uid" from store', error, stackTrace);
      return (
        task: null,
        error: jsonErrorResponse(
          HttpStatus.serviceUnavailable,
          'Transient storage failure.',
        ),
      );
    }
  }

  // Generate and atomically persist the terminal outcome BEFORE invoking
  // Cocoon so retries and concurrent deliveries reuse the exact same outcome.
  Future<({TaskRecord? terminalTask, Response? error})> _ensureTerminalOutcome(
    TaskRecord task,
  ) async {
    if (task.status.isTerminal) {
      return (terminalTask: task, error: null);
    }

    final outcome = _outcomeGenerator.generate(
      uid: task.uid,
      logUrlBuilder: _config.logUrl,
    );
    final completedAt = clock.now().toUtc();
    try {
      final winning = await _taskStore.saveTerminalOutcome(
        task.uid,
        status: outcome.status,
        message: outcome.message,
        details: outcome.details,
        completedAt: completedAt,
        updatedAt: completedAt,
      );
      return (terminalTask: winning, error: null);
    } catch (error, stackTrace) {
      _log.severe(
        'Failed to persist terminal outcome for "${task.uid}"',
        error,
        stackTrace,
      );
      return (
        terminalTask: null,
        error: jsonErrorResponse(
          HttpStatus.serviceUnavailable,
          'Failed to persist task outcome.',
        ),
      );
    }
  }

  Future<Response> _signAndDeliver(TaskRecord task) async {
    final String signedJwt;
    try {
      // Intentionally omits any top-level `version` claim per
      // RFC 610.0002 §§ 4.2.1, 8.1.2.
      signedJwt = await _jwtSigner.signJwt(
        issuer: _config.partnerIssuer,
        audience: _config.cocoonCallbackUrl,
        ttl: _config.jwtOutboundTtl,
        data: task.toCallbackDataJson(),
      );
    } catch (error, stackTrace) {
      _log.warning(
        'Failed to sign outbound callback JWT for "${task.uid}"',
        error,
        stackTrace,
      );
      return jsonErrorResponse(
        HttpStatus.serviceUnavailable,
        'Failed to sign callback JWT.',
      );
    }

    final callbackResult = await _callbackClient.sendCallback(signedJwt);
    switch (callbackResult.result) {
      case CallbackDeliveryResult.delivered:
        return _markSettled(
          task.uid,
          logFailureMessage:
              'Callback delivered for "${task.uid}" but failed to mark '
              'delivered in store',
          errorResponseMessage:
              'Callback delivered but failed to update local status.',
          successBody: <String, Object?>{
            'status': 'delivered',
            'outcome': task.status.wireValue,
          },
        );

      case CallbackDeliveryResult.permanentFailure:
        _log.warning(
          'Cocoon permanently rejected callback for "${task.uid}" '
          '(HTTP ${callbackResult.statusCode}): ${callbackResult.detail}',
        );
        return _markSettled(
          task.uid,
          logFailureMessage:
              'Failed to mark permanently rejected callback "${task.uid}" as '
              'settled in store',
          errorResponseMessage:
              'Callback settled but failed to update local status.',
          successBody: <String, Object?>{
            'status': 'permanent_failure',
            'http_status': callbackResult.statusCode,
          },
        );

      case CallbackDeliveryResult.retryableFailure:
        _log.warning(
          'Retryable callback failure for "${task.uid}" '
          '(HTTP ${callbackResult.statusCode}): ${callbackResult.detail}',
        );
        return jsonErrorResponse(
          HttpStatus.serviceUnavailable,
          'Callback delivery failed; retryable.',
        );
    }
  }

  Future<Response> _markSettled(
    String uid, {
    required String logFailureMessage,
    required String errorResponseMessage,
    required Map<String, Object?> successBody,
  }) async {
    try {
      await _taskStore.markCallbackDelivered(
        uid,
        updatedAt: clock.now().toUtc(),
      );
    } catch (error, stackTrace) {
      _log.severe(logFailureMessage, error, stackTrace);
      return jsonErrorResponse(
        HttpStatus.serviceUnavailable,
        errorResponseMessage,
      );
    }
    return _okJson(successBody);
  }
}

Response _okJson(Map<String, Object?> body) {
  return Response.ok(
    jsonEncode(body),
    headers: const <String, String>{
      HttpHeaders.contentTypeHeader: 'application/json',
      HttpHeaders.cacheControlHeader: 'no-store',
    },
  );
}

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:google_cloud_shelf/google_cloud_shelf.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'auth/cocoon_jwt_verifier.dart';
import 'auth/ed25519_jwt_signer.dart';
import 'auth/jwks_client.dart';
import 'auth/oidc_verifier.dart';
import 'config/dummy_ci_config.dart';
import 'handlers/complete_run_handler.dart';
import 'handlers/jwks_handler.dart';
import 'handlers/logs_handler.dart';
import 'handlers/status_handler.dart';
import 'handlers/webhook_handler.dart';
import 'service/cloud_kms_service.dart';
import 'service/cocoon_callback_client.dart';
import 'service/outcome_generator.dart';
import 'service/task_scheduler.dart';
import 'service/task_store.dart';

/// Minimal blank HTML document served at `GET /`.
@visibleForTesting
const String kBlankRootHtml =
    '<!DOCTYPE html><html><head><meta charset="utf-8">'
    '<title>Dummy CI</title></head><body></body></html>';

/// Creates the root Shelf [Handler] for the `dummy_ci` Cloud Run service.
///
/// Pass [loggingProjectId] only when running on GCP to enable structured Cloud
/// Logging JSON output with trace correlation; leave `null` for local text
/// logging.
Handler createDummyCiHandler({
  required DummyCiConfig config,
  required CloudKmsService cloudKms,
  required TaskStore taskStore,
  required TaskScheduler taskScheduler,
  required http.Client httpClient,
  OidcVerifier? oidcVerifier,
  OutcomeGenerator? outcomeGenerator,
  Ed25519JwtSigner? jwtSigner,
  CocoonCallbackClient? callbackClient,
  Random? random,
  String? loggingProjectId,
}) {
  final jwtVerifier = CocoonJwtVerifier(
    jwksClient: JwksClient(
      jwksUri: Uri.parse(config.cocoonJwksUrl),
      httpClient: httpClient,
      cacheTtl: config.jwksCacheTtl,
      refreshCooldown: config.jwksRefreshCooldown,
    ),
    expectedIssuer: config.cocoonIssuer,
    clockSkew: config.jwtClockSkew,
  );

  final effectiveOidcVerifier =
      oidcVerifier ??
      GoogleOidcVerifier(
        httpClient: httpClient,
        cacheTtl: config.jwksCacheTtl,
        refreshCooldown: config.jwksRefreshCooldown,
        clockSkew: config.jwtClockSkew,
      );

  final effectiveOutcomeGenerator =
      outcomeGenerator ?? OutcomeGenerator(random: random);

  final effectiveJwtSigner =
      jwtSigner ??
      Ed25519JwtSigner(
        cloudKms: cloudKms,
        cryptoKeyName: config.jwksKmsKeyName,
        cacheTtl: config.jwksCacheTtl,
      );

  final effectiveCallbackClient =
      callbackClient ??
      CocoonCallbackClient(
        callbackUri: Uri.parse(config.cocoonCallbackUrl),
        httpClient: httpClient,
      );

  final jwksHandler = JwksHandler(config: config, cloudKms: cloudKms);
  final webhookHandler = WebhookHandler(
    config: config,
    jwtVerifier: jwtVerifier,
    taskStore: taskStore,
    taskScheduler: taskScheduler,
  );
  final statusHandler = StatusHandler(
    config: config,
    jwtVerifier: jwtVerifier,
    taskStore: taskStore,
  );
  final logsHandler = LogsHandler(taskStore: taskStore);
  final completeRunHandler = CompleteRunHandler(
    config: config,
    oidcVerifier: effectiveOidcVerifier,
    taskStore: taskStore,
    outcomeGenerator: effectiveOutcomeGenerator,
    jwtSigner: effectiveJwtSigner,
    callbackClient: effectiveCallbackClient,
  );

  final router = Router()
    ..get('/', _handleRoot)
    ..get('/healthz', _handleHealthz)
    ..get('/api/v1/jwks', jwksHandler.call)
    ..post('/webhook', webhookHandler.call)
    ..get('/status', statusHandler.call)
    ..get('/logs/<uid>/<testName>', logsHandler.call)
    ..post('/complete-run', completeRunHandler.call);

  return const Pipeline()
      .addMiddleware(createLoggingMiddleware(projectId: loggingProjectId))
      .addHandler(router.call);
}

Response _handleRoot(Request request) {
  return Response.ok(
    kBlankRootHtml,
    headers: const <String, String>{
      HttpHeaders.contentTypeHeader: 'text/html; charset=utf-8',
    },
  );
}

Response _handleHealthz(Request request) {
  return Response.ok(
    jsonEncode(const <String, String>{'status': 'ok'}),
    headers: const <String, String>{
      HttpHeaders.contentTypeHeader: 'application/json',
    },
  );
}

/// Configures the root [Logger] to forward log records to [print] so
/// `google_cloud_shelf`'s [createLoggingMiddleware] attaches trace correlation.
void configureLogging({Level level = Level.INFO}) {
  Logger.root.level = level;
  Logger.root.onRecord.listen((LogRecord record) {
    final buffer = StringBuffer(
      '[${record.level.name}] ${record.loggerName}: ${record.message}',
    );
    if (record.error != null) {
      buffer.write(' (${record.error})');
    }
    if (record.stackTrace != null) {
      buffer
        ..writeln()
        ..write(record.stackTrace);
    }
    print(buffer);
  });
}

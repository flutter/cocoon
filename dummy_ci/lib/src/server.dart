// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:google_cloud_shelf/google_cloud_shelf.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'config/dummy_ci_config.dart';
import 'handlers/jwks_handler.dart';
import 'service/cloud_kms_service.dart';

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
  String? loggingProjectId,
}) {
  final jwksHandler = JwksHandler(config: config, cloudKms: cloudKms);

  final router = Router()
    ..get('/', _handleRoot)
    ..get('/healthz', _handleHealthz)
    ..get('/api/v1/jwks', jwksHandler.call);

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

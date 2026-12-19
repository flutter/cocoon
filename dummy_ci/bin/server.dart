// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/google_auth_provider.dart';
import 'package:dummy_ci/dummy_ci.dart';
import 'package:google_cloud/google_cloud.dart';
import 'package:google_cloud_shelf/google_cloud_shelf.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

final Logger _log = Logger('dummy_ci.server');

Future<void> main() async {
  configureLogging();

  http.Client? httpClient;
  CloudKmsService? cloudKms;
  FirestoreTaskStore? taskStore;
  CloudTasksScheduler? taskScheduler;

  try {
    final loggingProjectId = await _resolveProjectId();
    final config = DummyCiConfig.fromEnvironment(
      Platform.environment,
      fallbackProjectId: loggingProjectId,
    );
    httpClient = http.Client();
    cloudKms = await CloudKmsService.from(const GoogleAuthProvider());
    taskStore = FirestoreTaskStore.fromConfig(config);
    taskScheduler = await CloudTasksScheduler.fromApplicationDefaultCredentials(
      config,
    );

    final handler = createDummyCiHandler(
      config: config,
      cloudKms: cloudKms,
      taskStore: taskStore,
      taskScheduler: taskScheduler,
      httpClient: httpClient,
      loggingProjectId: loggingProjectId,
    );
    await serveHandler(handler);
  } finally {
    _closeSafely('CloudTasksScheduler', () => taskScheduler?.close());
    await _closeAsyncSafely('FirestoreTaskStore', () async {
      await taskStore?.close();
    });
    _closeSafely('CloudKmsService', () => cloudKms?.close());
    _closeSafely('http.Client', () => httpClient?.close());
  }
}

void _closeSafely(String resource, void Function() close) {
  try {
    close();
  } catch (error, stackTrace) {
    _log.warning(
      'Failed to close $resource during shutdown',
      error,
      stackTrace,
    );
  }
}

Future<void> _closeAsyncSafely(
  String resource,
  Future<void> Function() close,
) async {
  try {
    await close();
  } catch (error, stackTrace) {
    _log.warning(
      'Failed to close $resource during shutdown',
      error,
      stackTrace,
    );
  }
}

Future<String?> _resolveProjectId() async {
  for (final key in const <String>['GCP_PROJECT_ID', 'GOOGLE_CLOUD_PROJECT']) {
    final value = Platform.environment[key]?.trim();
    if (value != null && value.isNotEmpty) {
      return value;
    }
  }
  try {
    return await computeProjectId();
  } catch (_) {
    // Allow running locally without GCP credentials or metadata server.
    return null;
  }
}

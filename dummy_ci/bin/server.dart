// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:google_cloud/google_cloud.dart';
import 'package:google_cloud_shelf/google_cloud_shelf.dart';
import 'package:http/http.dart' as http;

Future<void> main() async {
  configureLogging();

  final loggingProjectId = await _resolveProjectId();
  final config = DummyCiConfig.fromEnvironment(
    Platform.environment,
    fallbackProjectId: loggingProjectId,
  );
  final httpClient = http.Client();
  final cloudKms = await CloudKmsService.fromApplicationDefaultCredentials();
  final taskStore = FirestoreTaskStore.fromConfig(config);
  final taskScheduler =
      await CloudTasksScheduler.fromApplicationDefaultCredentials(config);

  try {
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
    taskScheduler.close();
    await taskStore.close();
    cloudKms.close();
    httpClient.close();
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

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:google_cloud/google_cloud.dart';
import 'package:google_cloud_shelf/google_cloud_shelf.dart';

Future<void> main() async {
  configureLogging();

  final projectId = await _resolveProjectId();
  final handler = createDummyCiHandler(projectId: projectId);

  await serveHandler(handler);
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

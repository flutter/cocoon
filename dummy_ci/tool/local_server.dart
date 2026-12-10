// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:google_cloud_shelf/google_cloud_shelf.dart';
import 'package:http/http.dart' as http;

Future<void> main() async {
  configureLogging();

  final port = listenPortFromEnvironment();
  final baseUrl = 'http://localhost:$port';
  final config = DummyCiConfig(
    serviceBaseUrl: baseUrl,
    cocoonJwksUrl: _envOrDefault(
      'COCOON_JWKS_URL',
      'http://localhost:8081/api/v1/jwks',
    ),
    cocoonCallbackUrl: _envOrDefault(
      'COCOON_CALLBACK_URL',
      'http://localhost:8081/api/v1/partner/callback',
    ),
    allowInsecureLocalUrls: true,
  );

  final keyVersionName = '${config.jwksKmsKeyName}/cryptoKeyVersions/1';
  final cloudKms = FakeCloudKmsService()
    ..putKeyVersion(keyVersionName, pem: kTestEd25519PublicKeyPem);
  final taskStore = FakeTaskStore();
  final taskScheduler = FakeTaskScheduler(
    onSchedule: (ScheduledTask task) async {
      print(
        'Scheduled delayed complete-run for uid="${task.uid}" '
        'at ${task.scheduleTime.toIso8601String()}',
      );
    },
  );
  final jwk = Ed25519PublicJwk.fromPublicKeyPem(kTestEd25519PublicKeyPem);

  print('Starting dummy_ci local dev server on $baseUrl');
  print('  GET  $baseUrl/');
  print('  GET  $baseUrl/healthz');
  print('  GET  $baseUrl/api/v1/jwks (kid=${jwk.kid})');
  print('  POST $baseUrl/webhook');
  print('  GET  $baseUrl/status?uid=<uid>');
  print('  GET  $baseUrl/logs/<uid>/<testName>');

  final httpClient = http.Client();
  try {
    final handler = createDummyCiHandler(
      config: config,
      cloudKms: cloudKms,
      taskStore: taskStore,
      taskScheduler: taskScheduler,
      httpClient: httpClient,
    );
    await serveHandler(handler);
  } finally {
    httpClient.close();
  }
}

String _envOrDefault(String key, String fallback) {
  return switch (Platform.environment[key]?.trim()) {
    null || '' => fallback,
    final value => value,
  };
}

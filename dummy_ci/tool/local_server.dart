// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

import 'package:cocoon_server_test/fake_cloud_kms_service.dart';
import 'package:cocoon_server_test/test_jwks_keys.dart';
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

  final localKeyPair = TestEcP384KeyPair.testKey1();

  final keyVersionName = '${config.jwksKmsKeyName}/cryptoKeyVersions/1';
  final cloudKms =
      FakeCloudKmsService(
        signHandler: (String version, Uint8List data) async {
          return localKeyPair.signBytes(data);
        },
      )..putKeyVersion(
        keyVersionName,
        pem: localKeyPair.publicJwk.toPublicKeyPem(),
      );
  final taskStore = FakeTaskStore();
  final taskScheduler = FakeTaskScheduler(
    onSchedule: (ScheduledTask task) async {
      print(
        'Scheduled delayed complete-run for uid="${task.uid}" '
        'at ${task.scheduleTime.toIso8601String()}',
      );
    },
  );
  final oidcVerifier = FakeOidcVerifier(acceptAll: true);

  print('Starting dummy_ci local dev server on $baseUrl');
  print('  GET  $baseUrl/');
  print('  GET  $baseUrl/healthz');
  print('  GET  $baseUrl/api/v1/jwks (kid=${localKeyPair.kid})');
  print('  POST $baseUrl/webhook');
  print('  GET  $baseUrl/status?uid=<uid>');
  print('  GET  $baseUrl/logs/<uid>/<testName>');
  print('  POST $baseUrl/complete-run (accepts any Bearer token locally)');

  final httpClient = http.Client();
  try {
    final handler = createDummyCiHandler(
      config: config,
      cloudKms: cloudKms,
      taskStore: taskStore,
      taskScheduler: taskScheduler,
      httpClient: httpClient,
      oidcVerifier: oidcVerifier,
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

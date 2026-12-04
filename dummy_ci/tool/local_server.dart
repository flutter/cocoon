// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:google_cloud_shelf/google_cloud_shelf.dart';
import 'package:http/http.dart' as http;
import 'package:jose_plus/jose.dart';

// Official RFC 8037 Appendix A.1 Ed25519 test keypair for local development.
const String _kLocalTestPublicKeyPem =
    '-----BEGIN PUBLIC KEY-----\n'
    'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
    '-----END PUBLIC KEY-----\n';
const String _kLocalTestX = '11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo';
const String _kLocalTestD = 'nWGxne_9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A';

Future<void> main() async {
  configureLogging();

  final port = listenPortFromEnvironment();
  final baseUrl = 'http://localhost:$port';
  final config = DummyCiConfig(
    serviceBaseUrl: baseUrl,
    cocoonJwksUrl:
        Platform.environment['COCOON_JWKS_URL'] ??
        'http://localhost:8081/api/v1/jwks',
    cocoonCallbackUrl:
        Platform.environment['COCOON_CALLBACK_URL'] ??
        'http://localhost:8081/api/v1/partner/callback',
    allowInsecureLocalUrls: true,
  );

  final jwk = Ed25519PublicJwk.fromPublicKeyPem(_kLocalTestPublicKeyPem);
  final localSigningKey = JsonWebKey.fromJson(<String, dynamic>{
    'kty': 'OKP',
    'crv': 'Ed25519',
    'd': _kLocalTestD,
    'x': _kLocalTestX,
    'alg': 'EdDSA',
    'use': 'sig',
    'kid': jwk.kid,
  })!;

  final keyVersionName = '${config.jwksKmsKeyName}/cryptoKeyVersions/1';
  final cloudKms = FakeCloudKmsService(
    signHandler: (String version, Uint8List data) async {
      return Uint8List.fromList(localSigningKey.sign(data, algorithm: 'EdDSA'));
    },
  )..putKeyVersion(keyVersionName, pem: _kLocalTestPublicKeyPem);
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
  print('  GET  $baseUrl/api/v1/jwks (kid=${jwk.kid})');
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

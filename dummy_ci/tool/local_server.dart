// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:google_cloud_shelf/google_cloud_shelf.dart';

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
  final jwk = Ed25519PublicJwk.fromPublicKeyPem(kTestEd25519PublicKeyPem);

  print('Starting dummy_ci local dev server on $baseUrl');
  print('  GET $baseUrl/');
  print('  GET $baseUrl/healthz');
  print('  GET $baseUrl/api/v1/jwks (kid=${jwk.kid})');

  final handler = createDummyCiHandler(config: config, cloudKms: cloudKms);
  await serveHandler(handler);
}

String _envOrDefault(String key, String fallback) {
  return switch (Platform.environment[key]?.trim()) {
    null || '' => fallback,
    final value => value,
  };
}

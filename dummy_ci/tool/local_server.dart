// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:google_cloud_shelf/google_cloud_shelf.dart';

// Official RFC 8037 Appendix A.1 Ed25519 test public key for local development.
const String _kLocalTestPublicKeyPem =
    '-----BEGIN PUBLIC KEY-----\n'
    'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
    '-----END PUBLIC KEY-----\n';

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

  final keyVersionName = '${config.jwksKmsKeyName}/cryptoKeyVersions/1';
  final cloudKms = FakeCloudKmsService()
    ..putKeyVersion(keyVersionName, pem: _kLocalTestPublicKeyPem);
  final jwk = Ed25519PublicJwk.fromPublicKeyPem(_kLocalTestPublicKeyPem);

  print('Starting dummy_ci local dev server on $baseUrl');
  print('  GET $baseUrl/');
  print('  GET $baseUrl/healthz');
  print('  GET $baseUrl/api/v1/jwks (kid=${jwk.kid})');

  final handler = createDummyCiHandler(config: config, cloudKms: cloudKms);
  await serveHandler(handler);
}

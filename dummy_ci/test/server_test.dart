// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  const rfcPublicPem =
      '-----BEGIN PUBLIC KEY-----\n'
      'MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n'
      '-----END PUBLIC KEY-----\n';

  group('createDummyCiHandler', () {
    late DummyCiConfig config;
    late FakeCloudKmsService cloudKms;
    late Handler handler;

    setUp(() {
      config = DummyCiConfig(
        serviceBaseUrl: 'https://dummy-ci.example.run.app',
        cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
        cocoonCallbackUrl: 'https://cocoon.example.com/api/v1/partner/callback',
      );
      cloudKms = FakeCloudKmsService()
        ..putKeyVersion(
          '${config.jwksKmsKeyName}/cryptoKeyVersions/1',
          pem: rfcPublicPem,
        );
      handler = createDummyCiHandler(config: config, cloudKms: cloudKms);
    });

    test('GET / returns 200 OK with minimal blank HTML document', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/')),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'text/html; charset=utf-8',
      );
      expect(await response.readAsString(), kBlankRootHtml);
    });

    test('GET /healthz returns 200 OK with status ok JSON', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/healthz')),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'application/json',
      );
      expect(jsonDecode(await response.readAsString()), <String, Object?>{
        'status': 'ok',
      });
    });

    test('GET /api/v1/jwks serves active Ed25519 JWKS', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/api/v1/jwks')),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'application/json',
      );
      expect(
        response.headers[HttpHeaders.cacheControlHeader],
        'public, max-age=300',
      );
      final expectedJwk = Ed25519PublicJwk.fromPublicKeyPem(rfcPublicPem);
      expect(jsonDecode(await response.readAsString()), <String, Object?>{
        'keys': <Map<String, Object>>[expectedJwk.toJson()],
      });
    });

    test('unknown route returns 404 Not Found', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/does-not-exist')),
      );

      expect(response.statusCode, HttpStatus.notFound);
    });

    test('works with Cloud Logging middleware when projectId is set', () async {
      final cloudHandler = createDummyCiHandler(
        config: config,
        cloudKms: cloudKms,
        projectId: 'flutter-dashboard-dev',
      );
      final response = await cloudHandler(
        Request('GET', Uri.parse('http://localhost/healthz')),
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(jsonDecode(await response.readAsString()), <String, Object?>{
        'status': 'ok',
      });
    });
  });
}

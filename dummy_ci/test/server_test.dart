// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  group('createDummyCiHandler', () {
    late Handler handler;

    setUp(() {
      handler = createDummyCiHandler();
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

    test('unknown route returns 404 Not Found', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/does-not-exist')),
      );

      expect(response.statusCode, HttpStatus.notFound);
    });

    test('works with Cloud Logging middleware when projectId is set', () async {
      final cloudHandler = createDummyCiHandler(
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

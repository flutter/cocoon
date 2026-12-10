// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';

/// Builds a JSON error [Response] with `Content-Type: application/json` and
/// `Cache-Control: no-store`.
Response jsonErrorResponse(int statusCode, String message) {
  return Response(
    statusCode,
    body: jsonEncode(<String, Object?>{'message': message}),
    headers: const <String, String>{
      HttpHeaders.contentTypeHeader: 'application/json',
      HttpHeaders.cacheControlHeader: 'no-store',
    },
  );
}

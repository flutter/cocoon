// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';

/// Builds a JSON error [Response] with `Content-Type: application/json`,
/// `Cache-Control: no-store`, and any optional extra [headers].
Response jsonErrorResponse(
  int statusCode,
  String message, {
  Map<String, String>? headers,
}) {
  return Response(
    statusCode,
    body: jsonEncode(<String, Object?>{'message': message}),
    headers: headers == null
        ? const <String, String>{
            HttpHeaders.contentTypeHeader: 'application/json',
            HttpHeaders.cacheControlHeader: 'no-store',
          }
        : <String, String>{
            HttpHeaders.contentTypeHeader: 'application/json',
            HttpHeaders.cacheControlHeader: 'no-store',
            ...headers,
          },
  );
}

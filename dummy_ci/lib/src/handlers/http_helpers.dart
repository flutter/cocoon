// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';

import 'json_error_response.dart';

final RegExp _whitespacePattern = RegExp(r'\s+');

/// Exception thrown by [readBoundedBody] when a request body exceeds its
/// maximum allowed byte limit.
final class PayloadTooLargeException implements Exception {
  /// Creates a [PayloadTooLargeException].
  const PayloadTooLargeException();
}

/// Extracts the token from an HTTP `Authorization: Bearer <token>` header, or
/// returns `null` if the header is missing or malformed.
String? extractBearerToken(String? authorizationHeader) {
  if (authorizationHeader == null) {
    return null;
  }
  final parts = authorizationHeader.trim().split(_whitespacePattern);
  if (parts.length != 2 || parts[0].toLowerCase() != 'bearer') {
    return null;
  }
  final token = parts[1];
  return token.isEmpty ? null : token;
}

/// Builds a `401 Unauthorized` JSON error [Response] with
/// `WWW-Authenticate: Bearer` and `Cache-Control: no-store`.
Response unauthorizedBearerResponse(String message) => jsonErrorResponse(
  HttpStatus.unauthorized,
  message,
  headers: const <String, String>{HttpHeaders.wwwAuthenticateHeader: 'Bearer'},
);

/// Reads at most [maxBytes] from [request], throwing
/// [PayloadTooLargeException] if `Content-Length` or streamed chunks exceed
/// [maxBytes].
Future<Uint8List> readBoundedBody(Request request, int maxBytes) async {
  final contentLength = request.contentLength;
  if (contentLength != null && contentLength > maxBytes) {
    throw const PayloadTooLargeException();
  }
  final builder = BytesBuilder(copy: false);
  await for (final chunk in request.read()) {
    if (builder.length + chunk.length > maxBytes) {
      throw const PayloadTooLargeException();
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}

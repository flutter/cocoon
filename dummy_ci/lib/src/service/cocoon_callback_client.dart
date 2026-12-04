// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

/// Default HTTP timeout for outbound signed callbacks to Cocoon (30 seconds).
const Duration kDefaultCallbackTimeout = Duration(seconds: 30);

/// Classification of an outbound callback attempt to Cocoon (RFC 610.0002
/// § 3.2.5).
enum CallbackDeliveryResult {
  /// Cocoon acknowledged the callback (`2xx`).
  delivered,

  /// Cocoon permanently rejected the callback (`409 Conflict` or non-retryable
  /// `4xx`); Cloud Tasks should not retry.
  permanentFailure,

  /// Transient failure (`5xx`, `408`, `429`, timeout, or network error);
  /// Cloud Tasks should retry with backoff.
  retryableFailure,
}

/// Structured outcome of a single outbound callback POST to Cocoon.
@immutable
final class CallbackResponse {
  /// Creates a [CallbackResponse].
  const CallbackResponse({required this.result, this.statusCode, this.detail});

  /// Delivery classification guiding Cloud Tasks retry behavior.
  final CallbackDeliveryResult result;

  /// HTTP response status code, if a response was received.
  final int? statusCode;

  /// Optional short diagnostic detail (response snippet or exception string).
  final String? detail;
}

/// HTTP client delivering signed Ed25519 callback JWTs to Cocoon's
/// `POST /api/v1/partner/callback` endpoint.
final class CocoonCallbackClient {
  /// Creates a [CocoonCallbackClient] targeting [callbackUri].
  CocoonCallbackClient({
    required this.callbackUri,
    http.Client? httpClient,
    this.timeout = kDefaultCallbackTimeout,
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsClient = httpClient == null;

  /// Cocoon callback endpoint URI.
  final Uri callbackUri;

  /// Timeout applied to each POST attempt (default 30 seconds).
  final Duration timeout;

  final http.Client _httpClient;
  final bool _ownsClient;

  /// Sends [signedJwt] to [callbackUri] with `Content-Type: application/jwt`.
  Future<CallbackResponse> sendCallback(String signedJwt) async {
    final http.Response response;
    try {
      response = await _httpClient
          .post(
            callbackUri,
            headers: const <String, String>{
              HttpHeaders.contentTypeHeader: 'application/jwt',
            },
            body: signedJwt,
            encoding: utf8,
          )
          .timeout(timeout);
    } on TimeoutException catch (error) {
      return CallbackResponse(
        result: CallbackDeliveryResult.retryableFailure,
        detail: 'Callback POST timed out: $error',
      );
    } catch (error) {
      return CallbackResponse(
        result: CallbackDeliveryResult.retryableFailure,
        detail: 'Callback network error: $error',
      );
    }

    final status = response.statusCode;
    final bodySnippet = _truncate(response.body, 256);

    if (status >= 200 && status < 300) {
      return CallbackResponse(
        result: CallbackDeliveryResult.delivered,
        statusCode: status,
        detail: bodySnippet,
      );
    }

    if (status == HttpStatus.requestTimeout ||
        status == HttpStatus.tooManyRequests ||
        status >= 500) {
      return CallbackResponse(
        result: CallbackDeliveryResult.retryableFailure,
        statusCode: status,
        detail: bodySnippet,
      );
    }

    return CallbackResponse(
      result: CallbackDeliveryResult.permanentFailure,
      statusCode: status,
      detail: bodySnippet,
    );
  }

  /// Releases any owned HTTP resources.
  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

String _truncate(String text, int maxLength) {
  final trimmed = text.trim();
  if (trimmed.length <= maxLength) {
    return trimmed;
  }
  return '${trimmed.substring(0, maxLength)}...';
}

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

/// Default HTTP timeout for outbound signed callbacks to Cocoon (30 seconds).
const Duration kDefaultCallbackTimeout = Duration(seconds: 30);

/// Maximum character length of the diagnostic body snippet stored in
/// [CallbackResponse.detail].
const int _kMaxDiagnosticSnippetChars = 256;

/// Maximum raw response bytes buffered while streaming a diagnostic snippet.
///
/// Four bytes per UTF-8 code point plus one sentinel byte guarantees accurate
/// truncation detection without buffering unbounded proxy responses.
const int _kMaxDiagnosticBodyBytes = _kMaxDiagnosticSnippetChars * 4 + 1;

/// Classification of an outbound callback attempt to Cocoon (RFC 610.0002
/// §§ 3.2.5, 9.4.2.2).
enum CallbackDeliveryResult {
  /// Cocoon acknowledged the callback (`2xx`) or returned `409 Conflict`
  /// (already processed; idempotent success).
  delivered,

  /// Cocoon permanently rejected the callback (non-retryable `4xx` other than
  /// `408`, `409`, or `429`); Cloud Tasks should not retry.
  permanentFailure,

  /// Transient failure (`3xx` redirect, `5xx`, `408`, `429`, timeout, or
  /// network error); Cloud Tasks should retry with backoff.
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
       _ownsClient = httpClient == null {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'Must be positive.');
    }
  }

  /// Cocoon callback endpoint URI.
  final Uri callbackUri;

  /// Timeout applied to each POST attempt (default 30 seconds).
  final Duration timeout;

  final http.Client _httpClient;
  final bool _ownsClient;

  /// Sends [signedJwt] to [callbackUri] with `Content-Type: application/jwt`.
  ///
  /// Redirects are never followed automatically (`followRedirects = false`)
  /// and `3xx` responses are classified as
  /// [CallbackDeliveryResult.retryableFailure].
  /// Response bodies are streamed up to a small diagnostic cap and decoded
  /// tolerantly so malformed or huge diagnostic responses never disrupt
  /// classification of an already-received HTTP status code.
  Future<CallbackResponse> sendCallback(String signedJwt) async {
    final request = http.Request('POST', callbackUri)
      ..followRedirects = false
      ..headers[HttpHeaders.contentTypeHeader] = 'application/jwt'
      ..bodyBytes = utf8.encode(signedJwt);
    final stopwatch = clock.stopwatch()..start();

    final sendFuture = _httpClient.send(request);
    final http.StreamedResponse response;
    try {
      response = await sendFuture.timeout(timeout);
    } on TimeoutException catch (error) {
      unawaited(
        sendFuture.then(
          (http.StreamedResponse lateResponse) =>
              _cancelStreamBestEffort(lateResponse.stream),
          onError: (Object _) {},
        ),
      );
      return CallbackResponse(
        result: CallbackDeliveryResult.retryableFailure,
        detail: 'Callback POST timed out: $error',
      );
    } on Exception catch (error) {
      return CallbackResponse(
        result: CallbackDeliveryResult.retryableFailure,
        detail: 'Callback network error: $error',
      );
    }

    final status = response.statusCode;
    final remaining = timeout - stopwatch.elapsed;
    final bodySnippet = await _readBoundedSnippet(response.stream, remaining);

    if ((status >= 200 && status < 300) || status == HttpStatus.conflict) {
      return CallbackResponse(
        result: CallbackDeliveryResult.delivered,
        statusCode: status,
        detail: bodySnippet,
      );
    }

    if ((status >= 300 && status < 400) ||
        status == HttpStatus.requestTimeout ||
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

Future<String> _readBoundedSnippet(
  http.ByteStream stream,
  Duration remainingTimeout,
) async {
  if (remainingTimeout <= Duration.zero) {
    _cancelStreamBestEffort(stream);
    return '';
  }

  final builder = BytesBuilder(copy: false);
  final completer = Completer<({Uint8List bytes, bool truncated})>();
  var finished = false;
  StreamSubscription<List<int>>? subscription;
  Timer? timer;

  void finish({required bool truncated}) {
    if (finished) {
      return;
    }
    finished = true;
    timer?.cancel();
    final sub = subscription;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
    if (!completer.isCompleted) {
      completer.complete((bytes: builder.takeBytes(), truncated: truncated));
    }
  }

  timer = Timer(remainingTimeout, () => finish(truncated: false));

  subscription = stream.listen(
    (List<int> chunk) {
      if (finished) {
        return;
      }
      final remainingBytes = _kMaxDiagnosticBodyBytes - builder.length;
      if (chunk.length >= remainingBytes) {
        builder.add(
          chunk.length == remainingBytes
              ? chunk
              : chunk.sublist(0, remainingBytes),
        );
        finish(truncated: true);
        return;
      }
      builder.add(chunk);
    },
    onError: (Object _) => finish(truncated: false),
    onDone: () => finish(truncated: false),
    cancelOnError: true,
  );

  final (:bytes, :truncated) = await completer.future;
  final decoded = utf8.decode(bytes, allowMalformed: true);
  return _truncate(
    decoded,
    _kMaxDiagnosticSnippetChars,
    forceEllipsis: truncated,
  );
}

void _cancelStreamBestEffort(http.ByteStream stream) {
  final sub = stream.listen((_) {}, onError: (Object _) {});
  unawaited(sub.cancel().catchError((Object _) {}));
}

String _truncate(String text, int maxLength, {bool forceEllipsis = false}) {
  final trimmed = text.trim();
  if (trimmed.length > maxLength) {
    return '${trimmed.substring(0, maxLength)}...';
  }
  return forceEllipsis && trimmed.isNotEmpty ? '$trimmed...' : trimmed;
}

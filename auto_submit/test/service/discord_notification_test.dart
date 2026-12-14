// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:auto_submit/service/discord_notification.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  final targetUri = Uri.parse('https://discord.test/api/webhooks/1/token');

  /// Sends [message] through [notification] and returns the HTTP request made.
  ///
  /// [DiscordNotification] creates its client with `http.Client()`, which
  /// returns the client of the enclosing [http.runWithClient] zone.
  Future<http.Request> send(
    DiscordNotification notification,
    String message,
  ) async {
    final requests = <http.Request>[];
    await http.runWithClient(
      () => notification.notifyDiscordChannelWebhook(message),
      () => MockClient((request) async {
        requests.add(request);
        return http.Response('', 204);
      }),
    );
    return requests.single;
  }

  test('posts the message as JSON by default', () async {
    final request = await send(
      DiscordNotification(targetUri: targetUri),
      '{"content": "hello"}',
    );

    expect(request.method, 'POST');
    expect(request.url, targetUri);
    expect(request.body, '{"content": "hello"}');
    expect(request.headers['content-type'], startsWith('application/json'));
  });

  test('sends the headers given to the constructor', () async {
    final request = await send(
      DiscordNotification(
        targetUri: targetUri,
        headers: {'content-type': 'text/plain', 'x-test': 'yes'},
      ),
      'hello',
    );

    expect(request.body, 'hello');
    expect(request.headers['content-type'], startsWith('text/plain'));
    expect(request.headers['x-test'], 'yes');
  });
}

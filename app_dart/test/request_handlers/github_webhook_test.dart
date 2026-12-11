// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/protos.dart';
import 'package:cocoon_service/src/model/firestore/github_webhook_message.dart'
    as ghwm;
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../src/request_handling/request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late GithubWebhook webhook;
  late FakeConfig config;
  late FakeHttpRequest request;
  late FakePubSub pubsub;
  late RequestHandlerTester tester;
  const keyString = 'not_a_real_key';

  String getHmac(Uint8List list, Uint8List key) {
    final hmac = Hmac(sha1, key);
    return hmac.convert(list).toString();
  }

  setUp(() {
    request = FakeHttpRequest();
    tester = RequestHandlerTester(request: request);

    config = FakeConfig(webhookKeyValue: keyString);
    pubsub = FakePubSub();

    webhook = GithubWebhook(
      config: config,
      pubsub: pubsub,
      secret: config.webhookKey,
      topic: 'github-webhooks',
    );
  });

  test('Rejects non-POST methods with methodNotAllowed', () async {
    expect(tester.get(webhook), throwsA(isA<MethodNotAllowed>()));
    expect(pubsub.messages, isEmpty);
  });

  test('Rejects missing headers', () async {
    expect(tester.post(webhook), throwsA(isA<BadRequestException>()));
    expect(pubsub.messages, isEmpty);
  });

  test('Rejects invalid hmac', () async {
    request.headers.set('X-GitHub-Event', 'pull_request');
    request.headers.set('X-Hub-Signature', 'bar');
    request.body = 'Hello, World!';
    await expectLater(tester.post(webhook), throwsA(isA<Forbidden>()));
    expect(pubsub.messages, isEmpty);
  });

  test('Publishes message', () async {
    request.headers.set('X-GitHub-Event', 'pull_request');
    request.body = '{}';
    final body = utf8.encode(request.body!);
    final key = utf8.encode(keyString);
    final hmac = getHmac(body, key);
    request.headers.set('X-Hub-Signature', 'sha1=$hmac');
    await tester.post(webhook);

    expect(pubsub.messages, hasLength(1));
    final messageJson = pubsub.messages.single as Map<String, dynamic>;
    final message = GithubWebhookMessage.fromJson(jsonEncode(messageJson));
    expect(message.event, 'pull_request');
    expect(message.payload, '{}');
  });

  test('writes merge_group events to firebase for CI-enabled repo', () async {
    final firestore = FakeFirestoreService();

    webhook = GithubWebhook(
      config: config,
      pubsub: pubsub,
      secret: config.webhookKey,
      topic: 'github-webhooks',
      firestore: firestore,
      now: () => DateTime.utc(2024, 1, 1, 12, 0, 0),
    );

    request.headers.set('X-GitHub-Event', 'merge_group');
    const payload =
        '{"repository":{"full_name":"flutter/flutter"},"test":"data"}';
    request.body = payload;
    final body = utf8.encode(request.body!);
    final key = utf8.encode(keyString);
    final hmac = getHmac(body, key);
    request.headers.set('X-Hub-Signature', 'sha1=$hmac');
    await tester.post(webhook);

    expect(firestore.documents, hasLength(1));
    expect(
      firestore,
      existsInStorage(ghwm.GithubWebhookMessage.metadata, [
        isGithubWebhookMessage
            .hasJsonString(payload)
            .hasEvent('merge_group')
            .hasTimestamp(DateTime.utc(2024, 1, 1, 12, 0, 0))
            .hasExpireAt(DateTime.utc(2024, 1, 8, 12, 0, 0)),
      ]),
    );
  });

  test('skips firestore write for merge_group from non-CI repo', () async {
    final firestore = FakeFirestoreService();

    webhook = GithubWebhook(
      config: config,
      pubsub: pubsub,
      secret: config.webhookKey,
      topic: 'github-webhooks',
      firestore: firestore,
      now: () => DateTime.utc(2024, 1, 1, 12, 0, 0),
    );

    request.headers.set('X-GitHub-Event', 'merge_group');
    const payload = '{"repository":{"full_name":"flutter/rfc"}}';
    request.body = payload;
    final body = utf8.encode(request.body!);
    final key = utf8.encode(keyString);
    final hmac = getHmac(body, key);
    request.headers.set('X-Hub-Signature', 'sha1=$hmac');
    await tester.post(webhook);

    expect(firestore.documents, isEmpty);
    expect(pubsub.messages, hasLength(1));
  });

  test(
    'skips firestore write for malformed merge_group JSON and still publishes',
    () async {
      final firestore = FakeFirestoreService();

      webhook = GithubWebhook(
        config: config,
        pubsub: pubsub,
        secret: config.webhookKey,
        topic: 'github-webhooks',
        firestore: firestore,
        now: () => DateTime.utc(2024, 1, 1, 12, 0, 0),
      );

      request.headers.set('X-GitHub-Event', 'merge_group');
      const payload = '{not valid json';
      request.body = payload;
      final body = utf8.encode(request.body!);
      final key = utf8.encode(keyString);
      final hmac = getHmac(body, key);
      request.headers.set('X-Hub-Signature', 'sha1=$hmac');
      await tester.post(webhook);

      expect(firestore.documents, isEmpty);
      expect(pubsub.messages, hasLength(1));
    },
  );

  test('does not write non-merge_group events to firebase', () async {
    final firestore = FakeFirestoreService();

    webhook = GithubWebhook(
      config: config,
      pubsub: pubsub,
      secret: config.webhookKey,
      topic: 'github-webhooks',
      firestore: firestore,
      now: () => DateTime.utc(2024, 1, 1, 12, 0, 0),
    );

    request.headers.set('X-GitHub-Event', 'pull_request');
    request.body = '{"test": "data"}';
    final body = utf8.encode(request.body!);
    final key = utf8.encode(keyString);
    final hmac = getHmac(body, key);
    request.headers.set('X-Hub-Signature', 'sha1=$hmac');
    await tester.post(webhook);

    expect(firestore.documents, isEmpty);
  });
}

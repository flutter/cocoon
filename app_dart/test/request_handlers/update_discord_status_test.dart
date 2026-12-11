// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/build_status_snapshot.dart';
import 'package:cocoon_service/src/request_handlers/update_discord_status.dart';
import 'package:cocoon_service/src/service/build_status_service.dart'
    hide BuildStatus;
import 'package:cocoon_service/src/service/discord_service.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../src/request_handling/request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late RequestHandlerTester tester;
  late UpdateDiscordStatus handler;
  late FakeFirestoreService firestore;
  late MockDiscordService discord;

  Future<T> decodeHandlerBody<T>() async {
    tester.request.uri = tester.request.uri.replace(query: 'repo=flutter');
    final body = await tester.get(handler);
    return await utf8.decoder
            .bind(body.body as Stream<List<int>>)
            .transform(json.decoder)
            .single
        as T;
  }

  final alwaysTime = DateTime(2025, 4, 9, 12, 00);

  setUp(() {
    discord = MockDiscordService();
    when(
      discord.postTreeStatusMessage(any),
    ).thenAnswer((_) async => DiscordStatus.ok);

    firestore = FakeFirestoreService();

    final config = FakeConfig();
    tester = RequestHandlerTester();
    handler = UpdateDiscordStatus(
      config: config,
      discord: discord,
      buildStatusService: BuildStatusService(
        firestore: firestore,
        config: config,
      ),
      firestore: firestore,
      now: () => alwaysTime,
    );
  });

  test('creates an initial doc when the first status is a failure', () async {
    firestore.putDocument(generateFirestoreCommit(1));
    firestore.putDocument(
      generateFirestoreTask(1, status: TaskStatus.failed, commitSha: '1'),
    );

    await decodeHandlerBody<Map<String, Object?>>();

    expect(
      firestore,
      existsInStorage(BuildStatusSnapshot.metadata, [
        isBuildStatusSnapshot.hasStatus(BuildStatus.failure),
      ]),
    );

    // Verify we actually posted it
    final [message] = verify(
      discord.postTreeStatusMessage(captureAny),
    ).captured;
    expect(message, contains('flutter/flutter is now :red_circle:!'));
  });

  test('does not post on unchanged value', () async {
    firestore.putDocument(generateFirestoreCommit(1));
    firestore.putDocument(
      generateFirestoreTask(1, status: TaskStatus.succeeded, commitSha: '1'),
    );

    await firestore.createDocument(
      BuildStatusSnapshot(
        createdOn: alwaysTime.toUtc(),
        status: BuildStatus.success,
        failingTasks: [],
      ),
      collectionId: BuildStatusSnapshot.metadata.collectionId,
    );

    await decodeHandlerBody<Map<String, Object?>>();

    // Verify we never wrote a document
    expect(
      firestore,
      existsInStorage(BuildStatusSnapshot.metadata, hasLength(1)),
    );

    // Verify we never posted it
    verifyNever(discord.postTreeStatusMessage(any));
  });

  test('posts on success -> failed', () async {
    firestore.putDocument(generateFirestoreCommit(1));
    firestore.putDocument(
      generateFirestoreTask(
        1,
        status: TaskStatus.failed,
        commitSha: '1',
        name: 'Linux foo',
      ),
    );
    await firestore.createDocument(
      BuildStatusSnapshot(
        createdOn: alwaysTime.toUtc(),
        status: BuildStatus.success,
        failingTasks: [],
      ),
      collectionId: BuildStatusSnapshot.metadata.collectionId,
    );

    await decodeHandlerBody<Map<String, Object?>>();

    // Verify we wrote the status
    expect(
      firestore,
      existsInStorage(BuildStatusSnapshot.metadata, [
        isBuildStatusSnapshot.hasStatus(BuildStatus.success),
        isBuildStatusSnapshot.hasStatus(BuildStatus.failure),
      ]),
    );

    // Verify we actually posted it
    final [String message] = verify(
      discord.postTreeStatusMessage(captureAny),
    ).captured;
    expect(
      message,
      stringContainsInOrder([
        'flutter/flutter is now :red_circle:',
        'Now failing',
        'Linux foo',
      ]),
    );
  });

  test('posts on failed -> success', () async {
    firestore.putDocument(generateFirestoreCommit(1));
    firestore.putDocument(
      generateFirestoreTask(
        1,
        status: TaskStatus.succeeded,
        commitSha: '1',
        name: 'Linux foo',
        created: alwaysTime,
      ),
    );
    await firestore.createDocument(
      BuildStatusSnapshot(
        createdOn: alwaysTime.subtract(const Duration(hours: 1)),
        status: BuildStatus.failure,
        failingTasks: ['Linux foo'],
      ),
      collectionId: BuildStatusSnapshot.metadata.collectionId,
    );

    await decodeHandlerBody<Map<String, Object?>>();

    // Verify we wrote the status
    expect(
      firestore,
      existsInStorage(BuildStatusSnapshot.metadata, [
        isBuildStatusSnapshot.hasStatus(BuildStatus.failure),
        isBuildStatusSnapshot.hasStatus(BuildStatus.success),
      ]),
    );

    // Verify we actually posted it
    final [String message] = verify(
      discord.postTreeStatusMessage(captureAny),
    ).captured;
    expect(
      message,
      stringContainsInOrder([
        'flutter/flutter is now :green_circle:',
        'It took 60 minutes to become green',
        'Now passing',
        'Linux foo',
      ]),
    );
  });

  group('time to become green', () {
    Future<void> createSnapshot(
      BuildStatus status, {
      required Duration ago,
      List<String> failingTasks = const [],
    }) async {
      await firestore.createDocument(
        BuildStatusSnapshot(
          createdOn: alwaysTime.subtract(ago),
          status: status,
          failingTasks: failingTasks,
        ),
        collectionId: BuildStatusSnapshot.metadata.collectionId,
      );
    }

    Future<String> postedMessage() async {
      await decodeHandlerBody<Map<String, Object?>>();
      final [String message] = verify(
        discord.postTreeStatusMessage(captureAny),
      ).captured;
      return message;
    }

    setUp(() {
      firestore.putDocument(generateFirestoreCommit(1));
      firestore.putDocument(
        generateFirestoreTask(1, status: TaskStatus.succeeded, commitSha: '1'),
      );
    });

    test('counts from the first failure after the last success', () async {
      await createSnapshot(BuildStatus.success, ago: const Duration(hours: 3));
      await createSnapshot(
        BuildStatus.failure,
        ago: const Duration(hours: 2),
        failingTasks: ['Linux foo'],
      );
      await createSnapshot(
        BuildStatus.failure,
        ago: const Duration(hours: 1),
        failingTasks: ['Linux foo', 'Mac bar'],
      );

      expect(
        await postedMessage(),
        contains('It took 120 minutes to become green'),
      );
    });

    test('does not count failures before the last success', () async {
      await createSnapshot(
        BuildStatus.failure,
        ago: const Duration(hours: 5),
        failingTasks: ['Mac bar'],
      );
      await createSnapshot(BuildStatus.success, ago: const Duration(hours: 3));
      await createSnapshot(
        BuildStatus.failure,
        ago: const Duration(hours: 1),
        failingTasks: ['Linux foo'],
      );

      expect(
        await postedMessage(),
        contains('It took 60 minutes to become green'),
      );
    });

    test('counts from the first snapshot if none was a success', () async {
      await createSnapshot(
        BuildStatus.failure,
        ago: const Duration(hours: 2),
        failingTasks: ['Linux foo'],
      );
      await createSnapshot(
        BuildStatus.failure,
        ago: const Duration(hours: 1),
        failingTasks: ['Linux foo', 'Mac bar'],
      );

      expect(
        await postedMessage(),
        contains('It took 120 minutes to become green'),
      );
    });

    test('looks at a limited number of snapshots', () async {
      const limit = BuildStatusSnapshot.maxRecentSnapshots;
      for (var minutes = 1; minutes <= limit + 1; minutes++) {
        await createSnapshot(
          BuildStatus.failure,
          ago: Duration(minutes: minutes),
          failingTasks: ['Linux foo'],
        );
      }

      expect(
        await postedMessage(),
        contains('It took $limit minutes to become green'),
      );
    });
  });

  test('posts on failed -> failed (tasks changed)', () async {
    firestore.putDocument(generateFirestoreCommit(1));
    firestore.putDocument(
      generateFirestoreTask(
        1,
        status: TaskStatus.failed,
        commitSha: '1',
        name: 'Linux foo',
      ),
    );
    firestore.putDocument(
      generateFirestoreTask(
        1,
        status: TaskStatus.failed,
        commitSha: '1',
        name: 'Mac bar',
      ),
    );
    firestore.putDocument(
      generateFirestoreTask(
        1,
        status: TaskStatus.succeeded,
        commitSha: '1',
        name: 'Windows baz',
      ),
    );

    await firestore.createDocument(
      BuildStatusSnapshot(
        createdOn: alwaysTime.toUtc(),
        status: BuildStatus.failure,
        failingTasks: ['Linux foo', 'Windows baz'],
      ),
      collectionId: BuildStatusSnapshot.metadata.collectionId,
    );

    await decodeHandlerBody<Map<String, Object?>>();

    // Verify we wrote the status
    expect(
      firestore,
      existsInStorage(BuildStatusSnapshot.metadata, [
        isBuildStatusSnapshot.hasStatus(BuildStatus.failure),
        isBuildStatusSnapshot.hasStatus(BuildStatus.failure),
      ]),
    );

    // Verify we actually posted it
    final [String message] = verify(
      discord.postTreeStatusMessage(captureAny),
    ).captured;
    expect(
      message,
      stringContainsInOrder([
        'flutter/flutter is still :red_circle:',
        'Now failing',
        'Mac bar',
        'Still failing',
        'Linux foo',
        'Now passing',
        'Windows baz',
      ]),
    );
  });

  test('limits size of the message sent to discord', () async {
    firestore.putDocument(generateFirestoreCommit(1));
    firestore.putDocument(
      generateFirestoreTask(
        1,
        name: 'a' * 2000,
        status: TaskStatus.failed,
        commitSha: '1',
      ),
    );

    await decodeHandlerBody<Map<String, Object?>>();

    // Verify we actually posted it
    final [String message] = verify(
      discord.postTreeStatusMessage(captureAny),
    ).captured;

    expect(
      message,
      stringContainsInOrder([
        'flutter/flutter is now :red_circle:!',
        ':cry: 1 tasks are failing',
      ]),
    );
  });
}

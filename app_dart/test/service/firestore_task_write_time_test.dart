// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/task.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// Every write to a task has Firestore record when it was made, in
/// [Task.fieldUpdateTimestamp].
void main() {
  useTestLoggerPerTest();

  /// What has Firestore set the field to the time of the write.
  const stamp = {
    'fieldPath': Task.fieldUpdateTimestamp,
    'setToServerValue': 'REQUEST_TIME',
  };

  final task = generateFirestoreTask(1, commitSha: 'abc123');
  final commit = generateFirestoreCommit(1, sha: 'abc123');

  group('FirestoreService.withTaskWriteTimes', () {
    test('has Firestore set the time on a task that is written whole', () {
      final [write] = FirestoreService.withTaskWriteTimes(
        documentsToWrites([task], exists: false),
      );

      expect(write.update!.name, task.name);
      expect(write.update!.fields, task.fields);
      expect(write.updateMask, isNull);
      expect(write.currentDocument!.exists, isFalse);
      expect([for (final t in write.updateTransforms!) t.toJson()], [stamp]);
    });

    test('has Firestore set the time on a task of which one field is '
        'written', () {
      final [write] = FirestoreService.withTaskWriteTimes([
        Task.patchStatus(
          TaskId.parse(task.name!.split('/').last),
          TaskStatus.succeeded,
        ),
      ]);

      expect(write.update!.fields!.keys, [Task.fieldStatus]);
      expect(write.updateMask!.fieldPaths, [Task.fieldStatus]);
      expect(write.currentDocument!.exists, isTrue);
      expect([for (final t in write.updateTransforms!) t.toJson()], [stamp]);
    });

    test('does not write back the time that a task was read with', () {
      // As a task that was read, changed, and is written whole again.
      final read = Task.fromDocument(
        Document(
          name: task.name,
          fields: {
            ...task.fields,
            Task.fieldUpdateTimestamp: Value(
              timestampValue: '2026-12-01T00:00:00Z',
            ),
          },
        ),
      );

      final [whole, masked] = FirestoreService.withTaskWriteTimes([
        Write(update: read),
        Write(
          update: read,
          updateMask: DocumentMask(
            fieldPaths: [Task.fieldStatus, Task.fieldUpdateTimestamp],
          ),
        ),
      ]);

      expect(whole.update!.fields, task.fields);
      expect(masked.updateMask!.fieldPaths, [Task.fieldStatus]);
      for (final write in [whole, masked]) {
        expect([for (final t in write.updateTransforms!) t.toJson()], [stamp]);
      }
      // What was passed in is as it was.
      expect(read.fields, contains(Task.fieldUpdateTimestamp));
    });

    test('keeps what else a write has Firestore do, and sets the time '
        'once', () {
      final other = FieldTransform(
        fieldPath: Task.fieldAttempt,
        increment: Value(integerValue: '1'),
      );
      final once = FirestoreService.withTaskWriteTimes([
        Write(update: task, updateTransforms: [other]),
      ]);
      final twice = FirestoreService.withTaskWriteTimes(once);

      for (final [write] in [once, twice]) {
        expect(
          [for (final t in write.updateTransforms!) t.toJson()],
          [other.toJson(), stamp],
        );
      }
    });

    test('leaves the writes that are passed in as they are', () {
      final writes = documentsToWrites([task], exists: true);
      FirestoreService.withTaskWriteTimes(writes);

      expect(writes.single.updateTransforms, isNull);
      expect(writes.single.update, same(task));
    });

    test('leaves writes to other documents alone', () {
      final writes = [
        Write(update: commit),
        Write(delete: task.name),
        Write(update: Document(name: '$kDocumentParent/tasks')),
        Write(update: Document(name: '$kDocumentParent/other/tasks/abc')),
        Write(),
      ];

      final result = FirestoreService.withTaskWriteTimes(writes);

      expect(result, hasLength(writes.length));
      for (final (index, write) in result.indexed) {
        expect(write, same(writes[index]), reason: 'write $index');
        expect(write.updateTransforms, isNull, reason: 'write $index');
      }
      expect(FirestoreService.withTaskWriteTimes(null), isEmpty);
    });
  });

  group('the real service', () {
    // Over an HTTP client that keeps what is sent.
    late List<({String method, Map<String, Object?> body})> sent;
    late FirestoreService service;

    setUp(() {
      sent = [];
      final client = MockClient((request) async {
        sent.add((
          method: request.url.path.split(RegExp('[:/]')).last,
          body: request.body.isEmpty
              ? const {}
              : json.decode(request.body) as Map<String, Object?>,
        ));
        return http.Response(
          request.url.path.endsWith(':beginTransaction')
              ? '{"transaction": "dHg="}'
              : '{}',
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      service = FirestoreService.forTesting(FirestoreApi(client));
    });

    /// What each write that was sent has Firestore do after it, by the
    /// last part of the name of its document.
    Map<String, Object?> transformsSent() {
      final writes = sent.last.body['writes'] as List<Object?>;
      return {
        for (final write in writes.cast<Map<String, Object?>>())
          ((write['update'] as Map<String, Object?>)['name'] as String)
                  .split('/')
                  .last:
              write['updateTransforms'],
      };
    }

    final writes = documentsToWrites([task, commit], exists: true);

    test('sets the time in a batch write', () async {
      await service.batchWriteDocuments(
        BatchWriteRequest(writes: writes, labels: {'a': 'b'}),
        kDatabase,
      );

      expect(sent.single.method, 'batchWrite');
      expect(sent.single.body['labels'], {'a': 'b'});
      expect(transformsSent(), {
        'abc123_task1_1': [stamp],
        'abc123': null,
      });
    });

    test('sets the time when a transaction is committed', () async {
      await service.commit(await service.beginTransaction(), writes);

      expect([for (final s in sent) s.method], ['beginTransaction', 'commit']);
      expect(sent.last.body['transaction'], 'dHg=');
      expect(transformsSent(), {
        'abc123_task1_1': [stamp],
        'abc123': null,
      });
    });

    test('sets the time in a write that is its own transaction', () async {
      await service.writeViaTransaction(writes);

      expect([for (final s in sent) s.method], ['beginTransaction', 'commit']);
      expect(transformsSent(), {
        'abc123_task1_1': [stamp],
        'abc123': null,
      });
    });

    test('does not create a task with a request that cannot set the '
        'time', () async {
      await expectLater(
        service.createDocument(
          task,
          collectionId: kTaskCollectionId,
          documentId: 'abc123_task1_1',
        ),
        throwsArgumentError,
      );
      expect(sent, isEmpty);

      await service.createDocument(commit, collectionId: 'commits');
      expect(sent.single.method, 'commits');
    });
  });

  group('the fake service', () {
    late FakeFirestoreService firestore;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 17, 8);
      firestore = FakeFirestoreService()..now = () => now;
    });

    String? writtenAt(Document document) {
      return firestore
          .peekDocumentByName(document.name!)
          .fields![Task.fieldUpdateTimestamp]
          ?.timestampValue;
    }

    test('sets the time on every write to a task, however it is '
        'made', () async {
      await firestore.batchWriteDocuments(
        BatchWriteRequest(writes: documentsToWrites([task], exists: false)),
        kDatabase,
      );
      expect(writtenAt(task), '2026-12-17T08:00:00.000Z');

      now = now.add(const Duration(minutes: 1));
      await firestore.batchWriteDocuments(
        BatchWriteRequest(
          writes: [
            Task.patchStatus(
              TaskId.parse(task.name!.split('/').last),
              TaskStatus.inProgress,
            ),
          ],
        ),
        kDatabase,
      );
      expect(writtenAt(task), '2026-12-17T08:01:00.000Z');
      expect(
        Task.fromDocument(firestore.peekDocumentByName(task.name!)).status,
        TaskStatus.inProgress,
      );

      now = now.add(const Duration(minutes: 1));
      await firestore.writeViaTransaction(
        documentsToWrites([task], exists: true),
      );
      expect(writtenAt(task), '2026-12-17T08:02:00.000Z');

      now = now.add(const Duration(minutes: 1));
      await firestore.commit(
        await firestore.beginTransaction(),
        documentsToWrites([task]),
      );
      expect(writtenAt(task), '2026-12-17T08:03:00.000Z');
    });

    test('sets no time on other documents, nor on a task that is put '
        'there behind its back', () async {
      await firestore.batchWriteDocuments(
        BatchWriteRequest(writes: documentsToWrites([commit], exists: false)),
        kDatabase,
      );
      firestore.putDocument(task);

      expect(writtenAt(commit), isNull);
      expect(writtenAt(task), isNull);
    });

    test('does not create a task with createDocument either', () async {
      await expectLater(
        firestore.createDocument(task, collectionId: kTaskCollectionId),
        throwsArgumentError,
      );
      expect(firestore.tryPeekDocumentByName(task.name!), isNull);
    });

    test('refuses to set the time of a field that is not named', () {
      expect(
        () => firestore.putDocument(
          task,
          updateTransforms: [FieldTransform(setToServerValue: 'REQUEST_TIME')],
        ),
        throwsArgumentError,
      );
      expect(firestore.tryPeekDocumentByName(task.name!), isNull);
    });
  });
}

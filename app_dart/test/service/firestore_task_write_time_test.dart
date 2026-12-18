// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/task.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// The transform that sets [Task.fieldUpdateTimestamp] to the time of the
/// request, as JSON.
const _stamp = {
  'fieldPath': Task.fieldUpdateTimestamp,
  'setToServerValue': 'REQUEST_TIME',
};

/// [Task.fieldUpdateTimestamp] quoted with backticks, which Firestore accepts
/// as a field path too.
const _quoted = '`${Task.fieldUpdateTimestamp}`';

/// The transforms that [write] applies after its update, as JSON.
List<Map<String, Object?>> _transformsJson(Write write) {
  return [for (final transform in write.updateTransforms!) transform.toJson()];
}

/// Matches an [ArgumentError] about the argument [name] whose message
/// contains [message].
Matcher _throwsArgumentError(String name, String message) {
  return throwsA(
    isA<ArgumentError>()
        .having((e) => e.name, 'name', name)
        .having((e) => '${e.message}', 'message', contains(message)),
  );
}

/// Every write to a task sets [Task.fieldUpdateTimestamp] to Firestore's
/// server time. The tests of the fake service are in
/// `packages/cocoon_integration_test/test/fake_firestore_service_test.dart`.
void main() {
  useTestLoggerPerTest();

  final task = generateFirestoreTask(1, commitSha: 'abc123');
  final commit = generateFirestoreCommit(1, sha: 'abc123');

  group('FirestoreService.withTaskWriteTimes', () {
    test('adds the transform to a task that is written whole', () {
      final [write] = FirestoreService.withTaskWriteTimes(
        documentsToWrites([task], exists: false),
      );

      expect(write.update!.name, task.name);
      expect(write.update!.fields, task.fields);
      expect(write.updateMask, isNull);
      expect(write.currentDocument!.exists, isFalse);
      expect(_transformsJson(write), [_stamp]);
    });

    test('adds the transform to a write of one field of a task', () {
      final [write] = FirestoreService.withTaskWriteTimes([
        Task.patchStatus(
          TaskId.parse(task.name!.split('/').last),
          TaskStatus.succeeded,
        ),
      ]);

      expect(write.update!.fields!.keys, [Task.fieldStatus]);
      expect(write.updateMask!.fieldPaths, [Task.fieldStatus]);
      expect(write.currentDocument!.exists, isTrue);
      expect(_transformsJson(write), [_stamp]);
    });

    test('does not write back the updateTimestamp that a task was read '
        'with', () {
      // A task that was read, changed, and is written back whole.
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
      expect(masked.update!.fields, task.fields);
      expect(masked.updateMask!.fieldPaths, [Task.fieldStatus]);
      expect(_transformsJson(whole), [_stamp]);
      expect(_transformsJson(masked), [_stamp]);
      // The task that was passed in is not modified.
      expect(read.fields, contains(Task.fieldUpdateTimestamp));
    });

    test('keeps an update mask that becomes empty', () {
      // A write without a mask replaces the whole document, so a mask that
      // only named updateTimestamp must stay a mask, with no paths.
      final [onlyStamp, noPaths] = FirestoreService.withTaskWriteTimes([
        Write(
          update: Document(
            name: task.name,
            fields: {
              Task.fieldUpdateTimestamp: Value(
                timestampValue: '2026-12-01T00:00:00Z',
              ),
            },
          ),
          updateMask: DocumentMask(fieldPaths: [Task.fieldUpdateTimestamp]),
        ),
        Write(
          update: Document(name: task.name),
          updateMask: DocumentMask(),
        ),
      ]);

      for (final write in [onlyStamp, noPaths]) {
        expect(write.updateMask, isNotNull);
        expect(write.updateMask!.fieldPaths, isEmpty);
        expect(write.update!.fields, isEmpty);
        expect(_transformsJson(write), [_stamp]);
      }
    });

    test('recognizes updateTimestamp quoted with backticks', () {
      final [write] = FirestoreService.withTaskWriteTimes([
        Write(
          update: task,
          updateMask: DocumentMask(fieldPaths: [Task.fieldStatus, _quoted]),
          updateTransforms: [
            FieldTransform(
              fieldPath: _quoted,
              setToServerValue: 'REQUEST_TIME',
            ),
          ],
        ),
      ]);

      expect(write.updateMask!.fieldPaths, [Task.fieldStatus]);
      expect(_transformsJson(write), [_stamp]);
    });

    test('keeps the other transforms of a write and adds the transform '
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
        expect(_transformsJson(write), [other.toJson(), _stamp]);
      }
    });

    test('adds the transform to a write that only transforms fields of a '
        'task', () {
      final other = FieldTransform(
        fieldPath: Task.fieldAttempt,
        increment: Value(integerValue: '1'),
      );
      final original = Write(
        currentDocument: Precondition(exists: true),
        transform: DocumentTransform(
          document: task.name,
          fieldTransforms: [
            other,
            FieldTransform(
              fieldPath: _quoted,
              setToServerValue: 'REQUEST_TIME',
            ),
          ],
        ),
      );
      final once = FirestoreService.withTaskWriteTimes([original]);
      final twice = FirestoreService.withTaskWriteTimes(once);

      for (final [write] in [once, twice]) {
        expect(write.update, isNull);
        expect(write.currentDocument!.exists, isTrue);
        expect(write.transform!.document, task.name);
        expect(
          [for (final t in write.transform!.fieldTransforms!) t.toJson()],
          [other.toJson(), _stamp],
        );
      }
      // The write that was passed in is not modified.
      expect(original.transform!.fieldTransforms, hasLength(2));

      final [bare] = FirestoreService.withTaskWriteTimes([
        Write(transform: DocumentTransform(document: task.name)),
      ]);
      expect(
        [for (final t in bare.transform!.fieldTransforms!) t.toJson()],
        [_stamp],
      );
    });

    test('does not modify the writes that are passed in', () {
      final writes = documentsToWrites([task], exists: true);
      FirestoreService.withTaskWriteTimes(writes);

      expect(writes.single.updateTransforms, isNull);
      expect(writes.single.update, same(task));
    });

    test('does not change writes to other documents', () {
      const project = Config.flutterGcpProjectId;
      const database = Config.flutterGcpFirestoreDatabase;
      final writes = [
        Write(update: commit),
        Write(delete: task.name),
        Write(transform: DocumentTransform(document: commit.name)),
        Write(),
        // Not the name of a task document in this database:
        for (final name in [
          // the collection itself, and a task without an ID;
          '$kDocumentParent/tasks',
          '$kDocumentParent/tasks/',
          // a document of another collection, and a subcollection;
          '$kDocumentParent/other/tasks/abc',
          '$kDocumentParent/other/documents/tasks/abc',
          '$kDocumentParent/tasks/abc/tasks/def',
          // a name that does not start with the database;
          'documents/tasks/abc',
          // another project, and another database.
          'projects/other/databases/$database/documents/tasks/abc',
          'projects/$project/databases/other/documents/tasks/abc',
        ]) ...[
          Write(update: Document(name: name)),
          Write(transform: DocumentTransform(document: name)),
        ],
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

  group('FirestoreService', () {
    // Uses an HTTP client that records the requests.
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

    /// The `updateTransforms` of each write in the last request, keyed by
    /// the last segment of the name of its document.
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

    test('batchWriteDocuments adds the transform to tasks', () async {
      await service.batchWriteDocuments(
        BatchWriteRequest(writes: writes, labels: {'a': 'b'}),
        kDatabase,
      );

      expect(sent.single.method, 'batchWrite');
      expect(sent.single.body['labels'], {'a': 'b'});
      expect(transformsSent(), {
        'abc123_task1_1': [_stamp],
        'abc123': null,
      });
    });

    test('commit adds the transform to tasks', () async {
      await service.commit(await service.beginTransaction(), writes);

      expect([for (final s in sent) s.method], ['beginTransaction', 'commit']);
      expect(sent.last.body['transaction'], 'dHg=');
      expect(transformsSent(), {
        'abc123_task1_1': [_stamp],
        'abc123': null,
      });
    });

    test('writeViaTransaction adds the transform to tasks', () async {
      await service.writeViaTransaction(writes);

      expect([for (final s in sent) s.method], ['beginTransaction', 'commit']);
      expect(transformsSent(), {
        'abc123_task1_1': [_stamp],
        'abc123': null,
      });
    });

    test('createDocument rejects tasks, because it cannot set '
        'updateTimestamp', () async {
      await expectLater(
        service.createDocument(
          task,
          collectionId: kTaskCollectionId,
          documentId: 'abc123_task1_1',
        ),
        _throwsArgumentError('collectionId', 'createDocument'),
      );
      expect(sent, isEmpty);

      await service.createDocument(commit, collectionId: 'commits');
      expect(sent.single.method, 'commits');
    });
  });
}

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

/// Firestore can be asked which tasks were written after a time: by the time
/// that it records on every write to a task, [Task.fieldUpdateTimestamp].
void main() {
  useTestLoggerPerTest();

  group('the real service', () {
    test('asks for the tasks whose time of writing is after the one '
        'given, the earliest first', () async {
      final sent = <Map<String, Object?>>[];
      final written = generateFirestoreTask(
        1,
        commitSha: 'abc123',
        status: TaskStatus.succeeded,
      );
      final service = FirestoreService.forTesting(
        FirestoreApi(
          MockClient((request) async {
            expect(request.url.path, endsWith('/documents:runQuery'));
            sent.add(json.decode(request.body) as Map<String, Object?>);
            return http.Response(
              json.encode([
                {
                  'document': {
                    'name': written.name,
                    'fields': {
                      ...written.fields,
                      Task.fieldUpdateTimestamp: {
                        'timestampValue': '2026-12-17T08:00:01.5Z',
                      },
                    },
                  },
                },
                // As Firestore ends a list of results.
                {'readTime': '2026-12-17T08:00:02Z'},
              ]),
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        ),
      );

      // In whatever zone the time is given.
      final tasks = await service.queryTasksWrittenAfter(
        DateTime.utc(2026, 12, 17, 8, 0, 0, 250).toLocal(),
      );

      expect(sent, [
        {
          'structuredQuery': {
            'from': [
              {'collectionId': 'tasks'},
            ],
            'where': {
              'compositeFilter': {
                'filters': [
                  {
                    'fieldFilter': {
                      'field': {'fieldPath': '`updateTimestamp`'},
                      'op': 'GREATER_THAN',
                      'value': {'timestampValue': '2026-12-17T08:00:00.250Z'},
                    },
                  },
                ],
                'op': 'AND',
              },
            },
            'orderBy': [
              {
                'field': {'fieldPath': 'updateTimestamp'},
                'direction': 'ASCENDING',
              },
            ],
          },
        },
      ]);
      expect(tasks.single.commitSha, 'abc123');
      expect(tasks.single.taskName, 'task1');
      expect(tasks.single.status, TaskStatus.succeeded);
    });
  });

  group('the fake service', () {
    late FakeFirestoreService firestore;
    late DateTime now;

    Future<void> write(Task task) async {
      await firestore.batchWriteDocuments(
        BatchWriteRequest(writes: documentsToWrites([task])),
        kDatabase,
      );
    }

    setUp(() {
      now = DateTime.utc(2026, 12, 17, 8);
      firestore = FakeFirestoreService()..now = () => now;
    });

    test('returns the tasks that were written after the time given, the '
        'earliest first', () async {
      final start = now;
      await write(generateFirestoreTask(1, commitSha: 'aaa'));
      now = start.add(const Duration(seconds: 2));
      await write(generateFirestoreTask(1, commitSha: 'ccc'));
      now = start.add(const Duration(seconds: 1));
      await write(generateFirestoreTask(1, commitSha: 'bbb'));
      // And a commit, which has no such time.
      await firestore.batchWriteDocuments(
        BatchWriteRequest(
          writes: documentsToWrites([generateFirestoreCommit(1, sha: 'aaa')]),
        ),
        kDatabase,
      );

      Future<List<String>> writtenAfter(Duration time) async {
        return [
          for (final task in await firestore.queryTasksWrittenAfter(
            start.add(time).toLocal(),
          ))
            task.commitSha,
        ];
      }

      expect(await writtenAfter(const Duration(seconds: -1)), [
        'aaa',
        'bbb',
        'ccc',
      ]);
      // After, not at.
      expect(await writtenAfter(Duration.zero), ['bbb', 'ccc']);
      expect(await writtenAfter(const Duration(milliseconds: 1999)), ['ccc']);
      expect(await writtenAfter(const Duration(seconds: 2)), isEmpty);
    });

    test('returns a task that was written again at its latest time '
        'only', () async {
      final task = generateFirestoreTask(1, commitSha: 'aaa');
      await write(task);
      final first = now;
      now = now.add(const Duration(minutes: 1));
      await write(task..setStatus(TaskStatus.succeeded));

      expect(await firestore.queryTasksWrittenAfter(now), isEmpty);
      final [found] = await firestore.queryTasksWrittenAfter(first);
      expect(found.status, TaskStatus.succeeded);
    });

    test('does not return a task that has no time of writing', () async {
      firestore.putDocument(generateFirestoreTask(1, commitSha: 'aaa'));

      expect(
        await firestore.queryTasksWrittenAfter(DateTime.utc(2000)),
        isEmpty,
      );
    });

    test('can be asked for the documents with a given time', () async {
      await write(generateFirestoreTask(1, commitSha: 'aaa'));

      expect(
        await firestore.query(kTaskCollectionId, {
          '${Task.fieldUpdateTimestamp} =': now.toLocal(),
        }),
        hasLength(1),
      );
      expect(
        await firestore.query(kTaskCollectionId, {
          '${Task.fieldUpdateTimestamp} =': now.add(
            const Duration(milliseconds: 1),
          ),
        }),
        isEmpty,
      );
      expect(
        await firestore.query(kTaskCollectionId, {
          '${Task.fieldUpdateTimestamp} !=': now,
        }),
        isEmpty,
      );
    });
  });
}

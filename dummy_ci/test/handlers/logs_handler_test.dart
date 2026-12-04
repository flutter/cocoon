// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  group('LogsHandler', () {
    late FakeTaskStore taskStore;
    late LogsHandler handler;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      taskStore = FakeTaskStore();
      handler = LogsHandler(taskStore: taskStore);
    });

    TaskRecord seedTask({
      TaskStatus status = TaskStatus.inProgress,
      TaskStatus suiteStatus = TaskStatus.inProgress,
    }) {
      final task = TaskRecord(
        uid: 'task-42',
        slug: 'flutter/flutter',
        branch: 'main',
        pr: 101,
        sha: 'deadbeef',
        status: status,
        message: status.isTerminal ? 'Summary' : null,
        details: <TaskDetail>[
          TaskDetail(
            name: 'device_1_test_suite_1',
            status: suiteStatus,
            url: 'https://dummy.example/logs/task-42/device_1_test_suite_1',
          ),
        ],
        taskScheduled: true,
        callbackDelivered: status.isTerminal,
        createdAt: now,
        updatedAt: now,
        completedAt: status.isTerminal
            ? now.add(const Duration(minutes: 5))
            : null,
      );
      taskStore.put(task);
      return task;
    }

    test('returns 200 plain-text log for existing task and suite', () async {
      seedTask(status: TaskStatus.succeeded, suiteStatus: TaskStatus.succeeded);

      final response = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/logs/task-42/device_1_test_suite_1'),
        ),
        'task-42',
        'device_1_test_suite_1',
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'text/plain; charset=utf-8',
      );
      final body = await response.readAsString();
      expect(body, contains('Task UID:     task-42'));
      expect(body, contains('Repository:   flutter/flutter'));
      expect(body, contains('Test Suite:   device_1_test_suite_1'));
      expect(body, contains('Suite Status: succeeded'));
      expect(body, contains('PASS: All synthetic checks succeeded.'));
    });

    test('renders in_progress log without completedAt line', () async {
      seedTask();

      final response = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/logs/task-42/device_1_test_suite_1'),
        ),
        'task-42',
        'device_1_test_suite_1',
      );

      expect(response.statusCode, HttpStatus.ok);
      final body = await response.readAsString();
      expect(body, contains('Suite Status: in_progress'));
      expect(body, isNot(contains('Completed At:')));
    });

    test(
      'returns 404 for unknown uid, invalid uid, or unknown suite',
      () async {
        seedTask();

        final missingTask = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/logs/unknown/device_1_test_suite_1'),
          ),
          'unknown',
          'device_1_test_suite_1',
        );
        expect(missingTask.statusCode, HttpStatus.notFound);

        final invalidUid = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/logs/../device_1_test_suite_1'),
          ),
          '..',
          'device_1_test_suite_1',
        );
        expect(invalidUid.statusCode, HttpStatus.notFound);

        final unknownSuite = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/logs/task-42/nonexistent_suite'),
          ),
          'task-42',
          'nonexistent_suite',
        );
        expect(unknownSuite.statusCode, HttpStatus.notFound);
      },
    );
  });
}

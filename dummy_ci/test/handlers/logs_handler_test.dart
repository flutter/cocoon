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
      String uid = 'task-42',
      String suiteName = 'device_1_test_suite_1',
      TaskStatus status = TaskStatus.inProgress,
      TaskStatus suiteStatus = TaskStatus.inProgress,
    }) {
      final task = TaskRecord(
        uid: uid,
        slug: 'flutter/flutter',
        branch: 'main',
        pr: 101,
        sha: 'deadbeef',
        status: status,
        message: status.isTerminal ? 'Summary' : null,
        details: <TaskDetail>[
          TaskDetail(
            name: suiteName,
            status: suiteStatus,
            url: 'https://dummy.example/logs/$uid/$suiteName',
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

    void expectPlainTextSecurityHeaders(Response response) {
      expect(
        response.headers[HttpHeaders.contentTypeHeader],
        'text/plain; charset=utf-8',
      );
      expect(response.headers[HttpHeaders.cacheControlHeader], 'no-store');
      expect(response.headers['x-content-type-options'], 'nosniff');
    }

    test('renders step 3 outcome and headers for every TaskStatus', () async {
      const expectedOutcomes = <TaskStatus, String>{
        TaskStatus.inProgress: 'Execution still in progress...',
        TaskStatus.succeeded: 'PASS: All synthetic checks succeeded.',
        TaskStatus.failed:
            'FAIL: Synthetic assertion failure in device_1_test_suite_1.',
        TaskStatus.infraFailure:
            'INFRA_FAILURE: Simulated device runner disconnected.',
        TaskStatus.cancelled:
            'CANCELLED: Execution cancelled before completion.',
        TaskStatus.neutral: 'NEUTRAL: Completed with non-blocking warnings.',
        TaskStatus.skipped: 'SKIPPED: Suite skipped for this simulated run.',
      };

      for (final status in TaskStatus.values) {
        taskStore.clear();
        seedTask(status: status, suiteStatus: status);

        final response = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/logs/task-42/device_1_test_suite_1'),
          ),
          'task-42',
          'device_1_test_suite_1',
        );

        expect(response.statusCode, HttpStatus.ok);
        expectPlainTextSecurityHeaders(response);
        final body = await response.readAsString();
        expect(body, contains('Task UID:     task-42'));
        expect(body, contains('Repository:   flutter/flutter'));
        expect(body, contains('Test Suite:   device_1_test_suite_1'));
        expect(body, contains('Suite Status: ${status.wireValue}'));
        expect(body, contains('[step 3/3] ${expectedOutcomes[status]}'));
        if (status.isTerminal) {
          expect(body, contains('Completed At: 2026-12-03T12:05:00.000Z'));
        } else {
          expect(body, isNot(contains('Completed At:')));
        }
      }
    });

    test(
      'decodes percent-encoded uid and testName segments from router',
      () async {
        seedTask(uid: 'task.uid:42', suiteName: 'suite 1:alpha');

        final response = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/logs/task.uid%3A42/suite%201%3Aalpha'),
          ),
          'task.uid%3A42',
          'suite%201%3Aalpha',
        );

        expect(response.statusCode, HttpStatus.ok);
        expectPlainTextSecurityHeaders(response);
        final body = await response.readAsString();
        expect(body, contains('Task UID:     task.uid:42'));
        expect(body, contains('Test Suite:   suite 1:alpha'));
      },
    );

    test(
      'returns 404 for encoded traversal, malformed escapes, empty testName, '
      'unknown uid, or unknown suite',
      () async {
        seedTask();

        // Fail loudly if invalid inputs ever reach the store.
        taskStore.getError = StateError('should not query store');

        for (final (uid, testName) in const <(String, String)>[
          ('..', 'device_1_test_suite_1'),
          ('%2e%2e', 'device_1_test_suite_1'),
          ('a%2fb', 'device_1_test_suite_1'),
          ('%20task-42%20', 'device_1_test_suite_1'),
          ('%ZZ', 'device_1_test_suite_1'),
          ('%FF', 'device_1_test_suite_1'),
          ('task-42', '%ZZ'),
          ('task-42', ''),
        ]) {
          final response = await handler(
            Request('GET', Uri.parse('http://localhost/logs/x/y')),
            uid,
            testName,
          );
          expect(
            response.statusCode,
            HttpStatus.notFound,
            reason: 'uid="$uid" testName="$testName"',
          );
          expectPlainTextSecurityHeaders(response);
        }

        taskStore.getError = null;

        final missingTask = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/logs/unknown/device_1_test_suite_1'),
          ),
          'unknown',
          'device_1_test_suite_1',
        );
        expect(missingTask.statusCode, HttpStatus.notFound);
        expectPlainTextSecurityHeaders(missingTask);

        final unknownSuite = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/logs/task-42/nonexistent_suite'),
          ),
          'task-42',
          'nonexistent_suite',
        );
        expect(unknownSuite.statusCode, HttpStatus.notFound);
        expectPlainTextSecurityHeaders(unknownSuite);
      },
    );

    test('returns 500 with security headers on TaskStore failure', () async {
      taskStore.getError = StateError('Firestore unavailable');

      final response = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/logs/task-42/device_1_test_suite_1'),
        ),
        'task-42',
        'device_1_test_suite_1',
      );

      expect(response.statusCode, HttpStatus.internalServerError);
      expectPlainTextSecurityHeaders(response);
      expect(await response.readAsString(), 'Failed to load execution log.\n');
    });
  });
}

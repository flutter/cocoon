// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:google_cloud_tasks_v2/cloudtasks.dart' as tasks;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  DummyCiConfig makeConfig() => DummyCiConfig(
    projectId: 'flutter-dashboard-dev',
    location: 'us-central1',
    cloudTasksQueue: 'dummy-ci-delay-queue',
    serviceBaseUrl: 'https://dummy-ci.example.run.app',
    cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
    cocoonCallbackUrl: 'https://cocoon.example.com/api/v1/partner/callback',
    cloudTasksServiceAccountEmail:
        'dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com',
  );

  group('CloudTasksScheduler', () {
    test('creates POST /complete-run HTTP task with deterministic hashed name, '
        'scheduleTime, and OidcToken', () async {
      final config = makeConfig();
      final scheduleTime = DateTime.utc(2026, 12, 3, 12, 5, 0);
      Map<String, Object?>? capturedRequestBody;
      Uri? capturedUrl;

      final mockClient = MockClient((http.Request request) async {
        expect(request.method, 'POST');
        capturedUrl = request.url;
        capturedRequestBody = jsonDecode(request.body) as Map<String, Object?>;
        return http.Response(
          jsonEncode(<String, Object>{
            'name': CloudTasksScheduler.taskNameForUid(
              config.cloudTasksQueuePath,
              'task.uid:42',
            ),
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final scheduler = CloudTasksScheduler(
        config: config,
        cloudTasks: tasks.CloudTasks(client: mockClient),
      );
      addTearDown(scheduler.close);

      await scheduler.scheduleCompleteRun(
        uid: 'task.uid:42',
        scheduleTime: scheduleTime,
      );

      expect(
        capturedUrl?.path,
        '/v2/projects/flutter-dashboard-dev/locations/us-central1/'
        'queues/dummy-ci-delay-queue/tasks',
      );
      final taskJson = capturedRequestBody!['task'] as Map<String, Object?>;
      expect(
        taskJson['name'],
        CloudTasksScheduler.taskNameForUid(
          config.cloudTasksQueuePath,
          'task.uid:42',
        ),
      );
      // Verify task ID satisfies Cloud Tasks [A-Za-z0-9_-] requirement even
      // when uid contains '.' and ':'.
      final taskId = (taskJson['name'] as String).split('/').last;
      expect(RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(taskId), isTrue);
      expect(taskJson['scheduleTime'], '2026-12-03T12:05:00Z');

      final httpReq = taskJson['httpRequest'] as Map<String, Object?>;
      expect(httpReq['url'], 'https://dummy-ci.example.run.app/complete-run');
      expect(httpReq['httpMethod'], 'POST');
      expect(httpReq['headers'], <String, String>{
        'Content-Type': 'application/json',
      });

      final decodedBody = utf8.decode(base64Decode(httpReq['body'] as String));
      expect(jsonDecode(decodedBody), <String, String>{'uid': 'task.uid:42'});

      expect(httpReq['oidcToken'], <String, String>{
        'serviceAccountEmail':
            'dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com',
        'audience': 'https://dummy-ci.example.run.app/complete-run',
      });
    });

    test(
      'treats Cloud Tasks 409 ALREADY_EXISTS as idempotent success',
      () async {
        final config = makeConfig();
        final mockClient = MockClient((http.Request request) async {
          return http.Response(
            jsonEncode(<String, Object>{
              'error': <String, Object>{
                'code': 409,
                'message': 'Requested entity already exists',
                'status': 'ALREADY_EXISTS',
              },
            }),
            409,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        });

        final scheduler = CloudTasksScheduler(
          config: config,
          cloudTasks: tasks.CloudTasks(client: mockClient),
        );
        addTearDown(scheduler.close);

        await scheduler.scheduleCompleteRun(
          uid: 'duplicate-uid',
          scheduleTime: DateTime.utc(2026, 12, 3, 12, 5, 0),
        );
      },
    );

    test('rethrows non-409 Cloud Tasks errors', () async {
      final config = makeConfig();
      final mockClient = MockClient((http.Request request) async {
        return http.Response(
          jsonEncode(<String, Object>{
            'error': <String, Object>{
              'code': 500,
              'message': 'Internal error',
              'status': 'INTERNAL',
            },
          }),
          500,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final scheduler = CloudTasksScheduler(
        config: config,
        cloudTasks: tasks.CloudTasks(client: mockClient),
      );
      addTearDown(scheduler.close);

      await expectLater(
        scheduler.scheduleCompleteRun(
          uid: 'err-uid',
          scheduleTime: DateTime.utc(2026, 12, 3, 12, 5, 0),
        ),
        throwsA(isA<tasks.ServiceException>()),
      );
    });

    test('fromApplicationDefaultCredentials constructs scheduler', () async {
      final config = makeConfig();
      final mockClient = MockClient((http.Request request) async {
        if (request.url.path.endsWith('/scopes')) {
          return http.Response(CloudTasksScheduler.cloudPlatformScope, 200);
        }
        if (request.url.path.endsWith('/universe-domain')) {
          return http.Response('googleapis.com', 200);
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'access_token': 'fake-token',
            'expires_in': 3600,
            'token_type': 'Bearer',
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final scheduler =
          await CloudTasksScheduler.fromApplicationDefaultCredentials(
            config,
            baseClient: mockClient,
          );
      expect(scheduler.close, returnsNormally);
    });
  });

  group('FakeTaskScheduler', () {
    test('records schedules, invokes onSchedule, clears, and closes', () async {
      final observed = <ScheduledTask>[];
      final fake = FakeTaskScheduler(
        onSchedule: (ScheduledTask task) async => observed.add(task),
      );
      final when = DateTime.utc(2026, 12, 3, 12, 5, 0);
      await fake.scheduleCompleteRun(uid: 'u-1', scheduleTime: when);
      expect(fake.scheduledTasks, hasLength(1));
      expect(observed.single.uid, 'u-1');

      fake.clear();
      expect(fake.scheduledTasks, isEmpty);
      expect(fake.close, returnsNormally);
    });
  });
}

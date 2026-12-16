// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:dummy_ci/dummy_ci.dart';
import 'package:google_cloud_firestore/google_cloud_firestore.dart'
    as firestore;
import 'package:test/test.dart';

void main() {
  group('TaskStatus', () {
    test('round-trips wire values and identifies terminal states', () {
      expect(TaskStatus.inProgress.isTerminal, isFalse);
      expect(TaskStatus.terminalValues, hasLength(6));
      for (final status in TaskStatus.values) {
        expect(TaskStatus.fromWireValue(status.wireValue), status);
      }
      expect(
        () => TaskStatus.fromWireValue('unknown_status'),
        throwsFormatException,
      );
    });
  });

  group('TaskDetail', () {
    test('validates fields, equality, hashCode, and readable toString', () {
      const detail = TaskDetail(
        name: 'device_1_test_suite_1',
        status: TaskStatus.succeeded,
        url: 'https://dummy.example/logs/uid-1/device_1_test_suite_1',
      );
      final parsed = TaskDetail.fromMap(detail.toJson());
      expect(parsed, detail);
      expect(parsed.hashCode, detail.hashCode);
      expect(
        detail.toString(),
        allOf(
          contains('device_1_test_suite_1'),
          contains('succeeded'),
          contains('https://dummy.example/logs/uid-1/device_1_test_suite_1'),
        ),
      );

      expect(
        () => TaskDetail.fromMap(const <String, Object?>{
          'name': '',
          'status': 'succeeded',
          'url': 'https://x',
        }),
        throwsFormatException,
      );
      expect(
        () => TaskDetail.fromMap(const <String, Object?>{
          'name': 'suite',
          'status': 123,
          'url': 'https://x',
        }),
        throwsFormatException,
      );
      expect(
        () => TaskDetail.fromMap(const <String, Object?>{
          'name': 'suite',
          'status': 'succeeded',
          'url': '',
        }),
        throwsFormatException,
      );
    });
  });

  group('WebhookPayload', () {
    test('parses valid v1 payload (including pr=0) and ignores extras', () {
      final payload = WebhookPayload.fromClaims(<String, Object?>{
        'iss': 'cocoon',
        'version': 'v1',
        'extra_top_level': 'ignored',
        'data': <String, Object?>{
          'uid': 'task-abc-123',
          'slug': 'flutter/flutter',
          'branch': 'main',
          'pr': 42,
          'sha': 'deadbeef',
          'future_field': <String, Object?>{'nested': true},
        },
      });

      expect(payload.uid, 'task-abc-123');
      expect(payload.slug, 'flutter/flutter');
      expect(payload.branch, 'main');
      expect(payload.pr, 42);
      expect(payload.sha, 'deadbeef');
      expect(
        payload.toString(),
        allOf(contains('task-abc-123'), contains('flutter/flutter')),
      );

      final zeroPr = WebhookPayload.fromClaims(<String, Object?>{
        'version': 'v1',
        'data': <String, Object?>{
          'uid': 'task-0',
          'slug': 'flutter/flutter',
          'branch': 'main',
          'pr': 0,
          'sha': 'deadbeef',
        },
      });
      expect(zeroPr.pr, 0);
    });

    test('rejects invalid version, missing fields, bad pr, and unsafe uid', () {
      expect(
        () => WebhookPayload.fromClaims(<String, Object?>{
          'version': 'v2',
          'data': <String, Object?>{
            'uid': 'task-1',
            'slug': 'flutter/flutter',
            'branch': 'main',
            'pr': 1,
            'sha': 'abc',
          },
        }),
        throwsFormatException,
      );
      expect(
        () => WebhookPayload.fromClaims(<String, Object?>{
          'version': 'v1',
          'data': 'not-a-map',
        }),
        throwsFormatException,
      );

      for (final badUid in <String>[
        '',
        ' task-1 ',
        ' task-1',
        'task-1 ',
        'a/b',
        '.',
        '..',
        '__reserved__',
        'a\nb',
        'x' * 257,
      ]) {
        expect(isValidTaskUid(badUid), isFalse, reason: 'uid="$badUid"');
        expect(
          () => WebhookPayload.fromClaims(<String, Object?>{
            'version': 'v1',
            'data': <String, Object?>{
              'uid': badUid,
              'slug': 'flutter/flutter',
              'branch': 'main',
              'pr': 1,
              'sha': 'abc',
            },
          }),
          throwsFormatException,
        );
      }

      // Non-integer and negative `pr` must be rejected.
      for (final badPr in const <Object?>['42', -1, null]) {
        expect(
          () => WebhookPayload.fromClaims(<String, Object?>{
            'version': 'v1',
            'data': <String, Object?>{
              'uid': 'task-1',
              'slug': 'flutter/flutter',
              'branch': 'main',
              'pr': badPr,
              'sha': 'abc',
            },
          }),
          throwsFormatException,
        );
      }
    });
  });

  group('TaskRecord', () {
    test('round-trips Firestore map with DateTime, Timestamp, and ISO '
        'strings', () {
      final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      const payload = WebhookPayload(
        uid: 'uid-1',
        slug: 'flutter/flutter',
        branch: 'main',
        pr: 123,
        sha: 'abcdef',
      );
      final record = TaskRecord.initialFromWebhook(
        payload,
        now: now,
        logUrlBuilder: (String uid, String test) =>
            'https://dummy.example/logs/$uid/$test',
      );

      expect(record.status, TaskStatus.inProgress);
      expect(record.details, hasLength(4));
      expect(record.taskScheduled, isFalse);
      expect(record.callbackDelivered, isFalse);
      expect(record.message, isNull);
      expect(record.completedAt, isNull);

      final asMap = record.toFirestoreMap();
      final decoded = TaskRecord.fromFirestoreMap(asMap);
      expect(decoded, record);
      expect(decoded.hashCode, record.hashCode);

      // Verify decoding Firestore `Timestamp` and ISO string values.
      final withTimestamps = <String, Object?>{
        ...asMap,
        'created_at': firestore.Timestamp.fromDate(now),
        'updated_at': now.toIso8601String(),
        'completed_at': firestore.Timestamp.fromDate(now),
      };
      expect(
        TaskRecord.fromFirestoreMap(withTimestamps),
        record.copyWith(completedAt: now),
      );

      // `toStatusResponseJson` omits `message` when null, includes when set.
      final statusJson = record.toStatusResponseJson();
      expect(statusJson.containsKey('message'), isFalse);
      expect(statusJson['status'], 'in_progress');
      expect(statusJson['details'] as List<Object?>, hasLength(4));

      final withMessage = record.copyWith(message: 'All green');
      expect(withMessage.toStatusResponseJson()['message'], 'All green');
    });

    test(
      'enforces unmodifiable details, typed copyWith, and readable toString',
      () {
        final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final later = DateTime.utc(2026, 12, 3, 12, 5, 0);
        final mutableInput = <TaskDetail>[
          const TaskDetail(
            name: 'suite-1',
            status: TaskStatus.inProgress,
            url: 'https://x/task-1/suite-1',
          ),
        ];
        final record = TaskRecord(
          uid: 'task-1',
          slug: 'flutter/flutter',
          branch: 'main',
          pr: 1,
          sha: 'abc123',
          status: TaskStatus.inProgress,
          message: 'initial',
          details: mutableInput,
          taskScheduled: false,
          callbackDelivered: false,
          createdAt: now,
          updatedAt: now,
          completedAt: later,
        );

        // Mutating original input list does not affect the record, and
        // `record.details` itself is unmodifiable.
        mutableInput.clear();
        expect(record.details, hasLength(1));
        expect(record.details.clear, throwsUnsupportedError);

        expect(
          record.toString(),
          allOf(
            contains('TaskRecord('),
            contains('task-1'),
            contains('in_progress'),
          ),
        );

        // copyWith updates and clears nullable fields cleanly.
        final cleared = record.copyWith(
          clearMessage: true,
          clearCompletedAt: true,
          taskScheduled: true,
          callbackDelivered: true,
          updatedAt: later,
        );
        expect(cleared.message, isNull);
        expect(cleared.completedAt, isNull);
        expect(cleared.taskScheduled, isTrue);
        expect(cleared.callbackDelivered, isTrue);
        expect(cleared.updatedAt, later);

        expect(
          () => record.copyWith(message: 'x', clearMessage: true),
          throwsArgumentError,
        );
        expect(
          () => record.copyWith(completedAt: later, clearCompletedAt: true),
          throwsArgumentError,
        );
      },
    );

    test('fromFirestoreMap rejects malformed fields', () {
      final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      final valid = TaskRecord.initialFromWebhook(
        const WebhookPayload(
          uid: 'uid-1',
          slug: 'flutter/flutter',
          branch: 'main',
          pr: 1,
          sha: 'abcdef',
        ),
        now: now,
        logUrlBuilder: (String u, String s) => 'https://x/$u/$s',
      ).toFirestoreMap();

      final invalidVariants = <Map<String, Object?>>[
        <String, Object?>{...valid, 'uid': ' uid-1 '},
        <String, Object?>{...valid, 'pr': -5},
        <String, Object?>{...valid, 'message': 42},
        <String, Object?>{...valid, 'details': 'not-a-list'},
        <String, Object?>{
          ...valid,
          'details': <Object?>['not-a-map'],
        },
        <String, Object?>{...valid, 'task_scheduled': 'yes'},
        <String, Object?>{...valid, 'callback_delivered': 1},
        <String, Object?>{...valid, 'created_at': 12345},
      ];
      for (final variant in invalidVariants) {
        expect(
          () => TaskRecord.fromFirestoreMap(variant),
          throwsFormatException,
        );
      }
    });

    test(
      'toCallbackDataJson serializes terminal tasks and rejects non-terminal',
      () {
        final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        const detail = TaskDetail(
          name: 'suite_1',
          status: TaskStatus.succeeded,
          url: 'https://example.run.app/logs/u1/suite_1',
        );
        TaskRecord make({
          TaskStatus status = TaskStatus.succeeded,
          String? message = 'Done.',
          List<TaskDetail> details = const <TaskDetail>[detail],
        }) => TaskRecord(
          uid: 'u1',
          slug: 'flutter/flutter',
          branch: 'main',
          pr: 1,
          sha: 'abc',
          status: status,
          message: message,
          details: details,
          taskScheduled: true,
          callbackDelivered: false,
          createdAt: now,
          updatedAt: now,
          completedAt: status.isTerminal ? now : null,
        );

        expect(make().toCallbackDataJson(), <String, Object?>{
          'uid': 'u1',
          'status': 'succeeded',
          'message': 'Done.',
          'details': <Map<String, Object>>[detail.toJson()],
        });

        final failed = make(
          status: TaskStatus.failed,
          message: null,
          details: const <TaskDetail>[],
        ).toCallbackDataJson();
        expect(failed.containsKey('message'), isFalse);
        expect(failed, <String, Object?>{
          'uid': 'u1',
          'status': 'failed',
          'details': const <Object>[],
        });

        for (final bad in <TaskRecord>[
          make(status: TaskStatus.inProgress),
          make(
            details: const <TaskDetail>[
              TaskDetail(
                name: 'suite_1',
                status: TaskStatus.inProgress,
                url: 'https://example.run.app/logs/u1/suite_1',
              ),
            ],
          ),
        ]) {
          expect(
            bad.toCallbackDataJson,
            throwsStateError,
            reason: 'status=${bad.status}, details=${bad.details}',
          );
        }
      },
    );
  });
}

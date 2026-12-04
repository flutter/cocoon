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

  group('WebhookPayload', () {
    test('parses valid v1 payload and ignores extra fields', () {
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

      for (final badUid in <String>[
        '',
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

      // Non-integer `pr` must be rejected.
      expect(
        () => WebhookPayload.fromClaims(<String, Object?>{
          'version': 'v1',
          'data': <String, Object?>{
            'uid': 'task-1',
            'slug': 'flutter/flutter',
            'branch': 'main',
            'pr': '42',
            'sha': 'abc',
          },
        }),
        throwsFormatException,
      );
    });
  });

  group('TaskRecord', () {
    test('round-trips Firestore map with DateTime and Timestamp', () {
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
      expect(TaskRecord.fromFirestoreMap(asMap), record);

      // Verify decoding Firestore `Timestamp` instances returned by the SDK.
      final withTimestamps = <String, Object?>{
        ...asMap,
        'created_at': firestore.Timestamp.fromDate(now),
        'updated_at': firestore.Timestamp.fromDate(now),
      };
      expect(TaskRecord.fromFirestoreMap(withTimestamps), record);

      // `toStatusResponseJson` omits `message` when null.
      final statusJson = record.toStatusResponseJson();
      expect(statusJson.containsKey('message'), isFalse);
      expect(statusJson['status'], 'in_progress');
      expect(statusJson['details'] as List<Object?>, hasLength(4));
    });
  });
}

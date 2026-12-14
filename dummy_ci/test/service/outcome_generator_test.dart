// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:test/test.dart';

void main() {
  group('OutcomeGenerator', () {
    test('covers all 6 terminal states with logically consistent terminal '
        'details and log URLs', () {
      const uid = 'task-123';
      String logUrlBuilder(String id, String testName) =>
          'https://dummy-ci.example.run.app/logs/$id/$testName';

      for (var statusIndex = 0; statusIndex < 6; statusIndex++) {
        final generator = OutcomeGenerator(
          random: _FixedSequenceRandom(<int>[statusIndex, 1]),
        );
        final outcome = generator.generate(
          uid: uid,
          logUrlBuilder: logUrlBuilder,
        );

        expect(outcome.status, TaskStatus.terminalValues[statusIndex]);
        expect(outcome.status.isTerminal, isTrue);
        expect(outcome.message, isNotEmpty);
        expect(outcome.details, hasLength(4));

        for (var i = 0; i < kDefaultMockTestSuites.length; i++) {
          final detail = outcome.details[i];
          final expectedName = kDefaultMockTestSuites[i];
          expect(detail.name, expectedName);
          expect(detail.status.isTerminal, isTrue);
          expect(detail.status, isNot(TaskStatus.inProgress));
          expect(detail.url, logUrlBuilder(uid, expectedName));
        }

        final detailStatuses = outcome.details
            .map((TaskDetail d) => d.status)
            .toList();
        switch (outcome.status) {
          case TaskStatus.succeeded:
            expect(detailStatuses, everyElement(TaskStatus.succeeded));
          case TaskStatus.failed:
            expect(detailStatuses, contains(TaskStatus.failed));
          case TaskStatus.infraFailure:
            expect(detailStatuses, contains(TaskStatus.infraFailure));
          case TaskStatus.cancelled:
            expect(detailStatuses, contains(TaskStatus.cancelled));
          case TaskStatus.neutral:
            expect(detailStatuses, contains(TaskStatus.neutral));
            expect(detailStatuses, isNot(contains(TaskStatus.failed)));
            expect(detailStatuses, isNot(contains(TaskStatus.infraFailure)));
          case TaskStatus.skipped:
            expect(detailStatuses, contains(TaskStatus.skipped));
            expect(detailStatuses, isNot(contains(TaskStatus.failed)));
            expect(detailStatuses, isNot(contains(TaskStatus.infraFailure)));
          case TaskStatus.inProgress:
            fail('Unexpected in_progress status');
        }
      }
    });

    test('cancelled and skipped counts equal total - affectedIndex', () {
      for (final statusIdx in <int>[3, 5]) {
        for (
          var affected = 0;
          affected < kDefaultMockTestSuites.length;
          affected++
        ) {
          final outcome =
              OutcomeGenerator(
                random: _FixedSequenceRandom(<int>[statusIdx, affected]),
              ).generate(
                uid: 'u1',
                logUrlBuilder: (String u, String s) => 'https://x/$u/$s',
              );
          final expected = kDefaultMockTestSuites.length - affected;
          expect(
            outcome.message,
            contains('$expected of ${kDefaultMockTestSuites.length}'),
          );
        }
      }
    });

    test('rejects empty suiteNames', () {
      expect(
        () => OutcomeGenerator().generate(
          uid: 'u1',
          logUrlBuilder: (String u, String s) => 'https://x/$u/$s',
          suiteNames: const <String>[],
        ),
        throwsArgumentError,
      );
    });
  });
}

final class _FixedSequenceRandom implements Random {
  _FixedSequenceRandom(this._values);

  final List<int> _values;
  int _index = 0;

  @override
  int nextInt(int max) => _values[_index++ % _values.length] % max;

  @override
  bool nextBool() => nextInt(2) == 1;

  @override
  double nextDouble() => nextInt(100) / 100.0;
}

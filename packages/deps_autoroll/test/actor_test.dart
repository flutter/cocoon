// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server_test/test_logging.dart';
import 'package:deps_autoroll/actor.dart';
import 'package:deps_autoroll/src/constants.dart';
import 'package:deps_autoroll/src/roll_models.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  DepsRollAction buildAction({
    required String streamId,
    required RollType rollType,
    required DepsRollState state,
  }) {
    return DepsRollAction(
      state: state,
      info: DepsRollInfo(rollType: rollType, streamId: streamId),
    );
  }

  group('DepsRollActor outline', () {
    test('passive observation states complete with performed=false', () async {
      final actor = DepsRollActor();
      final started = <String>[];
      final completed = <String>[];

      final report = await actor.performActions(
        <DepsRollAction>[
          buildAction(
            streamId: kCombinedRollStreamId,
            rollType: RollType.combined,
            state: DepsRollState.waitForGreenBaseCommit,
          ),
          buildAction(
            streamId: 'split-skia',
            rollType: RollType.split,
            state: DepsRollState.waitForPresubmit,
          ),
          buildAction(
            streamId: 'split-icu',
            rollType: RollType.split,
            state: DepsRollState.waitForMerge,
          ),
        ],
        onActionStarted: started.add,
        onActionCompleted: completed.add,
      );

      expect(report.hasErrors, isFalse);
      expect(report.results, hasLength(3));
      expect(report.results.every((r) => !r.performed && r.succeeded), isTrue);
      expect(started, isEmpty);
      expect(completed, isEmpty);
    });

    test('executes Phase 1 actions before Phase 2 regardless of input order and isolates per-stream errors', () async {
      final actor = DepsRollActor();
      final startedOrder = <String>[];
      final completedOrder = <String>[];

      final report = await actor.performActions(
        <DepsRollAction>[
          buildAction(
            streamId: kCombinedRollStreamId,
            rollType: RollType.combined,
            state: DepsRollState.createRollPr,
          ),
          buildAction(
            streamId: 'split-skia',
            rollType: RollType.split,
            state: DepsRollState.addAutosubmit,
          ),
          buildAction(
            streamId: 'split-icu',
            rollType: RollType.split,
            state: DepsRollState.waitForPresubmit,
          ),
          buildAction(
            streamId: 'split-dart-sdk',
            rollType: RollType.split,
            state: DepsRollState.rerunFailedChecks,
          ),
        ],
        onActionStarted: startedOrder.add,
        onActionCompleted: completedOrder.add,
      );

      // Phase 1 streams (split-skia, split-icu, split-dart-sdk) run before
      // Phase 2 (combined).
      expect(report.results.map((r) => r.streamId).toList(), <String>[
        'split-skia',
        'split-icu',
        'split-dart-sdk',
        'combined',
      ]);
      expect(startedOrder, <String>[
        'split-skia',
        'split-dart-sdk',
        'combined',
      ]);
      expect(completedOrder, equals(startedOrder));

      // Passive split-icu succeeded despite unimplemented sibling streams.
      final icuResult = report.results.singleWhere(
        (r) => r.streamId == 'split-icu',
      );
      expect(icuResult.succeeded, isTrue);
      expect(icuResult.performed, isFalse);

      expect(report.failedResults, hasLength(3));
      for (final failed in report.failedResults) {
        expect(
          failed.error,
          anyOf(isA<UnimplementedError>(), isA<StateError>(), isA<Exception>()),
        );
        expect(failed.performed, isFalse);
      }
    });
  });
}

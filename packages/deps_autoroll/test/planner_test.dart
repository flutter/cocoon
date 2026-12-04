// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server_test/test_logging.dart';
import 'package:deps_autoroll/planner.dart';
import 'package:deps_autoroll/src/config_provider.dart';
import 'package:deps_autoroll/src/constants.dart';
import 'package:deps_autoroll/src/roll_models.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  group('planDepsRollActions outline', () {
    test('returns empty DepsRollPlan propagating skipAutosubmit', () async {
      final plan = await planDepsRollActions(
        config: const DepsAutorollConfig(
          enabledDependencies: <String>['skia'],
          skipAutosubmit: true,
        ),
      );

      expect(plan.actions, isEmpty);
      expect(plan.combinedAction, isNull);
      expect(plan.splitActions, isEmpty);
      expect(plan.blockedNotifications, isEmpty);
      expect(plan.activeNotification, isNull);
      expect(plan.skipAutosubmit, isTrue);
    });

    test('DepsRollPlan exposes combinedAction, splitActions, and alerts', () {
      const combined = DepsRollAction(
        state: DepsRollState.waitForPresubmit,
        info: DepsRollInfo(
          rollType: RollType.combined,
          streamId: kCombinedRollStreamId,
          prNumber: 101,
        ),
      );
      final split = DepsRollAction(
        state: DepsRollState.markFailedAndAbandon,
        info: DepsRollInfo(
          rollType: RollType.split,
          streamId: splitStreamIdForDep('skia'),
          prNumber: 102,
        ),
        notification: const RollNotification(
          message: 'Action alert',
          key: 'failed-split-skia-102',
        ),
      );
      final plan = DepsRollPlan(
        actions: <DepsRollAction>[combined, split],
        blockedNotifications: const <RollNotification>[
          RollNotification(message: 'Standing alert', key: 'standing-1'),
        ],
      );

      expect(plan.combinedAction, same(combined));
      expect(plan.splitActions, <DepsRollAction>[split]);
      expect(plan.activeNotification?.message, 'Action alert');
    });
  });
}

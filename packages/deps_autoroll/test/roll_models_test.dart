// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server_test/test_logging.dart';
import 'package:deps_autoroll/src/constants.dart';
import 'package:deps_autoroll/src/exceptions.dart';
import 'package:deps_autoroll/src/roll_models.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  const skiaFrom = 'aaaa000000001111111122222222333333334444';
  const skiaTo = 'bbbb000000001111111122222222333333334444';

  group('Constants, exceptions & roll_models', () {
    test('split stream, branch helpers, and notification keys match spec', () {
      expect(kDepsAutorollBotAuthor, 'engine-flutter-autoroll');
      expect(kCombinedRollStreamId, 'combined');
      expect(kCombinedRollBranch, 'deps-roll/combined');
      expect(kDefaultRollPrLabels, <String>['engine', 'CICD']);
      expect(kAutosubmitLabel, 'autosubmit');
      expect(kMaxDeflakeRetries, 2);
      expect(kActorErrorNotificationKey, 'actor-error');
      expect(kLoopErrorNotificationKey, 'loop-error');
      expect(kDaemonFatalNotificationKey, 'daemon-fatal');
      expect(splitStreamIdForDep('skia'), 'split-skia');
      expect(splitBranchForDep('skia'), 'deps-roll/split-skia');
    });

    test('RollException and ProcessCancelledException format messages', () {
      const rollErr = RollException('sync failed');
      const cancelledErr = ProcessCancelledException('SIGTERM');
      expect(rollErr.toString(), 'RollException: sync failed');
      expect(cancelledErr, isA<RollException>());
      expect(cancelledErr.toString(), 'ProcessCancelledException: SIGTERM');
    });

    test('RollType and AbandonReason parse and format trailer values', () {
      expect(RollType.combined.trailerValue, 'COMBINED');
      expect(RollType.split.trailerValue, 'SPLIT');
      expect(RollType.tryParseTrailer('COMBINED'), RollType.combined);
      expect(RollType.tryParseTrailer(' SPLIT '), RollType.split);
      expect(RollType.tryParseTrailer('UNKNOWN'), isNull);

      expect(AbandonReason.presubmitFailure.trailerValue, 'PRESUBMIT_FAILURE');
      expect(AbandonReason.conflict.trailerValue, 'CONFLICT');
      expect(AbandonReason.manual.trailerValue, 'MANUAL');
      expect(AbandonReason.presubmitFailure.isBenign, isFalse);
      expect(AbandonReason.conflict.isBenign, isTrue);
      expect(AbandonReason.manual.isBenign, isTrue);
      expect(
        AbandonReason.tryParseTrailer('PRESUBMIT_FAILURE'),
        AbandonReason.presubmitFailure,
      );
      expect(AbandonReason.tryParseTrailer('CONFLICT'), AbandonReason.conflict);
      expect(AbandonReason.tryParseTrailer('MANUAL'), AbandonReason.manual);
      expect(AbandonReason.tryParseTrailer('OTHER'), isNull);
    });

    test('value equality and copyWith work on roll_models', () {
      const range1 = RolledDependencyRange(
        depName: 'skia',
        fromRevision: skiaFrom,
        toRevision: skiaTo,
      );
      const range2 = RolledDependencyRange(
        depName: 'skia',
        fromRevision: skiaFrom,
        toRevision: skiaTo,
      );
      expect(range1, equals(range2));
      expect(range1.hashCode, equals(range2.hashCode));
      expect(range1.toString(), 'skia:$skiaFrom..$skiaTo');

      const info = DepsRollInfo(
        rollType: RollType.split,
        streamId: 'split-skia',
        rolledDependencies: <RolledDependencyRange>[range1],
      );
      expect(info.branchName, 'deps-roll/split-skia');
      final updatedInfo = info.copyWith(
        prNumber: 42,
        deflakeAttemptCount: 1,
        failedChecks: const <String>['Linux engine_build'],
      );
      expect(updatedInfo.prNumber, 42);
      expect(updatedInfo.deflakeAttemptCount, 1);
      expect(updatedInfo.failedChecks, <String>['Linux engine_build']);

      const notif1 = RollNotification(
        key: 'fail-42',
        message: 'Roll failed',
        longMessage: 'Details',
      );
      const notif2 = RollNotification(
        key: 'fail-42',
        message: 'Roll failed',
        longMessage: 'Details',
      );
      expect(notif1, equals(notif2));
      expect(notif1.hashCode, equals(notif2.hashCode));

      final action = DepsRollAction(
        state: DepsRollState.markFailedAndAbandon,
        info: updatedInfo,
        progress: 'Abandoning PR #42',
        notification: notif1,
      );
      expect(action.state, DepsRollState.markFailedAndAbandon);
      expect(action.notification, notif1);
      expect(action.abandonComment, isNull);
      expect(action.toString(), contains('abandonComment: null'));
    });

    test('DepsRollAction carries an optional abandonComment', () {
      const action = DepsRollAction(
        state: DepsRollState.abandonRoll,
        info: DepsRollInfo(
          rollType: RollType.combined,
          streamId: kCombinedRollStreamId,
          prNumber: 20,
        ),
        abandonComment: 'Closing this roll PR: it is superseded by #25.',
      );

      expect(
        action.abandonComment,
        'Closing this roll PR: it is superseded by #25.',
      );
      expect(
        action.toString(),
        contains(
          'abandonComment: Closing this roll PR: it is superseded by #25.',
        ),
      );
    });

    test('DepsRollState only has states the Planner plans', () {
      expect(DepsRollState.values.map((state) => state.name), <String>[
        'waitForGreenBaseCommit',
        'createRollPr',
        'waitForPresubmit',
        'rerunFailedChecks',
        'splitCombinedRoll',
        'markFailedAndAbandon',
        'abandonRoll',
        'addAutosubmit',
        'waitForMerge',
        'paused',
      ]);
    });
  });
}

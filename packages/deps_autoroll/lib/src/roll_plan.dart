// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:meta/meta.dart';

import 'roll_models.dart';

/// The Planner's output for one unpaused loop tick: the action to take on each
/// roll stream that has something to do, standing alerts, and the state those
/// decisions were based on (shown on the status dashboard).
///
/// The plan only describes work; `DepsRollActor` performs it.
@immutable
class const DepsRollPlan({
  /// What to do this tick: one action per open roll PR stream, and one per roll
  /// to be started. Streams with nothing to do have no action.
  required final List<DepsRollAction> actions,

  /// Standing alerts for blocked enabled dependencies.
  final List<RollNotification> blockedNotifications =
      const <RollNotification>[],

  /// Whether adding the `autosubmit` label after presubmit checks pass is
  /// skipped for this tick.
  final bool skipAutosubmit = false,

  /// Revisions pinned in the `DEPS` file on this tick, keyed by dependency
  /// name.
  final Map<String, String> revisionsInDepsFile = const <String, String>{},

  /// Latest valid upstream revisions resolved on this tick, keyed by
  /// dependency name.
  final Map<String, String> latestRevisions = const <String, String>{},
}) {
  // TODO(chingjun): Add dashboard-facing recentPullRequests and dependencyHealth fields.

  /// The alert to surface this tick: one raised by an action (it happens once)
  /// before a standing blocked alert (it repeats).
  RollNotification? get activeNotification =>
      actions.map((action) => action.notification).nonNulls.firstOrNull ??
      blockedNotifications.firstOrNull;

  /// The planned action for the combined roll stream, or `null` if the
  /// combined stream has nothing to do this tick.
  DepsRollAction? get combinedAction {
    for (final action in actions) {
      if (action.info.rollType == RollType.combined) {
        return action;
      }
    }
    return null;
  }

  /// Planned actions for the split roll streams.
  List<DepsRollAction> get splitActions => List<DepsRollAction>.unmodifiable(
    actions.where((a) => a.info.rollType == RollType.split),
  );
}

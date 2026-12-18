// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:meta/meta.dart';

import 'constants.dart';

/// Distinguishes the single combined roll stream from per-dependency split
/// roll streams.
enum RollType {
  /// Rolls all currently healthy dependencies together in a single PR.
  combined,

  /// Rolls a single unhealthy dependency in an isolated PR.
  split;

  /// Canonical string value stored in the `ROLL_TYPE` PR body trailer.
  String get trailerValue => this == RollType.combined ? 'COMBINED' : 'SPLIT';

  /// Parses [raw] into a [RollType], or returns `null` if [raw] is not a
  /// recognized `ROLL_TYPE` trailer value.
  static RollType? tryParseTrailer(String raw) {
    switch (raw.trim()) {
      case 'COMBINED':
        return RollType.combined;
      case 'SPLIT':
        return RollType.split;
      default:
        return null;
    }
  }
}

/// Reason why a roll pull request was closed without merging.
enum AbandonReason {
  /// The roll PR failed LUCI presubmit checks after exhausting deflake retries.
  presubmitFailure,

  /// The roll PR encountered a merge conflict or was rejected by the merge
  /// queue due to a conflicting commit on `master`.
  conflict,

  /// The roll PR was manually closed by an operator.
  manual;

  /// Canonical string value stored in the `ABANDON_REASON` PR body trailer.
  String get trailerValue {
    switch (this) {
      case AbandonReason.presubmitFailure:
        return 'PRESUBMIT_FAILURE';
      case AbandonReason.conflict:
        return 'CONFLICT';
      case AbandonReason.manual:
        return 'MANUAL';
    }
  }

  /// Whether this abandonment was caused by an external conflict or manual
  /// intervention rather than a presubmit test failure.
  bool get isBenign =>
      this == AbandonReason.conflict || this == AbandonReason.manual;

  /// Parses [raw] into an [AbandonReason], or returns `null` if [raw] is not a
  /// recognized `ABANDON_REASON` trailer value.
  static AbandonReason? tryParseTrailer(String raw) {
    switch (raw.trim()) {
      case 'PRESUBMIT_FAILURE':
        return AbandonReason.presubmitFailure;
      case 'CONFLICT':
        return AbandonReason.conflict;
      case 'MANUAL':
        return AbandonReason.manual;
      default:
        return null;
    }
  }
}

/// States of a dependency roll stream in the Planner–Actor loop.
///
/// Every value is something the Planner asks the Actor to do (or to wait for)
/// on a stream this tick, or `paused` when the loop skips planning because
/// operator configuration paused all rolling. A stream with nothing to do gets
/// no action at all.
enum DepsRollState {
  /// Waiting for a commit on master at or after the latest DEPS change to turn
  /// green on the Flutter dashboard.
  waitForGreenBaseCommit,

  /// Ready to sync the local checkout, commit updates, push the branch, and
  /// open a new roll PR.
  createRollPr,

  /// Waiting for LUCI presubmit checks on the open roll PR to complete.
  waitForPresubmit,

  /// Triggering an in-place rerun of failed LUCI presubmit checks via Cocoon.
  rerunFailedChecks,

  /// Closing a failed roll PR of 2+ dependencies (normally the combined roll)
  /// so each of them can be isolated in its own split roll.
  splitCombinedRoll,

  /// Closing a failed single-dependency roll PR after exhausting deflake
  /// retries and emitting a failure alert.
  markFailedAndAbandon,

  /// Closing a roll PR that cannot land (a merge conflict) or that a newer
  /// open PR on the same stream supersedes, with `ABANDON_REASON=CONFLICT`, so
  /// prior dependency health is preserved.
  abandonRoll,

  /// Adding the `autosubmit` label after all LUCI presubmit checks pass.
  addAutosubmit,

  /// Waiting for Cocoon's `auto_submit` bot and the GitHub Merge Queue to land
  /// the PR.
  waitForMerge,

  /// Rolling is globally paused via runtime operator configuration.
  paused,
}

/// Revision range (`<fromRevision>..<toRevision>`) for a single dependency in a
/// roll pull request.
@immutable
class const RolledDependencyRange({
  /// Canonical dependency name (e.g., `'skia'`, `'fuchsia-linux-sdk'`).
  required final String depName,

  /// Full revision before the roll (40-char Git SHA or full CIPD instance ID).
  required final String fromRevision,

  /// Full revision rolled to (40-char Git SHA or full CIPD instance ID).
  required final String toRevision,
}) {
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RolledDependencyRange &&
          other.depName == depName &&
          other.fromRevision == fromRevision &&
          other.toRevision == toRevision;

  @override
  int get hashCode => Object.hash(depName, fromRevision, toRevision);

  @override
  String toString() => '$depName:$fromRevision..$toRevision';
}

/// Metadata describing an active or planned dependency roll stream.
@immutable
class const DepsRollInfo({
  /// Whether this stream is the combined roll or an isolated split roll.
  required final RollType rollType,

  /// Unique stream identifier (e.g., `'combined'` or `'split-skia'`).
  final String streamId = kCombinedRollStreamId,

  /// GitHub pull request number if an open or completed PR is associated with
  /// this stream.
  final int? prNumber,

  /// URL of the GitHub pull request, if any.
  final String? prUrl,

  /// Full markdown description body of the GitHub pull request, if any.
  final String? prBody,

  /// Head Git commit SHA of the pull request branch, if any.
  final String? commitSha,

  /// Green `master` commit SHA to branch from when creating a new roll PR, if
  /// any.
  final String? baseCommitSha,

  /// Dependency revision ranges rolled in this stream.
  final List<RolledDependencyRange> rolledDependencies =
      const <RolledDependencyRange>[],

  /// Number of in-place presubmit deflake reruns already performed on this PR.
  final int deflakeAttemptCount = 0,

  /// Human-readable summary of LUCI presubmit progress.
  final String? presubmitSummary,

  /// Names of failed LUCI presubmit check runs on the current attempt.
  final List<String> failedChecks = const <String>[],

  /// Optional LUCI build log URLs keyed by failed presubmit check name.
  final Map<String, String> failedCheckUrls = const <String, String>{},
}) {
  /// Deterministic Git branch name for this roll stream on `flutter/flutter`.
  String get branchName {
    if (rollType == RollType.combined) {
      return kCombinedRollBranch;
    }
    if (streamId.startsWith(kSplitRollStreamPrefix)) {
      final depName = streamId.substring(kSplitRollStreamPrefix.length);
      return splitBranchForDep(depName);
    }
    return splitBranchForDep(streamId);
  }

  /// Returns a copy of this [DepsRollInfo] with the specified fields replaced.
  DepsRollInfo copyWith({
    RollType? rollType,
    String? streamId,
    int? prNumber,
    String? prUrl,
    String? prBody,
    String? commitSha,
    String? baseCommitSha,
    List<RolledDependencyRange>? rolledDependencies,
    int? deflakeAttemptCount,
    String? presubmitSummary,
    List<String>? failedChecks,
    Map<String, String>? failedCheckUrls,
  }) {
    return DepsRollInfo(
      rollType: rollType ?? this.rollType,
      streamId: streamId ?? this.streamId,
      prNumber: prNumber ?? this.prNumber,
      prUrl: prUrl ?? this.prUrl,
      prBody: prBody ?? this.prBody,
      commitSha: commitSha ?? this.commitSha,
      baseCommitSha: baseCommitSha ?? this.baseCommitSha,
      rolledDependencies: rolledDependencies ?? this.rolledDependencies,
      deflakeAttemptCount: deflakeAttemptCount ?? this.deflakeAttemptCount,
      presubmitSummary: presubmitSummary ?? this.presubmitSummary,
      failedChecks: failedChecks ?? this.failedChecks,
      failedCheckUrls: failedCheckUrls ?? this.failedCheckUrls,
    );
  }

  @override
  String toString() =>
      'DepsRollInfo(rollType: $rollType, streamId: $streamId, '
      'prNumber: $prNumber, commitSha: $commitSha, '
      'baseCommitSha: $baseCommitSha, '
      'rolledDependencies: $rolledDependencies, '
      'deflakeAttemptCount: $deflakeAttemptCount, '
      'presubmitSummary: $presubmitSummary, failedChecks: $failedChecks)';
}

/// Alert notification emitted when a roll stream requires operator attention.
@immutable
class const RollNotification({
  /// Deduplication key identifying this notification instance.
  required final String key,

  /// Short one-line summary of the alert.
  required final String message,

  /// Optional multi-line diagnostic details (e.g., failed LUCI builders).
  final String? longMessage,
}) {
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RollNotification &&
          other.key == key &&
          other.message == message &&
          other.longMessage == longMessage;

  @override
  int get hashCode => Object.hash(key, message, longMessage);

  @override
  String toString() =>
      'RollNotification(key: $key, message: $message, longMessage: $longMessage)';
}

/// Planned state and action to take for a single roll stream on the current
/// loop tick.
@immutable
class const DepsRollAction({
  /// Target state and action for the stream.
  required final DepsRollState state,

  /// Roll stream metadata associated with this action.
  required final DepsRollInfo info,

  /// Optional human-readable progress message for timeline reporting.
  final String? progress,

  /// Optional alert notification to emit on this transition.
  final RollNotification? notification,

  /// Comment to post when [state] is [DepsRollState.abandonRoll]; `null` for
  /// the default merge-conflict comment.
  final String? abandonComment,
}) {
  @override
  String toString() =>
      'DepsRollAction(state: $state, info: $info, progress: $progress, '
      'notification: $notification, abandonComment: $abandonComment)';
}

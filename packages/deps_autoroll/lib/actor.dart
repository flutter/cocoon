// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server/logging.dart';
import 'package:meta/meta.dart';

import 'src/constants.dart';
import 'src/exceptions.dart';
import 'src/roll_models.dart';

/// Callback invoked when the Actor updates the progress message of a roll
/// stream.
typedef StreamProgressCallback = void Function(
  String streamId,
  String progress,
);

/// Outcome of executing (or skipping) a [DepsRollAction] for a single roll
/// stream.
@immutable
class const ActorStreamResult({
  /// Identifier of the roll stream (e.g., `'combined'` or `'split-skia'`).
  required final String streamId,

  /// Planned state that was evaluated for this stream.
  required final DepsRollState state,

  /// Whether a state-mutating side effect was executed for this stream.
  required final bool performed,

  /// Exception caught while executing the action for this stream, or `null` if
  /// execution succeeded.
  final Object? error,

  /// Stack trace associated with [error], if any.
  final StackTrace? stackTrace,
}) {
  /// Whether this stream's action completed without throwing an error.
  bool get succeeded => error == null;

  @override
  String toString() =>
      'ActorStreamResult(streamId: $streamId, state: $state, '
      'performed: $performed, '
      'succeeded: $succeeded, error: $error)';
}

/// Aggregated report of all stream results from a single Actor tick.
@immutable
class ActorExecutionReport {
  /// Creates an [ActorExecutionReport].
  ActorExecutionReport({required List<ActorStreamResult> results})
    : results = List<ActorStreamResult>.unmodifiable(results);

  /// Per-stream execution results in the order they were processed.
  final List<ActorStreamResult> results;

  /// Whether any stream encountered an error during execution.
  bool get hasErrors => results.any((r) => !r.succeeded);

  /// Subset of [results] where [ActorStreamResult.succeeded] is `false`.
  List<ActorStreamResult> get failedResults =>
      results.where((r) => !r.succeeded).toList();

  @override
  String toString() =>
      'ActorExecutionReport(results: ${results.length}, '
      'failed: ${failedResults.length})';
}

/// Executes planned [DepsRollAction] items in two phases:
///
/// 1. **Phase 1 (Fast API Actions)**: Executes all non-checkout actions first
///    so they are never blocked behind slow local checkout syncs.
/// 2. **Phase 2 (Sequential Local Checkout Actions)**: Executes all
///    [DepsRollState.createRollPr] actions sequentially on the shared local
///    `flutter/flutter` checkout.
class DepsRollActor {
  /// Creates a [DepsRollActor].
  DepsRollActor({
    String? botUsername,
    this.targetOwner = 'flutter',
    this.targetRepo = 'flutter',
    String? sourceOwner,
    String? sourceRepo,
    this.visibilityPollInterval = const Duration(seconds: 2),
    this.maxVisibilityPollAttempts = 15,
    Future<void> Function(Duration)? delayFn,
  }) : botUsername = _resolveBotUsername(botUsername, kDepsAutorollBotAuthor),
       sourceOwner = resolveSourceRepository(
         botUsername: _resolveBotUsername(botUsername, kDepsAutorollBotAuthor),
         targetRepo: targetRepo,
         explicitSourceOwner: sourceOwner,
         explicitSourceRepo: sourceRepo,
       ).sourceOwner,
       sourceRepo = resolveSourceRepository(
         botUsername: _resolveBotUsername(botUsername, kDepsAutorollBotAuthor),
         targetRepo: targetRepo,
         explicitSourceOwner: sourceOwner,
         explicitSourceRepo: sourceRepo,
       ).sourceRepo,
       _delayFn = delayFn ?? Future<void>.delayed;

  /// GitHub username of the bot account authoring roll commits and PRs.
  final String botUsername;

  /// GitHub owner of the target repository where pull requests are opened.
  final String targetOwner;

  /// GitHub name of the target repository where pull requests are opened.
  final String targetRepo;

  /// GitHub owner of the source repository/fork to push roll branches to.
  final String sourceOwner;

  /// GitHub repository name of the source repository/fork to push roll branches
  /// to.
  final String sourceRepo;

  /// HTTPS GitHub URL used when pushing roll branches.
  String get pushRemoteUrl => 'https://github.com/$sourceOwner/$sourceRepo.git';

  /// Delay interval between post-mutation visibility poll attempts.
  final Duration visibilityPollInterval;

  /// Maximum number of visibility poll attempts before logging a warning.
  final int maxVisibilityPollAttempts;

  final Future<void> Function(Duration) _delayFn;

  /// Executes [actions] in two phases (fast API actions first, sequential local
  /// checkout `createRollPr` actions second) and returns an
  /// [ActorExecutionReport].
  Future<ActorExecutionReport> performActions(
    List<DepsRollAction> actions, {
    StreamProgressCallback? onProgress,
    void Function(String streamId)? onActionStarted,
    void Function(String streamId)? onActionCompleted,
  }) async {
    final phase1Actions = actions
        .where((a) => a.state != DepsRollState.createRollPr)
        .toList();
    final phase2Actions = actions
        .where((a) => a.state == DepsRollState.createRollPr)
        .toList();

    final mutatingPhase1Count = phase1Actions
        .where(_isMutatingPhase1State)
        .length;
    if (mutatingPhase1Count > 0 || phase2Actions.isNotEmpty) {
      log.info(
        '[actor] Executing $mutatingPhase1Count Phase 1 API mutation(s) '
        '(${phase1Actions.length - mutatingPhase1Count} passive stream(s)) '
        'and ${phase2Actions.length} Phase 2 local checkout roll(s).',
      );
    } else if (actions.isEmpty) {
      log.debug('[actor] No stream has an action this tick.');
    } else {
      log.debug(
        '[actor] All ${phase1Actions.length} stream(s) are in passive '
        'observation states; zero Actor mutations needed.',
      );
    }

    final results = <ActorStreamResult>[];

    // Phase 1: Fast API actions and passive no-op states.
    for (final action in phase1Actions) {
      if (_isCancelled) {
        break;
      }
      final isMutating = _isMutatingPhase1State(action);
      final streamId = action.info.streamId;
      if (isMutating) {
        onActionStarted?.call(streamId);
      }
      try {
        results.add(
          await _executeIsolated(
            action,
            () => _performPhase1Action(action, onProgress: onProgress),
          ),
        );
      } finally {
        if (isMutating) {
          onActionCompleted?.call(streamId);
        }
      }
    }

    // Phase 2: Sequential local checkout PR creations.
    for (final action in phase2Actions) {
      if (_isCancelled) {
        break;
      }
      final streamId = action.info.streamId;
      onActionStarted?.call(streamId);
      try {
        results.add(
          await _executeIsolated(
            action,
            () => _performCreateRollPr(action, onProgress: onProgress),
          ),
        );
      } finally {
        onActionCompleted?.call(streamId);
      }
    }

    return ActorExecutionReport(results: results);
  }

  static bool _isMutatingPhase1State(DepsRollAction action) {
    return switch (action.state) {
      DepsRollState.rerunFailedChecks ||
      DepsRollState.addAutosubmit ||
      DepsRollState.splitCombinedRoll ||
      DepsRollState.markFailedAndAbandon ||
      DepsRollState.abandonRoll => true,
      _ => false,
    };
  }

  Future<ActorStreamResult> _executeIsolated(
    DepsRollAction action,
    Future<ActorStreamResult> Function() runner,
  ) async {
    final stopwatch = Stopwatch()..start();
    try {
      final result = await runner();
      stopwatch.stop();
      if (result.performed) {
        log.info(
          '[actor] [${action.info.streamId}] Completed ${action.state.name} in '
          '${stopwatch.elapsedMilliseconds}ms.',
        );
      }
      return result;
    } on Object catch (e, stackTrace) {
      stopwatch.stop();
      if (!_logIfCancelledOnShutdown(
        action,
        e,
        stackTrace,
        stopwatch.elapsedMilliseconds,
      )) {
        log.error(
          '[${action.info.streamId}] Actor action ${action.state} failed after '
          '${stopwatch.elapsedMilliseconds}ms',
          e,
          stackTrace,
        );
      }
      return ActorStreamResult(
        streamId: action.info.streamId,
        state: action.state,
        performed: false,
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<ActorStreamResult> _performRerunFailedChecks(
    DepsRollAction action, {
    StreamProgressCallback? onProgress,
  }) async {
    // TODO(chingjun): rerunFailedChecks: request a Cocoon rerun; poll until visible.
    if (action.info.streamId.isEmpty) {
      _requireCommitSha(action);
    }
    throw UnimplementedError('rerunFailedChecks is not implemented yet.');
  }

  Future<ActorStreamResult> _performPhase1Action(
    DepsRollAction action, {
    StreamProgressCallback? onProgress,
  }) async {
    final streamId = action.info.streamId;
    switch (action.state) {
      case DepsRollState.rerunFailedChecks:
        return _performRerunFailedChecks(action, onProgress: onProgress);

      case DepsRollState.addAutosubmit:
        return _performAddAutosubmit(action, onProgress: onProgress);

      case DepsRollState.splitCombinedRoll:
      case DepsRollState.markFailedAndAbandon:
      case DepsRollState.abandonRoll:
        return _performAbandonAction(action, onProgress: onProgress);

      case DepsRollState.waitForGreenBaseCommit:
      case DepsRollState.waitForPresubmit:
      case DepsRollState.waitForMerge:
      case DepsRollState.paused:
      case DepsRollState.createRollPr:
        return ActorStreamResult(
          streamId: streamId,
          state: action.state,
          performed: false,
        );
    }
  }

  static const String _conflictAbandonComment =
      'Closing roll PR due to merge conflict on DEPS; will recreate on top of '
      'master.';

  static int _requirePrNumber(DepsRollAction action) {
    final prNumber = action.info.prNumber;
    if (prNumber == null) {
      throw RollException(
        'Action ${action.state} on stream "${action.info.streamId}" requires '
        'a non-null prNumber.',
      );
    }
    return prNumber;
  }

  static String _requireCommitSha(DepsRollAction action) {
    final commitSha = action.info.commitSha;
    if (commitSha == null || commitSha.trim().isEmpty) {
      throw RollException(
        'Action ${action.state} on stream "${action.info.streamId}" requires '
        'a non-empty commitSha.',
      );
    }
    return commitSha;
  }

  Future<ActorStreamResult> _performAddAutosubmit(
    DepsRollAction action, {
    StreamProgressCallback? onProgress,
  }) async {
    // TODO(chingjun): addAutosubmit: add the label, then record AUTOSUBMIT_REQUESTED=true.
    throw UnimplementedError('addAutosubmit is not implemented yet.');
  }

  Future<ActorStreamResult> _performAbandonAction(
    DepsRollAction action, {
    StreamProgressCallback? onProgress,
  }) async {
    // TODO(chingjun): splitCombinedRoll / markFailedAndAbandon / abandonRoll: close with ABANDON_REASON + comment.
    final prNum = _requirePrNumber(action);
    final sha = _requireCommitSha(action);
    throw UnimplementedError(
      '${action.state.name} on PR #$prNum ($sha, $_conflictAbandonComment) is '
      'not implemented yet.',
    );
  }

  /// Resolves the effective GitHub source repository (`sourceOwner` and
  /// `sourceRepo`) for pushing roll branches and opening pull requests.
  static ({String sourceOwner, String sourceRepo}) resolveSourceRepository({
    required String botUsername,
    required String targetRepo,
    String? explicitSourceOwner,
    String? explicitSourceRepo,
  }) {
    return (
      sourceOwner: _resolveNonEmpty(explicitSourceOwner, botUsername),
      sourceRepo: _resolveNonEmpty(explicitSourceRepo, targetRepo.trim()),
    );
  }

  static String _resolveBotUsername(String? explicit, String fallback) {
    final trimmed = explicit?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      return trimmed;
    }
    final trimmedFallback = fallback.trim();
    return trimmedFallback.isNotEmpty
        ? trimmedFallback
        : kDepsAutorollBotAuthor;
  }

  static String _resolveNonEmpty(String? explicit, String fallback) {
    final trimmed = explicit?.trim();
    return (trimmed != null && trimmed.isNotEmpty) ? trimmed : fallback;
  }

  Future<ActorStreamResult> _performCreateRollPr(
    DepsRollAction action, {
    StreamProgressCallback? onProgress,
  }) async {
    // TODO(chingjun): createRollPr: execute local dependency roll updates with combined-roll fallback.
    // TODO(chingjun): createRollPr: reset to base commit, push to pushRemoteUrl, open PR, add labels, poll until visible.
    throw UnimplementedError(
      'createRollPr for ${action.info.streamId} ($pushRemoteUrl) is '
      'not implemented yet.',
    );
  }

  /// Polls [fetch] until [predicate] returns `true` or
  /// [maxVisibilityPollAttempts] is exhausted.
  @visibleForTesting
  Future<T?> pollUntilVisibleForTest<T>({
    required String streamId,
    required String description,
    required Future<T?> Function() fetch,
    required bool Function(T value) predicate,
  }) => _pollUntilVisible<T>(
    streamId: streamId,
    description: description,
    fetch: fetch,
    predicate: predicate,
  );

  Future<T?> _pollUntilVisible<T>({
    required String streamId,
    required String description,
    required Future<T?> Function() fetch,
    required bool Function(T value) predicate,
  }) async {
    if (maxVisibilityPollAttempts <= 0) {
      return null;
    }
    final pollStopwatch = Stopwatch()..start();
    for (var attempt = 1; attempt <= maxVisibilityPollAttempts; attempt++) {
      _checkPollCancelled(description);
      try {
        final value = await fetch();
        if (value != null && predicate(value)) {
          pollStopwatch.stop();
          log.debug(
            '[$streamId] Visibility confirmed for $description on attempt '
            '$attempt/$maxVisibilityPollAttempts '
            '(${pollStopwatch.elapsedMilliseconds}ms).',
          );
          return value;
        }
      } on Exception catch (e) {
        log.warn(
          '[$streamId] Visibility poll attempt $attempt/'
          '$maxVisibilityPollAttempts for $description failed: $e',
        );
      }
      if (attempt < maxVisibilityPollAttempts) {
        await _delayBetweenPolls();
      }
    }
    pollStopwatch.stop();
    log.warn(
      '[$streamId] Visibility polling timed out after '
      '$maxVisibilityPollAttempts attempts '
      '(${pollStopwatch.elapsedMilliseconds}ms) waiting for $description.',
    );
    return null;
  }

  // TODO(chingjun): Honor shutdown cancellation between actions and while polling.
  bool get _isCancelled => false;

  bool _logIfCancelledOnShutdown(
    DepsRollAction action,
    Object error,
    StackTrace stackTrace,
    int elapsedMs,
  ) {
    return false;
  }

  void _checkPollCancelled(String description) {}

  Future<void> _delayBetweenPolls() => _delayFn(visibilityPollInterval);
}

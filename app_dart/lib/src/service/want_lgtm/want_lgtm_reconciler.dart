// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart';
import 'package:meta/meta.dart';

import '../../model/firestore/want_lgtm_state.dart';
import '../../service/config.dart';
import '../../service/firestore.dart';
import 'want_lgtm_check_writer.dart';
import 'want_lgtm_evaluator.dart';
import 'want_lgtm_graphql.dart';
import 'want_lgtm_models.dart';
import 'want_lgtm_parser.dart';

/// Result returned from [WantLgtmReconciler.reconcilePullRequest].
@immutable
sealed class WantLgtmReconcileResult {
  const WantLgtmReconcileResult();
}

/// The pull request review state was successfully reconciled and updated.
final class WantLgtmReconcileSuccess extends WantLgtmReconcileResult {
  const WantLgtmReconcileSuccess({required this.verdict, required this.state});

  final WantLgtmVerdict verdict;
  final WantLgtmState state;
}

/// Reconciliation was skipped (e.g. rollout flag disabled or PR closed).
final class WantLgtmReconcileSkipped extends WantLgtmReconcileResult {
  const WantLgtmReconcileSkipped({required this.reason});

  final String reason;
}

/// A stateless neutral check run was posted for a pull request without a
/// WANT_LGTM directive in a repository where WANT_LGTM is required.
final class WantLgtmReconcileNeutral extends WantLgtmReconcileResult {
  const WantLgtmReconcileNeutral({required this.checkRun});

  final CheckRun checkRun;
}

/// Orchestrates atomic, race-free reconciliation of WANT_LGTM check runs on pull requests.
interface class WantLgtmReconciler {
  WantLgtmReconciler({
    required Config config,
    required WantLgtmGraphQLClient graphQLClient,
    required WantLgtmCheckWriter checkWriter,
    required FirestoreService firestoreService,
  }) : _config = config,
       _graphQLClient = graphQLClient,
       _checkWriter = checkWriter,
       _firestoreService = firestoreService;

  final Config _config;
  final WantLgtmGraphQLClient _graphQLClient;
  final WantLgtmCheckWriter _checkWriter;
  final FirestoreService _firestoreService;

  /// Trigger reason used by backfill callers to emit neutral check runs for
  /// directive-free pull requests on required repositories.
  static const kBackfillTriggerReason = 'backfill';

  /// Trigger reason emitted when a closed pull request is reopened.
  static const kReopenedTriggerReason = 'reopened';

  /// Synthetic trigger reason emitted when a check run is rerequested.
  static const kCheckRunRerequestedTriggerReason = 'check_run_rerequested';

  static const _kNeutralTriggerReasons = <String>{
    'opened',
    'synchronize',
    kReopenedTriggerReason,
    kCheckRunRerequestedTriggerReason,
    kBackfillTriggerReason,
  };

  static bool _isCompletedNeutral(WantLgtmState state) =>
      state.checkRunStatus == 'completed' &&
      state.checkRunConclusion == 'neutral';

  static const _kWaivedDirectiveRemovedVerdict = WantLgtmSatisfied(
    approvedBy: [],
    latestApprovalAt: null,
    title: 'WANT_LGTM: waived (directive removed)',
    summary: 'WANT_LGTM directive was removed.',
  );

  /// Reconciles the WANT_LGTM check run for a pull request.
  ///
  /// Callers should hold the per-PR WANT_LGTM distributed lock. Pass
  /// [triggerReason] (such as `'opened'`, `'synchronize'`,
  /// [kReopenedTriggerReason], [kCheckRunRerequestedTriggerReason], or
  /// [kBackfillTriggerReason]) to control stateless neutral check-run creation
  /// on required repositories.
  Future<WantLgtmReconcileResult> reconcilePullRequest(
    RepositorySlug slug,
    int prNumber, {
    PullRequest? pullRequest,
    String? triggerReason,
  }) async {
    final wantLgtmFlags = _config.flags.wantLgtm;
    final isEnabled = wantLgtmFlags.isEnabledForRepo(slug);
    final isRequired = wantLgtmFlags.isRequiredForRepo(slug);

    final existingState = await WantLgtmState.fromFirestoreOrNull(
      firestoreService: _firestoreService,
      slug: slug,
      pr: prNumber,
    );

    if (!isEnabled) {
      return _reconcileDisabled(slug, prNumber, existingState);
    }

    // Recreate a fresh check run when reopening a PR whose pre-close check run
    // was waived to neutral, while keeping reopened retries idempotent once an
    // active or terminal non-neutral check run exists for the same head SHA.
    final shouldRecreateOnReopen =
        triggerReason == kReopenedTriggerReason &&
        existingState != null &&
        _isCompletedNeutral(existingState);
    final stateForUpdate = shouldRecreateOnReopen ? null : existingState;

    if (pullRequest != null) {
      final result = await _tryReconcileWithoutGraphQL(
        slug,
        prNumber,
        pullRequest,
        existingState: existingState,
        stateForUpdate: stateForUpdate,
        triggerReason: triggerReason,
        isRequired: isRequired,
      );
      if (result != null) {
        return result;
      }
    }

    return _reconcileSnapshot(
      slug,
      prNumber,
      existingState: existingState,
      stateForUpdate: stateForUpdate,
      triggerReason: triggerReason,
      isRequired: isRequired,
    );
  }

  Future<WantLgtmReconcileResult> _reconcileDisabled(
    RepositorySlug slug,
    int prNumber,
    WantLgtmState? existingState,
  ) async {
    if (existingState != null &&
        existingState.checkRunStatus == 'in_progress') {
      log.info(
        'WANT_LGTM disabled for $slug. Waiving open check run on #$prNumber',
      );
      final state = await _checkWriter.writeWaivedCheckRun(
        slug: slug,
        prNumber: prNumber,
        checkRunId: existingState.checkRunId,
        headSha: existingState.headSha,
        reason: 'feature disabled',
        existingState: existingState,
      );
      return WantLgtmReconcileSuccess(
        verdict: const WantLgtmSatisfied(
          approvedBy: [],
          latestApprovalAt: null,
          title: 'WANT_LGTM: waived (feature disabled)',
          summary:
              'WANT_LGTM rollout flag is disabled for this repository. Check run waived.',
        ),
        state: state,
      );
    }
    return const WantLgtmReconcileSkipped(reason: 'Rollout flag disabled');
  }

  /// Attempts to reconcile the pull request from [pullRequest] without querying
  /// GitHub GraphQL.
  ///
  /// This fast path handles states that do not need review history or requested
  /// reviewers:
  ///
  /// - Closed pull requests: skips reconciliation.
  /// - Invalid directives ([InvalidWantLgtmDirective]): writes a failed check
  ///   run immediately.
  /// - Missing directives ([NoWantLgtmDirective]):
  ///   - When [existingState] is present, returns early without GraphQL only if
  ///     [existingState] is already `completed`/`neutral` and either WANT_LGTM is
  ///     not required or `head.sha` matches [existingState.headSha]. Any
  ///     non-neutral existing state falls back to GraphQL so stale webhook
  ///     bodies cannot waive a live gate.
  ///   - When [existingState] is absent, posts a stateless neutral check run on
  ///     required repos for eligible triggers (when `head.sha` is non-empty), or
  ///     skips reconciliation.
  ///
  /// Returns `null` when the pull request is open with a
  /// [ValidWantLgtmDirective], when [existingState] is present and not already
  /// short-circuited above (including cross-SHA updates on required repos and
  /// any non-neutral gate), or when [pullRequest] omits `head.sha` on a
  /// [NoWantLgtmDirective] while WANT_LGTM is required for [slug] on an
  /// eligible [triggerReason], so [reconcilePullRequest] falls back to
  /// [_reconcileSnapshot].
  ///
  /// GitHub API and Firestore write errors propagate to the caller. If
  /// [pullRequest] omits `head.sha` on an invalid directive, [_checkWriter]
  /// sends an empty SHA to GitHub.
  Future<WantLgtmReconcileResult?> _tryReconcileWithoutGraphQL(
    RepositorySlug slug,
    int prNumber,
    PullRequest pullRequest, {
    required WantLgtmState? existingState,
    required WantLgtmState? stateForUpdate,
    required String? triggerReason,
    required bool isRequired,
  }) async {
    if (pullRequest.state == 'closed') {
      return const WantLgtmReconcileSkipped(reason: 'PR is closed or merged');
    }

    final authorLogin = pullRequest.user?.login ?? '';
    final directive = parseWantLgtmDirective(
      pullRequest.body,
      authorLogin: authorLogin,
    );

    if (directive is InvalidWantLgtmDirective) {
      log.info(
        'WANT_LGTM invalid directive on $slug #$prNumber; writing failure without GraphQL',
      );
      final verdict = evaluateWantLgtm(
        directive: directive,
        snapshot: WantLgtmGraphQLSnapshot.empty(
          headRefOid: pullRequest.head?.sha ?? '',
          authorLogin: authorLogin,
        ),
        rollerAccounts: _config.rollerAccounts,
      );
      final state = await _checkWriter.writePrVerdict(
        slug: slug,
        prNumber: prNumber,
        headSha: pullRequest.head?.sha ?? '',
        verdict: verdict,
        existingState: stateForUpdate,
      );
      return WantLgtmReconcileSuccess(verdict: verdict, state: state);
    }

    if (directive is NoWantLgtmDirective) {
      final headSha = pullRequest.head?.sha ?? '';
      if (existingState != null) {
        // Webhook bodies can be stale (Pub/Sub retries or reordering); only an
        // authoritative GraphQL snapshot may lift a non-neutral gate.
        final isAlreadyNeutral =
            _isCompletedNeutral(existingState) &&
            (!isRequired || headSha == existingState.headSha);
        return isAlreadyNeutral
            ? WantLgtmReconcileSuccess(
                verdict: _kWaivedDirectiveRemovedVerdict,
                state: existingState,
              )
            : null;
      }
      if (headSha.isEmpty &&
          isRequired &&
          _kNeutralTriggerReasons.contains(triggerReason)) {
        return null;
      }
      return _postStatelessNeutralIfRequired(
        slug,
        prNumber,
        currentHeadSha: headSha,
        triggerReason: triggerReason,
        isRequired: isRequired,
      );
    }

    return null;
  }

  Future<WantLgtmReconcileResult> _handleDirectiveRemoved(
    RepositorySlug slug,
    int prNumber, {
    required WantLgtmState? existingState,
    required String currentHeadSha,
    required String? triggerReason,
    required bool isRequired,
  }) async {
    if (existingState != null) {
      return _waiveExistingState(
        slug,
        prNumber,
        existingState: existingState,
        currentHeadSha: currentHeadSha,
        isRequired: isRequired,
      );
    }
    return _postStatelessNeutralIfRequired(
      slug,
      prNumber,
      currentHeadSha: currentHeadSha,
      triggerReason: triggerReason,
      isRequired: isRequired,
    );
  }

  Future<WantLgtmReconcileResult> _waiveExistingState(
    RepositorySlug slug,
    int prNumber, {
    required WantLgtmState existingState,
    required String currentHeadSha,
    required bool isRequired,
  }) async {
    if (existingState.headSha == currentHeadSha) {
      if (_isCompletedNeutral(existingState)) {
        return WantLgtmReconcileSuccess(
          verdict: _kWaivedDirectiveRemovedVerdict,
          state: existingState,
        );
      }

      log.info(
        'WANT_LGTM directive removed on $slug #$prNumber; waiving check run to neutral',
      );
      final state = await _checkWriter.writeWaivedCheckRun(
        slug: slug,
        prNumber: prNumber,
        checkRunId: existingState.checkRunId,
        headSha: existingState.headSha,
        reason: 'directive removed',
        existingState: existingState,
      );
      return WantLgtmReconcileSuccess(
        verdict: _kWaivedDirectiveRemovedVerdict,
        state: state,
      );
    }

    var state = await _waiveStaleCheckRun(
      slug,
      prNumber,
      state: existingState,
      continueOnError: isRequired && currentHeadSha.isNotEmpty,
      currentHeadSha: currentHeadSha,
    );

    if (isRequired) {
      if (currentHeadSha.isEmpty) {
        log.warn(
          'WANT_LGTM required on $slug #$prNumber after directive removal, '
          'but head SHA is empty; skipping waived check run on new head SHA',
        );
        return const WantLgtmReconcileSkipped(
          reason: 'Missing head SHA for required WANT_LGTM neutral check run',
        );
      }
      log.info(
        'WANT_LGTM required on $slug #$prNumber; posting waived check run on new head SHA $currentHeadSha',
      );
      state = await _checkWriter.writeWaivedOnNewHeadSha(
        slug: slug,
        prNumber: prNumber,
        headSha: currentHeadSha,
        reason: 'directive removed',
        existingState: state,
      );
    }

    return WantLgtmReconcileSuccess(
      verdict: _kWaivedDirectiveRemovedVerdict,
      state: state,
    );
  }

  Future<WantLgtmState> _waiveStaleCheckRun(
    RepositorySlug slug,
    int prNumber, {
    required WantLgtmState state,
    required bool continueOnError,
    required String currentHeadSha,
  }) async {
    if (_isCompletedNeutral(state)) {
      return state;
    }
    final staleCheckRunId = state.checkRunId;
    log.info(
      'WANT_LGTM directive removed on $slug #$prNumber; '
      'waiving stale check run $staleCheckRunId on ${state.headSha}',
    );
    try {
      return await _checkWriter.writeWaivedCheckRun(
        slug: slug,
        prNumber: prNumber,
        checkRunId: staleCheckRunId,
        headSha: state.headSha,
        reason: 'directive removed',
        existingState: state,
      );
    } on Exception catch (e, s) {
      if (!continueOnError) {
        rethrow;
      }
      log.warn(
        'Failed to waive stale WANT_LGTM check run $staleCheckRunId on '
        '$slug #$prNumber (${state.headSha}); continuing to post on '
        '$currentHeadSha',
        e,
        s,
      );
      return state;
    }
  }

  Future<WantLgtmReconcileResult> _postStatelessNeutralIfRequired(
    RepositorySlug slug,
    int prNumber, {
    required String currentHeadSha,
    required String? triggerReason,
    required bool isRequired,
  }) async {
    if (isRequired && _kNeutralTriggerReasons.contains(triggerReason)) {
      if (currentHeadSha.isEmpty) {
        log.warn(
          'WANT_LGTM required on $slug #$prNumber with no directive, '
          'but head SHA is empty; skipping neutral check run',
        );
        return const WantLgtmReconcileSkipped(
          reason: 'Missing head SHA for required WANT_LGTM neutral check run',
        );
      }
      log.info(
        'WANT_LGTM required on $slug #$prNumber with no directive; posting neutral check run',
      );
      final checkRun = await _checkWriter.writeNeutralNoDirective(
        slug: slug,
        prNumber: prNumber,
        headSha: currentHeadSha,
      );
      return WantLgtmReconcileNeutral(checkRun: checkRun);
    }
    return const WantLgtmReconcileSkipped(
      reason: 'No WANT_LGTM directive declared',
    );
  }

  Future<WantLgtmReconcileResult> _reconcileSnapshot(
    RepositorySlug slug,
    int prNumber, {
    required WantLgtmState? existingState,
    required WantLgtmState? stateForUpdate,
    required String? triggerReason,
    required bool isRequired,
  }) async {
    final snapshot = await _graphQLClient.fetchSnapshot(slug, prNumber);

    if (snapshot.prState == 'CLOSED' || snapshot.prState == 'MERGED') {
      return const WantLgtmReconcileSkipped(reason: 'PR is closed or merged');
    }

    final directive = parseWantLgtmDirective(
      snapshot.body,
      authorLogin: snapshot.authorLogin,
    );

    if (directive is NoWantLgtmDirective) {
      return _handleDirectiveRemoved(
        slug,
        prNumber,
        existingState: existingState,
        currentHeadSha: snapshot.headRefOid,
        triggerReason: triggerReason,
        isRequired: isRequired,
      );
    }

    final verdict = evaluateWantLgtm(
      directive: directive,
      snapshot: snapshot,
      rollerAccounts: _config.rollerAccounts,
    );

    final directiveStr = switch (directive) {
      ValidWantLgtmDirective(:final canonicalStorageValue) =>
        canonicalStorageValue,
      _ => null,
    };

    log.info(
      'WANT_LGTM evaluated for $slug #$prNumber: verdict=${verdict.runtimeType}, '
      'queries=${snapshot.queryCount}, title="${verdict.title}"',
    );

    final state = await _checkWriter.writePrVerdict(
      slug: slug,
      prNumber: prNumber,
      headSha: snapshot.headRefOid,
      verdict: verdict,
      existingState: stateForUpdate,
      directive: directiveStr,
    );

    return WantLgtmReconcileSuccess(verdict: verdict, state: state);
  }

  /// Automatically waives the WANT_LGTM check run for a merge group commit.
  Future<CheckRun> reconcileMergeGroup({
    required RepositorySlug slug,
    required int prNumber,
    required String mergeGroupSha,
  }) async {
    return _checkWriter.writeMergeGroupVerdict(
      slug: slug,
      prNumber: prNumber,
      mergeGroupSha: mergeGroupSha,
    );
  }
}

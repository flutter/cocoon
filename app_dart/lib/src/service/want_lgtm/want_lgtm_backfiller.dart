// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math';

import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart';
import 'package:meta/meta.dart';

import '../../model/firestore/want_lgtm_state.dart';
import '../cache_service.dart';
import '../firestore.dart';
import '../pull_request_manager.dart';
import 'want_lgtm_check_writer.dart';
import 'want_lgtm_graphql.dart';
import 'want_lgtm_models.dart';
import 'want_lgtm_parser.dart';
import 'want_lgtm_reconciler.dart';

/// Summary counters and pagination cursor returned by [WantLgtmBackfiller].
@immutable
final class WantLgtmBackfillResult {
  const WantLgtmBackfillResult({
    required this.repo,
    required this.dryRun,
    required this.scanned,
    required this.skippedExisting,
    required this.backfilledNeutral,
    required this.backfilledDirective,
    required this.failed,
    required this.hasNextPage,
    required this.nextCursor,
  });

  /// Repository slug (`owner/name`) that was scanned.
  final String repo;

  /// Whether the run was executed in dry-run mode without mutations.
  final bool dryRun;

  /// Total open pull requests scanned across all fetched pages.
  final int scanned;

  /// Pull requests skipped because they already had a check run, lacked a head
  /// SHA, or were skipped during reconciliation (e.g. closed between scan and lock).
  final int skippedExisting;

  /// Pull requests that received (or in dry-run would receive) a neutral check run.
  final int backfilledNeutral;

  /// Pull requests evaluated via [WantLgtmReconciler] due to a directive or
  /// existing Firestore state.
  final int backfilledDirective;

  /// Pull requests that failed due to lock contention or API errors.
  final int failed;

  /// Whether more open pull requests remain after [nextCursor].
  final bool hasNextPage;

  /// GraphQL cursor to resume pagination on the next request, or `null` when done.
  final String? nextCursor;

  /// Serializes this result to the JSON payload returned by `/api/backfill-want-lgtm`.
  Map<String, Object?> toJson() => <String, Object?>{
    'repo': repo,
    'dry_run': dryRun,
    'scanned': scanned,
    'skipped_existing': skippedExisting,
    'backfilled_neutral': backfilledNeutral,
    'backfilled_directive': backfilledDirective,
    'failed': failed,
    'has_next_page': hasNextPage,
    'next_cursor': nextCursor,
  };
}

enum _BackfillOutcome { neutral, directive, skipped }

final class _BackfillCounters {
  int scanned = 0;
  int skippedExisting = 0;
  int backfilledNeutral = 0;
  int backfilledDirective = 0;
  int failed = 0;
}

/// Backfills missing `WANT_LGTM` check runs on open pull requests for a
/// repository where `WANT_LGTM` is configured as a required check.
final class WantLgtmBackfiller {
  const WantLgtmBackfiller({
    required WantLgtmGraphQLClient graphQLClient,
    required WantLgtmCheckWriter checkWriter,
    required WantLgtmReconciler reconciler,
    required FirestoreService firestoreService,
    required CacheService cache,
  }) : _graphQLClient = graphQLClient,
       _checkWriter = checkWriter,
       _reconciler = reconciler,
       _firestoreService = firestoreService,
       _cache = cache;

  /// Default maximum number of open pull requests scanned per backfill call.
  static const int kDefaultLimit = 100;

  /// Upper bound on open pull requests scanned per backfill call.
  static const int kMaxLimit = 1000;

  /// Maximum number of pull requests requested in a single GraphQL page.
  static const int kMaxPageSize = 100;

  /// Default bounded concurrency for per-PR backfill mutations.
  static const int kDefaultMaxConcurrency = 5;

  static const String _kLockPrefix = 'want_lgtm_lock';

  final WantLgtmGraphQLClient _graphQLClient;
  final WantLgtmCheckWriter _checkWriter;
  final WantLgtmReconciler _reconciler;
  final FirestoreService _firestoreService;
  final CacheService _cache;

  /// Scans up to [limit] open pull requests in [slug] starting after [cursor],
  /// backfilling any missing `WANT_LGTM` check runs from [appId].
  Future<WantLgtmBackfillResult> backfillRepo({
    required RepositorySlug slug,
    required int appId,
    bool dryRun = true,
    int limit = kDefaultLimit,
    String? cursor,
    int maxConcurrency = kDefaultMaxConcurrency,
  }) async {
    RangeError.checkValueInInterval(limit, 1, kMaxLimit, 'limit');
    if (maxConcurrency < 1) {
      throw RangeError.range(maxConcurrency, 1, null, 'maxConcurrency');
    }

    var currentCursor = cursor;
    var hasNextPage = false;
    final counters = _BackfillCounters();

    while (counters.scanned < limit) {
      final pageSize = min(kMaxPageSize, limit - counters.scanned);
      final page = await _graphQLClient.fetchOpenPrsPage(
        slug,
        appId: appId,
        pageSize: pageSize,
        cursor: currentCursor,
      );
      hasNextPage = page.hasNextPage;
      currentCursor = page.endCursor;

      await _processPage(
        slug,
        page.pullRequests,
        dryRun: dryRun,
        maxConcurrency: maxConcurrency,
        counters: counters,
      );

      if (!hasNextPage || currentCursor == null || page.pullRequests.isEmpty) {
        break;
      }
    }

    return WantLgtmBackfillResult(
      repo: slug.fullName,
      dryRun: dryRun,
      scanned: counters.scanned,
      skippedExisting: counters.skippedExisting,
      backfilledNeutral: counters.backfilledNeutral,
      backfilledDirective: counters.backfilledDirective,
      failed: counters.failed,
      hasNextPage: hasNextPage,
      nextCursor: hasNextPage ? currentCursor : null,
    );
  }

  Future<void> _processPage(
    RepositorySlug slug,
    List<WantLgtmOpenPrSummary> pullRequests, {
    required bool dryRun,
    required int maxConcurrency,
    required _BackfillCounters counters,
  }) async {
    final missingPrs = <WantLgtmOpenPrSummary>[];
    for (final pr in pullRequests) {
      counters.scanned++;
      if (pr.hasWantLgtmCheckRun) {
        counters.skippedExisting++;
        continue;
      }
      if (pr.headRefOid.isEmpty) {
        log.warn(
          'Skipping WANT_LGTM backfill for ${slug.fullName}#${pr.number}: missing headRefOid',
        );
        counters.skippedExisting++;
        continue;
      }
      if (dryRun) {
        _recordDryRun(pr, counters);
        continue;
      }
      missingPrs.add(pr);
    }

    await _processWithBoundedConcurrency(
      missingPrs,
      maxConcurrency: maxConcurrency,
      task: (pr) => _backfillPr(slug, pr, counters),
    );
  }

  void _recordDryRun(WantLgtmOpenPrSummary pr, _BackfillCounters counters) {
    final directive = parseWantLgtmDirective(
      pr.body,
      authorLogin: pr.authorLogin,
    );
    switch (directive) {
      case NoWantLgtmDirective():
        counters.backfilledNeutral++;
      case ValidWantLgtmDirective() || InvalidWantLgtmDirective():
        counters.backfilledDirective++;
    }
  }

  Future<void> _processWithBoundedConcurrency(
    List<WantLgtmOpenPrSummary> pullRequests, {
    required int maxConcurrency,
    required Future<void> Function(WantLgtmOpenPrSummary pr) task,
  }) async {
    if (pullRequests.isEmpty) {
      return;
    }
    var nextIndex = 0;
    final workerCount = min(maxConcurrency, pullRequests.length);

    Future<void> runWorker() async {
      while (nextIndex < pullRequests.length) {
        final pr = pullRequests[nextIndex++];
        await task(pr);
      }
    }

    await Future.wait<void>([
      for (var i = 0; i < workerCount; i++) runWorker(),
    ]);
  }

  Future<void> _backfillPr(
    RepositorySlug slug,
    WantLgtmOpenPrSummary pr,
    _BackfillCounters counters,
  ) async {
    try {
      final outcome = await PullRequestManager.runWithPrLock<_BackfillOutcome>(
        slug: slug,
        prNumber: pr.number,
        cache: _cache,
        lockPrefix: _kLockPrefix,
        action: () => _backfillPrLocked(slug, pr),
      );
      _recordOutcome(outcome, counters);
    } catch (error, stackTrace) {
      counters.failed++;
      log.error(
        'Failed to backfill WANT_LGTM for ${slug.fullName}#${pr.number}',
        error,
        stackTrace,
      );
    }
  }

  Future<_BackfillOutcome> _backfillPrLocked(
    RepositorySlug slug,
    WantLgtmOpenPrSummary pr,
  ) async {
    final directive = parseWantLgtmDirective(
      pr.body,
      authorLogin: pr.authorLogin,
    );
    if (directive is NoWantLgtmDirective) {
      final existingState = await WantLgtmState.fromFirestoreOrNull(
        firestoreService: _firestoreService,
        slug: slug,
        pr: pr.number,
      );
      if (existingState == null) {
        await _checkWriter.writeNeutralNoDirective(
          slug: slug,
          prNumber: pr.number,
          headSha: pr.headRefOid,
        );
        return .neutral;
      }
    }

    final result = await _reconciler.reconcilePullRequest(
      slug,
      pr.number,
      triggerReason: 'backfill',
    );
    return switch (result) {
      WantLgtmReconcileSuccess() => .directive,
      WantLgtmReconcileNeutral() => .neutral,
      WantLgtmReconcileSkipped() => .skipped,
    };
  }

  void _recordOutcome(_BackfillOutcome outcome, _BackfillCounters counters) {
    switch (outcome) {
      case .neutral:
        counters.backfilledNeutral++;
      case .directive:
        counters.backfilledDirective++;
      case .skipped:
        counters.skippedExisting++;
    }
  }
}

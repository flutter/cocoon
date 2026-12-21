// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_common/is_release_branch.dart';
import 'package:cocoon_common/labels.dart';
import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart';
import 'package:github/github.dart' as github;
import 'package:github/hooks.dart';
import 'package:meta/meta.dart';

import '../../../cocoon_service.dart';
import '../../../protos.dart' as pb;
import '../../foundation/github_checks_util.dart';
import '../../model/github/checks.dart' as cocoon_checks;
import '../../model/github/labels.dart';
import '../../model/github/workflow_job.dart' as workflow_job;
import '../../request_handling/exceptions.dart';
import '../../request_handling/subscription_handler.dart';
import '../../service/commit_service.dart';
import '../../service/scheduler/process_check_run_result.dart';

/// Subscription for processing GitHub webhooks.
///
/// The PubSub subscription is set up here:
/// https://console.cloud.google.com/cloudpubsub/subscription/detail/github-webhooks-sub?project=flutter-dashboard&tab=overview
///
/// This endpoint enables Cocoon to recover from outages.
///
/// This endpoint takes in a POST request with the GitHub event JSON.
// TODO(chillers): There's potential now to split this into separate subscriptions
// for various activities (such as infra vs releases). This would mitigate
// breakages across Cocoon.
final class GithubWebhookSubscription extends SubscriptionHandler {
  static const _estimatedGitOnBorgMaximumSyncDuration = Duration(minutes: 15);
  static const _maxWorkflowJobRetryDuration = Duration(minutes: 15);
  static const _maxWantLgtmMergeGroupRetryDuration = Duration(minutes: 15);

  /// Creates a subscription for processing GitHub webhooks.
  GithubWebhookSubscription({
    required super.cache,
    required super.config,
    required this.scheduler,
    required this.gerritService,
    required this.commitService,
    required this.firestore,
    this.issueService,
    @visibleForTesting WantLgtmReconciler? wantLgtmReconciler,
    @visibleForTesting
    GithubChecksUtil githubChecksUtil = const GithubChecksUtil(),
    super.authProvider,
    this.pullRequestLabelProcessorProvider = PullRequestLabelProcessor.new,
    @visibleForTesting DateTime Function() now = DateTime.now,
    // Gets the initial github events from this sub after the webhook uploads them.
  }) : _wantLgtmReconciler = wantLgtmReconciler,
       _githubChecksUtil = githubChecksUtil,
       _now = now,
       super(subscriptionName: 'github-webhooks-sub');

  final WantLgtmReconciler? _wantLgtmReconciler;
  final GithubChecksUtil _githubChecksUtil;
  final DateTime Function() _now;

  /// Cocoon scheduler to trigger tasks against changes from GitHub.
  final Scheduler scheduler;

  /// To verify whether a commit was mirrored to GoB.
  final GerritService gerritService;

  /// Used to handle push events and create commits based on those events.
  final CommitService commitService;

  final FirestoreService firestore;
  final PullRequestLabelProcessorProvider pullRequestLabelProcessorProvider;
  final IssueService? issueService;

  @override
  Future<Response> post(Request request) async {
    if (message.data == null || message.data!.isEmpty) {
      log.warn('GitHub webhook message was empty. No-oping');
      return Response.emptyOk;
    }

    final webhook = pb.GithubWebhookMessage.fromJson(message.data!);

    log.info('Processing ${webhook.event}');
    log.debug(webhook.payload);
    switch (webhook.event) {
      case 'pull_request':
        return _handlePullRequest(webhook.payload);
      case 'issues':
        return _handleIssues(webhook.payload);
      case 'merge_group':
        final result = await _handleMergeGroup(
          webhook.payload,
          messagePublishedOn: DateTime.parse(message.publishTime!),
        );
        return result.toResponse();
      case 'check_run':
        return _handleCheckRun(webhook.payload);
      case 'pull_request_review':
        return _handlePullRequestReview(webhook.payload);
      case 'push':
        final event = jsonDecode(webhook.payload) as Map<String, dynamic>;
        final branch = (event['ref'] as String).split(
          '/',
        )[2]; // Eg: refs/heads/beta would return beta.
        final repository = event['repository']['name'] as String;
        // If the branch is beta/stable, then a commit wasn't created through a PR,
        // meaning the commit needs to be added to the Firestore here instead.
        if (repository == 'flutter' &&
            (branch == 'stable' || branch == 'beta')) {
          await commitService.handlePushGithubRequest(event);
        }
        break;
      case 'create':
        await _handleCreate(webhook.payload);
      case 'workflow_job':
        final result = await _handleWorkflowJob(
          webhook.payload,
          messagePublishedOn: DateTime.tryParse(message.publishTime ?? ''),
        );
        return result.toResponse();
    }

    return Response.emptyOk;
  }

  /// Handles GitHub `create` webhooks for CI-enabled repositories.
  ///
  /// Non-CI repositories that install the Cocoon GitHub App (for example,
  /// `WANT_LGTM`-only repos) are ignored here because [CommitService] does not
  /// check [Config.supportedRepos] before writing branch commits to Firestore.
  Future<void> _handleCreate(String rawRequest) async {
    final CreateEvent createEvent;
    try {
      createEvent = CreateEvent.fromJson(
        json.decode(rawRequest) as Map<String, Object?>,
      );
    } catch (e, s) {
      log.warn('Failed to parse create event: $rawRequest', e, s);
      return;
    }
    final createRepo = createEvent.repository?.fullName;
    final ref = createEvent.ref;
    if (createRepo == null || ref == null) {
      return;
    }
    final createSlug = RepositorySlug.full(createRepo);
    if (!config.supportedRepos.contains(createSlug)) {
      return;
    }
    // Create a commit object for candidate branches in the Firestore so
    // dart-internal builds that are triggered by the initial branch
    // creation have an associated commit.
    if (isReleaseCandidateBranch(branchName: ref)) {
      log.debug(
        'Branch $ref is a candidate branch, creating new '
        'commit in the Firestore',
      );
      await commitService.handleCreateGithubRequest(createEvent);
    }
  }

  /// Handles a GitHub `workflow_job` webhook, returning HTTP 503 for retriable
  /// results within [_maxWorkflowJobRetryDuration] and intentionally ACKing
  /// (HTTP 200 + warning) once expired or when `publishTime` is missing.
  @useResult
  Future<ProcessCheckRunResult> _handleWorkflowJob(
    String rawRequest, {
    required DateTime? messagePublishedOn,
  }) async {
    final workflow_job.WorkflowJobEvent job;
    try {
      job = workflow_job.WorkflowJobEvent.fromJson(
        json.decode(rawRequest) as Map<String, Object?>,
      );
    } catch (e, s) {
      log.warn('Failed to parse workflow_job event: $rawRequest', e, s);
      return const ProcessCheckRunResult.success();
    }

    // Skip non-CI repositories (such as WANT_LGTM-only repos) early to avoid
    // noisy workflow_job logging and scheduler dispatch for unrelated actions.
    final jobSlug = job.repository?.slug();
    if (jobSlug == null || !config.supportedRepos.contains(jobSlug)) {
      return const ProcessCheckRunResult.success();
    }

    log.debug('workflow_job: $job');
    final result = await scheduler.processWorkflowJob(job);
    if (result case RetrySoonErrorResult(message: final retryMessage)) {
      if (messagePublishedOn == null) {
        log.warn(
          '$retryMessage (missing or unparseable publishTime; not retrying)',
        );
        return const ProcessCheckRunResult.success();
      }
      final duration = _now().difference(messagePublishedOn);
      if (duration >= _maxWorkflowJobRetryDuration) {
        log.warn('$retryMessage (exceeded retry window after $duration)');
        return const ProcessCheckRunResult.success();
      }
    }
    return result;
  }

  /// Handles a GitHub webhook with the event type "pull_request".
  ///
  /// Regarding merged pull request events: the commit must be mirrored to GoB
  /// before we can trigger postsubmit tasks. If the commit is not found, the
  /// event will be failed so it can be retried, but only while the pull
  /// request was closed less than [_estimatedGitOnBorgMaximumSyncDuration]
  /// ago. After that, the event fails with a "missing entity" error and is
  /// not retried. Commits missed this way can still be added later by
  /// [VacuumGithubCommits].
  Future<Response> _handlePullRequest(String rawRequest) async {
    final pullRequestEvent = _getPullRequestEvent(rawRequest);
    if (pullRequestEvent == null) {
      throw const BadRequestException('Expected pull request event.');
    }
    final eventAction = pullRequestEvent.action;
    final pr = pullRequestEvent.pullRequest!;
    final crumb = '$GithubWebhookSubscription._handlePullRequest(${pr.number})';

    final slug = pr.base!.repo!.slug();
    final wantCi = config.supportedRepos.contains(slug);
    final wantLgtmEnabled = config.flags.wantLgtm.isEnabledForRepo(slug);
    if (!wantCi && !wantLgtmEnabled) {
      log.warn(
        '$crumb: repo $slug is not enabled for CI or WANT_LGTM (${pr.htmlUrl})',
      );
    } else {
      log.info('$crumb: processing $eventAction for ${pr.htmlUrl}');
    }

    // Run WANT_LGTM even when disabled so a repo rollback or kill-switch flip
    // still waives open in_progress check runs inside the PR lock.
    if (wantCi) {
      await _handleWantLgtmPullRequestOnce(pr, eventAction, slug);
      return _handleCiPullRequest(pullRequestEvent, rawRequest, crumb);
    }
    await _handleWantLgtmPullRequest(pr, eventAction, slug);
    return Response.emptyOk;
  }

  /// Runs `WANT_LGTM` pull request handling at most once per Pub/Sub message ID
  /// so retries caused by downstream CI failures cannot replay a stale payload
  /// over newer `WANT_LGTM` state.
  Future<void> _handleWantLgtmPullRequestOnce(
    PullRequest pr,
    String? eventAction,
    RepositorySlug slug,
  ) async {
    final doneKey = switch (message.messageId) {
      final id? when id.isNotEmpty => 'want_lgtm_done:$id',
      _ => null,
    };
    if (doneKey != null && await cache.get(subscriptionName, doneKey) != null) {
      return;
    }
    final completed = await _handleWantLgtmPullRequest(pr, eventAction, slug);
    if (completed && doneKey != null) {
      await cache.set(
        subscriptionName,
        doneKey,
        utf8.encode('1'),
        ttl: const Duration(days: 7),
      );
    }
  }

  Future<Response> _handleCiPullRequest(
    PullRequestEvent pullRequestEvent,
    String rawRequest,
    String crumb,
  ) async {
    final pr = pullRequestEvent.pullRequest!;
    final context = PullRequestEventContext(
      cache: cache,
      firestore: firestore,
      config: config,
      scheduler: scheduler,
      gerritService: gerritService,
      pullRequestLabelProcessorProvider: pullRequestLabelProcessorProvider,
    );

    // See the API reference:
    // https://developer.github.com/v3/activity/events/types/#pullrequestevent
    // which unfortunately is a bit light on explanations.
    switch (pullRequestEvent.action) {
      case 'closed':
        return await PullRequestManager.handleClosed(
          pullRequestEvent,
          context,
          _processPullRequestClosed,
        );
      case 'edited':
        await PullRequestManager.handleEdited(pullRequestEvent, context);
      case 'opened':
        await PullRequestManager.handleOpened(pullRequestEvent, context);
      case 'reopened':
        await PullRequestManager.handleReopened(pullRequestEvent, context);
      case 'labeled':
        log.info(
          '$crumb: PR labels = [${pr.labels?.map((label) => '"${label.name}"').join(', ')}]',
        );
        final labelEvent = _getLabeledEvent(rawRequest);
        await PullRequestManager.handleLabeled(
          pullRequestEvent,
          context,
          labelEvent?.label.name,
          labelEvent?.label.id,
        );
      case 'dequeued':
        await _respondToPullRequestDequeued(pullRequestEvent);
      case 'synchronize':
        await PullRequestManager.handleSynchronize(pullRequestEvent, context);
      case 'ready_for_review':
        await PullRequestManager.handleReadyForReview(
          pullRequestEvent,
          context,
        );
      case 'unlabeled':
      case 'assigned':
      case 'locked':
      case 'unassigned':
      case 'unlocked':
        break;
    }
    return Response.emptyOk;
  }

  /// Returns `true` when `WANT_LGTM` handling completed without a caught error.
  Future<bool> _handleWantLgtmPullRequest(
    PullRequest pr,
    String? action,
    RepositorySlug slug,
  ) async {
    final prNumber = pr.number;
    if (prNumber == null || action == null) {
      return true;
    }
    return switch (action) {
      'opened' ||
      'edited' ||
      'reopened' ||
      'synchronize' ||
      'ready_for_review' ||
      'review_requested' ||
      'review_request_removed' => _reconcileWantLgtmForPr(
        slug: slug,
        prNumber: prNumber,
        pullRequest: pr,
        triggerReason: action,
      ),
      'closed' => _runWithWantLgtmLock<bool>(
        slug: slug,
        prNumber: prNumber,
        action: () => _waiveWantLgtmOnClose(pr),
      ),
      _ => true,
    };
  }

  Future<T> _runWithWantLgtmLock<T>({
    required RepositorySlug slug,
    required int prNumber,
    required Future<T> Function() action,
  }) => PullRequestManager.runWithPrLock<T>(
    slug: slug,
    prNumber: prNumber,
    cache: cache,
    action: action,
    lockPrefix: 'want_lgtm_lock',
  );

  Future<bool> _reconcileWantLgtmForPr({
    required RepositorySlug slug,
    required int prNumber,
    PullRequest? pullRequest,
    required String triggerReason,
  }) => _runWithWantLgtmLock<bool>(
    slug: slug,
    prNumber: prNumber,
    action: () async {
      try {
        final reconciler = await _getReconciler(slug, prNumber: prNumber);
        await reconciler?.reconcilePullRequest(
          slug,
          prNumber,
          pullRequest: pullRequest,
          triggerReason: triggerReason,
        );
        return true;
      } catch (e, s) {
        log.error(
          'Error reconciling WANT_LGTM ($triggerReason) for $slug #$prNumber: $e\n$s',
        );
        return false;
      }
    },
  );

  Future<Response> _handleCheckRun(String rawRequest) async {
    final event = jsonDecode(rawRequest) as Map<String, dynamic>;
    final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(event);
    final checkRun = checkRunEvent.checkRun;
    if (checkRun?.name == Config.kWantLgtmCheckName) {
      return _handleWantLgtmCheckRun(checkRunEvent);
    }
    final slug = checkRunEvent.repository?.slug();
    if (slug == null || !config.supportedRepos.contains(slug)) {
      log.debug(
        '$GithubWebhookSubscription._handleCheckRun: ignoring non-CI repo $slug',
      );
      return Response.emptyOk;
    }
    final result = await scheduler.processCheckRun(checkRunEvent);
    return result.toResponse();
  }

  Future<Response> _handleWantLgtmCheckRun(
    cocoon_checks.CheckRunEvent checkRunEvent,
  ) async {
    if (checkRunEvent.action != 'rerequested') {
      return Response.emptyOk;
    }
    final repository = checkRunEvent.repository;
    if (repository == null) {
      return Response.emptyOk;
    }
    final slug = repository.slug();
    final checkRun = checkRunEvent.checkRun;
    final checkRunId = checkRun?.id;
    var prNumber = checkRun?.pullRequests?.firstOrNull?.number;
    if (prNumber == null && checkRunId != null) {
      final state = await WantLgtmState.findByCheckRunId(
        firestoreService: firestore,
        checkRunId: checkRunId,
      );
      prNumber = state?.pr;
    }
    if (prNumber == null && config.flags.wantLgtm.isEnabledForRepo(slug)) {
      if (checkRun case cocoon_checks.CheckRun(
        headSha: final headSha?,
        checkSuite: github.CheckSuite(id: final checkSuiteId?),
      ) when headSha.isNotEmpty) {
        prNumber = await _findPullRequestNumberForCheckRun(
          slug: slug,
          headSha: headSha,
          checkSuiteId: checkSuiteId,
        );
      }
    }
    if (prNumber == null) {
      return Response.emptyOk;
    }
    await _reconcileWantLgtmForPr(
      slug: slug,
      prNumber: prNumber,
      triggerReason: WantLgtmReconciler.kCheckRunRerequestedTriggerReason,
    );
    return Response.emptyOk;
  }

  /// Resolves a pull request number for a `check_run` `rerequested` event when
  /// GitHub omits `pull_requests` (e.g. fork PRs) and no `WantLgtmState` row
  /// exists (e.g. stateless neutral check runs).
  ///
  /// Uses a [slug]-scoped GitHub client so `WANT_LGTM`-only repositories do not
  /// reuse the default `flutter/flutter` installation token, and matches
  /// [checkSuiteId] to avoid linking duplicate-SHA PRs or merge-group runs.
  Future<int?> _findPullRequestNumberForCheckRun({
    required RepositorySlug slug,
    required String headSha,
    required int checkSuiteId,
  }) async {
    try {
      final githubService = await config.createGithubService(slug);
      final prIssues = await githubService.searchIssuesAndPRs(
        slug,
        '$headSha type:pr',
      );
      for (final prIssue in prIssues) {
        final candidatePrNumber = prIssue.number;
        final checkSuites = await _githubChecksUtil.listCheckSuitesForRef(
          githubService.github,
          slug,
          ref: 'refs/pull/$candidatePrNumber/head',
        );
        if (checkSuites.any((suite) => suite.id == checkSuiteId)) {
          return candidatePrNumber;
        }
      }
      log.debug(
        'No matching PR found for WANT_LGTM check_run rerequest on $slug '
        '(headSha=$headSha, checkSuiteId=$checkSuiteId)',
      );
    } on Exception catch (e, s) {
      log.error(
        'Failed to resolve PR for WANT_LGTM check_run rerequest on $slug '
        '(headSha=$headSha, checkSuiteId=$checkSuiteId)',
        e,
        s,
      );
    }
    return null;
  }

  /// Handles a GitHub webhook with the event type "merge_group".
  ///
  /// A merge group contains commits from multiple pull requests. Each pull
  /// request is squashed into one commit, then that commit is stacked on top of
  /// other commits in the queue. A merge group is therefore not associated with
  /// any one pull request. Instead, its `head_sha` (the SHA of the top-most
  /// commit) is the one the CI runs all the checks against. If the checks pass,
  /// the group of commits is pushed onto the main/master branch.
  ///
  /// The commit SHAs in the merge group are not the same as the commit SHAs in
  /// the pull request. Merge group SHAs are rewritten while they are stacked on
  /// top of each other.
  @useResult
  Future<ProcessCheckRunResult> _handleMergeGroup(
    String rawRequest, {
    required DateTime messagePublishedOn,
  }) async {
    final request = json.decode(rawRequest);

    if (request is! Map<String, Object?>) {
      throw BadRequestException('Malformed merge_group request:\n$rawRequest');
    }

    final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(request);
    final cocoon_checks.MergeGroupEvent(:mergeGroup, :action) = mergeGroupEvent;
    final headSha = mergeGroup.headSha;

    // See the API reference:
    // https://docs.github.com/en/webhooks/webhook-events-and-payloads#merge_group
    log.info('Processing $action for merge queue @ $headSha');
    return switch (action) {
      'checks_requested' => _handleMergeGroupChecksRequested(
        mergeGroupEvent,
        messagePublishedOn: messagePublishedOn,
      ),
      'destroyed' => _handleMergeGroupDestroyed(mergeGroupEvent),
      _ => const ProcessCheckRunResult.success(),
    };
  }

  Future<ProcessCheckRunResult> _handleMergeGroupChecksRequested(
    cocoon_checks.MergeGroupEvent mergeGroupEvent, {
    required DateTime messagePublishedOn,
  }) async {
    final cocoon_checks.MergeGroupEvent(:mergeGroup) = mergeGroupEvent;
    final headSha = mergeGroup.headSha;
    final slug = mergeGroupEvent.repository!.slug();

    log.info('Checks requests for merge queue @ $headSha');

    final wantCi = config.supportedRepos.contains(slug);
    final wantLgtmEnabled = config.flags.wantLgtm.isEnabledForRepo(slug);

    // Non-CI repos have no GoB mirror or LUCI scheduler, so bypass the GoB
    // check below. CI repos wait until GoB mirrors the commit before posting
    // the WANT_LGTM verdict so Pub/Sub retries do not create duplicate check
    // runs.
    switch ((wantCi, wantLgtmEnabled)) {
      case (false, false):
        return const ProcessCheckRunResult.success();
      case (false, true):
        return _reconcileWantLgtmMergeGroupOnce(
          slug: slug,
          mergeGroup: mergeGroup,
          messagePublishedOn: messagePublishedOn,
        );
      case (true, _):
        break;
    }

    if (!await _shaExistsInGob(slug, headSha)) {
      // There is a chance the branch has been deleted, and this is a stale
      // merge queue pub-sub message that will *never* complete. Check and
      // see if the message is a tad-old (>=15m), and if it is, check if
      // the corresponding branch on GitHub has been deleted.
      //
      // See https://github.com/flutter/flutter/issues/166078.
      final duration = _now().difference(messagePublishedOn);
      if (duration >= _estimatedGitOnBorgMaximumSyncDuration) {
        // Check GitHub.
        final githubService = await config.createGithubService(slug);
        try {
          await githubService.getReference(slug, mergeGroup.headRef);
          log.info(
            '$slug/$headSha was not found on GoB, but was found on GitHub.',
          );
        } on github.NotFound {
          final message =
              '$slug/$headSha was not found on GoB and appears deleted on '
              'GitHub.';
          log.info(message);
          return ProcessCheckRunResult.missingEntity(message);
        }
      }
      return ProcessCheckRunResult.retrySoon(
        '$slug/$headSha was not found on GoB. Failing so this event can be retried',
      );
    }
    return _scheduleCiMergeGroup(
      mergeGroupEvent,
      slug: slug,
      wantLgtmEnabled: wantLgtmEnabled,
      messagePublishedOn: messagePublishedOn,
    );
  }

  Future<ProcessCheckRunResult> _scheduleCiMergeGroup(
    cocoon_checks.MergeGroupEvent mergeGroupEvent, {
    required RepositorySlug slug,
    required bool wantLgtmEnabled,
    required DateTime messagePublishedOn,
  }) async {
    final mergeGroup = mergeGroupEvent.mergeGroup;
    if (wantLgtmEnabled) {
      final result = await _reconcileWantLgtmMergeGroupOnce(
        slug: slug,
        mergeGroup: mergeGroup,
        messagePublishedOn: messagePublishedOn,
      );
      if (result is RetrySoonErrorResult) {
        return result;
      }
    }
    log.info(
      '$slug/${mergeGroup.headSha} was found on GoB mirror. '
      'Scheduling merge group tasks',
    );
    await scheduler.handleMergeGroupEvent(mergeGroupEvent: mergeGroupEvent);
    return const ProcessCheckRunResult.success();
  }

  Future<ProcessCheckRunResult> _reconcileWantLgtmMergeGroupOnce({
    required RepositorySlug slug,
    required cocoon_checks.MergeGroup mergeGroup,
    required DateTime messagePublishedOn,
  }) async {
    // Best-effort deduplication across Pub/Sub retries; duplicate completed/neutral
    // check runs are benign in GitHub merge queues.
    final doneKey =
        'want_lgtm_mg_done:${slug.owner.toLowerCase()}_${slug.name.toLowerCase()}_${mergeGroup.headSha}';
    if (await cache.get(subscriptionName, doneKey) != null) {
      return const ProcessCheckRunResult.success();
    }
    try {
      final headBranch = mergeGroup.headRef.replaceFirst('refs/heads/', '');
      final (:parsed, :pullRequestNumber, branch: _) =
          tryParseGitHubMergeQueueBranch(headBranch);
      final prNumber = parsed ? pullRequestNumber : 0;
      final reconciler = await _getReconciler(slug);
      if (reconciler != null) {
        await reconciler.reconcileMergeGroup(
          slug: slug,
          prNumber: prNumber,
          mergeGroupSha: mergeGroup.headSha,
        );
        await cache.set(
          subscriptionName,
          doneKey,
          utf8.encode('1'),
          ttl: const Duration(days: 7),
        );
      }
      return const ProcessCheckRunResult.success();
    } catch (e, s) {
      return _handleWantLgtmMergeGroupError(
        slug: slug,
        headSha: mergeGroup.headSha,
        messagePublishedOn: messagePublishedOn,
        error: e,
        stackTrace: s,
      );
    }
  }

  ProcessCheckRunResult _handleWantLgtmMergeGroupError({
    required RepositorySlug slug,
    required String headSha,
    required DateTime messagePublishedOn,
    required Object error,
    required StackTrace stackTrace,
  }) {
    // In package:github 9.26.0, AccessForbidden maps to HTTP 401 (which can
    // recover once the 8-minute installation token cache expires) and missing
    // content-type headers on 5xx responses throw TypeError, so only known
    // permanent client/config failures short-circuit retries.
    final isPermanentError =
        error is github.NotFound ||
        error is github.BadRequest ||
        error is github.ValidationFailed ||
        error is StateError;
    if (!config.flags.isWantLgtmRequiredForRepo(slug) || isPermanentError) {
      log.error(
        'Error reconciling WANT_LGTM in merge group for $slug/$headSha: '
        '$error\n$stackTrace',
      );
      return const ProcessCheckRunResult.success();
    }
    // Cap total merge_group retry age (including any preceding GoB sync wait)
    // from messagePublishedOn so CI scheduling is never stalled indefinitely.
    final duration = _now().difference(messagePublishedOn);
    if (duration < _maxWantLgtmMergeGroupRetryDuration) {
      log.warn(
        'Error reconciling required WANT_LGTM in merge group for '
        '$slug/$headSha (duration=$duration); retrying: $error\n$stackTrace',
      );
      return ProcessCheckRunResult.retrySoon(
        'Error reconciling required WANT_LGTM in merge group for '
        '$slug/$headSha: $error',
      );
    }
    log.error(
      'Error reconciling required WANT_LGTM in merge group for '
      '$slug/$headSha (exceeded retry window after $duration): '
      '$error\n$stackTrace',
    );
    return const ProcessCheckRunResult.success();
  }

  Future<ProcessCheckRunResult> _handleMergeGroupDestroyed(
    cocoon_checks.MergeGroupEvent mergeGroupEvent,
  ) async {
    final cocoon_checks.MergeGroupEvent(:mergeGroup, :reason) = mergeGroupEvent;
    final headSha = mergeGroup.headSha;
    final slug = mergeGroupEvent.repository!.slug();

    if (!config.supportedRepos.contains(slug)) {
      return const ProcessCheckRunResult.success();
    }

    log.info(
      'Merge group destroyed for $slug/$headSha because it was $reason.',
    );
    switch (reason) {
      case 'invalidated' || 'dequeued':
        await scheduler.cancelDestroyedMergeGroupTargets(headSha: headSha);
      case 'merged':
        log.info('Merge group for $slug/$headSha was merged successfully.');
      default:
        log.warn(
          'Unrecognized reason for merge group destroyed event: $reason',
        );
    }
    return const ProcessCheckRunResult.success();
  }

  Future<bool> _commitExistsInGob(PullRequest pr) async {
    final slug = pr.base!.repo!.slug();
    final sha = pr.mergeCommitSha!;
    return _shaExistsInGob(slug, sha);
  }

  Future<bool> _shaExistsInGob(RepositorySlug slug, String sha) async {
    final gobCommit = await gerritService.findMirroredCommit(slug, sha);
    return gobCommit != null;
  }

  /// Responds to the "dequeued" pull request event.
  ///
  /// See also: https://docs.github.com/en/webhooks/webhook-events-and-payloads?actionType=dequeued#pull_request
  Future<void> _respondToPullRequestDequeued(
    PullRequestEvent pullRequestEvent,
  ) async {
    final pr = pullRequestEvent.pullRequest!;
    final slug = pullRequestEvent.repository!.slug();
    final githubService = await config.createGithubService(slug);

    // Remove the autosubmit label when a pull request is kicked out of the
    // merge queue to avoid infinite loops.
    //
    // An example of an infinite loop:
    //
    // 1. Autosubmit bot is notified that a PR is ready (reviewed, all green, has `autosubmit` label).
    // 2. Autosubmit bot puts the PR onto the merge queue.
    // 3. The PR fails some tests in the merge queue.
    // 4. GitHub kicks the PR back, removing it from the merge queue.
    // 5. GOTO step 1.
    //
    // Removing the `autosubmit` label will prevent the autosubmit bot from
    // repeating the process, until a human looks at the PR, decides that it's
    // ready again, and manually adds the `autosubmit` label on it.
    final hasAutosubmitLabel =
        pr.labels?.any((label) => label.name == kAutosubmitLabel) ?? false;
    if (hasAutosubmitLabel) {
      await githubService.removeLabel(slug, pr.number!, kAutosubmitLabel);
    }
  }

  @useResult
  Future<ProcessCheckRunResult> _processPullRequestClosed(
    PullRequestEvent pullRequestEvent,
  ) async {
    final pr = pullRequestEvent.pullRequest!;

    // Cancel any outstanding presubmit jobs. They are useless after the PR is
    // closed. If the PR was merged, then the post-submit results will determine
    // what needs to be done about this PR (maybe it lands, or maybe it will be
    // reverted). If the PR was just closed and abandoned, well, that means we
    // don't care about it any more.
    await scheduler.cancelPreSubmitTargets(
      pullRequest: pr,
      reason: (!pr.merged!) ? 'Pull request closed' : 'Pull request merged',
    );

    if (!pr.merged!) {
      return const ProcessCheckRunResult.success();
    }

    log.debug('Pull request ${pr.number} was closed and merged.');

    if (await _commitExistsInGob(pr)) {
      log.debug(
        'Merged commit was found on GoB mirror. Scheduling postsubmit tasks...',
      );
      await scheduler.addPullRequest(pr);
      return const ProcessCheckRunResult.success();
    }
    final duration = _now().difference(pr.closedAt!);
    if (duration < _estimatedGitOnBorgMaximumSyncDuration) {
      return ProcessCheckRunResult.retrySoon(
        '${pr.mergeCommitSha!} was not found on GoB (duration=$duration). Retry.',
      );
    }
    return ProcessCheckRunResult.missingEntity(
      '${pr.mergeCommitSha!} was not found on GoB (duration=$duration).',
    );
  }

  /// Waives any open `in_progress` `WANT_LGTM` check run for [pr] to neutral on
  /// GitHub and in Firestore.
  ///
  /// Only calls GitHub when Firestore has an `in_progress` [WantLgtmState].
  /// Completing the check run keeps closed pull requests out of rollback
  /// sweeps. It also avoids a stuck check run if the pull request reopens after
  /// disabling `wantLgtm`.
  Future<bool> _waiveWantLgtmOnClose(PullRequest pr) async {
    final slug = pr.base?.repo?.slug();
    final prNumber = pr.number;
    if (slug == null || prNumber == null || prNumber <= 0) {
      return true;
    }
    try {
      final state = await WantLgtmState.fromFirestoreOrNull(
        firestoreService: firestore,
        slug: slug,
        pr: prNumber,
      );
      if (state != null && state.checkRunStatus == 'in_progress') {
        final checkWriter = WantLgtmCheckWriter(
          config: config,
          githubChecksUtil: _githubChecksUtil,
          firestoreService: firestore,
        );
        await checkWriter.writeWaivedCheckRun(
          slug: slug,
          prNumber: prNumber,
          checkRunId: state.checkRunId,
          headSha: state.headSha,
          reason: 'PR closed',
          existingState: state,
        );
      }
      return true;
    } catch (e, s) {
      log.error(
        'Error waiving WANT_LGTM check run on close for $slug #$prNumber: $e\n$s',
      );
      return false;
    }
  }

  PullRequestEvent? _getPullRequestEvent(String request) {
    try {
      return PullRequestEvent.fromJson(
        json.decode(request) as Map<String, dynamic>,
      );
    } on FormatException catch (e) {
      log.warn('Failed to parse $request', e);
      return null;
    }
  }

  Future<Response> _handleIssues(String rawRequest) async {
    final issueEvent = _getIssueEvent(rawRequest);
    if (issueEvent == null) {
      throw const BadRequestException('Expected issue event.');
    }
    final slug = issueEvent.repository?.slug();
    if (slug == null || !config.supportedRepos.contains(slug)) {
      return Response.emptyOk;
    }
    if (issueService case final service?) {
      await service.handleIssueEvent(issueEvent);
    }
    return Response.emptyOk;
  }

  IssueEvent? _getIssueEvent(String request) {
    try {
      return IssueEvent.fromJson(jsonDecode(request) as Map<String, dynamic>);
    } catch (e, s) {
      log.warn('_getIssueEvent: Failed to parse $request', e, s);
      return null;
    }
  }

  LabeledEvent? _getLabeledEvent(String request) {
    try {
      return LabeledEvent.fromJson(
        json.decode(request) as Map<String, dynamic>,
      );
    } catch (e, s) {
      log.warn('_getLabeledEvent: Failed to parse $request', e, s);
      return null;
    }
  }

  Future<WantLgtmReconciler?> _getReconciler(
    RepositorySlug slug, {
    int? prNumber,
  }) async {
    if (!config.flags.wantLgtm.isEnabledForRepo(slug) &&
        !await _hasInProgressWantLgtmState(slug, prNumber)) {
      return null;
    }
    if (_wantLgtmReconciler != null) {
      return _wantLgtmReconciler;
    }
    final graphQLClient = await config.createGitHubGraphQLClient();
    return WantLgtmReconciler(
      config: config,
      graphQLClient: WantLgtmGraphQLClient(graphQLClient),
      checkWriter: WantLgtmCheckWriter(
        config: config,
        githubChecksUtil: _githubChecksUtil,
        firestoreService: firestore,
      ),
      firestoreService: firestore,
    );
  }

  Future<bool> _hasInProgressWantLgtmState(
    RepositorySlug slug,
    int? prNumber,
  ) async {
    if (prNumber == null || prNumber <= 0) {
      return false;
    }
    final existing = await WantLgtmState.fromFirestoreOrNull(
      firestoreService: firestore,
      slug: slug,
      pr: prNumber,
    );
    return existing != null && existing.checkRunStatus == 'in_progress';
  }

  Future<Response> _handlePullRequestReview(String rawRequest) async {
    final event = jsonDecode(rawRequest) as Map<String, dynamic>;
    final reviewEvent = PullRequestReviewEvent.fromJson(event);
    final action = reviewEvent.action;
    if (action != 'submitted' && action != 'dismissed') {
      return Response.emptyOk;
    }
    final repository = reviewEvent.repository;
    final pr = reviewEvent.pullRequest;
    final prNumber = pr?.number;
    if (repository == null || pr == null || prNumber == null) {
      log.warn(
        '$GithubWebhookSubscription._handlePullRequestReview: missing repo or pr',
      );
      return Response.emptyOk;
    }
    final slug = repository.slug();
    if (!config.supportedRepos.contains(slug) &&
        !config.flags.wantLgtm.isEnabledForRepo(slug)) {
      log.warn(
        '$GithubWebhookSubscription._handlePullRequestReview: repo $slug is not enabled for CI or WANT_LGTM (pr $prNumber)',
      );
    }
    await _reconcileWantLgtmForPr(
      slug: slug,
      prNumber: prNumber,
      pullRequest: pr,
      triggerReason: 'review_$action',
    );
    return Response.emptyOk;
  }
}

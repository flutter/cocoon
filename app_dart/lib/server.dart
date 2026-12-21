// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math';

import 'cocoon_service.dart';
import 'src/request_handlers/analyze_logs.dart';
import 'src/request_handlers/get_engine_artifacts_ready.dart';
import 'src/request_handlers/get_led_job.dart';
import 'src/request_handlers/get_presubmit_guard.dart';
import 'src/request_handlers/get_presubmit_guard_summaries.dart';
import 'src/request_handlers/get_presubmit_job.dart';
import 'src/request_handlers/get_tree_status_changes.dart';
import 'src/request_handlers/github_webhook_replay.dart';
import 'src/request_handlers/lookup_hash.dart';
import 'src/request_handlers/merge_queue_hooks.dart';
import 'src/request_handlers/rerun_all_failed_jobs.dart';
import 'src/request_handlers/rerun_failed_job.dart';
import 'src/request_handlers/scheduler/refresh_status_rows.dart';
import 'src/request_handlers/trigger_workflow.dart';
import 'src/request_handlers/update_discord_status.dart';
import 'src/request_handlers/update_suppressed_test.dart';
import 'src/request_handlers/update_tree_status.dart';
import 'src/request_handlers/vacuum_want_lgtm.dart';
import 'src/service/big_query.dart';
import 'src/service/build_status_service.dart';
import 'src/service/commit_service.dart';
import 'src/service/content_aware_hash_service.dart';
import 'src/service/discord_service.dart';
import 'src/service/log_analyzer.dart';
import 'src/service/scheduler/ci_yaml_fetcher.dart';
import 'src/service/status_row_cache.dart';

typedef Server = Future<void> Function(Request);

/// Creates a service with the given dependencies.
Server createServer({
  required Config config,
  required FirestoreService firestore,
  required BigQueryService bigQuery,
  required CacheService cache,
  required CloudKmsService cloudKms,
  required AuthenticationProvider dashboardAuthProvider,
  required AuthenticationProvider swarmingAuthProvider,
  required AuthenticationProvider cronAuthProvider,
  required BranchService branchService,
  required BuildBucketClient buildBucketClient,
  required LuciBuildService luciBuildService,
  required GithubChecksService githubChecksService,
  required CommitService commitService,
  required GerritService gerritService,
  required Scheduler scheduler,
  required CiYamlFetcher ciYamlFetcher,
  required BuildStatusService buildStatusService,
  required ContentAwareHashService contentAwareHashService,
  required AuthenticationProvider presubmitAuthProvider,
  required LogAnalyzer logAnalyzer,
  StatusRowCache? statusRows,
}) {
  final githubWebhook = GithubWebhook(
    config: config,
    pubsub: const PubSub(),
    secret: config.webhookKey,
    topic: 'github-webhooks',
    firestore: firestore,
  );

  final suppressionService = TestSuppression(
    firestore: firestore,
    cache: cache,
  );

  final issueService = IssueService(
    firestore: firestore,
    suppressionService: suppressionService,
  );

  final presubmitBuildCompletionService = PresubmitBuildCompletionService(
    config: config,
    firestore: firestore,
    githubChecksService: githubChecksService,
    contentAwareHash: contentAwareHashService,
    scheduler: scheduler,
  );

  final handlers = <String, RequestHandler>{
    '/api/analyze-logs': AnalyzeLogs(
      config: config,
      authenticationProvider: presubmitAuthProvider,
      luciBuildService: luciBuildService,
      firestore: firestore,
      logAnalyzer: logAnalyzer,
    ),
    '/api/create-branch': CreateBranch(
      branchService: branchService,
      config: config,
      authenticationProvider: dashboardAuthProvider,
    ),
    '/api/dart-internal-subscription': DartInternalSubscription(
      cache: cache,
      config: config,
      firestore: firestore,
    ),
    '/api/flush-cache': FlushCache(
      config: config,
      authenticationProvider: dashboardAuthProvider,
      cache: cache,
    ),
    '/api/github-webhook-pullrequest': githubWebhook,
    '/api/github-webhook-replay': GithubWebhookReplay(
      config: config,
      authenticationProvider: dashboardAuthProvider,
      firestoreService: firestore,
      githubWebhook: githubWebhook,
    ),
    // TODO(chillers): Move to release service. https://github.com/flutter/flutter/issues/132082
    '/api/github/frob-webhook': GithubWebhook(
      config: config,
      pubsub: const PubSub(),
      secret: config.frobWebhookKey,
      topic: 'frob-webhooks',
    ),
    '/api/github/webhook-subscription': GithubWebhookSubscription(
      config: config,
      cache: cache,
      gerritService: gerritService,
      scheduler: scheduler,
      commitService: commitService,
      firestore: firestore,
      issueService: issueService,
    ),
    '/api/v2/presubmit-luci-subscription': PresubmitLuciSubscription(
      cache: cache,
      config: config,
      luciBuildService: luciBuildService,
      githubChecksService: githubChecksService,
      presubmitBuildCompletionService: presubmitBuildCompletionService,
      ciYamlFetcher: ciYamlFetcher,
      firestore: firestore,
    ),
    '/api/v2/presubmit-ordered-subscription': PresubmitOrderedSubscription(
      cache: cache,
      config: config,
      luciBuildService: luciBuildService,
      githubChecksService: githubChecksService,
      presubmitBuildCompletionService: presubmitBuildCompletionService,
      ciYamlFetcher: ciYamlFetcher,
      firestore: firestore,
    ),
    '/api/v2/postsubmit-luci-subscription': PostsubmitLuciSubscription(
      cache: cache,
      config: config,
      githubChecksService: githubChecksService,
      ciYamlFetcher: ciYamlFetcher,
      luciBuildService: luciBuildService,
      firestore: firestore,
    ),
    '/api/push-build-status-to-github': PushBuildStatusToGithub(
      config: config,
      authenticationProvider: cronAuthProvider,
      buildStatusService: buildStatusService,
      firestore: firestore,
      bigQuery: bigQuery,
    ),
    '/api/push-gold-status-to-github': PushGoldStatusToGithub(
      config: config,
      authenticationProvider: dashboardAuthProvider,
      firestore: firestore,
    ),
    '/api/rerun-failed-job': RerunFailedJob(
      config: config,
      authenticationProvider: presubmitAuthProvider,
      scheduler: scheduler,
      luciBuildService: luciBuildService,
      firestore: firestore,
    ),
    '/api/rerun-all-failed-jobs': RerunAllFailedJobs(
      config: config,
      authenticationProvider: presubmitAuthProvider,
      scheduler: scheduler,
      luciBuildService: luciBuildService,
      firestore: firestore,
    ),
    // I do not believe these receive a build message.
    '/api/rerun-prod-task': RerunProdTask(
      config: config,
      authenticationProvider: dashboardAuthProvider,
      luciBuildService: luciBuildService,
      ciYamlFetcher: ciYamlFetcher,
      firestore: firestore,
    ),
    '/api/reset-try-task': ResetTryTask(
      config: config,
      authenticationProvider: dashboardAuthProvider,
      scheduler: scheduler,
    ),
    '/api/v2/reset-try-task': ResetTryTask(
      config: config,
      authenticationProvider: dashboardAuthProvider,
      scheduler: scheduler,
    ),
    '/api/update-tree-status': UpdateTreeStatus(
      config: config,
      authenticationProvider: dashboardAuthProvider,
      firestore: firestore,
    ),
    '/api/get-tree-status': GetTreeStatus(
      config: config,
      authenticationProvider: dashboardAuthProvider,
      firestore: firestore,
    ),

    /// Returns the presubmit guard status for a given slug and commit SHA.
    ///
    /// Consolidates multiple [PresubmitGuard] records (one per stage) into a single response.
    ///
    /// GET: /api/public/get-presubmit-guard
    ///
    /// Parameters:
    ///   sha: (string in query) required. The commit SHA to query for.
    ///   repo: (string in query) optional. The repository name. Defaults to 'flutter'.
    ///   owner: (string in query) optional. The repository owner. Defaults to 'flutter'.
    ///
    /// Response: Status 200 OK
    /// Returns [PresubmitGuardResponse]:
    ///  {
    ///    "pr_num": 123,
    ///    "check_run_id": 456,
    ///    "author": "dash",
    ///    "stages": [
    ///      {
    ///        "name": "fusion",
    ///        "created_at": 123456789,
    ///        "jobs": {
    ///          "test1": "Succeeded",
    ///          "test2": "In Progress"
    ///        }
    ///      }
    ///    ]
    ///  }
    '/api/public/get-presubmit-guard': GetPresubmitGuard(
      config: config,
      firestore: firestore,
    ),
    '/api/public/get-presubmit-guard-summaries': GetPresubmitGuardSummaries(
      config: config,
      firestore: firestore,
    ),
    '/api/public/get-presubmit-job': GetPresubmitJob(
      config: config,
      firestore: firestore,
    ),
    '/api/update-suppressed-test': UpdateSuppressedTest(
      authenticationProvider: dashboardAuthProvider,
      suppressionService: suppressionService,
      config: config,
    ),
    '/api/merge_queue_hooks': MergeQueueHooks(
      authenticationProvider: dashboardAuthProvider,
      firestore: firestore,
      config: config,
    ),
    '/api/scheduler/batch-backfiller': BatchBackfiller(
      config: config,
      authenticationProvider: cronAuthProvider,
      ciYamlFetcher: ciYamlFetcher,
      luciBuildService: luciBuildService,
      firestore: firestore,
    ),
    '/api/v2/scheduler/batch-request-subscription':
        SchedulerRequestSubscription(
          cache: cache,
          config: config,
          buildBucketClient: buildBucketClient,
          presubmitBuildCompletionService: presubmitBuildCompletionService,
        ),
    // Called by cron.yaml once a minute.
    if (statusRows != null)
      '/api/scheduler/refresh-status-rows': RefreshStatusRows(
        config: config,
        authenticationProvider: cronAuthProvider,
        statusRows: statusRows,
      ),
    '/api/scheduler/vacuum-stale-tasks': VacuumStaleTasks(
      config: config,
      authenticationProvider: cronAuthProvider,
      luciBuildService: luciBuildService,
      firestore: firestore,
      branchService: branchService,
    ),
    '/api/update_existing_flaky_issues': UpdateExistingFlakyIssue(
      config: config,
      authenticationProvider: cronAuthProvider,
      bigQuery: bigQuery,
      ciYamlFetcher: ciYamlFetcher,
    ),
    '/api/check_flaky_builders': CheckFlakyBuilders(
      config: config,
      authenticationProvider: cronAuthProvider,
      bigQuery: bigQuery,
      testSuppression: suppressionService,
    ),
    '/api/file_flaky_issue_and_pr': FileFlakyIssueAndPR(
      config: config,
      authenticationProvider: cronAuthProvider,
      bigQuery: bigQuery,
      testSuppression: suppressionService,
    ),
    '/api/vacuum-github-commits': VacuumGithubCommits(
      config: config,
      authenticationProvider: cronAuthProvider,
      scheduler: scheduler,
    ),
    '/api/v2/vacuum-github-commits': VacuumGithubCommits(
      config: config,
      authenticationProvider: cronAuthProvider,
      scheduler: scheduler,
    ),
    '/api/vacuum-want-lgtm': VacuumWantLgtm(
      config: config,
      authenticationProvider: cronAuthProvider,
      firestore: firestore,
    ),

    /// Temporary API to trigger a dispatch-able workflow from Cocoon.
    '/api/trigger-workflow': TriggerWorkflow(
      authenticationProvider: dashboardAuthProvider,
      config: config,
    ),

    '/api/lookup-hash': LookupHash(
      contentAwareHashService: contentAwareHashService,
      config: config,
      authenticationProvider: dashboardAuthProvider,
    ),

    /// Returns status of the framework tree.
    ///
    /// Returns a JSON object with the status of the tree and the list of
    /// offending tasks.
    ///
    /// GET: /api/public/build-status
    ///
    /// Parameters:
    ///   branch: (string in query) default: 'master'. Name of the repo branch.
    ///
    /// Response: Status 200 OK
    /// Returns [BuildStatusResponse]:
    ///  {
    ///    "buildStatus": "failure",
    ///    "failingTasks": [ "win_tool_tests_commands", "win_build_test", "win_module_test"]
    ///   }
    '/api/public/build-status': CacheRequestHandler(
      cache: cache,
      config: config,
      delegate: GetBuildStatus(
        config: config,
        buildStatusService: buildStatusService,
      ),
      ttl: const Duration(seconds: 15),
    ),
    '/api/public/build-status-badge': CacheRequestHandler(
      cache: cache,
      config: config,
      delegate: GetBuildStatusBadge(
        config: config,
        buildStatusService: buildStatusService,
      ),
      ttl: const Duration(seconds: 15),
    ),
    '/api/public/suppressed-tests': CacheRequestHandler(
      cache: cache,
      config: config,
      delegate: GetSuppressedTests(config: config, firestore: firestore),
      ttl: const Duration(seconds: 15),
    ),
    '/api/public/update-discord-status': CacheRequestHandler(
      cache: cache,
      config: config,
      delegate: UpdateDiscordStatus(
        config: config,
        discord: DiscordService(config: config),
        buildStatusService: buildStatusService,
        firestore: firestore,
      ),
      ttl: const Duration(seconds: 15),
    ),
    '/api/public/engine-artifacts-ready': CacheRequestHandler(
      cache: cache,
      config: config,
      delegate: GetEngineArtifactsReady(config: config, firestore: firestore),
      ttl: const Duration(minutes: 5),
    ),
    '/api/public/get-release-branches': CacheRequestHandler(
      cache: cache,
      config: config,
      delegate: GetReleaseBranches(
        config: config,
        branchService: branchService,
      ),
      ttl: const Duration(hours: 1),
    ),

    /// Returns task results for commits.
    ///
    /// Returns result details about each task in each checklist for every commit.
    ///
    /// GET: /api/public/get-status
    ///
    /// Parameters:
    ///   branch: (string in query) default: 'master'. Name of the repo branch.
    ///   lastCommitSha: (string in query) optional. SHA of a commit; only commits created before it are returned.
    ///
    /// Response: Status: 200 OK
    ///   {"Commits":[
    ///     {"Commit":{
    ///        "FlutterRepositoryPath":"flutter/flutter",
    ///        "CreateTimestamp":1620134239000,
    ///        "Sha":"7f1d1414cc5f0b0317272ced49a9c0b44e5c3af8",
    ///        "Message":"Revert \"Migrate to ChannelBuffers.push\"",
    ///        "Author":{"Login":"renyou","avatar_url":"https://avatars.githubusercontent.com/u/666474?v=4"},
    ///        "Branch":"master"},
    ///      "Tasks":[
    ///        {"CreateTimestamp":1620134239000,
    ///         "StartTimestamp":0,
    ///         "EndTimestamp":1620136203757,
    ///         "Attempts":1,
    ///         "IsBringup":false,
    ///         "IsFlaky":false,
    ///         "Status":"Succeeded",
    ///         "BuildNumberList":[1279],
    ///         "BuilderName":"Linux cubic_bezier_perf__e2e_summary",
    ///         "LastAttemptFailed":false,
    ///         "CurrentBuildNumber":1279}
    ///      ]}
    ///   ]}
    '/api/public/get-status': CacheRequestHandler(
      cache: cache,
      config: config,
      delegate: GetStatus(
        config: config,
        buildStatusService: buildStatusService,
        firestore: firestore,
        statusRows: statusRows,
      ),
    ),

    '/api/public/get-green-commits': GetGreenCommits(
      config: config,
      buildStatusService: buildStatusService,
    ),
    '/api/public/get-led-job': CacheRequestHandler(
      cache: cache,
      config: config,
      delegate: GetLedJob(
        config: config,
        firestore: firestore,
        ciYamlFetcher: ciYamlFetcher,
        luciBuildService: luciBuildService,
        contentAwareHashService: contentAwareHashService,
      ),
    ),

    /// Record GitHub API quota usage in BigQuery.
    ///
    /// Pushes data to BigQuery for metric collection to
    /// analyze usage over time.
    ///
    /// This api is called via cron job.
    ///
    /// GET: /api/public/github-rate-limit-status
    ///
    /// Response: Status 200 OK
    '/api/public/github-rate-limit-status': CacheRequestHandler(
      config: config,
      cache: cache,
      ttl: const Duration(minutes: 1),
      delegate: GithubRateLimitStatus(config: config, bigQuery: bigQuery),
    ),
    '/api/public/repos': GetRepos(config: config),

    /// Returns Cocoon's active ECDSA P-384 public keys in RFC 7517 JWKS format.
    ///
    /// GET: /api/v1/jwks
    ///
    /// Response: Status 200 OK
    ///   {"keys": [{"kty": "EC", "crv": "P-384", "use": "sig", "alg": "ES384", "kid": "...", "x": "...", "y": "..."}]}
    '/api/v1/jwks': GetJwks(config: config, cache: cache, cloudKms: cloudKms),

    /// Handler for AppEngine to identify when dart server is ready to serve requests.
    '/readiness_check': ReadinessCheck(config: config),
  };

  return (Request request) async {
    if (handlers.containsKey(request.uri.path)) {
      final handler = handlers[request.uri.path]!;
      await handler.service(request);
    } else {
      /// Requests with query parameters and anchors need to be trimmed to get the file path.
      // TODO(chillers): Use toFilePath(), https://github.com/dart-lang/sdk/issues/39373
      final queryIndex = request.uri.path.contains('?')
          ? request.uri.path.indexOf('?')
          : request.uri.path.length;
      final anchorIndex = request.uri.path.contains('#')
          ? request.uri.path.indexOf('#')
          : request.uri.path.length;

      /// Trim to the first instance of an anchor or query.
      final int trimIndex = min(queryIndex, anchorIndex);
      final filePath = request.uri.path.substring(0, trimIndex);

      const redirects = <String, String>{'/build.html': '/#/build'};
      if (redirects.containsKey(filePath)) {
        return request.response.redirect(
          Uri.parse(redirects[filePath]!),
          status: HttpStatus.permanentRedirect,
        );
      }
      await StaticFileHandler(filePath, config: config).service(request);
    }
  };
}

// Copyright 2021 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_server/logging.dart';
import 'package:collection/collection.dart';
import 'package:github/github.dart';
import 'package:github/hooks.dart';
import 'package:googleapis/bigquery/v2.dart';
import 'package:googleapis/firestore/v1.dart' as g;
import 'package:meta/meta.dart';

import '../foundation/utils.dart';
import '../model/ci_yaml/ci_yaml.dart';
import '../model/ci_yaml/target.dart';
import '../model/commit_ref.dart';
import '../model/firestore/base.dart';
import '../model/firestore/commit.dart' as fs;
import '../model/firestore/pr_check_runs.dart';
import '../model/firestore/task.dart' as fs;
import '../model/github/checks.dart' as cocoon_checks;
import '../model/github/checks.dart' show MergeGroup;
import '../model/github/workflow_job.dart';
import '../model/proto/internal/scheduler.pb.dart' as pb;
import '../request_handling/exceptions.dart';
import '../request_handling/http_utils.dart';
import 'big_query.dart';
import 'cache_service.dart';
import 'config.dart';
import 'content_aware_hash_service.dart';
import 'firestore.dart';
import 'firestore/unified_check_run.dart';
import 'get_files_changed.dart';
import 'github_checks_service.dart';
import 'github_service.dart';
import 'luci_build_service.dart';
import 'luci_build_service/engine_artifacts.dart';
import 'luci_build_service/pending_task.dart';
import 'scheduler/ci_yaml_fetcher.dart';
import 'scheduler/files_changed_optimization.dart';
import 'scheduler/policy.dart';
import 'scheduler/process_check_run_result.dart';

/// Scheduler service to validate all commits to supported Flutter repositories.
///
/// Scheduler responsibilities include:
///   1. Tracking commits in Cocoon
///   2. Ensuring commits are validated (via scheduling tasks against commits)
///   3. Retry mechanisms for tasks
class Scheduler {
  Scheduler({
    required CacheService cache,
    required Config config,
    required GithubChecksService githubChecksService,
    required LuciBuildService luciBuildService,
    required GithubService githubService,
    required GetFilesChanged getFilesChanged,
    required CiYamlFetcher ciYamlFetcher,
    required ContentAwareHashService contentAwareHash,
    required FirestoreService firestore,
    required BigQueryService bigQuery,
  }) : _cache = cache,
       _luciBuildService = luciBuildService,
       _githubChecksService = githubChecksService,
       _config = config,
       _getFilesChanged = getFilesChanged,
       _ciYamlFetcher = ciYamlFetcher,
       _contentAwareHash = contentAwareHash,
       _firestore = firestore,
       _bigQuery = bigQuery,
       _filesChangedOptimizer = FilesChangedOptimizer(
         getFilesChanged: getFilesChanged,
         ciYamlFetcher: ciYamlFetcher,
         config: config,
       );

  final CacheService _cache;
  final GetFilesChanged _getFilesChanged;
  final Config _config;
  final GithubChecksService _githubChecksService;
  final CiYamlFetcher _ciYamlFetcher;
  final ContentAwareHashService _contentAwareHash;
  final LuciBuildService _luciBuildService;
  final FilesChangedOptimizer _filesChangedOptimizer;
  final FirestoreService _firestore;
  final BigQueryService _bigQuery;

  /// Name of the subcache to store scheduler related values in redis.
  static const String subcacheName = 'scheduler';

  /// Maximum number of concurrent Firestore queries when evaluating postsubmit
  /// scheduling policies for a commit's targets.
  static const int _maxConcurrentTaskQueries = 20;

  /// TTL for the per-commit distributed lock preventing concurrent creation of
  /// the same commit and its tasks.
  static const Duration _addCommitLockTtl = Duration(minutes: 5);

  /// Ensure [commits] exist in Cocoon.
  ///
  /// If the commit already exists, it is ignored.
  ///
  /// Otherwise it is stored in Firestore, and scheduled, if appropriate.
  Future<void> addCommits(List<fs.Commit> commits) async {
    final newCommits = await _getMissingCommits(commits);
    log.debug('Found ${newCommits.length} new commits on GitHub');
    for (final commit in newCommits) {
      if (!await _tryAddCommit(commit)) {
        log.info(
          'Commit ${commit.sha} is currently being added by another instance; '
          'skipping.',
        );
      }
    }
  }

  /// Schedule tasks against [PullRequest].
  ///
  /// If [PullRequest] was merged, schedule prod tasks against it.
  /// Otherwise, a warning is logged and nothing is scheduled; presubmit (try)
  /// tasks are scheduled by [triggerPresubmitTargets] instead.
  Future<void> addPullRequest(PullRequest pr) async {
    // TODO(chillers): Support triggering on presubmit. https://github.com/flutter/flutter/issues/77858
    if (!pr.merged!) {
      log.warn(
        'Only pull requests that were closed and merged should have tasks scheduled',
      );
      return;
    }

    final sha = pr.mergeCommitSha!;
    if (await _commitExistsInFirestore(sha: sha)) {
      log.debug('$sha already exists in Firestore. Scheduling skipped.');
      return;
    }

    log.debug('Scheduling $sha via GitHub webhook');
    final mergedCommit = fs.Commit.fromGithubPullRequest(pr);
    if (!await _tryAddCommit(mergedCommit)) {
      throw ServiceUnavailable(
        'Commit $sha is currently being added by another instance',
      );
    }
  }

  /// Processes postsubmit tasks under a per-commit distributed lock.
  ///
  /// Returns `false` if the lock could not be acquired because another instance
  /// is currently adding [commit]; otherwise returns `true`.
  Future<bool> _tryAddCommit(fs.Commit commit) async {
    if (!_config.supportedRepos.contains(commit.slug)) {
      log.debug('Skipping ${commit.sha} as repo is not supported');
      return true;
    }

    return _cache.tryLock(
      'add_commit_${commit.sha}',
      () => _addCommitLocked(commit),
      _addCommitLockTtl,
      3,
    );
  }

  Future<void> _addCommitLocked(fs.Commit commit) async {
    // Re-check inside the lock in case another instance added this commit while
    // we were waiting to acquire the lock.
    if (await _commitExistsInFirestore(sha: commit.sha)) {
      log.debug(
        '${commit.sha} already exists in Firestore. Scheduling skipped.',
      );
      return;
    }

    final contentHash = await _contentAwareHash.getHashByCommitSha(commit.sha);

    final _TaskCommitScheduling scheduling;
    if (Config.defaultBranch(commit.slug) == commit.branch) {
      scheduling = _TaskCommitScheduling.defaultUseTargetSchedulingPolicy;
    } else {
      scheduling = _TaskCommitScheduling.nonDefaultBranchSkipTestsByDefault;
    }

    final ciYaml = await _ciYamlFetcher.getCiYamlByCommit(
      commit.toRef(),
      postsubmit: true,
    );
    final targets = ciYaml.postsubmitTargets();
    final isFusion = commit.slug == Config.flutterSlug;
    if (isFusion) {
      final fusionPostTargets = ciYaml.postsubmitTargets(
        type: CiType.fusionEngine,
      );
      targets.addAll(fusionPostTargets);
      // Note on post submit targets: CiYaml filters out release_true for release branches and fusion trees
    }

    final tasks = [
      ...targets.map((t) => fs.Task.initialFromTarget(t, commit: commit)),
    ];
    final toBeScheduled = await _evaluateSchedulingPolicies(
      commit: commit,
      targets: targets,
      tasks: tasks,
      scheduling: scheduling,
    );

    log.info(
      'Initial targets created for $commit: '
      '${targets.map((t) => '"${t.name}"').join(', ')}',
    );
    final wasAdded = await _addCommitFirestore(commit, tasks);
    if (!wasAdded) {
      return;
    }

    log.info(
      'Immediately scheduled tasks for $commit: '
      '${toBeScheduled.map((t) => '"${t.taskName}"').join(', ')}',
    );
    await _batchScheduleBuilds(
      commit.toRef(),
      toBeScheduled,
      contentHash: contentHash,
    );
    await _uploadToBigQuery(commit);
  }

  /// Evaluates postsubmit scheduling policies for [targets], updating [tasks]
  /// in place and returning the subset of tasks to schedule immediately.
  Future<List<PendingTask>> _evaluateSchedulingPolicies({
    required fs.Commit commit,
    required List<Target> targets,
    required List<fs.Task> tasks,
    required _TaskCommitScheduling scheduling,
  }) async {
    final tasksByName = <String, fs.Task>{};
    for (final task in tasks) {
      if (tasksByName.containsKey(task.taskName)) {
        throw StateError('Duplicate task name: ${task.taskName}');
      }
      tasksByName[task.taskName] = task;
    }

    final targetsToEvaluate = <({Target target, fs.Task task})>[];
    for (final target in targets) {
      final task = tasksByName[target.name]!;
      // For flutter/flutter builds (non-master branch), we mark all builds that
      // do not build the engine as "skipped" for later manual scheduling. Most
      // branches won't have any release builds at this stage, but experimental
      // branches *will*, which is why "!target.isReleaseBuild" is used.
      //
      // See https://github.com/flutter/flutter/issues/169088.
      if (scheduling.skipPostsubmitTasks && !target.isReleaseBuild) {
        task.setStatus(TaskStatus.skipped);
        continue;
      }
      if (target.schedulerPolicy is OmitPolicy) {
        continue;
      }
      targetsToEvaluate.add((target: target, task: task));
    }

    final toBeScheduled = <PendingTask>[];
    for (
      var i = 0;
      i < targetsToEvaluate.length;
      i += _maxConcurrentTaskQueries
    ) {
      final batch = targetsToEvaluate.sublist(
        i,
        min(i + _maxConcurrentTaskQueries, targetsToEvaluate.length),
      );
      toBeScheduled.addAll(
        await _evaluatePolicyBatch(commitSha: commit.sha, batch: batch),
      );
    }
    return toBeScheduled;
  }

  Future<List<PendingTask>> _evaluatePolicyBatch({
    required String commitSha,
    required List<({Target target, fs.Task task})> batch,
  }) async {
    final priorities = await Future.wait(
      batch.map((entry) async {
        final recentTasks = await _firestore.queryRecentTasks(
          name: entry.task.taskName,
        );
        return entry.target.schedulerPolicy.triggerPriority(
          taskName: entry.task.taskName,
          commitSha: commitSha,
          recentTasks: recentTasks,
        );
      }),
    );

    final scheduled = <PendingTask>[];
    for (var i = 0; i < batch.length; i++) {
      final priority = priorities[i];
      if (priority != null) {
        final (:target, :task) = batch[i];
        // Mark task as in progress to ensure it isn't scheduled over
        task.setStatus(TaskStatus.inProgress);
        scheduled.add(
          PendingTask(
            target: target,
            taskName: task.taskName,
            priority: priority,
            currentAttempt: 1,
          ),
        );
      }
    }
    return scheduled;
  }

  /// Writes [commit] and its [tasks] to Firestore in a single transaction if
  /// [commit] does not already exist.
  ///
  /// Returns `true` if the documents were created, or `false` if [commit]
  /// already existed in Firestore (for example, added concurrently by another
  /// instance or cron job).
  Future<bool> _addCommitFirestore(
    fs.Commit commit,
    List<fs.Task> tasks,
  ) async {
    final transaction = await _firestore.beginTransaction();

    Future<void> rollbackQuietly() async {
      try {
        await _firestore.rollback(transaction);
      } catch (rollbackError, rollbackStack) {
        log.warn(
          'Failed to rollback transaction for commit ${commit.sha}',
          rollbackError,
          rollbackStack,
        );
      }
    }

    final fs.Commit? existing;
    try {
      existing = await fs.Commit.tryFromFirestoreBySha(
        _firestore,
        sha: commit.sha,
        transaction: transaction,
      );
    } catch (_) {
      await rollbackQuietly();
      rethrow;
    }

    if (existing != null) {
      await rollbackQuietly();
      log.info(
        'Commit ${commit.sha} already exists in Firestore; skipping write '
        'and build scheduling.',
      );
      return false;
    }

    // Do not roll back if commit fails; Firestore automatically aborts the
    // transaction on a failed commit.
    try {
      await _firestore.commit(
        transaction,
        documentsToWrites([...tasks, commit], exists: false),
      );
      return true;
    } on g.DetailedApiRequestError catch (e) {
      if (e.status == HttpStatus.conflict &&
          await _commitExistsInFirestore(sha: commit.sha)) {
        log.info(
          'Commit ${commit.sha} already exists in Firestore (conflict on '
          'commit); skipping build scheduling.',
        );
        return false;
      }
      rethrow;
    }
  }

  /// Schedule all builds in batch requests instead of a single request.
  ///
  /// Each batch request contains [Config.batchSize] builds to be scheduled.
  Future<void> _batchScheduleBuilds(
    CommitRef commit,
    List<PendingTask> toBeScheduled, {
    String? contentHash,
  }) async {
    final batchLog = StringBuffer(
      'Scheduling ${toBeScheduled.length} tasks in batches for ${commit.sha} as follows:\n',
    );
    final futures = <Future<void>>[];
    for (var i = 0; i < toBeScheduled.length; i += _config.batchSize) {
      final batch = toBeScheduled.sublist(
        i,
        min(i + _config.batchSize, toBeScheduled.length),
      );
      batchLog.writeln('  - ${batch.map((t) => '"${t.taskName}"').join(', ')}');
      futures.add(
        _luciBuildService.schedulePostsubmitBuilds(
          commit: commit,
          toBeScheduled: batch,
          contentHash: contentHash,
        ),
      );
    }
    log.info('$batchLog');
    await Future.wait<void>(futures);
  }

  /// Return subset of [commits] not stored in Firestore.
  Future<List<fs.Commit>> _getMissingCommits(List<fs.Commit> commits) async {
    final newCommits = <fs.Commit>[];
    // Ensure commits are sorted from newest to oldest (descending order)
    commits.sort((a, b) => b.createTimestamp.compareTo(a.createTimestamp));
    for (final commit in commits) {
      // Cocoon may randomly drop commits, so check the entire list.
      if (!await _commitExistsInFirestore(sha: commit.sha)) {
        newCommits.add(commit);
      }
    }

    // Commits are returned in the order sorted above: newest to oldest.
    return newCommits;
  }

  /// Whether [Commit] already exists in Firestore.
  ///
  /// Firestore is Cocoon's source of truth for what commits have been
  /// scheduled. Since webhooks or cron jobs can schedule commits, we must
  /// verify a commit has not already been scheduled.
  Future<bool> _commitExistsInFirestore({required String sha}) async {
    final commit = await fs.Commit.tryFromFirestoreBySha(_firestore, sha: sha);
    return commit != null;
  }

  /// Cancel all incomplete targets against a pull request.
  Future<void> cancelPreSubmitTargets({
    required PullRequest pullRequest,
    String reason = 'Newer commit available',
  }) async {
    log.info('Cancelling presubmit targets with buildbucket v2.');
    await _luciBuildService.cancelBuilds(
      pullRequest: pullRequest,
      reason: reason,
    );
  }

  /// Schedule presubmit targets against a pull request.
  ///
  /// Cancels all existing targets then schedules the targets.
  ///
  /// Schedules a [Config.kCiYamlCheckName] to validate [CiYamlSet] is valid and all builds were able to be triggered.
  /// If [builderTriggerList] is specified, then trigger only those targets.
  Future<void> triggerPresubmitTargets({
    required PullRequest pullRequest,
    String reason = 'Newer commit available',
    List<String>? builderTriggerList,
  }) async {
    // To avoid re-running all checks if the CICD label is removed and added
    // after presubmits have started, check if builds already exist for the
    // current SHA. If builds already exist, there is no need to cancel them
    // and create new ones.
    final sha = pullRequest.head!.sha!;
    final tryBuilds = await _luciBuildService.getTryBuildsBySha(sha: sha);
    if (tryBuilds.isNotEmpty) {
      log.info(
        'CICD label was already applied to pr:${pullRequest.number} for sha:$sha and ${tryBuilds.length} jobs have been already scheduled, skipping.',
      );
      return;
    }

    // Always cancel running builds so we don't ever schedule duplicates.
    log.info(
      'Attempting to cancel existing presubmit targets for ${pullRequest.number}',
    );
    await cancelPreSubmitTargets(pullRequest: pullRequest, reason: reason);

    final slug = pullRequest.base!.repo!.slug();

    // The MQ only waits for "required status checks" before deciding whether to
    // merge the PR into the target branch. This required check added to both
    // the PR and to the merge group, and so it must be completed in both cases.
    final lockResult = await lockMergeGroupChecks(
      slug,
      sha,
      detailsUrl:
          'https://flutter-dashboard.appspot.com/#/presubmit?repo=${slug.name}&sha=$sha',
      isMergeQueue: false,
      omitDashboardChecks:
          pullRequest.user?.login != null &&
          _config.flags.isOmitDashboardChecksEnabledForUser(
            pullRequest.user!.login!,
          ),
    );
    final dashboardChecks = lockResult.dashboardChecks;
    final mergeQueueGuard = lockResult.mergeQueueGuard;
    final presubmit = lockResult.presubmit;

    // Track if we should unlock the merge group lock immediately, which is the
    // case for repositories other than flutter/flutter and flutter/packages.
    var unlockMergeGroup = false;

    final ciValidationCheckRun = await _createCiYamlCheckRun(pullRequest, slug);

    log.info('Creating presubmit targets for ${pullRequest.number}');
    Object? exception;
    final isFlutterRepo = slug == Config.flutterSlug;
    final isPackagesRepo = slug == Config.packagesSlug;
    do {
      try {
        // If it's not flutter or packages, unlock the merge group lock.
        if (!isFlutterRepo && !isPackagesRepo) {
          unlockMergeGroup = true;
        }

        // Feature request: skip engine builds and tests in monorepo if the PR only contains framework related
        // files.
        // NOTE: This creates an empty staging doc for the engine builds as staging is handled on check_run completion
        //       events from GitHub. Engine Tests are also skipped, and the base.sha is passed to LUCI to use prod
        //       binaries.
        if (await _filesChangedOptimizer.checkPullRequest(pullRequest)
            case final opt when opt.shouldUsePrebuiltEngine) {
          final logCrumb =
              'triggerPresubmitTargets($slug, $sha){frameworkOnly}';
          log.info('$logCrumb: FRAMEWORK_ONLY_TESTING_PR');

          await UnifiedCheckRun.initializeCiStagingDocument(
            firestoreService: _firestore,
            slug: slug,
            sha: sha,
            stage: CiStage.fusionEngineBuild,
            tasks: [],
            pullRequest: pullRequest,
            config: _config,
            dashboardChecks: dashboardChecks,
            mergeQueueGuard: mergeQueueGuard,
          );

          await _runCiTestingStage(
            pullRequest: pullRequest,
            dashboardChecks: dashboardChecks,
            mergeQueueGuard: mergeQueueGuard,
            logCrumb: logCrumb,

            // The if-branch already skips the engine build phase.
            testsToRun: switch (opt) {
              FilesChangedOptimization.skipPresubmitAllExceptFlutterAnalyze =>
                _FlutterRepoTestsToRun.frameworkFlutterAnalyzeOnly,
              FilesChangedOptimization.skipPresubmitEngine =>
                _FlutterRepoTestsToRun.frameworkTestsOnly,
              FilesChangedOptimization.none => throw StateError('Unreachable'),
            },
          );
          break;
        }
        final presubmitTargets = isFlutterRepo
            ? await _getTestsForStage(pullRequest, CiStage.fusionEngineBuild)
            : await getPresubmitTargets(pullRequest);
        final presubmitTriggerTargets = filterTargets(
          presubmitTargets,
          builderTriggerList,
        );

        final stage = isFlutterRepo
            ? CiStage.fusionEngineBuild
            : CiStage.genericTests;

        // When running presubmits for a fusion PR; create a new staging document to track tasks needed
        // to complete before we can schedule more tests (i.e. build engine artifacts before testing against them).
        await UnifiedCheckRun.initializeCiStagingDocument(
          firestoreService: _firestore,
          slug: slug,
          sha: sha,
          stage: stage,
          tasks: [...presubmitTriggerTargets.map((t) => t.name)],
          pullRequest: pullRequest,
          config: _config,
          dashboardChecks: dashboardChecks,
          mergeQueueGuard: mergeQueueGuard,
        );
        // Even though this appears to be an engine build, it could be a
        // release candidate build, where the engine artifacts are built
        // via the dart-internal builder.
        //
        // In either case, providing FLUTTER_PREBUILT_ENGINE_VERSION has no
        // consequences for engine builds, as it just won't be used (it is
        // only understood by the Flutter CLI).
        //
        // See https://github.com/flutter/flutter/issues/165810.
        final engineArtifacts = isFlutterRepo
            ? EngineArtifacts.usingExistingEngine(commitSha: sha)
            : const EngineArtifacts.noFrameworkTests(
                reason: 'This is not the flutter/flutter repository',
              );

        await _luciBuildService.scheduleTryBuilds(
          targets: presubmitTriggerTargets,
          pullRequest: pullRequest,
          engineArtifacts: engineArtifacts,
          dashboardChecks: dashboardChecks,
          mergeQueueGuard: mergeQueueGuard,
          stage: stage,
        );
      } on FormatException catch (e, s) {
        log.warn(
          'FormatException encountered when scheduling presubmit targets for '
          '${pullRequest.number}',
          e,
          s,
        );
        exception = e;
      } catch (e, s) {
        if (e is g.DetailedApiRequestError && e.status == HttpStatus.conflict) {
          rethrow;
        }
        log.warn(
          'Exception encountered when scheduling presubmit targets for '
          '${pullRequest.number}',
          e,
          s,
        );
        exception = e;
      }
    } while (false);

    // Update validate ci.yaml check
    await closeCiYamlCheckRun(
      'PR ${pullRequest.number}',
      exception,
      slug,
      ciValidationCheckRun,
    );

    // Normally the lock stays pending until the PR is ready to be enqueued, but
    // there are situations (see code above) when it needs to be unlocked
    // immediately.
    if (unlockMergeGroup) {
      if (dashboardChecks != null) {
        await _githubChecksService.unlockCheckRun(slug, sha, dashboardChecks);
      }
      await _githubChecksService.unlockCheckRun(slug, sha, mergeQueueGuard);
      if (presubmit != null) {
        await _githubChecksService.unlockCheckRun(slug, sha, presubmit);
      }
    }
    log.info(
      'Finished triggering builds for: pr ${pullRequest.number}, commit $sha, branch ${pullRequest.head!.ref} and slug $slug',
    );
  }

  Future<void> closeCiYamlCheckRun(
    String description,
    Object? exception,
    RepositorySlug slug,
    CheckRun ciValidationCheckRun,
  ) async {
    log.info('Updating ci.yaml validation check for $description');
    if (exception == null) {
      // Success in validating ci.yaml
      log.info('ci.yaml validation check was successful for $description');
      await _githubChecksService.githubChecksUtil.updateCheckRun(
        _config,
        slug,
        ciValidationCheckRun,
        status: CheckRunStatus.completed,
        conclusion: CheckRunConclusion.success,
      );
    } else {
      log.warn(
        'Marking $description ${Config.kCiYamlCheckName} as failed',
        exception,
      );
      // Failure when validating ci.yaml
      await _githubChecksService.githubChecksUtil.updateCheckRun(
        _config,
        slug,
        ciValidationCheckRun,
        status: CheckRunStatus.completed,
        conclusion: CheckRunConclusion.failure,
        output: CheckRunOutput(
          title: Config.kCiYamlCheckName,
          summary: '.ci.yaml has failures',
          text: exception.toString(),
        ),
      );
    }
  }

  Future<CheckRun> _createCiYamlCheckRun(
    PullRequest pullRequest,
    RepositorySlug slug,
  ) async {
    log.info('Creating ciYaml validation check run for ${pullRequest.number}');
    final ciValidationCheckRun = await _githubChecksService.githubChecksUtil
        .createCheckRun(
          _config,
          slug,
          pullRequest.head!.sha!,
          Config.kCiYamlCheckName,
          output: const CheckRunOutput(
            title: Config.kCiYamlCheckName,
            summary:
                'If this check is stuck pending, push an empty commit to retrigger the checks',
          ),
        );
    return ciValidationCheckRun;
  }

  Future<void> handleMergeGroupEvent({
    required cocoon_checks.MergeGroupEvent mergeGroupEvent,
  }) async {
    final MergeGroup(:headSha, :headRef, :baseRef) = mergeGroupEvent.mergeGroup;
    final slug = mergeGroupEvent.repository!.slug();
    final isFusion = slug == Config.flutterSlug;

    final logCrumb =
        'handleMergeGroupEvent($slug, $headSha, ${isFusion ? 'real' : 'simulated'})';

    if (isFusion) {
      // Temporarily trigger content-aware-hash for merge groups.
      // We will not actually wait for the results yet.
      try {
        await _contentAwareHash.triggerWorkflow(headRef);
      } catch (e, s) {
        log.warn('contentAwareHash unexpectedly threw', e, s);
      }
      if (_config.flags.contentAwareHashing.waitOnContentHash) {
        log.info(
          '$logCrumb: content hashing requested; waiting on job to complete',
        );
        return;
      }
    }
    log.info('$logCrumb: scheduling merge group checks');
    return await triggerTargetsForMergeGroup(
      baseRef: baseRef,
      headSha: headSha,
      headRef: headRef,
      slug: slug,
    );
  }

  Future<void> triggerTargetsForMergeGroup({
    required String headSha,
    required String headRef,
    required String baseRef,
    required RepositorySlug slug,
    String? contentHash,
  }) async {
    // Behave similar to addPullRequest, except we're not yet merged into master.
    //   - We are mirrored in to GoB
    //   - We want PROD builds
    //   - We want check_runs as well
    //   - We want updates on check_runs to the presubmit pubsub.
    // We do not want "Task" objects because these are for flutter-dashboard tracking (post submit)
    // final mergeGroup = mergeGroupEvent.mergeGroup;
    final isFusion = slug == Config.flutterSlug;

    final logCrumb =
        'triggerTargetsForMergeGroup($slug, $headSha, ${isFusion ? 'real' : 'simulated'}'
        '${contentHash != null ? ', contentHash: $contentHash' : ''})';
    log.info('$logCrumb: scheduling merge group checks');

    final lockResult = await lockMergeGroupChecks(
      slug,
      headSha,
      isMergeQueue: true,
      omitDashboardChecks: _config.flags.omitDashboardChecks.useForAll,
    );
    final dashboardChecks = lockResult.dashboardChecks;
    final mergeQueueGuard = lockResult.mergeQueueGuard;

    // If the repo is not fusion, it doesn't run anything in the MQ, so just
    // close the merge group guard.
    if (!isFusion) {
      await _githubChecksService.unlockCheckRun(slug, headSha, mergeQueueGuard);
      return;
    }

    final mergeGroupTargets = {
      ...await getMergeGroupTargetsForStage(
        baseRef,
        slug,
        headSha,
        CiStage.fusionEngineBuild,
      ),
    };

    try {
      // Filter out targets missing builders - we cannot wait to complete the merge group if we will never complete.
      final availableBuilders = await _luciBuildService.getAvailableBuilderSet(
        project: 'flutter',
        bucket: 'prod',
      );
      final availableTargets = mergeGroupTargets.where(
        (t) => availableBuilders.contains(t.name),
      );

      // Create the staging doc that will track our engine progress and allow us to unlock
      // the merge group lock later.
      await UnifiedCheckRun.initializeCiStagingDocument(
        firestoreService: _firestore,
        slug: slug,
        sha: headSha,
        stage: CiStage.fusionEngineBuild,
        tasks: [...availableTargets.map((t) => t.name)],
        config: _config,
        dashboardChecks: dashboardChecks,
        mergeQueueGuard: mergeQueueGuard,
      );

      // Create the minimal Commit needed to pass the next stage.
      // Note: headRef encodes refs/heads/... and what we want is the branch
      await _luciBuildService.scheduleMergeGroupBuilds(
        targets: [...availableTargets],
        commit: CommitRef(
          branch: headRef.substring('refs/heads/'.length),
          slug: slug,
          sha: headSha,
        ),
        contentHash: contentHash,
      );

      // Do not unlock the merge group guard in successful case - that will be done by staging checks.
      log.info('$logCrumb: successfully scheduled merge group checks');
    } catch (e, s) {
      log.warn(
        '$logCrumb: error encountered when scheduling merge group checks',
        e,
        s,
      );
      // If Cocoon/LUCI failed to schedule targets, the PR should be kicked out
      // of the queue. To do that, the merge queue guard must fail as it's the
      // only required GitHub check.
      await _githubChecksService.failGuardForMergeGroup(
        slug: slug,
        lock: mergeQueueGuard,
        headSha: headSha,
        summary: 'Failed to schedule checks for merge group',
        details:
            '''
$logCrumb

ERROR: $e
$s
''',
      );
    }
  }

  /// Processes a GitHub `workflow_job` event for content-aware hashing,
  /// returning [ProcessCheckRunResult.retrySoon] on transient failures.
  @useResult
  Future<ProcessCheckRunResult> processWorkflowJob(
    WorkflowJobEvent event,
  ) async {
    try {
      final artifactStatus = await _contentAwareHash.processWorkflowJob(event);
      log.info(
        'scheduler.processWorkflowJob(): artifacts status: $artifactStatus '
        'for ${event.workflowJob?.checkRunUrl}',
      );

      // TODO: MergeQueueHashStatus
      //   - .build: trigger targets!
      //   - .wait: something is building.
      //   - .completed: hash already built, complete!
      //   - .hashUnavailable / .error: return 503 so Pub/Sub retries.
      //   - .ignoreJob: do nothing.
      // FOR NOW: trigger builds for build/wait/completed because they are also
      //          building for SHA.
      switch (artifactStatus.status) {
        case MergeQueueHashStatus.build ||
                MergeQueueHashStatus.wait ||
                MergeQueueHashStatus.complete
            when _config.flags.contentAwareHashing.waitOnContentHash &&
                artifactStatus.contentHash.isNotEmpty:
          // Note from codefu: We do not have the merge queue lock yet.
          // It was short-circuited if the waitOnContentHash is set. The
          // CAH document _has_ been created. In the future, "wait" will need
          // to create the lock - and auto complete it - to let the merge
          // group complete.
          final job = event.workflowJob!;
          log.info(
            'triggering merge group targets for $artifactStatus / ${job.headSha}',
          );
          await triggerTargetsForMergeGroup(
            headSha: job.headSha!,
            headRef: 'refs/heads/${job.headBranch!}',
            baseRef:
                'refs/heads/${tryParseGitHubMergeQueueBranch(job.headBranch!).branch}',
            slug: event.repository!.slug(),
            contentHash: artifactStatus.status == MergeQueueHashStatus.build
                ? artifactStatus.contentHash
                : null,
          );
          return const ProcessCheckRunResult.success();

        case MergeQueueHashStatus.hashUnavailable:
          return ProcessCheckRunResult.retrySoon(
            'Content-aware hash not yet available for '
            '${event.workflowJob?.checkRunUrl}. Failing so this event can be retried',
          );

        case MergeQueueHashStatus.error:
          return ProcessCheckRunResult.retrySoon(
            'Failed to update content-aware hash state for '
            '${event.workflowJob?.checkRunUrl}. Failing so this event can be retried',
          );

        case MergeQueueHashStatus.build ||
            MergeQueueHashStatus.wait ||
            MergeQueueHashStatus.complete ||
            MergeQueueHashStatus.ignoreJob:
          return const ProcessCheckRunResult.success();
      }
    } catch (e, s) {
      log.warn(
        'scheduler.processWorkflowJob(${event.workflowJob?.checkRunUrl}) failed; retrying',
        e,
        s,
      );
      return ProcessCheckRunResult.retrySoon(
        'Failed to process workflow job for '
        '${event.workflowJob?.checkRunUrl}. Failing so this event can be retried',
      );
    }
  }

  Future<List<Target>> getMergeGroupTargetsForStage(
    String baseRef,
    RepositorySlug slug,
    String headSha,
    CiStage stage,
  ) async {
    final mergeGroupTargets =
        [
          ...await getMergeGroupTargets(baseRef, slug, headSha),
          ...await getMergeGroupTargets(
            baseRef,
            slug,
            headSha,
            type: CiType.fusionEngine,
          ),
        ].where(
          (Target target) => switch (stage) {
            CiStage.fusionEngineBuild => target.isReleaseBuild,
            CiStage.fusionTests => !target.isReleaseBuild,
            _ => true, // Include all targets for non-flutter repositories
          },
        );

    return [...mergeGroupTargets];
  }

  Future<List<Target>> getMergeGroupTargets(
    String baseRef,
    RepositorySlug slug,
    String headSha, {
    CiType type = CiType.any,
  }) async {
    log.info(
      'Attempting to read merge group targets from ci.yaml for $headSha',
    );

    final branch = baseRef.substring('refs/heads/'.length);
    final ciYaml = await _ciYamlFetcher.getCiYamlByCommit(
      CommitRef(sha: headSha, branch: branch, slug: slug),
    );
    log.info(
      'ci.yaml loaded successfully; collecting merge group targets for $headSha',
    );

    final inner = ciYaml.ciYamlFor(type);

    // Filter out targets with schedulers different than luci or cocoon.
    bool filter(Target target) =>
        target.scheduler == pb.SchedulerSystem.luci ||
        target.scheduler == pb.SchedulerSystem.cocoon;
    return [...inner.presubmitTargets.where(filter)];
  }

  /// Cancels builds for a destroyed merge group.
  Future<void> cancelDestroyedMergeGroupTargets({
    required String headSha,
  }) async {
    log.info('Cancelling merge group targets for $headSha');
    await _luciBuildService.cancelBuildsBySha(
      sha: headSha,
      reason: 'Merge group was destroyed',
    );
    // Mark content hash as invalid (if it exists)
    await _contentAwareHash.completeArtifacts(
      commitSha: headSha,
      successful: false,
    );
  }

  /// Pushes the required "Merge Queue Guard" check to the merge queue, which
  /// serves as a "lock".
  ///
  /// While this check is still in progress, the merge queue will not merge the
  /// respective PR onto the target branch (e.g. main or master), because this
  /// check is "required".
  Future<CheckRunLockResult> lockMergeGroupChecks(
    RepositorySlug slug,
    String headSha, {
    String? detailsUrl,
    required bool isMergeQueue,
    required bool omitDashboardChecks,
  }) async {
    final mergeQueueGuard = await _githubChecksService.githubChecksUtil
        .createCheckRun(
          _config,
          slug,
          headSha,
          Config.kMergeQueueLockName,
          output: const CheckRunOutput(
            title: Config.kMergeQueueLockName,
            summary: GithubChecksService.kMergeQueueLockDescription,
          ),
          detailsUrl: (!isMergeQueue && omitDashboardChecks)
              ? detailsUrl
              : null,
        );

    CheckRun? dashboardChecks;
    if (!omitDashboardChecks) {
      dashboardChecks = await _githubChecksService.githubChecksUtil
          .createCheckRun(
            _config,
            slug,
            headSha,
            Config.kDashboardCheckName,
            output: const CheckRunOutput(
              title: Config.kDashboardCheckName,
              summary: GithubChecksService.kDashboardChecksDescription,
            ),
            detailsUrl: isMergeQueue ? null : detailsUrl,
          );
      if (isMergeQueue) {
        // Skip Dashboard Checks
        await _githubChecksService.githubChecksUtil.updateCheckRun(
          _config,
          slug,
          dashboardChecks,
          status: CheckRunStatus.completed,
          conclusion: CheckRunConclusion.success,
        );
      }
    }

    CheckRun? presubmit;
    if (!isMergeQueue) {
      presubmit = await _githubChecksService.githubChecksUtil.createCheckRun(
        _config,
        slug,
        headSha,
        Config.kPresubmitCheckName,
        output: const CheckRunOutput(
          title: Config.kPresubmitCheckName,
          summary: GithubChecksService.kPresubmitCheckDescription,
        ),
        status: CheckRunStatus.inProgress,
        detailsUrl: detailsUrl,
      );
    }

    return CheckRunLockResult(
      dashboardChecks: dashboardChecks,
      mergeQueueGuard: mergeQueueGuard,
      presubmit: presubmit,
    );
  }

  /// Creates a pending check run for "Awaiting CICD label" if it doesn't exist.
  Future<CheckRun?> createAwaitingCicdLabelCheckRun(
    RepositorySlug slug,
    String headSha,
  ) async {
    final githubService = await _config.createGithubService(slug);
    final existing = await githubService.getCheckRunsFiltered(
      slug: slug,
      ref: headSha,
      checkName: 'Awaiting CICD label',
    );
    if (existing.isEmpty) {
      return _githubChecksService.githubChecksUtil.createCheckRun(
        _config,
        slug,
        headSha,
        'Awaiting CICD label',
        output: const CheckRunOutput(
          title: 'Awaiting CICD label',
          summary: 'This PR is awaiting the CICD label to start tests.',
        ),
      );
    }
    return null;
  }

  /// Resolves the pending check run for "Awaiting CICD label".
  Future<void> resolveAwaitingCicdLabelCheckRun(
    RepositorySlug slug,
    String headSha,
  ) async {
    final githubService = await _config.createGithubService(slug);
    final guard = (await githubService.getCheckRunsFiltered(
      slug: slug,
      ref: headSha,
      checkName: 'Awaiting CICD label',
    )).singleOrNull;
    if (guard != null) {
      await githubService.updateCheckRun(
        slug: slug,
        checkRun: guard,
        status: CheckRunStatus.completed,
        conclusion: CheckRunConclusion.success,
        output: const CheckRunOutput(
          title: 'Awaiting CICD label',
          summary: 'CICD label added.',
        ),
      );
    }
  }

  /// If [builderTriggerList] is specified, return only builders that are contained in [presubmitTarget].
  /// Otherwise, return [presubmitTarget].
  List<Target> filterTargets(
    List<Target> presubmitTarget,
    List<String>? builderTriggerList,
  ) {
    if (builderTriggerList != null && builderTriggerList.isNotEmpty) {
      return presubmitTarget
          .where((Target target) => builderTriggerList.contains(target.name))
          .toList();
    }
    return presubmitTarget;
  }

  /// Get LUCI presubmit builders from .ci.yaml.
  ///
  /// Filters targets with runIf, matching them to the diff of [pullRequest].
  ///
  /// In the case there is an issue getting the diff from GitHub, all targets are returned.
  @visibleForTesting
  Future<List<Target>> getPresubmitTargets(
    PullRequest pullRequest, {
    CiType type = CiType.any,
  }) async {
    log.info(
      'Attempting to read presubmit targets from ci.yaml for ${pullRequest.number}',
    );

    final branch = pullRequest.base!.ref!;
    final slug = pullRequest.base!.repo!.slug();
    final ciYaml = await _ciYamlFetcher.getCiYamlByCommit(
      CommitRef(slug: slug, branch: branch, sha: pullRequest.head!.sha!),
    );

    log.info('ci.yaml loaded successfully.');
    log.info('Collecting presubmit targets for ${pullRequest.number}');

    final inner = ciYaml.ciYamlFor(type);

    // Filter out schedulers targets with schedulers different than luci or cocoon.
    final presubmitTargets = inner.presubmitTargets
        .where(
          (Target target) =>
              target.scheduler == pb.SchedulerSystem.luci ||
              target.scheduler == pb.SchedulerSystem.cocoon,
        )
        .toList();

    log.info('Collected ${presubmitTargets.length} presubmit targets.');
    // Release branches should run every test.
    if (pullRequest.base!.ref !=
        Config.defaultBranch(pullRequest.base!.repo!.slug())) {
      log.info(
        'Release branch found, scheduling all targets for ${pullRequest.number}',
      );
      return presubmitTargets;
    }

    // Filter builders based on the PR diff
    final filesChanged = await _getFilesChanged.get(
      pullRequest.base!.repo!.slug(),
      pullRequest.number!,
    );
    return getTargetsToRun(presubmitTargets, filesChanged);
  }

  /// Whether the [checkRun] is for a merge group (rather than a pull request).
  bool detectMergeGroup(cocoon_checks.CheckRun checkRun) {
    final headBranch = checkRun.checkSuite?.headBranch;
    if (headBranch == null) {
      return false;
    }
    return tryParseGitHubMergeQueueBranch(headBranch).parsed;
  }

  /// Returns the presubmit targets for the fusion repo [pullRequest] that should run for the given [stage].
  Future<List<Target>> _getTestsForStage(
    PullRequest pullRequest,
    CiStage stage, {
    bool skipEngine = false,
  }) async {
    final presubmitTargets =
        [
          ...await getPresubmitTargets(pullRequest),
          if (!skipEngine)
            ...await getPresubmitTargets(
              pullRequest,
              type: CiType.fusionEngine,
            ),
        ].where(
          (Target target) => switch (stage) {
            CiStage.fusionEngineBuild => target.isReleaseBuild,
            CiStage.fusionTests => !target.isReleaseBuild,
            _ => true, // Include all targets for non-flutter repositories
          },
        );
    return [...presubmitTargets];
  }

  /// Schedules post-engine build tests (i.e. engine tests, and framework tests).
  Future<void> _runCiTestingStage({
    required PullRequest pullRequest,
    CheckRun? dashboardChecks,
    CheckRun? mergeQueueGuard,
    required String logCrumb,
    required _FlutterRepoTestsToRun testsToRun,
  }) async {
    try {
      // Schedule the tests that would have run in a call to triggerPresubmitTargets - but for both the
      // engine and the framework.
      var presubmitTargets = await _getTestsForStage(
        pullRequest,
        CiStage.fusionTests,
        skipEngine:
            testsToRun != _FlutterRepoTestsToRun.engineTestsAndFrameworkTests,
      );

      // Create the document for tracking test check runs.
      final List<String> tasks;
      if (testsToRun == _FlutterRepoTestsToRun.frameworkFlutterAnalyzeOnly) {
        const linuxAnalyze = 'Linux analyze';
        final singleTarget = presubmitTargets.firstWhereOrNull(
          (t) => t.name == linuxAnalyze,
        );
        if (singleTarget == null) {
          log.warn('No target found named "$linuxAnalyze"');
          tasks = [];
          presubmitTargets = [];
        } else {
          log.info('Only running target "$linuxAnalyze"');
          tasks = [linuxAnalyze];
          presubmitTargets = [singleTarget];
        }
      } else {
        tasks = [...presubmitTargets.map((t) => t.name)];
      }

      await UnifiedCheckRun.initializeCiStagingDocument(
        firestoreService: _firestore,
        slug: pullRequest.base!.repo!.slug(),
        sha: pullRequest.head!.sha!,
        stage: CiStage.fusionTests,
        tasks: tasks,
        config: _config,
        pullRequest: pullRequest,
        dashboardChecks: dashboardChecks,
        mergeQueueGuard: mergeQueueGuard,
      );

      // Here is where it gets fun: how do framework tests* know what engine
      // artifacts to fetch and use on CI? For presubmits on flutter/flutter;
      // see https://github.com/flutter/flutter/issues/164031.
      //
      // *In theory, also engine tests, but engine tests build from the engine
      // from source and rely on remote-build execution (RBE) for builds to
      // fast and cached.
      final EngineArtifacts engineArtifacts;
      if (testsToRun != _FlutterRepoTestsToRun.engineTestsAndFrameworkTests) {
        // Use the engine that this PR was branched off of.
        engineArtifacts = EngineArtifacts.usingExistingEngine(
          commitSha: pullRequest.base!.sha!,
        );
      } else {
        // Use the engine that was built from source *for* this PR.
        engineArtifacts = EngineArtifacts.builtFromSource(
          commitSha: pullRequest.head!.sha!,
        );
      }

      await _luciBuildService.scheduleTryBuilds(
        targets: presubmitTargets,
        pullRequest: pullRequest,
        engineArtifacts: engineArtifacts,
        dashboardChecks: dashboardChecks,
        mergeQueueGuard: mergeQueueGuard,
        stage: CiStage.fusionTests,
      );
    } on FormatException catch (e, s) {
      log.warn(
        '$logCrumb: FormatException encountered when scheduling presubmit '
        'targets for ${pullRequest.number}',
        e,
        s,
      );
      rethrow;
    } catch (e, s) {
      log.warn(
        '$logCrumb: Exception encountered when scheduling presubmit targets '
        'for ${pullRequest.number}',
        e,
        s,
      );
      rethrow;
    }
  }

  /// Schedules the fusion testing stage after the engine build stage succeeds.
  Future<void> proceedToCiTestingStage({
    required cocoon_checks.CheckRun checkRun,
    required RepositorySlug slug,
    required String sha,
    String? dashboardChecks,
    String? mergeQueueGuard,
    required String logCrumb,
  }) async {
    final dashboardCheckRun = dashboardChecks != null
        ? GithubChecksService.checkRunFromString(dashboardChecks)
        : null;
    final mergeQueueGuardCheckRun = mergeQueueGuard != null
        ? GithubChecksService.checkRunFromString(mergeQueueGuard)
        : null;
    final checkRunName =
        dashboardCheckRun?.name ??
        mergeQueueGuardCheckRun?.name ??
        checkRun.name!;

    final pullRequest = await findPullRequestCached(
      checkRun.id!,
      checkRunName,
      slug,
      sha,
      checkRun.checkSuite!.id!,
    );

    // We cannot make any forward progress. Abandon all hope, Check runs who enter here.
    if (pullRequest == null) {
      throw 'No PR found matching this check_run(${checkRun.id}, $checkRunName)';
    }

    try {
      await _runCiTestingStage(
        pullRequest: pullRequest,
        dashboardChecks: dashboardCheckRun,
        mergeQueueGuard: mergeQueueGuardCheckRun,
        logCrumb: logCrumb,
        testsToRun: _FlutterRepoTestsToRun.engineTestsAndFrameworkTests,
      );
    } catch (error, stacktrace) {
      final githubService = await _config.createDefaultGitHubService();
      await githubService.createComment(
        slug,
        issueNumber: pullRequest.number!,
        body:
            '''
CI had a failure that stopped further tests from running.  We need to investigate to determine the root cause.

SHA at time of execution: $sha.

Possible causes:
* **Configuration Changes:** The `.ci.yaml` file might have been modified between the creation of this pull request and the start of this test run. This can lead to ci yaml validation errors.
* **Infrastructure Issues:** Problems with the CI environment itself (e.g., quota) could have caused the failure.

A blank commit, or merging to head, will be required to resume running CI for this PR.

**Error Details:**

```
$error
```

Stack trace:

```
$stacktrace
```
''',
      );
    }
  }

  /// Reschedules a failed build using a [CheckRunEvent]. The CheckRunEvent is
  /// generated when someone clicks the re-run button from a failed build from
  /// the Github UI.
  ///
  /// If the rerequested check is for [Config.kCiYamlCheckName], all presubmit jobs are retried.
  /// Otherwise, the specific check will be retried.
  ///
  /// Relevant APIs:
  ///   https://developer.github.com/v3/checks/runs/#check-runs-and-requested-actions
  @useResult
  Future<ProcessCheckRunResult> processCheckRun(
    cocoon_checks.CheckRunEvent checkRunEvent,
  ) async {
    switch (checkRunEvent.action) {
      case 'completed':
        // Processing of completed check runs is moved to PresubmitLuciSubscription.
        break;
      case 'rerequested':
        return await _reRun(checkRunEvent);
      case 'requested_action':
        switch (checkRunEvent.requestedAction?.identifier) {
          case 're_run_failed':
            return await _reRunFailed(checkRunEvent);
          default:
            log.debug(
              'Requested unexpected action identifier: ${checkRunEvent.requestedAction?.identifier} for ${checkRunEvent.checkRun!.id} check-run id',
            );
            break;
        }
        break;
      default:
        log.debug(
          'Requested unexpected action: ${checkRunEvent.action} for ${checkRunEvent.checkRun!.id} check-run id',
        );
        break;
    }

    return const ProcessCheckRunResult.success();
  }

  Future<ProcessCheckRunResult> _reRun(
    cocoon_checks.CheckRunEvent checkRunEvent,
  ) async {
    final logCrumb = 'reRun(${checkRunEvent.checkRun!.id})';
    log.debug(
      '$logCrumb: Rerun requested by GitHub user: ${checkRunEvent.sender?.login}',
    );
    final name = checkRunEvent.checkRun!.name;
    var success = false;

    final slug = checkRunEvent.repository!.slug();

    switch (name) {
      case Config.kMergeQueueLockName:
      case Config.kDashboardCheckName:
      case Config.kPresubmitCheckName:
        final checkSuiteId = checkRunEvent.checkRun!.checkSuite!.id!;
        log.debug(
          '$logCrumb: Requested re-run of "$name" for '
          '$slug / $checkSuiteId - ignoring',
        );
        success = true;
      case Config.kCiYamlCheckName:
        // The CheckRunEvent.checkRun.pullRequests array is empty for this
        // event, so we need to find the matching pull request.
        final headSha = checkRunEvent.checkRun!.headSha!;
        final checkSuiteId = checkRunEvent.checkRun!.checkSuite!.id!;
        final pullRequest = await _githubChecksService.findMatchingPullRequest(
          slug,
          headSha,
          checkSuiteId,
        );
        if (pullRequest != null) {
          log.debug('Matched PR: ${pullRequest.number} Repo: ${slug.fullName}');
          await triggerPresubmitTargets(pullRequest: pullRequest);
          success = true;
        } else {
          log.warn('No matching PR found for head_sha in check run event.');
        }
      case _:
        try {
          final sha = checkRunEvent.checkRun!.headSha!;

          // Only merged commits are added to the Database.
          // If a commit is found, this must be a postsubmit checkrun.
          final fsCommit = await fs.Commit.tryFromFirestoreBySha(
            _firestore,
            sha: sha,
          );

          // TODO(matanlurey): Refactor into its own branch.
          // https://github.com/flutter/flutter/issues/167211.
          final isPresubmit = fsCommit == null;
          if (isPresubmit) {
            log.debug('Rescheduling presubmit build for $name');
            final pullRequest = await PrCheckRuns.findPullRequestForSha(
              _firestore,
              sha,
            );
            if (pullRequest == null) {
              return ProcessCheckRunResult.userError(
                'Asked to reschedule presubmits for unknown sha/PR: $sha',
              );
            }
            await reRunTargets(slug, pullRequest, [name!]);
          } else {
            log.debug('Rescheduling postsubmit build.');

            final checkName = name;
            final fs.Task fsTask;

            // Query the latest run of the `checkName` against commit `sha`.
            final fsTasks = await _firestore.queryRecentTasks(
              limit: 1,
              commitSha: fsCommit.sha,
              name: checkName,
            );
            if (fsTasks.isEmpty) {
              throw StateError('Expected 1+ tasks for $checkName');
            }
            fsTask = fsTasks.first;

            log.debug('Latest firestore task is $fsTask');
            final ciYaml = await _ciYamlFetcher.getCiYamlByCommit(
              fsCommit.toRef(),
              postsubmit: true,
            );
            final target = ciYaml.postsubmitTargets().singleWhere(
              (target) => target.name == fsTask.taskName,
            );
            await _luciBuildService.reschedulePostsubmitBuildUsingCheckRunEvent(
              checkRunEvent,
              commit: fsCommit.toRef(),
              task: fsTask,
              target: target,
            );
          }

          success = true;
        } on FormatException catch (e) {
          // See https://github.com/flutter/flutter/issues/165018.
          log.info('CheckName: $name failed due to user error: $e');
          return ProcessCheckRunResult.userError('$e');
        }
    }

    log.debug('CheckName: $name State: $success');

    // TODO(matanlurey): It would be better to early return above where it is not a success.
    if (!success) {
      return const ProcessCheckRunResult.unexpectedError(
        'Not successful. See previous log messages',
      );
    }
    return const ProcessCheckRunResult.success();
  }

  /// Re-runs the specified presubmit targets for the given [pullRequest].
  ///
  /// This method fetches the list of available presubmit targets for the PR,
  /// filters them by [names], and schedules them.
  ///
  /// It handles both fusion and non-fusion repositories.
  @Deprecated('after unified check run flow is enabled')
  Future<ProcessCheckRunResult> reRunTargets(
    RepositorySlug slug,
    PullRequest pullRequest,
    List<String> names,
  ) async {
    final (presubmitTargets, engineArtifacts) =
        await getAllTargetsForPullRequest(slug, pullRequest);

    final targets = presubmitTargets
        .where((target) => names.contains(target.name))
        .toList();
    if (targets.isEmpty) {
      return ProcessCheckRunResult.missingEntity(
        'Could not reschedule checkRuns for: "$names", '
        'not found in list of presubmit targets: ${presubmitTargets.map((t) => t.name).toList()}',
      );
    }
    if (names.length != targets.length) {
      return ProcessCheckRunResult.missingEntity(
        'Could not reschedule all checkRuns for: "$names", '
        'No direct mapping found in targets: ${presubmitTargets.map((t) => t.name).toList()}',
      );
    }
    await _luciBuildService.scheduleTryBuilds(
      targets: targets,
      pullRequest: pullRequest,
      engineArtifacts: engineArtifacts,
      dashboardChecks: null,
      mergeQueueGuard: null,
      stage: null,
    );
    return const ProcessCheckRunResult.success();
  }

  Future<PullRequest?> findPullRequestCached(
    int checkRunId,
    String checkRunName,
    RepositorySlug slug,
    String headSha,
    int checkSuiteId,
  ) async {
    final logCrumb = 'findPullRequestCached($checkRunId)';
    PullRequest? pullRequest;
    // Look up the PR in our cache first. This reduces github quota and requires less calls.
    try {
      pullRequest = await PrCheckRuns.findPullRequestFor(
        _firestore,
        checkRunId,
        checkRunName,
      );
    } catch (e, s) {
      log.info('$logCrumb: unable to find PR in PrCheckRuns', e, s);
    }
    // We've failed to find the pull request; try a reverse look it from the check suite.

    pullRequest ??= await _githubChecksService.findMatchingPullRequest(
      slug,
      headSha,
      checkSuiteId,
    );
    if (pullRequest == null) {
      log.warn('$logCrumb: No pull request found');
    }
    return pullRequest;
  }

  Future<ProcessCheckRunResult> _reRunFailed(
    cocoon_checks.CheckRunEvent checkRunEvent,
  ) async {
    final logCrumb = 'reRunFailed(${checkRunEvent.checkRun!.id})';
    log.info('$logCrumb: Requested to re-run failed tests');

    // The CheckRunEvent.checkRun.pullRequests array is empty for this
    // event, so we need to find the matching pull request.
    final slug = checkRunEvent.repository!.slug();

    final pullRequest = await findPullRequestCached(
      checkRunEvent.checkRun!.id!,
      checkRunEvent.checkRun!.name!,
      checkRunEvent.repository!.slug(),
      checkRunEvent.checkRun!.headSha!,
      checkRunEvent.checkRun!.checkSuite!.id!,
    );

    var guardCheckRunId = checkRunEvent.checkRun!.id!;
    if (checkRunEvent.checkRun!.name == Config.kPresubmitCheckName) {
      final guard = await UnifiedCheckRun.getLatestPresubmitGuardForPrNum(
        firestoreService: _firestore,
        slug: slug,
        prNum: pullRequest!.number!,
      );
      if (guard != null) {
        guardCheckRunId = guard.checkRunId;
      }
    }

    final failedChecks = await UnifiedCheckRun.reInitializeFailedJobs(
      firestoreService: _firestore,
      slug: slug,
      prNum: pullRequest!.number!,
      guardCheckRunId: guardCheckRunId,
    );

    if (failedChecks == null || failedChecks.jobRetries.isEmpty) {
      log.error('$logCrumb: No failed targets found');
      return const ProcessCheckRunResult.missingEntity(
        'No failed targets found',
      );
    }

    final (targets, artifacts) = await getAllTargetsForPullRequest(
      slug,
      pullRequest,
    );

    final checkRetries = <Target, int>{};
    for (final target in targets) {
      if (failedChecks.jobRetries.containsKey(target.name)) {
        checkRetries[target] = failedChecks.jobRetries[target.name]!;
      }
    }

    if (checkRetries.length != failedChecks.jobRetries.length) {
      log.error(
        '$logCrumb: Failed to find all failed targets in presubmit targets',
      );
      return const ProcessCheckRunResult.missingEntity(
        'Failed to find all failed targets in presubmit targets',
      );
    }

    await _luciBuildService.reScheduleTryBuilds(
      targets: checkRetries,
      pullRequest: pullRequest,
      engineArtifacts: artifacts,
      dashboardChecks: failedChecks.dashboardChecks,
      mergeQueueGuard: failedChecks.mergeQueueGuard,
      stage: failedChecks.stage,
    );

    log.info(
      '$logCrumb: Successfully rescheduled ${checkRetries.length} targets',
    );
    return const ProcessCheckRunResult.success();
  }

  Future<(List<Target>, EngineArtifacts)> getAllTargetsForPullRequest(
    RepositorySlug slug,
    PullRequest pullRequest,
  ) async {
    final isFusion = slug == Config.flutterSlug;
    final List<Target> presubmitTargets;
    final EngineArtifacts engineArtifacts;
    if (isFusion) {
      // Fusion repos have presubmits split across two .ci.yaml files.
      // /.ci.yaml
      // /engine/src/flutter/.ci.yaml
      presubmitTargets = [
        ...await getPresubmitTargets(pullRequest),
        ...await getPresubmitTargets(pullRequest, type: CiType.fusionEngine),
      ];
      final opt = await _filesChangedOptimizer.checkPullRequest(pullRequest);
      if (opt.shouldUsePrebuiltEngine) {
        engineArtifacts = EngineArtifacts.usingExistingEngine(
          commitSha: pullRequest.base!.sha!,
        );
      } else {
        engineArtifacts = EngineArtifacts.builtFromSource(
          commitSha: pullRequest.head!.sha!,
        );
      }
    } else {
      presubmitTargets = await getPresubmitTargets(pullRequest);
      engineArtifacts = const EngineArtifacts.noFrameworkTests(
        reason: 'Not flutter/flutter',
      );
    }
    return (presubmitTargets, engineArtifacts);
  }

  /// Push [Commit] to BigQuery as part of the infra metrics dashboards.
  Future<void> _uploadToBigQuery(fs.Commit commit) async {
    const projectId = 'flutter-dashboard';
    const dataset = 'cocoon';
    const table = 'Checklist';

    log.info('Uploading commit ${commit.sha} info to bigquery.');

    final tabledataResource = _bigQuery.tabledata;
    final tableDataInsertAllRequestRows = <Map<String, Object>>[];

    /// Consolidate [commits] together
    ///
    /// Prepare for bigquery [insertAll]
    tableDataInsertAllRequestRows.add(<String, Object>{
      'json': <String, Object?>{
        'CreateTimestamp': commit.createTimestamp,
        'FlutterRepositoryPath': commit.repositoryPath,
        'CommitSha': commit.sha,
        'CommitAuthorLogin': commit.author,
        'CommitAuthorAvatarURL': commit.avatar,
        'CommitMessage': commit.message,
        'Branch': commit.branch,
      },
    });

    /// Final [rows] to be inserted to [BigQuery]
    final rows = TableDataInsertAllRequest.fromJson(<String, Object>{
      'rows': tableDataInsertAllRequestRows,
    });

    /// Insert [commits] to [BigQuery]
    try {
      if (rows.rows == null) {
        log.warn('Rows to be inserted is null');
      } else {
        log.info(
          'Inserting ${rows.rows!.length} into big query for ${commit.sha}',
        );
      }
      await tabledataResource.insertAll(rows, projectId, dataset, table);
    } on ApiRequestError catch (e) {
      log.warn('Failed to add commits to BigQuery', e);
    }
  }
}

/// Describes in `flutter/flutter` which tests to schedule.
enum _FlutterRepoTestsToRun {
  /// Run tests _of_ the engine, and tests in the framework (that use an engine).
  engineTestsAndFrameworkTests,

  /// Run only tests in the framework (that use an engine), skipping engine tests.
  frameworkTestsOnly,

  /// Run only the `Linux analyze` target, skipping all other tests.
  frameworkFlutterAnalyzeOnly,
}

enum _TaskCommitScheduling {
  /// Schedule according to how [Target.schedulerPolicy] is computed.
  defaultUseTargetSchedulingPolicy,

  /// Non-default branches skip tests by default for later (manual) scheduling.
  nonDefaultBranchSkipTestsByDefault;

  /// Whether postsubmit tasks should be initially skipped.
  bool get skipPostsubmitTasks {
    return this == nonDefaultBranchSkipTestsByDefault;
  }
}

class CheckRunLockResult {
  final CheckRun? dashboardChecks;
  final CheckRun mergeQueueGuard;
  final CheckRun? presubmit;

  const CheckRunLockResult({
    this.dashboardChecks,
    required this.mergeQueueGuard,
    this.presubmit,
  });
}

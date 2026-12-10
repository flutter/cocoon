// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart';
import 'package:retry/retry.dart';

import '../../model/common/checks_extension.dart';
import '../../model/common/presubmit_completed_check.dart';
import '../../model/common/presubmit_guard_conclusion.dart';
import '../../model/common/presubmit_job_state.dart';
import '../../model/firestore/base.dart';
import '../../model/firestore/ci_staging.dart';
import '../../model/firestore/presubmit_guard.dart';
import '../../model/github/checks.dart' as cocoon_checks;
import '../config.dart';
import '../content_aware_hash_service.dart';
import '../firestore.dart';
import '../firestore/unified_check_run.dart';
import '../github_checks_service.dart';
import '../scheduler.dart';

/// Processes completed presubmit LUCI builds for pull requests and merge groups.
///
/// Updates staging records in Firestore ([CiStaging] for merge groups and
/// [UnifiedCheckRun] for pull requests), updates GitHub guard check runs via
/// [GithubChecksService], updates content-aware hash artifacts, and advances
/// fusion pull requests from the engine build stage to the test stage via
/// [Scheduler.proceedToCiTestingStage].
class PresubmitBuildCompletionService {
  const PresubmitBuildCompletionService({
    required Config config,
    required FirestoreService firestore,
    required GithubChecksService githubChecksService,
    required ContentAwareHashService contentAwareHash,
    required Scheduler scheduler,
  }) : _config = config,
       _firestore = firestore,
       _githubChecksService = githubChecksService,
       _contentAwareHash = contentAwareHash,
       _scheduler = scheduler;

  final Config _config;
  final FirestoreService _firestore;
  final GithubChecksService _githubChecksService;
  final ContentAwareHashService _contentAwareHash;
  final Scheduler _scheduler;

  /// List of check runs that do not need to be tracked or looked up in
  /// any staging logic.
  static const kCheckRunsToIgnore = [
    Config.kMergeQueueLockName,
    Config.kCiYamlCheckName,
  ];

  /// Process a completed LUCI Build.
  ///
  /// Handles both fusion engine build and test stages, and both pull requests
  /// and merge groups.
  Future<bool> processBuildCompleted(PresubmitCompletedJob check) async {
    if (kCheckRunsToIgnore.contains(check.name)) {
      return true;
    }
    final requestor = check.isMergeGroup ? 'merge group' : 'pull request';
    final logCrumb =
        'checkCompleted(${check.name}, $requestor, ${check.slug}, ${check.sha}, ${check.status})';

    final isFusion = check.slug == Config.flutterSlug;
    if (!isFusion && check.isMergeGroup) {
      return true;
    }

    late CiStage stage;
    late PresubmitGuardConclusion stagingConclusion;

    if (check.isMergeGroup) {
      // for github flow check runs are processed only if the build succeeded or
      // some kind of failure occurred.
      if (!check.status.isComplete) {
        return true;
      }
      // Check runs are fired at every stage. However, at this point it is unknown
      // if this check run belongs in the engine build stage or in the test stage.
      // So first look for it in the engine stage, and if it's missing, look for
      // it in the test stage.
      stage = CiStage.fusionEngineBuild;
      stagingConclusion = await _recordCurrentCiStage(
        slug: check.slug,
        sha: check.sha,
        stage: stage,
        name: check.name,
        conclusion: check.status.toTaskConclusion(),
      );

      if (stagingConclusion.result == PresubmitGuardConclusionResult.missing) {
        // Check run not found in the engine stage. Look for it in the test stage.
        stage = CiStage.fusionTests;
        stagingConclusion = await _recordCurrentCiStage(
          slug: check.slug,
          sha: check.sha,
          stage: stage,
          name: check.name,
          conclusion: check.status.toTaskConclusion(),
        );
      }
    } else {
      stage = check.stage!;
      stagingConclusion = await _markUnifiedCheckRunConclusion(
        guardId: check.guardId,
        state: check.state,
      );
    }

    // First; check if we even recorded anything. This can occur if we've already passed the check_run and
    // have moved on to running more tests (which wouldn't be present in our document), or if an internal
    // error or duplicate transition occurred.
    if (!stagingConclusion.isOk) {
      return false;
    }

    if (stagingConclusion.isFailed) {
      // Something failed in the current CI stage:
      //
      // * If this is a merge group: kick the pull request out of the queue, and
      //   let the author sort it out.
      // * If this is a pull request and resetFailedCheckRun flag is enabled:
      //   keep the `Merge Queue Guard` open and require action on the
      //   `Presubmit` check run.
      // * If this is a pull request and resetFailedCheckRun flag is disabled:
      //   require action on the `Merge Queue Guard` check run.
      if (check.isMergeGroup) {
        await _completeArtifacts(check.sha, false);
        final guard = GithubChecksService.checkRunFromString(
          stagingConclusion.mergeQueueGuard!,
        );
        await _githubChecksService.failGuardForMergeGroup(
          slug: check.slug,
          lock: guard,
          headSha: check.sha,
          summary: stagingConclusion.summary,
          details: stagingConclusion.details,
        );
      } else {
        final guard = GithubChecksService.checkRunFromString(
          stagingConclusion.mergeQueueGuard!,
        );
        final legacyDashboardChecks = stagingConclusion.dashboardChecks != null
            ? GithubChecksService.checkRunFromString(
                stagingConclusion.dashboardChecks!,
              )
            : null;
        final detailsUrl =
            'https://flutter-dashboard.appspot.com/#/presubmit?repo=${check.slug.name}&sha=${check.sha}';
        final details =
            'Failed presubmit jobs:\n${stagingConclusion.failedJobNames.map((name) => "- `$name`").join("\n")}';
        // Require action for Merge Queue Guard check run or Presubmit check run
        // based on if the resetFailedCheckRun flag is enabled.
        if (check.author != null &&
            _config.flags.isResetFailedCheckRunEnabledForUser(check.author!)) {
          if (stagingConclusion.failedCountChanged) {
            final checkSuiteId =
                check.checkSuiteId ??
                guard.checkSuiteId ??
                legacyDashboardChecks?.checkSuiteId;
            if (checkSuiteId == null) {
              log.warn(
                '$logCrumb: Missing checkSuiteId for ${Config.kPresubmitCheckName} check run',
              );
            } else {
              final summary = _githubChecksService.getSummaryWithHeader('''
**[Failed Presubmit Jobs Details]($detailsUrl)**
''', GithubChecksService.kPresubmitCheckDescription);
              await _githubChecksService.requireActionForPresubmit(
                slug: check.slug,
                checkSuiteId: checkSuiteId,
                headSha: check.sha,
                summary: summary,
                details: details,
                detailsUrl: detailsUrl,
              );
            }
          }
        } else if (legacyDashboardChecks != null ||
            guard.name == Config.kDashboardCheckName) {
          final dashboardCheckRun = legacyDashboardChecks ?? guard;
          final summary = _githubChecksService.getSummaryWithHeader('''
**[Failed Presubmit Jobs Details]($detailsUrl)**
''', GithubChecksService.kDashboardChecksDescription);
          await _githubChecksService.requireActionForGuard(
            slug: check.slug,
            lock: dashboardCheckRun,
            headSha: check.sha,
            summary: summary,
            details: details,
            detailsUrl: detailsUrl,
            title: Config.kDashboardCheckName,
          );
        } else {
          final summary = _githubChecksService.getSummaryWithHeader('''
**[Failed Presubmit Jobs Details]($detailsUrl)**
''', GithubChecksService.kMergeQueueLockDescription);
          await _githubChecksService.requireActionForGuard(
            slug: check.slug,
            lock: guard,
            headSha: check.sha,
            summary: summary,
            details: details,
            detailsUrl: detailsUrl,
          );
        }
      }
      return true;
    }

    // Are there tests remaining? Keep waiting.
    if (stagingConclusion.isPending) {
      log.info(
        '$logCrumb: not progressing, remaining work count: ${stagingConclusion.remaining}',
      );
      return false;
    }
    // The logic for finishing a stage is different between build and test stages:
    //
    // * If this is a build stage, then:
    //    * If this is a pull request presubmit, then start the test stage.
    //    * If this is a merge group (in MQ), then close the MQ guard, letting
    //      GitHub land it.
    // * If this is a test stage, then close the MQ guard (allowing the PR to
    //   enter the MQ).
    switch (stage) {
      case CiStage.fusionEngineBuild:
        if (check.isMergeGroup) {
          await _completeArtifacts(check.sha, true);
          await _closeMergeQueue(
            mergeQueueGuard: stagingConclusion.mergeQueueGuard!,
            slug: check.slug,
            sha: check.sha,
            stage: CiStage.fusionEngineBuild,
            logCrumb: logCrumb,
          );
        } else {
          await _closeSuccessfulEngineBuildStage(
            checkRun: check.checkRun,
            dashboardChecks: stagingConclusion.dashboardChecks,
            mergeQueueGuard: stagingConclusion.mergeQueueGuard,
            slug: check.slug,
            sha: check.sha,
            logCrumb: logCrumb,
          );
        }
        break;
      case CiStage.fusionTests:
      case CiStage.genericTests:
        await _closeSuccessfulTestStage(
          check: check,
          logCrumb: logCrumb,
          dashboardChecks: stagingConclusion.dashboardChecks,
          mergeQueueGuard: stagingConclusion.mergeQueueGuard,
        );
        break;
    }
    return true;
  }

  Future<void> _completeArtifacts(String commitSha, bool successful) async {
    try {
      await _contentAwareHash.completeArtifacts(
        commitSha: commitSha,
        successful: successful,
      );
    } catch (e, s) {
      log.warn(
        'failed to simulate completing artifacts with successful:$successful',
        e,
        s,
      );
    }
  }

  Future<void> _closeSuccessfulEngineBuildStage({
    required cocoon_checks.CheckRun checkRun,
    String? dashboardChecks,
    String? mergeQueueGuard,
    required RepositorySlug slug,
    required String sha,
    required String logCrumb,
  }) async {
    log.info(
      '$logCrumb: Stage completed successfully: ${CiStage.fusionEngineBuild}',
    );

    await _scheduler.proceedToCiTestingStage(
      checkRun: checkRun,
      dashboardChecks: dashboardChecks != null
          ? GithubChecksService.checkRunFromString(dashboardChecks)
          : null,
      mergeQueueGuard: mergeQueueGuard != null
          ? GithubChecksService.checkRunFromString(mergeQueueGuard)
          : null,
      slug: slug,
      sha: sha,
      logCrumb: logCrumb,
    );
  }

  Future<void> _closeSuccessfulTestStage({
    required PresubmitCompletedJob check,
    required String logCrumb,
    String? dashboardChecks,
    String? mergeQueueGuard,
  }) async {
    log.info('$logCrumb: Test stage completed');
    if (check.isMergeGroup) {
      if (check.stage != CiStage.fusionTests) {
        // generic tests do not have a staging document nor are associated
        // with a merge group - they are only used to collect commit stats.
        log.warn('$logCrumb: generic tests have no merge queue guard.');
      } else if (mergeQueueGuard != null) {
        await _githubChecksService.unlockCheckRun(
          check.slug,
          check.sha,
          GithubChecksService.checkRunFromString(mergeQueueGuard),
        );
      }
    } else {
      final legacyDashboardChecks = dashboardChecks != null
          ? GithubChecksService.checkRunFromString(dashboardChecks)
          : null;
      final mergeQueueGuardCheckRun = mergeQueueGuard != null
          ? GithubChecksService.checkRunFromString(mergeQueueGuard)
          : null;
      if (legacyDashboardChecks != null) {
        await _githubChecksService.unlockCheckRun(
          check.slug,
          check.sha,
          legacyDashboardChecks,
        );
      }
      if (mergeQueueGuardCheckRun != null) {
        await _githubChecksService.unlockCheckRun(
          check.slug,
          check.sha,
          mergeQueueGuardCheckRun,
        );
      }
      if (check.author != null &&
          _config.flags.isResetFailedCheckRunEnabledForUser(check.author!)) {
        final checkSuiteId =
            check.checkSuiteId ??
            mergeQueueGuardCheckRun?.checkSuiteId ??
            legacyDashboardChecks?.checkSuiteId;
        if (checkSuiteId != null) {
          final checks = await _githubChecksService.githubChecksUtil
              .allCheckRuns(_config, check.slug, checkSuiteId);
          final presubmitCheck = checks[Config.kPresubmitCheckName];
          if (presubmitCheck != null) {
            await _githubChecksService.unlockCheckRun(
              check.slug,
              check.sha,
              presubmitCheck,
            );
          }
        }
      }
    }
  }

  Future<void> _closeMergeQueue({
    required String mergeQueueGuard,
    required RepositorySlug slug,
    required String sha,
    required CiStage stage,
    required String logCrumb,
  }) async {
    log.info('$logCrumb: Merge Queue finished successfully');

    // Unlock the guarding check_run.
    final checkRunGuard = GithubChecksService.checkRunFromString(
      mergeQueueGuard,
    );
    await _githubChecksService.unlockCheckRun(slug, sha, checkRunGuard);
  }

  Future<PresubmitGuardConclusion> _recordCurrentCiStage({
    required RepositorySlug slug,
    required String sha,
    required CiStage stage,
    required String name,
    required TaskConclusion conclusion,
  }) async {
    final logCrumb = 'checkCompleted($name, $slug, $sha, $conclusion)';
    final documentName = CiStaging.documentNameFor(
      slug: slug,
      sha: sha,
      stage: stage,
    );
    log.info('$logCrumb: $documentName');

    // We're doing a transactional update, which could fail if multiple tasks are running at the same time; so retry
    // a sane amount of times before giving up.
    const r = RetryOptions(maxAttempts: 3, delayFactor: Duration(seconds: 2));

    return r.retry(() {
      return CiStaging.markConclusion(
        firestoreService: _firestore,
        slug: slug,
        sha: sha,
        stage: stage,
        checkRun: name,
        conclusion: conclusion,
      );
    });
  }

  Future<PresubmitGuardConclusion> _markUnifiedCheckRunConclusion({
    required PresubmitGuardId guardId,
    required PresubmitJobState state,
  }) async {
    final logCrumb =
        'checkCompleted(${state.jobName}, ${state.buildNumber}, ${guardId.stage}, ${guardId.slug}, ${state.status})';

    log.info('$logCrumb: ${guardId.documentId}');
    // We're doing a transactional update, which could fail if multiple tasks
    // are running at the same time so retry a sane amount of times before
    // giving up.
    const r = RetryOptions(maxAttempts: 10, maxDelay: Duration(minutes: 2));

    try {
      return await r.retry(() {
        return UnifiedCheckRun.markConclusion(
          firestoreService: _firestore,
          guardId: guardId,
          state: state,
        );
      });
    } on Exception catch (e, s) {
      log.warn('$logCrumb: Failed to mark unified check run conclusion', e, s);
      rethrow;
    }
  }
}

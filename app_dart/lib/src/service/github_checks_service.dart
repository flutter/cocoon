// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart' as github;

import '../foundation/github_checks_util.dart';
import '../model/bbv2_extension.dart';
import 'config.dart';
import 'luci_build_service.dart';

const String kCheckRunHeader = '''
**[Understanding a LUCI build failure](https://github.com/flutter/flutter/blob/master/docs/infra/Understanding-a-LUCI-build-failure.md)**

''';

final List<bbv2.Status> terminalStatuses = [
  bbv2.Status.CANCELED,
  bbv2.Status.FAILURE,
  bbv2.Status.INFRA_FAILURE,
  bbv2.Status.SUCCESS,
];

/// Controls triggering builds and updating their status in the Github UI.
class GithubChecksService {
  GithubChecksService(this.config, {GithubChecksUtil? githubChecksUtil})
    : githubChecksUtil = githubChecksUtil ?? const GithubChecksUtil();

  Config config;
  GithubChecksUtil githubChecksUtil;

  /// Briefly describes what the "Merge Queue Guard" check is for.
  ///
  /// Find more details about this check at [Config.kMergeQueueLockName].
  ///
  /// This description appears next to the Github check run in the pull request
  /// and merge queue UI.
  static const String kMergeQueueLockDescription =
      'The merge queue guard is a GitHub check that prevents a PR from being '
      'merged or enqueued before it is ready. It becomes green automatically '
      'when all tests pass. No manual action is required. If you suspect that '
      'this check is not working correctly, contact #hackers-infra on Discord. '
      'If you need to merge your PR without tests (a rare situation, typically '
      'an emergency), then you can use the `emergency` label.';

  /// Briefly describes what the legacy "Dashboard Checks" check is for.
  static const String kDashboardChecksDescription =
      'Dashboard Checks is a set of presubmit jobs to ensure nothing breaks '
      'when changes are landed. For details on individual job executions, '
      'please see the presubmit dashboard via the link below. It becomes '
      'green automatically when all jobs successfully complete. If it fails, '
      'you can view failure details, get execution logs, and re-run failed '
      'jobs on the presubmit dashboard page. If you suspect that this check is '
      'not working correctly, contact #hackers-infra on Discord. If you need '
      'to merge your PR without presubmit checks (a rare situation, typically '
      'an emergency), then you can use the `emergency` label.';

  /// Briefly describes what the "Presubmit" check is for.
  ///
  /// Find more details about this check at [Config.kPresubmitCheckName].
  ///
  /// This description appears next to the Github check run in the pull request
  /// and merge queue UI.
  static const String kPresubmitCheckDescription =
      'The Presubmit check is a GitHub check that prevents a PR from being '
      'merged or enqueued before it is ready. It becomes green automatically '
      'when all tests pass. It will fail if at least one job is failed and '
      'reset to in-progress when all the failed jobs are retried. If it fails, '
      'you can view failure details, get execution logs, and re-run failed '
      'jobs on the presubmit dashboard page. If you suspect that this check is '
      'not working correctly, contact #hackers-infra on Discord. If you need '
      'to merge your PR without presubmit checks (a rare situation, typically '
      'an emergency), then you can use the `emergency` label.';

  static Set<github.CheckRunConclusion> failedStatesSet =
      <github.CheckRunConclusion>{
        github.CheckRunConclusion.cancelled,
        github.CheckRunConclusion.failure,
      };

  /// Updates the Github build status using a [BuildPushMessage] sent by LUCI in
  /// a pub/sub notification.
  /// Relevant APIs:
  ///   https://docs.github.com/en/rest/reference/checks#update-a-check-run
  Future<bool> updateCheckStatus({
    required bbv2.Build build,
    required LuciBuildService luciBuildService,
    required github.RepositorySlug slug,
    required int checkRunId,
    bool rescheduled = false,
    github.CheckRunConclusion? conclusionOverride,
    String? summaryPrepend,
  }) async {
    var status = statusForResult(build.status);
    log.info('status for build ${build.id} is ${status.value}');

    // Only `id` and `name` in the CheckRun are needed.
    // Instead of making an API call to get the details of each check run, we
    // generate the check run with only necessary info.
    final checkRun = github.CheckRun.fromJson({
      'id': checkRunId,
      'status': status,
      'check_suite': const {'id': null},
      'started_at': build.startTime.toDateTime().toString(),
      'conclusion': null,
      'name': build.builder.builder,
    });

    var conclusion =
        conclusionOverride ??
        ((terminalStatuses.contains(build.status))
            ? conclusionForResult(build.status)
            : null);
    log.info(
      'conclusion for build ${build.id} is ${(conclusion != null) ? conclusion.value : null}',
    );

    final url = 'https://cr-buildbucket.appspot.com/build/${build.id}';
    github.CheckRunOutput? output;
    // If status has completed with failure then provide more details.
    if (build.status.isTaskFailed()) {
      log.info(
        'failed presubmit task, ${build.id} has failed, status = ${build.status.toString()}',
      );
      if (rescheduled) {
        status = github.CheckRunStatus.queued;
        conclusion = null;
        output = github.CheckRunOutput(
          title: checkRun.name!,
          summary:
              'Note: this is an auto rerun. The timestamp above is based on the first attempt of this check run.',
        );
      } else {
        // summaryMarkdown should be present
        final buildbucketBuild = await luciBuildService.getBuildById(
          build.id,
          buildMask: bbv2.BuildMask(
            // Need to use allFields as there is a bug with fieldMask and summaryMarkdown.
            allFields: true,
          ),
        );
        var summary = getSummary(buildbucketBuild.summaryMarkdown);
        if (summaryPrepend != null && summaryPrepend.isNotEmpty) {
          summary = '$summaryPrepend\n\n$summary';
        }
        output = github.CheckRunOutput(title: checkRun.name!, summary: summary);
        log.debug(
          'Updating check run with output: [${output.toJson().toString()}]',
        );
      }
    }
    await githubChecksUtil.updateCheckRun(
      config,
      slug,
      checkRun,
      status: status,
      conclusion: conclusion,
      detailsUrl: url,
      output: output,
    );
    return true;
  }

  /// Appends triage wiki page to `summaryMarkdown` from LUCI build so that people can easily
  /// reference from github check run page.
  String getSummary(String? summary) {
    return getSummaryWithHeader(kCheckRunHeader, summary);
  }

  String getSummaryWithHeader(String header, String? summary) {
    if (summary == null) {
      return '${header}Empty summaryMarkdown';
    }
    // This is an imposed GitHub limit
    const checkSummaryLimit = 65535;
    // This is to give buffer room in case GitHub lowers the amount.
    final checkSummaryBufferLimit = checkSummaryLimit - 10000 - header.length;
    // Return the last [checkSummaryBufferLimit] characters as they are likely the most relevant.
    if (summary.length > checkSummaryBufferLimit) {
      final truncatedSummary = summary.substring(
        summary.length - checkSummaryBufferLimit,
      );
      summary = '[TRUNCATED...] $truncatedSummary';
    }
    return '$header$summary';
  }

  /// Relevant APIs:
  ///   https://developer.github.com/v3/checks/runs/#check-runs
  github.CheckRunConclusion conclusionForResult(bbv2.Status status) {
    if (status == bbv2.Status.CANCELED ||
        status == bbv2.Status.FAILURE ||
        status == bbv2.Status.INFRA_FAILURE) {
      return github.CheckRunConclusion.failure;
    } else if (status == bbv2.Status.SUCCESS) {
      return github.CheckRunConclusion.success;
    } else {
      // Now that result is gone this is a non terminal step.
      return github.CheckRunConclusion.empty;
    }
  }

  /// Transforms a [push_message.Status] to a [github.CheckRunStatus].
  /// Relevant APIs:
  ///   https://developer.github.com/v3/checks/runs/#check-runs
  // TODO temporary as this needs to be adjusted as a COMPLETED state is no longer
  // a valid state from buildbucket v2.
  github.CheckRunStatus statusForResult(bbv2.Status status) {
    // ignore: exhaustive_cases
    switch (status) {
      case bbv2.Status.SUCCESS:
      case bbv2.Status.FAILURE:
      case bbv2.Status.CANCELED:
      case bbv2.Status.INFRA_FAILURE:
        return github.CheckRunStatus.completed;
      case bbv2.Status.SCHEDULED:
        return github.CheckRunStatus.queued;
      case bbv2.Status.STARTED:
        return github.CheckRunStatus.inProgress;
      default:
        throw StateError('unreachable');
    }
  }

  /// Given a [headSha] and [checkSuiteId], finds the [PullRequest] that matches.
  Future<github.PullRequest?> findMatchingPullRequest(
    github.RepositorySlug slug,
    String headSha,
    int checkSuiteId,
  ) async {
    final githubService = await config.createDefaultGitHubService();

    // There could be multiple PRs that have the same [headSha] commit.
    final prIssues = await githubService.searchIssuesAndPRs(
      slug,
      '$headSha type:pr',
    );

    for (final prIssue in prIssues) {
      final prNumber = prIssue.number;

      // Each PR can have multiple check suites.
      final checkSuites = await githubChecksUtil.listCheckSuitesForRef(
        githubService.github,
        slug,
        ref: 'refs/pull/$prNumber/head',
      );

      // Use check suite ID equality to verify that we have iterated to the correct PR.
      final doesPrIncludeMatchingCheckSuite = checkSuites.any(
        (checkSuite) => checkSuite.id! == checkSuiteId,
      );
      if (doesPrIncludeMatchingCheckSuite) {
        return githubService.getPullRequest(slug, prNumber);
      }
    }

    return null;
  }

  /// Completes a guard or presubmit check run with a successful conclusion.
  Future<void> unlockCheckRun(
    github.RepositorySlug slug,
    String headSha,
    github.CheckRun lock,
  ) async {
    log.info('Unlocking check-run: ${lock.name} for $slug/$headSha');
    await githubChecksUtil.updateCheckRun(
      config,
      slug,
      lock,
      status: github.CheckRunStatus.completed,
      conclusion: github.CheckRunConclusion.success,
    );
  }

  /// Fails the "Merge Queue Guard" check for a merge group.
  ///
  /// This removes the merge group from the merge queue without landing it. The
  /// corresponding pull request will have to be fixed and re-enqueued again.
  Future<void> failGuardForMergeGroup({
    required github.RepositorySlug slug,
    required github.CheckRun lock,
    required String headSha,
    required String summary,
    required String details,
    String? detailsUrl,
  }) async {
    log.info('Failing merge group guard for merge group $headSha in $slug');
    await githubChecksUtil.updateCheckRun(
      config,
      slug,
      lock,
      status: github.CheckRunStatus.completed,
      conclusion: github.CheckRunConclusion.failure,
      output: github.CheckRunOutput(
        title: Config.kMergeQueueLockName,
        summary: summary,
        text: details,
      ),
      detailsUrl: detailsUrl,
    );
  }

  /// Marks the "Merge Queue Guard" check run as requiring action with a
  /// "Re-run Failed" button.
  Future<void> requireActionForGuard({
    required github.RepositorySlug slug,
    required github.CheckRun lock,
    required String headSha,
    required String summary,
    required String details,
    String? detailsUrl,
    String title = Config.kMergeQueueLockName,
  }) async {
    log.info('''
Require action for merge group guard ${lock.id} for:
head sha: $headSha
slug: $slug
summary: $summary
details: $details
detailsUrl: $detailsUrl
''');
    await githubChecksUtil.updateCheckRun(
      config,
      slug,
      lock,
      status: github.CheckRunStatus.completed,
      conclusion: github.CheckRunConclusion.actionRequired,
      output: github.CheckRunOutput(
        title: title,
        summary: summary,
        text: details,
      ),
      detailsUrl: detailsUrl,
      actions: [
        const github.CheckRunAction(
          label: 'Re-run Failed',
          description: 'Re-run failed tests',
          identifier: 're_run_failed',
        ),
      ],
    );
  }

  /// Marks the "Presubmit" check run in [checkSuiteId] as requiring action
  /// with a "Re-run Failed" button.
  Future<void> requireActionForPresubmit({
    required github.RepositorySlug slug,
    required int checkSuiteId,
    required String headSha,
    required String summary,
    required String details,
    String? detailsUrl,
  }) async {
    log.info('''
Require action for ${Config.kPresubmitCheckName}
with:
  summary: $summary
  details: $details
  detailsUrl: $detailsUrl
defined in:
  repository: $slug
  check suite: $checkSuiteId
  head sha: $headSha
''');
    final checks = await githubChecksUtil.allCheckRuns(
      config,
      slug,
      checkSuiteId,
    );
    log.info('Found check runs: ${checks.keys.join(', ')}');
    final presubmitCheck = checks[Config.kPresubmitCheckName];
    if (presubmitCheck == null) {
      log.warn(
        '${Config.kPresubmitCheckName} check run not found in check suite $checkSuiteId for $slug/$headSha',
      );
      return;
    }

    await githubChecksUtil.updateCheckRun(
      config,
      slug,
      presubmitCheck,
      status: github.CheckRunStatus.completed,
      conclusion: github.CheckRunConclusion.actionRequired,
      output: github.CheckRunOutput(
        title: Config.kPresubmitCheckName,
        summary: summary,
        text: details,
      ),
      detailsUrl: detailsUrl,
      actions: [
        const github.CheckRunAction(
          label: 'Re-run Failed',
          description: 'Re-run failed tests',
          identifier: 're_run_failed',
        ),
      ],
    );
  }

  /// Parses [github.CheckRun] from a previously JSON-encoded string.
  static github.CheckRun checkRunFromString(String input) {
    final checkRunJson = json.decode(input) as Map<String, dynamic>;
    // Workaround for https://github.com/SpinlockLabs/github.dart/issues/412
    if (checkRunJson['conclusion'] == 'null') {
      checkRunJson.remove('conclusion');
    }
    return github.CheckRun.fromJson(checkRunJson);
  }
}

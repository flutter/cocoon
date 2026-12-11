// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart';
import 'package:meta/meta.dart';
import 'package:retry/retry.dart';

import '../../../cocoon_service.dart';
import '../../foundation/github_checks_util.dart';
import '../../model/common/presubmit_completed_check.dart';
import '../../request_handling/exceptions.dart';
import '../../request_handling/subscription_handler.dart';
import '../../service/luci_build_service/build_tags.dart';
import '../../service/luci_build_service/user_data.dart';

/// Subscription for making requests to BuildBucket.
///
/// The PubSub subscription is set up here:
/// https://console.cloud.google.com/cloudpubsub/subscription/detail/cocoon-scheduler-requests-sub?project=flutter-dashboard
///
/// This endpoint allows Cocoon to defer BuildBucket requests off the main request loop. This is critical when new
/// commits are pushed, and they can schedule 100+ builds at once.
///
/// This endpoint takes in a POST request with the JSON of a [bbv2.BatchRequest]. In practice, the
/// [bbv2.BatchRequest] should contain a single request.
final class SchedulerRequestSubscription extends SubscriptionHandler {
  /// Creates a subscription for sending BuildBucket requests.
  const SchedulerRequestSubscription({
    required super.cache,
    required super.config,
    required BuildBucketClient buildBucketClient,
    required PresubmitBuildCompletionService presubmitBuildCompletionService,
    GithubChecksUtil githubChecksUtil = const GithubChecksUtil(),
    super.authProvider,
    RetryOptions retryOptions = Config.schedulerRetry,
    @visibleForTesting DateTime Function() utcNow = DateTime.timestamp,
  }) : _retryOptions = retryOptions,
       _buildBucketClient = buildBucketClient,
       _presubmitBuildCompletionService = presubmitBuildCompletionService,
       _githubChecksUtil = githubChecksUtil,
       _utcNow = utcNow,
       super(subscriptionName: 'cocoon-scheduler-requests-sub');

  // GitHub rejects CheckRunOutput.summary values exceeding 65,535 characters.
  static const int _maxCheckRunSummaryLength = 65535;
  static const String _truncationSuffix = '\n...[TRUNCATED]';

  final BuildBucketClient _buildBucketClient;

  final PresubmitBuildCompletionService _presubmitBuildCompletionService;

  final GithubChecksUtil _githubChecksUtil;

  final RetryOptions _retryOptions;

  final DateTime Function() _utcNow;

  static bool _isRetryableException(Exception e) {
    // Do not retry BatchRequestException: BuildBucketClient.batch throws it
    // only after an HTTP < 300 partial response and discards the partial
    // results, so retrying without requestId deduplication would duplicate
    // already-scheduled builds.
    if (e is InternalServerError) {
      return true;
    }
    if (e is BuildBucketException) {
      return e.statusCode >= 500 || e.statusCode == HttpStatus.tooManyRequests;
    }
    return false;
  }

  @override
  Future<Response> post(Request request) async {
    if (message.data == null) {
      log.info('no data in message');
      throw const BadRequestException('no data in message');
    }

    // final String data = message.data!;
    log.debug('attempting to read message ${message.data}');

    final batchRequest = bbv2.BatchRequest.create();

    // Merge from json only works with the integer field names.
    batchRequest.mergeFromProto3Json(
      jsonDecode(message.data!) as Map<String, dynamic>,
    );

    log.info(
      'Read the following data: ${batchRequest.toProto3Json().toString()}',
    );

    /// Retry scheduling builds up to 3 times.
    ///
    /// Log error message when still failing after retry. Avoid endless rescheduling
    /// by acking the pub/sub message without throwing an exception.
    ///
    /// Inform check_runs of failures so they are not infinitely scheduled.
    final errors = <String>[];
    final errorsByRequest = Map<bbv2.BatchRequest_Request, String>.identity();
    var unscheduledWarning = '';
    try {
      await _retryOptions.retry(() async {
        errors.clear();
        errorsByRequest.clear();
        final requestsToRetry = await _sendBatchRequest(batchRequest);

        // Reset the batch requests to retry scheduling of failed entries.
        batchRequest.requests.clear();
        batchRequest.requests.addAll(requestsToRetry.retries);
        errors.addAll(requestsToRetry.errors);
        errorsByRequest.addAll(requestsToRetry.errorsByRequest);
        if (requestsToRetry.retries.isNotEmpty) {
          unscheduledWarning =
              '${requestsToRetry.retries.map((e) => e.scheduleBuild.builder)}';
          throw InternalServerError(
            'Failed to schedule builds: $unscheduledWarning.',
          );
        }
      }, retryIf: _isRetryableException);
    } catch (e, s) {
      if (unscheduledWarning.isEmpty) {
        unscheduledWarning =
            '${batchRequest.requests.map((e) => e.scheduleBuild.builder)}';
      }
      if (errors.isEmpty &&
          errorsByRequest.isEmpty &&
          e is! InternalServerError) {
        errors.add('$e');
      }
      log.warn(
        'Failed to schedule builds on exception: $unscheduledWarning.',
        e,
        s,
      );

      await _failUnscheduledCheckRuns(
        batchRequest,
        errors,
        errorsByRequest: errorsByRequest,
      );

      return Response.string('Failed to schedule builds: $unscheduledWarning.');
    }

    return Response.emptyOk;
  }

  Future<void> _failUnscheduledCheckRuns(
    bbv2.BatchRequest batchRequest,
    List<String> errors, {
    Map<bbv2.BatchRequest_Request, String> errorsByRequest = const {},
  }) async {
    final fallbackErrorDetails = [for (final e in errors) e.trim()].join('\n');
    for (final failed in batchRequest.requests) {
      final errorDetails = errorsByRequest[failed] ?? fallbackErrorDetails;
      await _failUnscheduledBuild(failed.scheduleBuild, errorDetails);
    }
  }

  Future<void> _failUnscheduledBuild(
    bbv2.ScheduleBuildRequest scheduleBuild,
    String errorDetails,
  ) async {
    final builder = scheduleBuild.builder.builder;
    if (!scheduleBuild.hasNotify() || scheduleBuild.notify.userData.isEmpty) {
      log.warn('missing notify userData for $builder');
      return;
    }

    final PresubmitUserData userData;
    try {
      userData = PresubmitUserData.fromBytes(scheduleBuild.notify.userData);
    } catch (e) {
      // Non-presubmit builds (e.g. postsubmit builds using PostsubmitUserData)
      // are not tracked as presubmit check runs.
      log.warn('Unable to decode PresubmitUserData for $builder: $e');
      return;
    }

    final summary = _formatFailureSummary(builder, errorDetails);
    final tagSet = BuildTags.fromStringPairs(scheduleBuild.tags);
    final isMergeQueue = PresubmitCompletedJob.isMergeQueue(
      tags: tagSet,
      branch: userData.commit.branch,
    );

    if (isMergeQueue) {
      await _failUnscheduledMergeQueueBuild(
        builder: builder,
        userData: userData,
        tagSet: tagSet,
        summary: summary,
      );
      return;
    }

    await _failUnscheduledPresubmitBuild(
      builder: builder,
      userData: userData,
      tagSet: tagSet,
      summary: summary,
    );
  }

  Future<void> _failUnscheduledMergeQueueBuild({
    required String builder,
    required PresubmitUserData userData,
    required BuildTags tagSet,
    required String summary,
  }) async {
    final checkRunId = userData.checkRunId;
    if (checkRunId == null) {
      log.warn('missing check_run_id in userData for $builder');
      return;
    }

    await _failIndividualCheckRun(
      builder: builder,
      slug: userData.commit.slug,
      checkRunId: checkRunId,
      checkSuiteId: userData.checkSuiteId,
      summary: summary,
    );

    // Merge queue builds are scheduled in the `prod` bucket with individual
    // check runs, but report status on presubmit channels (`PresubmitUserData`
    // / `PresubmitBuildCompletionService`) to update `CiStaging` and the
    // `Merge Queue Guard` check run.
    await _reportCompletedJob(
      PresubmitCompletedJob(
        name: builder,
        sha: userData.commit.sha,
        slug: userData.commit.slug,
        status: TaskStatus.infraFailure,
        isMergeGroup: true,
        checkRunId: checkRunId,
        checkSuiteId: userData.checkSuiteId,
        headBranch: userData.commit.branch,
        attempt: tagSet.currentAttempt,
        endTime: _utcNow().millisecondsSinceEpoch,
        summary: summary,
        author: tagSet.author,
      ),
    );
  }

  Future<void> _failUnscheduledPresubmitBuild({
    required String builder,
    required PresubmitUserData userData,
    required BuildTags tagSet,
    required String summary,
  }) async {
    final guardCheckRunId = userData.guardCheckRunId;
    final stage = userData.stage;
    final prNum =
        userData.pullRequestNumber ??
        tagSet.getTagOfType<GitHubPullRequestBuildTag>()?.pullRequestNumber;
    if (guardCheckRunId == null || stage == null || prNum == null) {
      log.warn(
        'missing guard_check_run_id / stage / pull_request_number in userData for $builder',
      );
      return;
    }

    await _reportCompletedJob(
      PresubmitCompletedJob(
        name: builder,
        sha: userData.commit.sha,
        slug: userData.commit.slug,
        status: TaskStatus.infraFailure,
        isMergeGroup: false,
        checkRunId: guardCheckRunId,
        checkSuiteId: userData.checkSuiteId,
        headBranch: userData.commit.branch,
        stage: stage,
        prNum: prNum,
        attempt: tagSet.currentAttempt,
        endTime: _utcNow().millisecondsSinceEpoch,
        summary: summary,
        author: tagSet.author,
      ),
    );
  }

  Future<void> _failIndividualCheckRun({
    required String builder,
    required RepositorySlug slug,
    required int checkRunId,
    required int? checkSuiteId,
    required String summary,
  }) async {
    try {
      final checkRun = CheckRun.fromJson({
        'id': checkRunId,
        'status': CheckRunStatus.completed.value,
        'check_suite': {'id': checkSuiteId},
        'started_at': _utcNow().toIso8601String(),
        'conclusion': null,
        'name': builder,
      });

      await _githubChecksUtil.updateCheckRun(
        config,
        slug,
        checkRun,
        status: CheckRunStatus.completed,
        conclusion: CheckRunConclusion.failure,
        output: CheckRunOutput(
          title: 'Failed to schedule build',
          summary: summary,
        ),
      );
    } catch (e, s) {
      log.error(
        'Failed to update check run $checkRunId for unscheduled $builder',
        e,
        s,
      );
    }
  }

  Future<void> _reportCompletedJob(PresubmitCompletedJob completedJob) async {
    try {
      await _presubmitBuildCompletionService.processBuildCompleted(
        completedJob,
      );
    } catch (e, s) {
      final kind = completedJob.isMergeGroup ? 'merge queue' : 'presubmit';
      log.error(
        'Failed to process unscheduled $kind build ${completedJob.name}',
        e,
        s,
      );
    }
  }

  static String _formatFailureSummary(String builder, String errorDetails) {
    final prefix = 'Failed to schedule `$builder`:\n\n```\n';
    const suffix = '\n```\n';
    final body = errorDetails.isEmpty ? 'unknown' : errorDetails;
    final maxBodyLength =
        _maxCheckRunSummaryLength - prefix.length - suffix.length;
    if (body.length <= maxBodyLength) {
      return '$prefix$body$suffix';
    }
    final keepLength = maxBodyLength - _truncationSuffix.length;
    final truncated = keepLength > 0
        ? '${body.substring(0, keepLength)}$_truncationSuffix'
        : _truncationSuffix.substring(
            0,
            maxBodyLength.clamp(0, _truncationSuffix.length),
          );
    return '$prefix$truncated$suffix';
  }

  /// Returns [List<bbv2.BatchRequest_Request>] of requests that need to be retried.
  Future<
    ({
      List<bbv2.BatchRequest_Request> retries,
      List<String> errors,
      Map<bbv2.BatchRequest_Request, String> errorsByRequest,
    })
  >
  _sendBatchRequest(bbv2.BatchRequest request) async {
    log.info('Sending batch request for ${request.toProto3Json().toString()}');

    final response = await _buildBucketClient.batch(request);
    final errors = <String>[];
    final errorsByRequest = Map<bbv2.BatchRequest_Request, String>.identity();

    log.debug('Responses: ${response.responses}');

    if (response.responses.length == request.requests.length) {
      final retry = <bbv2.BatchRequest_Request>[];
      for (var i = 0; i < request.requests.length; i++) {
        final batchRequestItem = request.requests[i];
        final batchResponseItem = response.responses[i];
        if (!batchResponseItem.hasScheduleBuild()) {
          log.warn(
            'Response does not have schedule build: $batchResponseItem.',
          );
          final errorMessage = '$batchResponseItem'.trim();
          errors.add(errorMessage);
          errorsByRequest[batchRequestItem] = errorMessage;
          retry.add(batchRequestItem);
        }
      }
      return (retries: retry, errors: errors, errorsByRequest: errorsByRequest);
    }

    final retry = <bbv2.BatchRequest_Request>[...request.requests];
    for (final batchResponseResponse in response.responses) {
      if (batchResponseResponse.hasScheduleBuild()) {
        retry.removeWhere(
          (t) =>
              t.scheduleBuild.builder ==
              batchResponseResponse.scheduleBuild.builder,
        );
      } else {
        log.warn(
          'Response does not have schedule build: $batchResponseResponse.',
        );
        errors.add('$batchResponseResponse');
      }
    }

    return (retries: retry, errors: errors, errorsByRequest: errorsByRequest);
  }
}

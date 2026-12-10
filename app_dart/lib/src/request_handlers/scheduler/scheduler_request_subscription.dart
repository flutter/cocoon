// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart';
import 'package:retry/retry.dart';

import '../../../cocoon_service.dart';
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
    super.authProvider,
    RetryOptions retryOptions = Config.schedulerRetry,
  }) : _retryOptions = retryOptions,
       _buildBucketClient = buildBucketClient,
       _presubmitBuildCompletionService = presubmitBuildCompletionService,
       super(subscriptionName: 'cocoon-scheduler-requests-sub');

  final BuildBucketClient _buildBucketClient;

  final PresubmitBuildCompletionService _presubmitBuildCompletionService;

  final RetryOptions _retryOptions;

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
    var unscheduledWarning = '';
    try {
      await _retryOptions.retry(() async {
        final requestsToRetry = await _sendBatchRequest(batchRequest);

        // Reset the batch requests to retry scheduling of failed entries.
        batchRequest.requests.clear();
        batchRequest.requests.addAll(requestsToRetry.retries);
        errors
          ..clear()
          ..addAll(requestsToRetry.errors);
        if (requestsToRetry.retries.isNotEmpty) {
          unscheduledWarning =
              '${requestsToRetry.retries.map((e) => e.scheduleBuild.builder)}';
          throw InternalServerError(
            'Failed to schedule builds: $unscheduledWarning.',
          );
        }
      }, retryIf: (Exception e) => e is InternalServerError);
    } catch (e, s) {
      log.warn(
        'Failed to schedule builds on exception: $unscheduledWarning.',
        e,
        s,
      );

      await _failUnscheduledCheckRuns(batchRequest, errors);

      return Response.string('Failed to schedule builds: $unscheduledWarning.');
    }

    return Response.emptyOk;
  }

  Future<void> _failUnscheduledCheckRuns(
    bbv2.BatchRequest batchRequest,
    List<String> errors,
  ) async {
    for (var failed in batchRequest.requests) {
      final scheduleBuild = failed.scheduleBuild;
      final builder = scheduleBuild.builder.builder;
      if (!scheduleBuild.hasNotify() || scheduleBuild.notify.userData.isEmpty) {
        log.warn('missing notify userData for $builder');
        continue;
      }

      final PresubmitUserData userData;
      try {
        userData = PresubmitUserData.fromBytes(scheduleBuild.notify.userData);
      } catch (e) {
        // Non-presubmit builds (e.g. postsubmit builds using PostsubmitUserData)
        // are not tracked as presubmit check runs.
        log.warn('Unable to decode PresubmitUserData for $builder: $e');
        continue;
      }

      final summary =
          '''
Failed to schedule `$builder`:

```
${errors.isEmpty ? 'unknown' : errors.map((t) => t.trim()).join('\n')}
```
''';

      final tagSet = BuildTags.fromStringPairs(scheduleBuild.tags);
      final isMergeQueue =
          tagSet.containsType<InMergeQueueBuildTag>() ||
          tryParseGitHubMergeQueueBranch(userData.commit.branch).parsed;

      if (isMergeQueue ||
          (userData.guardCheckRunId == null && userData.checkRunId != null)) {
        final checkRunId = userData.checkRunId;
        if (checkRunId == null) {
          log.warn('missing check_run_id in userData for $builder');
          continue;
        }
        final slug = userData.commit.slug;
        try {
          final githubService = await config.createGithubService(slug);
          final checkRun = CheckRun.fromJson({
            'id': checkRunId,
            'status': CheckRunStatus.completed,
            'check_suite': {'id': userData.checkSuiteId},
            'started_at': DateTime.timestamp().toIso8601String(),
            'conclusion': null,
            'name': builder,
          });

          await githubService.updateCheckRun(
            slug: slug,
            checkRun: checkRun,
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.failure,
            output: CheckRunOutput(
              title: 'Failed to schedule build',
              summary: summary,
            ),
          );
        } catch (e, s) {
          log.warn(
            'Failed to update check run $checkRunId for unscheduled $builder',
            e,
            s,
          );
        }

        if (isMergeQueue) {
          final completedJob = PresubmitCompletedJob(
            name: builder,
            sha: userData.commit.sha,
            slug: slug,
            status: TaskStatus.infraFailure,
            isMergeGroup: true,
            checkRunId: checkRunId,
            checkSuiteId: userData.checkSuiteId,
            headBranch: userData.commit.branch,
            attempt: tagSet.currentAttempt,
            endTime: DateTime.timestamp().millisecondsSinceEpoch,
            summary: summary,
            author: tagSet.author,
          );
          try {
            await _presubmitBuildCompletionService.processBuildCompleted(
              completedJob,
            );
          } catch (e, s) {
            log.warn(
              'Failed to process unscheduled merge queue build $builder',
              e,
              s,
            );
          }
        }
      } else {
        final guardCheckRunId = userData.guardCheckRunId;
        final stage = userData.stage;
        if (guardCheckRunId == null || stage == null) {
          log.warn(
            'missing guard_check_run_id / stage in userData for $builder',
          );
          continue;
        }
        final completedJob = PresubmitCompletedJob(
          name: builder,
          sha: userData.commit.sha,
          slug: userData.commit.slug,
          status: TaskStatus.infraFailure,
          isMergeGroup: false,
          checkRunId: guardCheckRunId,
          checkSuiteId: userData.checkSuiteId,
          headBranch: userData.commit.branch,
          stage: stage,
          prNum: userData.pullRequestNumber,
          attempt: tagSet.currentAttempt,
          endTime: DateTime.timestamp().millisecondsSinceEpoch,
          summary: summary,
          author: tagSet.author,
        );
        try {
          await _presubmitBuildCompletionService.processBuildCompleted(
            completedJob,
          );
        } catch (e, s) {
          log.warn(
            'Failed to process unscheduled presubmit build $builder',
            e,
            s,
          );
        }
      }
    }
  }

  /// Returns [List<bbv2.BatchRequest_Request>] of requests that need to be retried.
  Future<({List<bbv2.BatchRequest_Request> retries, List<String> errors})>
  _sendBatchRequest(bbv2.BatchRequest request) async {
    log.info('Sending batch request for ${request.toProto3Json().toString()}');

    final response = await _buildBucketClient.batch(request);
    final errors = <String>[];

    log.debug('Responses: ${response.responses}');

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

    return (retries: retry, errors: errors);
  }
}

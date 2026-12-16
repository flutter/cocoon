// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_common/cocoon_common.dart';
import 'package:cocoon_common/labels.dart';
import 'package:cocoon_server/logging.dart';
import 'package:collection/collection.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../../cocoon_service.dart';
import '../model/firestore/github_build_status.dart';
import '../request_handling/api_request_handler.dart';
import '../service/big_query.dart';
import '../service/build_status_service.dart';

/// A pull request whose `tree-status` has to change from [oldStatus], which is
/// what [githubBuildStatus] says was last posted to it, to [status].
typedef _StatusUpdate = ({
  PullRequest pr,
  GithubBuildStatus githubBuildStatus,
  String oldStatus,
  String status,
  bool hasEmergencyLabel,
});

final class PushBuildStatusToGithub extends ApiRequestHandler {
  const PushBuildStatusToGithub({
    required super.config,
    required super.authenticationProvider,
    required BuildStatusService buildStatusService,
    required FirestoreService firestore,
    required BigQueryService bigQuery,
  }) : _buildStatusService = buildStatusService,
       _firestore = firestore,
       _bigQuery = bigQuery;

  final BuildStatusService _buildStatusService;
  final FirestoreService _firestore;
  final BigQueryService _bigQuery;

  static const _fullNameRepoParam = 'repo';

  /// How many pull requests are looked up, posted to, and recorded together.
  @visibleForTesting
  static const batchSize = 20;

  @override
  Future<Response> get(Request request) async {
    if (authContext!.clientContext.isDevelopmentEnvironment) {
      // Don't push GitHub status from the local dev server.
      log.debug('GitHub statuses are not pushed from local dev environments');
      return Response.emptyOk;
    }

    final repository =
        request.uri.queryParameters[_fullNameRepoParam] ?? 'flutter/flutter';
    final slug = RepositorySlug.full(repository);
    final status = await _buildStatusService.calculateCumulativeStatus(
      slug,
      branch: Config.defaultBranch(slug),
    );
    await _insertBigQuery(
      slug,
      status.githubStatus,
      Config.defaultBranch(slug),
      config,
    );
    await _updatePRs(slug, status.githubStatus);
    log.debug('All the PRs for $repository have been updated with $status');

    return Response.emptyOk;
  }

  Future<void> _updatePRs(RepositorySlug slug, String realStatus) async {
    final github = await config.createGitHubClient(slug: slug);

    final listed = await github.pullRequests
        .list(slug, base: Config.defaultBranch(slug))
        .toList();
    final prList = <PullRequest>[];
    final prNumbers = <int>{};
    for (final pr in listed) {
      // Tree status only affects the default branch - which github should filter for.. but check for a whoopsie.
      if (pr.base!.ref != Config.defaultBranch(slug)) {
        log.warn(
          'when asked for PRs for ${Config.defaultBranch(slug)} - github '
          'returns something else: $pr',
        );
        continue;
      }
      // GitHub can list a PR twice. The list is fetched in pages, and a PR that
      // is opened in the meantime moves the last PR of a page to the next page.
      // Skip the repeat, as Firestore rejects a write with the same document in
      // it twice.
      if (prNumbers.add(pr.number!)) {
        prList.add(pr);
      }
    }

    // Post to the newest PRs first, as it takes minutes to get a new status to
    // all of them.
    prList.sort((a, b) => b.number!.compareTo(a.number!));

    for (final batch in prList.slices(batchSize)) {
      // A batch that fails is left for the next run. It does not keep the
      // other batches from being updated.
      try {
        await _updateBatch(github, slug, realStatus, batch);
      } catch (e, s) {
        final prs = [for (final pr in batch) '#${pr.number}'].join(', ');
        log.error(
          'Failed to update the tree status of ${slug.fullName}$prs',
          e,
          s,
        );
      }
    }
  }

  /// Posts [realStatus] to the pull requests in [prList] that do not show it.
  Future<void> _updateBatch(
    GitHub github,
    RepositorySlug slug,
    String realStatus,
    List<PullRequest> prList,
  ) async {
    final lastBuildStatuses = await _lastBuildStatuses(slug, prList);
    final updates = <_StatusUpdate>[];
    for (final (i, pr) in prList.indexed) {
      final githubBuildStatus = lastBuildStatuses[i];

      // Look at the labels on the PR to figure out if we need to turn a failing status into a neutral one.
      // This will have the side effect of flipping a neutral to (success|failure) if the emergency label is removed.
      final hasEmergencyLabel =
          pr.labels?.any((label) => label.name == kEmergencyLabel) ?? false;
      final status =
          (realStatus != GithubBuildStatus.statusSuccess && hasEmergencyLabel)
          ? GithubBuildStatus.statusNeutral
          : realStatus;
      if (githubBuildStatus.status != status) {
        updates.add((
          pr: pr,
          githubBuildStatus: githubBuildStatus,
          oldStatus: githubBuildStatus.status,
          status: status,
          hasEmergencyLabel: hasEmergencyLabel,
        ));
      }
    }

    // Set the status to unknown in Firestore. This run could fail before or
    // after the status is successfully posted to GitHub. If it does, the next
    // run retries these PRs unconditionally.
    final toClear = <GithubBuildStatus>[];
    for (final update in updates) {
      // There is nothing to set to unknown if the status is empty, which means
      // that Firestore has no record of this PR yet, or if it is unknown
      // already, as it is after a run that failed.
      if (update.oldStatus.isEmpty ||
          update.oldStatus == GithubBuildStatus.statusUnknown) {
        continue;
      }
      update.githubBuildStatus.setStatus(GithubBuildStatus.statusUnknown);
      toClear.add(update.githubBuildStatus);
    }
    // Write the unknown status to Firestore. The PRs for which the write failed
    // end up in notCleared and are skipped in this run, so that the status in
    // Firestore stays consistent with the actual status on GitHub.
    final notCleared = await _writeBuildStatuses(
      slug,
      toClear,
      failureMessage:
          'Not posting a tree status yet, as the last one could not be '
          'cleared from Firestore, for',
    );

    final githubBuildStatuses = <GithubBuildStatus>[];
    for (final update in updates) {
      if (notCleared.contains(update.pr.number)) {
        continue;
      }
      if (await _postStatus(github, slug, update)) {
        githubBuildStatuses.add(update.githubBuildStatus);
      }
    }
    await _writeBuildStatuses(
      slug,
      githubBuildStatuses,
      failureMessage:
          'Posted a tree status that could not be recorded in Firestore, '
          'so it will be posted again, for',
    );
  }

  /// Posts the status of [update] to its pull request.
  ///
  /// Returns whether GitHub accepted the status, in which case the status is
  /// also set in the record of the pull request. The record is not written to
  /// Firestore.
  Future<bool> _postStatus(
    GitHub github,
    RepositorySlug slug,
    _StatusUpdate update,
  ) async {
    final (:pr, :githubBuildStatus, :oldStatus, :status, :hasEmergencyLabel) =
        update;
    log.log(
      severity: hasEmergencyLabel ? Severity.warning : Severity.debug,
      'Updating status of ${slug.fullName}#${pr.number} from '
      '$oldStatus to $status',
    );
    // GitHub has no neutral state for a status: it only takes error, failure,
    // pending and success. A neutral status is posted as a success, with a
    // description that says the tree is broken.
    final githubState = status == GithubBuildStatus.statusNeutral
        ? GithubBuildStatus.statusSuccess
        : status;
    final request = CreateStatus(
      githubState,
      targetUrl:
          'https://flutter-dashboard.appspot.com/#/build?repo=${slug.name}',
      context: 'tree-status',
      description: switch (status) {
        GithubBuildStatus.statusNeutral => config.flutterTreeStatusEmergency,
        GithubBuildStatus.statusSuccess => null,
        _ => config.flutterTreeStatusRed,
      },
    );
    final RepositoryStatus posted;
    try {
      posted = await github.repositories.createStatus(
        slug,
        pr.head!.sha!,
        request,
      );
    } catch (e, s) {
      log.error(
        'Failed to post status update to ${slug.fullName}#${pr.number}',
        e,
        s,
      );
      return false;
    }
    // createStatus does not check the response code. If GitHub rejects the
    // status, say because of a rate limit, it returns what it could read from
    // the error response, which is a status without a state.
    if (posted.state != githubState) {
      log.error(
        'Failed to post status update to ${slug.fullName}#${pr.number}: '
        'GitHub answered with the state ${posted.state} instead of '
        '$githubState',
      );
      return false;
    }

    githubBuildStatus.setStatus(status);
    githubBuildStatus.setUpdates(githubBuildStatus.updates + 1);
    githubBuildStatus.setUpdateTimeMillis(
      DateTime.timestamp().millisecondsSinceEpoch,
    );
    return true;
  }

  /// Queries Firestore for the status that was last posted to GitHub for each
  /// pull request in [prList].
  ///
  /// The result is in the same order as [prList]. A pull request that has no
  /// record yet gets a new one, with an empty status.
  Future<List<GithubBuildStatus>> _lastBuildStatuses(
    RepositorySlug slug,
    List<PullRequest> prList,
  ) async {
    final currentTimeMillisecondsSinceEpoch =
        DateTime.timestamp().millisecondsSinceEpoch;
    final githubBuildStatuses = [
      for (final pr in prList)
        GithubBuildStatus(
          // Empty until a status is posted to the PR and recorded.
          status: '',
          head: pr.head!.sha!,
          repository: slug.fullName,
          prNumber: pr.number!,
          updateTimeMillis: currentTimeMillisecondsSinceEpoch,
          updates: 0,
        ),
    ];

    // A record is named after the PR and its head commit, so the records of
    // all the PRs can be asked for by name, in one request.
    final response = await _firestore.batchGetDocuments([
      for (final githubBuildStatus in githubBuildStatuses)
        githubBuildStatus.name!,
    ]);

    // The response has the documents that exist, in no particular order. They
    // are matched on the last part of their name, which is the part that is
    // specific to a record.
    final found = <String, Document>{};
    for (final element in response) {
      if (element.found case final document?) {
        found[p.posix.basename(document.name!)] = document;
      }
    }
    return [
      for (final githubBuildStatus in githubBuildStatuses)
        if (found[p.posix.basename(githubBuildStatus.name!)]
            case final document?)
          GithubBuildStatus.fromDocument(document)
        else
          githubBuildStatus,
    ];
  }

  /// Writes [githubBuildStatuses] to Firestore, and returns the numbers of the
  /// pull requests for which that failed.
  ///
  /// A failed write is logged, with [failureMessage] ahead of the pull requests
  /// it affects, rather than thrown: it should not keep the other pull requests
  /// from being updated.
  Future<Set<int>> _writeBuildStatuses(
    RepositorySlug slug,
    List<GithubBuildStatus> githubBuildStatuses, {
    required String failureMessage,
  }) async {
    final failed = <int>{};
    if (githubBuildStatuses.isEmpty) {
      return failed;
    }
    final writes = documentsToWrites(githubBuildStatuses);
    final BatchWriteResponse response;
    try {
      response = await _firestore.batchWriteDocuments(
        BatchWriteRequest(writes: writes),
        kDatabase,
      );
    } catch (e, s) {
      final prs = [
        for (final status in githubBuildStatuses) '#${status.prNumber}',
      ].join(', ');
      log.error('$failureMessage ${slug.fullName}$prs', e, s);
      return {for (final status in githubBuildStatuses) status.prNumber};
    }
    // Each write succeeds or fails on its own, without failing the request.
    final results = response.status ?? const [];
    for (final (i, githubBuildStatus) in githubBuildStatuses.indexed) {
      // A write that the response has no status for is taken to have failed.
      if (i >= results.length) {
        log.error(
          '$failureMessage ${slug.fullName}#${githubBuildStatus.prNumber}: '
          'missing status in Firestore response',
        );
        failed.add(githubBuildStatus.prNumber);
        continue;
      }
      final result = results[i];
      if (result.code case final code? when code != 0) {
        log.error(
          '$failureMessage ${slug.fullName}#${githubBuildStatus.prNumber}: '
          '${result.message} (code $code)',
        );
        failed.add(githubBuildStatus.prNumber);
      }
    }
    return failed;
  }

  Future<void> _insertBigQuery(
    RepositorySlug slug,
    String status,
    String branch,
    Config config,
  ) async {
    const bigqueryTableName = 'BuildStatus';
    final bigqueryData = <String, dynamic>{
      'Timestamp': DateTime.now().millisecondsSinceEpoch,
      'Status': status,
      'Branch': branch,
      'Repo': slug.name,
    };

    await insertBigQuery(bigqueryTableName, bigqueryData, _bigQuery.tabledata);
  }
}

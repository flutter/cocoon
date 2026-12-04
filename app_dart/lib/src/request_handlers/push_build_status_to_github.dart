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
    await _updatePRs(slug, status.githubStatus, _firestore);
    log.debug('All the PRs for $repository have been updated with $status');

    return Response.emptyOk;
  }

  Future<void> _updatePRs(
    RepositorySlug slug,
    String realStatus,
    FirestoreService firestoreService,
  ) async {
    final github = await config.createGitHubClient(slug: slug);

    final listed = await github.pullRequests
        .list(slug, base: Config.defaultBranch(slug))
        .toList();
    final prList = <PullRequest>[];
    final prNumbers = <int>{};
    for (var pr in listed) {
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
      await _updateBatch(github, slug, realStatus, batch, firestoreService);
    }
  }

  /// Posts [realStatus] to the pull requests in [prList] that do not show it.
  Future<void> _updateBatch(
    GitHub github,
    RepositorySlug slug,
    String realStatus,
    List<PullRequest> prList,
    FirestoreService firestoreService,
  ) async {
    final lastBuildStatuses = await _lastBuildStatuses(
      slug,
      prList,
      firestoreService,
    );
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
      // An empty status means that Firestore has no record of this PR yet, so
      // there is nothing to set to unknown.
      if (update.oldStatus.isEmpty) {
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
      final (:pr, :githubBuildStatus, :oldStatus, :status, :hasEmergencyLabel) =
          update;
      if (notCleared.contains(githubBuildStatus)) {
        continue;
      }
      log.log(
        severity: hasEmergencyLabel ? Severity.warning : Severity.debug,
        'Updating status of ${slug.fullName}#${pr.number} from '
        '$oldStatus to $status',
      );
      final request = CreateStatus(status);
      request.targetUrl =
          'https://flutter-dashboard.appspot.com/#/build?repo=${slug.name}';
      request.context = 'tree-status';
      if (status == GithubBuildStatus.statusNeutral) {
        request.description = config.flutterTreeStatusEmergency;
      } else if (status != GithubBuildStatus.statusSuccess) {
        request.description = config.flutterTreeStatusRed;
      }
      try {
        await github.repositories.createStatus(slug, pr.head!.sha!, request);
        final currentTimeMillisecondsSinceEpoch =
            DateTime.now().millisecondsSinceEpoch;

        githubBuildStatus.setStatus(status);
        githubBuildStatus.setUpdates(githubBuildStatus.updates + 1);
        githubBuildStatus.setUpdateTimeMillis(
          currentTimeMillisecondsSinceEpoch,
        );
        githubBuildStatuses.add(githubBuildStatus);
      } catch (e) {
        log.error(
          'Failed to post status update to ${slug.fullName}#${pr.number}',
          e,
        );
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

  /// Queries Firestore for the status that was last posted to GitHub for each
  /// pull request in [prList].
  ///
  /// The result is in the same order as [prList]. A pull request that has no
  /// record yet gets a new one, with an empty status.
  Future<List<GithubBuildStatus>> _lastBuildStatuses(
    RepositorySlug slug,
    List<PullRequest> prList,
    FirestoreService firestoreService,
  ) async {
    final currentTimeMillisecondsSinceEpoch =
        DateTime.now().millisecondsSinceEpoch;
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
    final response = await firestoreService.batchGetDocuments([
      for (final githubBuildStatus in githubBuildStatuses)
        githubBuildStatus.name!,
    ]);

    // The response has the documents that exist, in no particular order. They
    // are matched on the last part of their name, which is the part that is
    // specific to a record.
    final found = {
      for (final document in response.map((element) => element.found).nonNulls)
        p.posix.basename(document.name!): document,
    };
    return [
      for (final githubBuildStatus in githubBuildStatuses)
        if (found[p.posix.basename(githubBuildStatus.name!)]
            case final document?)
          GithubBuildStatus.fromDocument(document)
        else
          githubBuildStatus,
    ];
  }

  /// Writes [githubBuildStatuses] to Firestore, and returns those that failed.
  ///
  /// A failed write is logged, with [failureMessage] ahead of the pull requests
  /// it affects, rather than thrown: it should not keep the other pull requests
  /// from being updated.
  Future<Set<GithubBuildStatus>> _writeBuildStatuses(
    RepositorySlug slug,
    List<GithubBuildStatus> githubBuildStatuses, {
    required String failureMessage,
  }) async {
    final failed = Set<GithubBuildStatus>.identity();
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
      final prs = githubBuildStatuses.map((status) => '#${status.prNumber}');
      log.error('$failureMessage ${slug.fullName}${prs.join(', ')}', e, s);
      return failed..addAll(githubBuildStatuses);
    }
    // Each write succeeds or fails on its own, without failing the request.
    final results = response.status ?? const [];
    for (final (i, githubBuildStatus) in githubBuildStatuses.indexed) {
      final result = i < results.length ? results[i] : null;
      if (result?.code case final code? when code != 0) {
        log.error(
          '$failureMessage ${slug.fullName}#${githubBuildStatus.prNumber}: '
          '${result?.message} (code $code)',
        );
        failed.add(githubBuildStatus);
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

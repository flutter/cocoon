// Copyright 2024 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_server/logging.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:meta/meta.dart';
import 'package:retry/retry.dart';

import '../../cocoon_service.dart';
import '../model/firestore/content_aware_hash_builds.dart'
    show BuildStatus, ContentAwareHashBuilds;
import '../model/github/annotations.dart';
import '../model/github/workflow_job.dart';

enum ContentHashWorkflowStatus { ok, error }

/// Requests GitHub to run the content-aware-hash workflow for a requests REF
interface class ContentAwareHashService {
  /// Default in-process retry policy (~2.25-3.25s total with +/-25% jitter)
  /// to absorb GitHub Checks API eventual consistency before Pub/Sub 503 retry.
  @visibleForTesting
  static const defaultAnnotationRetry = RetryOptions(
    delayFactor: Duration(milliseconds: 500),
    maxDelay: Duration(seconds: 2),
    maxAttempts: 3,
  );

  ContentAwareHashService({
    required Config config,
    required FirestoreService firestore,
    @visibleForTesting DateTime Function() now = DateTime.now,
    @visibleForTesting RetryOptions annotationRetry = defaultAnnotationRetry,
  }) : _config = config,
       _firestore = firestore,
       _now = now,
       _annotationRetry = annotationRetry {
    if (annotationRetry.maxAttempts < 1) {
      throw ArgumentError.value(
        annotationRetry.maxAttempts,
        'annotationRetry.maxAttempts',
        'must be at least 1',
      );
    }
  }

  /// The global configuration of this AppEngine server.
  final Config _config;

  final FirestoreService _firestore;

  final DateTime Function() _now;

  final RetryOptions _annotationRetry;

  /// Trigger github workflow to generate a content aware hash for the [gitRef].
  Future<ContentHashWorkflowStatus> triggerWorkflow(String gitRef) async {
    // Use this specific token to trigger the workflow.
    final gh = _config.createGitHubClientWithToken(
      await _config.githubOAuthToken,
    );

    // The external package has no API for this:
    // https://docs.github.com/en/rest/actions/workflows?apiVersion=2022-11-28#create-a-workflow-dispatch-event
    //
    // Also: we need to call `request` directly because the body is empty.
    final response = await gh.request(
      'POST',
      '/repos/flutter/flutter/actions/workflows/content-aware-hash.yml/dispatches',
      body: json.encode({'ref': gitRef}),
    );
    if (response.statusCode != 204 || response.body.isNotEmpty) {
      log.warn(
        '$ContentAwareHashService.triggerWorkflow($gitRef): failed; '
        '${response.statusCode} / '
        '${response.body}',
      );
      return ContentHashWorkflowStatus.error;
    }
    return ContentHashWorkflowStatus.ok;
  }

  static final _validSha = RegExp(r'^[0-9a-f]{40}$');
  static final _validCheckRunUrl = RegExp(
    r'^https://api\.github\.com/repos/flutter/flutter/check-runs/\d+$',
  );

  /// Extracts validated metadata for a completed, successful content-aware-hash
  /// workflow job on a `flutter/flutter` merge queue branch, or returns `null`
  /// if [workflow] is unrelated.
  ({String headSha, String annotationsUrl})? _extractContentHashJob(
    WorkflowJobEvent workflow,
  ) {
    // Perform a very conservative validation
    // We've triggered a workflow from a dispatch workflow event.
    // We want to make sure we're only looking at CAH values from:
    //   cocoon, merge groups, finished successfully, flutter/flutter.
    if (workflow.action != 'completed') return null;
    final workflowJob = workflow.workflowJob;
    if (workflowJob == null) return null;
    if (workflow.repository?.fullName != 'flutter/flutter') return null;
    final checkRunUrl = workflowJob.checkRunUrl;
    final headSha = workflowJob.headSha;
    if (workflowJob.name != 'generate-engine-content-hash' ||
        workflowJob.status != 'completed' ||
        workflowJob.conclusion != 'success' ||
        workflowJob.workflowName !=
            'Generate a content aware hash for the Flutter Engine' ||
        checkRunUrl == null ||
        !_validCheckRunUrl.hasMatch(checkRunUrl) ||
        headSha == null ||
        !_validSha.hasMatch(headSha) ||
        !tryParseGitHubMergeQueueBranch(workflowJob.headBranch ?? '').parsed) {
      return null;
    }
    if (workflow.sender?.login != 'fluttergithubbot') {
      log.warn('Workflow Job Sender unexpected: ${workflow.sender?.login}');
      return null;
    }
    return (headSha: headSha, annotationsUrl: '$checkRunUrl/annotations');
  }

  Future<String?> _fetchHashFromAnnotations({
    required String headSha,
    required String annotationsUrl,
  }) async {
    final maxAttempts = _annotationRetry.maxAttempts;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      final isLast = attempt == maxAttempts;
      final hash = await _fetchHashOnce(
        headSha: headSha,
        annotationsUrl: annotationsUrl,
        onFailure: (msg, [e, s]) => isLast
            ? log.warn(msg, e, s)
            : log.info('$msg (attempt $attempt/$maxAttempts; retrying)'),
      );
      if (hash != null) return hash;
      if (!isLast) {
        final delay = _annotationRetry.delay(attempt);
        if (delay > Duration.zero) await Future<void>.delayed(delay);
      }
    }
    return null;
  }

  Future<String?> _fetchHashOnce({
    required String headSha,
    required String annotationsUrl,
    required void Function(String message, [Object? error, StackTrace? stack])
    onFailure,
  }) async {
    // Download the annotations.
    final String responseBody;
    try {
      final gh = await _config.createGithubService(
        RepositorySlug.full('flutter/flutter'),
      );
      final response = await gh.github.request('GET', annotationsUrl);
      if (response.statusCode != 200) {
        onFailure(
          'CAHS(headSha: $headSha): failed to fetch annotations from '
          '$annotationsUrl (status ${response.statusCode}): ${response.body}',
        );
        return null;
      }
      responseBody = response.body;
    } catch (e, s) {
      onFailure(
        'CAHS(headSha: $headSha): exception fetching annotations from '
        '$annotationsUrl',
        e,
        s,
      );
      return null;
    }

    // Find the correct annotation.
    final List<Annotation> annotations;
    try {
      final decoded = json.decode(responseBody);
      if (decoded is! List<Object?>) {
        onFailure(
          'CAHS(headSha: $headSha): decoded annotation JSON from '
          '$annotationsUrl is not a List: $responseBody',
        );
        return null;
      }
      annotations = Annotation.fromJsonList(decoded);
    } catch (e, s) {
      onFailure(
        'CAHS(headSha: $headSha): error decoding annotation json from '
        '$annotationsUrl: $responseBody',
        e,
        s,
      );
      return null;
    }
    for (final annotation in annotations) {
      if (annotation.message == null) continue;
      try {
        final message = json.decode(annotation.message!);
        if (message case {'engine_content_hash': final String hash}) {
          if (_validSha.hasMatch(hash)) {
            log.debug('content_aware_hash = $hash');
            return hash;
          }
        }
      } catch (_) {}
    }

    onFailure(
      'CAHS(headSha: $headSha): no valid engine_content_hash found in '
      '${annotations.length} annotations from $annotationsUrl',
    );
    return null;
  }

  /// Finds the hash status for [job] and updates any tracking docs.
  Future<ContentAwareHashStatus> processWorkflowJob(
    WorkflowJobEvent job, {
    @visibleForTesting RetryOptions retry = const RetryOptions(maxAttempts: 5),
  }) async {
    final jobInfo = _extractContentHashJob(job);
    if (jobInfo == null) {
      return (status: MergeQueueHashStatus.ignoreJob, contentHash: '');
    }

    final (:headSha, :annotationsUrl) = jobInfo;
    final hash = await _fetchHashFromAnnotations(
      headSha: headSha,
      annotationsUrl: annotationsUrl,
    );
    if (hash == null) {
      // The job matched a completed, successful content-aware-hash workflow
      // run, but its hash could not be retrieved after in-process retries.
      // Signal the caller to retry via Pub/Sub.
      return (status: MergeQueueHashStatus.hashUnavailable, contentHash: '');
    }

    try {
      final result = await retry.retry(() async {
        // Important to do this bit in a transaction.
        final transaction = await _firestore.beginTransaction();

        try {
          return await _updateFirestore(transaction, hash, headSha);
        } catch (e, s) {
          log.warn(
            'CAHS(headSha: $headSha, hash: $hash): failure to read/modify to firestore',
            e,
            s,
          );
          await _firestore.rollback(transaction);
          rethrow;
        }
      });
      return (status: result, contentHash: hash);
    } catch (e, s) {
      log.warn(
        'CAHS(headSha: $headSha, hash: $hash): multiple failures calling _updateFirestore',
        e,
        s,
      );
      return (status: MergeQueueHashStatus.error, contentHash: '');
    }
  }

  Future<MergeQueueHashStatus> _updateFirestore(
    Transaction transaction,
    String hash,
    String headSha,
  ) async {
    // First, see if there's a document that already exists. This can be an old
    // content hash that already has artifacts, or one that is currently being
    // built.
    final doc = await ContentAwareHashBuilds.getByContentHash(
      _firestore,
      contentHash: hash,
      transaction: transaction,
    );

    // There isn't a doc - so we're the first request. Start one.
    if (doc == null) {
      await _firestore.commit(transaction, [
        Write(
          currentDocument: Precondition(exists: false),
          update: ContentAwareHashBuilds(
            buildStatus: BuildStatus.inProgress,
            createdOn: _now(),
            contentHash: hash,
            commitSha: headSha,
            waitingShas: [],
          ),
        ),
      ]);

      log.info(
        'CAHS(headSha: $headSha, hash: $hash): first hash seen; building',
      );
      return MergeQueueHashStatus.build;
    }

    // A doc exists!

    // Check to see if the artifacts are ready.
    if (doc.status == BuildStatus.success) {
      log.info(
        'CAHS(headSha: $headSha, hash: $hash): artifacts already built - would auto-complete merge group here',
      );
      await _firestore.rollback(transaction);
      return MergeQueueHashStatus.complete;
    }

    // Check to see if the artifacts were failed - this can happen if the merge
    // queue is destroyed because someone jumped the queue or something happened
    // to a PR in front of us.  In this world - we're taking over this.
    if (doc.status == BuildStatus.failure) {
      log.info(
        'CAHS(headSha: $headSha, hash: $hash): artifacts failed - we will take over',
      );

      final commitResult = await _firestore.commit(transaction, [
        Write(
          update: Document(
            name: doc.name,
            fields: {
              ContentAwareHashBuilds.fieldCommitSha: headSha.toValue(),
              ContentAwareHashBuilds.fieldStatus: BuildStatus.inProgress.name
                  .toValue(),
            },
          ),
          updateMask: DocumentMask(
            fieldPaths: [
              ContentAwareHashBuilds.fieldCommitSha,
              ContentAwareHashBuilds.fieldStatus,
            ],
          ),
          updateTransforms: [
            FieldTransform(
              fieldPath: ContentAwareHashBuilds.fieldFailedCommitShas,
              appendMissingElements: [doc.commitSha].toArrayValue(),
            ),
          ],
        ),
      ]);

      log.debug(
        'CAHS(headSha: $headSha, hash: $hash): results: ${commitResult.writeResults?.map((e) => e.toJson())}',
      );
      return MergeQueueHashStatus.build;
    }

    if (doc.commitSha == headSha) {
      log.info(
        'CAHS(headSha: $headSha, hash: $hash): already building for this commit; resuming',
      );
      await _firestore.rollback(transaction);
      return MergeQueueHashStatus.build;
    }

    // Artifacts are currently building, add ourselves to the waiting list
    // to be notified later.
    log.info(
      'CAHS(headSha: $headSha, hash: $hash): still building; adding to waiting list',
    );
    final commitResult = await _firestore.commit(transaction, [
      Write(
        update: doc,
        updateTransforms: [
          FieldTransform(
            fieldPath: ContentAwareHashBuilds.fieldWaitingShas,
            appendMissingElements: ArrayValue(values: [headSha.toValue()]),
          ),
        ],
      ),
    ]);

    log.debug(
      'CAHS(headSha: $headSha, hash: $hash): results: ${commitResult.writeResults?.map((e) => e.toJson())}',
    );
    return MergeQueueHashStatus.wait;
  }

  /// Mark the [commitSha] as having finished building artifacts.
  ///
  /// The commit sha is tracked along with the content hash; but unless we
  /// ensure the content hash is piped through all the different systems -
  /// Cocoon will not know about it.
  Future<List<String>> completeArtifacts({
    required String commitSha,
    required bool successful,
    @visibleForTesting int maxAttempts = 5,
  }) async {
    final r = RetryOptions(
      maxAttempts: maxAttempts, // number of entries in the merge group?
    );

    try {
      final result = await r.retry(() async {
        // Important to do this bit in a transaction.
        final transaction = await _firestore.beginTransaction();

        try {
          return await _markShaAsCompleted(transaction, commitSha, successful);
        } catch (e, s) {
          log.warn(
            'CAHS(commitSha: $commitSha): failure to read/modify to firestore',
            e,
            s,
          );
          await _firestore.rollback(transaction);
          rethrow;
        }
      });
      return result;
    } catch (e, s) {
      log.warn(
        'CAHS(commitSha: $commitSha): multiple failures calling _markShaAsCompleted',
        e,
        s,
      );
    }
    return const [];
  }

  Future<List<String>> _markShaAsCompleted(
    Transaction transaction,
    String commitSha,
    bool successful,
  ) async {
    // Look up the document via the commit sha - we don't have the hash value
    // at this point in time.
    final docs = await _firestore.query(
      ContentAwareHashBuilds.metadata.collectionId,
      {'${ContentAwareHashBuilds.fieldCommitSha} =': commitSha},
      orderMap: {
        ContentAwareHashBuilds.fieldCreateTimestamp: kQueryOrderDescending,
      },
      transaction: transaction,
    );

    // Do some validation
    if (docs.isEmpty) {
      // For now: this is an "info" because we'll have concurrent artifact
      // builds finishing which fulfill the "every commit has artifacts"
      // from the initial monorepo. Once we have a config for this and we switch
      // to CAH - we should switch back to a throw / alert as this is
      // unexpected.
      log.info('CAHS(commitSha: $commitSha): no matching hash found');
      return const [];
    }
    if (docs.length > 1) {
      log.warn(
        'CAHS(commitSha: $commitSha): multiple hashes found; using latest',
      );
    }
    final contentHash = ContentAwareHashBuilds.fromDocument(docs.first);

    // Don't complete an already completed document.
    if (contentHash.status != BuildStatus.inProgress) {
      log.warn(
        'CAHS(commitSha: $commitSha): already completed ${contentHash.contentHash} with ${contentHash.status} - nothing to do',
      );
      await _firestore.rollback(transaction);
      return const [];
    }

    contentHash.status = successful ? BuildStatus.success : BuildStatus.failure;

    // Commit the change
    await _firestore.commit(transaction, [
      Write(
        currentDocument: Precondition(exists: true),
        update: contentHash,
        updateMask: DocumentMask(
          fieldPaths: [ContentAwareHashBuilds.fieldStatus],
        ),
      ),
    ]);

    log.info(
      'CAHS(commitSha: $commitSha): completed hash ${contentHash.status} - '
      'should notify ${contentHash.waitingShas}',
    );
    return contentHash.waitingShas;
  }

  /// Looks up a content hash via its [commitSha] and returns the hash if
  /// the document is found.
  ///
  /// Note: This only returns the content hash if the commitSha was used to
  /// build the engine artifacts. It is not a generic "what is the hash" of
  /// this git commitSha.
  Future<String?> getHashByCommitSha(String commitSha) async {
    final docs = await _firestore.query(
      ContentAwareHashBuilds.metadata.collectionId,
      {'${ContentAwareHashBuilds.fieldCommitSha} =': commitSha},
      orderMap: {
        ContentAwareHashBuilds.fieldCreateTimestamp: kQueryOrderDescending,
      },
    );
    if (docs.isEmpty) {
      return null;
    }
    if (docs.length > 1) {
      log.warn(
        'CAHS(commitSha: $commitSha): getHashByCommitSha - multiple hashes found; using latest',
      );
    }
    return ContentAwareHashBuilds.fromDocument(docs.first).contentHash;
  }

  /// Tries to locate and return a [ContentAwareHashBuilds] via any [hash]
  /// found in the document.
  Future<List<ContentAwareHashBuilds>> getBuildsByHash(String hash) async {
    final docs = await _firestore.query(
      ContentAwareHashBuilds.metadata.collectionId,
      {
        '${ContentAwareHashBuilds.fieldContentHash} =': hash,
        '${ContentAwareHashBuilds.fieldCommitSha} =': hash,
        '${ContentAwareHashBuilds.fieldWaitingShas} @>': hash,
      },
      orderMap: {
        ContentAwareHashBuilds.fieldCreateTimestamp: kQueryOrderDescending,
      },
      compositeFilterOp: kCompositeFilterOpOr,
    );
    if (docs.isEmpty) {
      return const [];
    }
    return [for (var doc in docs) ContentAwareHashBuilds.fromDocument(doc)];
  }
}

/// Outcome of processing a `workflow_job` event for content-aware hashing.
enum MergeQueueHashStatus {
  /// Artifacts for this hash are currently building.
  wait,

  /// This commit should build and publish artifacts for the content hash.
  build,

  /// Artifacts for this content hash are already built.
  complete,

  /// Job is unrelated to `flutter/flutter` merge-queue CAH.
  ignoreJob,

  /// Job matched CAH, but check-run annotations could not be retrieved yet.
  hashUnavailable,

  /// Updating Firestore tracking state failed after retries.
  error,
}

typedef ContentAwareHashStatus = ({
  String contentHash,
  MergeQueueHashStatus status,
});

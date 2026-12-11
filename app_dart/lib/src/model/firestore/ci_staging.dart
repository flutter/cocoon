// Copyright 2024 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// @docImport 'task.dart';
library;

import 'package:cocoon_server/logging.dart';
import 'package:collection/collection.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart' hide Status;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../../model/common/presubmit_guard_conclusion.dart';
import '../../service/firestore.dart';
import 'base.dart';

final class CiStagingId extends AppDocumentId<CiStaging> {
  CiStagingId({
    required this.owner,
    required this.repo,
    required this.sha,
    required this.stage,
  });

  /// The repository owner.
  final String owner;

  /// The repository name.
  final String repo;

  /// The commit SHA.
  final String sha;

  /// The stage of the CI process.
  final CiStage stage;

  @override
  String get documentId => [owner, repo, sha, stage].join('_');

  @override
  AppDocumentMetadata<CiStaging> get runtimeMetadata => CiStaging.metadata;
}

/// Representation of the current work scheduled for a given stage of monorepo check runs.
///
/// 'Staging' is the breaking up of the CI tasks such that some are performed before others.
/// This is required so that engine build artifacts can be made available to any tests that
/// depend on them.
///
/// This document layout is currently:
/// ```
///  /projects/flutter-dashboard/databases/cocoon/documents/ciStaging/
///     document: <this.slug.owner>_<this.slug.repo>_<this.sha>_<this.stage>
///       total: int >= 0
///       remaining: int >= 0
///       [*fields]: string {unknown, scheduled, success, neutral, failure}
/// ```
final class CiStaging extends AppDocument<CiStaging> {
  /// Firestore collection for the staging documents.
  static const _collectionId = 'ciStaging';

  static const kRemainingField = 'remaining';
  static const kTotalField = 'total';
  static const kFailedField = 'failed_count';
  static const kCheckRunGuardField = 'check_run_guard';

  @visibleForTesting
  static const fieldRepoFullPath = 'repository';

  @visibleForTesting
  static const fieldCommitSha = 'commit_sha';

  @visibleForTesting
  static const fieldStage = 'stage';

  static AppDocumentId<CiStaging> documentIdFor({
    required RepositorySlug slug,
    required String sha,
    required CiStage stage,
  }) => CiStagingId(owner: slug.owner, repo: slug.name, sha: sha, stage: stage);

  @override
  AppDocumentMetadata<CiStaging> get runtimeMetadata => metadata;

  /// Description of the document in Firestore.
  static final metadata = AppDocumentMetadata<CiStaging>(
    collectionId: _collectionId,
    fromDocument: CiStaging.fromDocument,
  );

  /// Returns a firebase documentName used in [fromFirestore].
  static String documentNameFor({
    required RepositorySlug slug,
    required String sha,
    required CiStage stage,
  }) {
    // Document names cannot cannot have '/' in the document id.
    final docId = documentIdFor(slug: slug, sha: sha, stage: stage);
    return '$kDocumentParent/$_collectionId/${docId.documentId}';
  }

  /// Lookup [CiStaging] from Firestore.
  ///
  /// Use [documentNameFor] to get the correct [documentName]
  static Future<CiStaging> fromFirestore({
    required FirestoreService firestoreService,
    required String documentName,
  }) async {
    final document = await firestoreService.getDocument(documentName);
    return CiStaging.fromDocument(document);
  }

  /// Lookup [CiStaging] from Firestore, or return `null` if not found.
  ///
  /// Use [documentNameFor] to get the correct [documentName].
  static Future<CiStaging?> fromFirestoreOrNull({
    required FirestoreService firestoreService,
    required String documentName,
  }) async {
    final document = await firestoreService.getDocumentOrNull(documentName);
    return document == null ? null : CiStaging.fromDocument(document);
  }

  /// Queries for [CiStaging] records by [slug] and [sha].
  ///
  /// This is used to get both `_engine` and `_fusion` documents.
  static Future<List<CiStaging>> getCiStagingForCommitSha({
    required FirestoreService firestoreService,
    required RepositorySlug slug,
    required String sha,
  }) async {
    final filterMap = {
      '$fieldRepoFullPath =': slug.fullName,
      '$fieldCommitSha =': sha,
    };
    final documents = await firestoreService.query(_collectionId, filterMap);
    return documents.map(CiStaging.fromDocument).toList();
  }

  /// Create [CiStaging] from a CiStaging Document.
  CiStaging.fromDocument(Document other) {
    this
      ..name = other.name
      ..fields = {...?other.fields}
      ..createTime = other.createTime
      ..updateTime = other.updateTime;
  }

  /// The repository that this stage is recorded for.
  RepositorySlug get slug {
    // TODO(matanlurey): Simplify this when existing documents are backfilled.
    if (fields[fieldRepoFullPath]?.stringValue case final repoFullPath?) {
      return RepositorySlug.full(repoFullPath);
    }

    // Read it from the document name.
    final [owner, repo, _, _] = p.posix.basename(name!).split('_');
    return RepositorySlug(owner, repo);
  }

  /// Which commit this stage is recorded for.
  String get sha {
    // TODO(matanlurey): Simplify this when existing documents are backfilled.
    if (fields[fieldCommitSha]?.stringValue case final sha?) {
      return sha;
    }

    // Read it from the document name.
    final [_, _, sha, _] = p.posix.basename(name!).split('_');
    return sha;
  }

  /// The stage of the CI process.
  CiStage? get stage {
    // TODO(matanlurey): Simplify this when existing documents are backfilled.
    if (fields[fieldStage]?.stringValue case final stageName?) {
      return CiStage.values.firstWhereOrNull((e) => e.name == stageName);
    }

    // Read it from the document name.
    final [_, _, _, stageName] = p.posix.basename(name!).split('_');
    return CiStage.values.firstWhereOrNull((e) => e.name == stageName);
  }

  /// The remaining number of checks in this staging.
  int get remaining => int.parse(fields[kRemainingField]!.integerValue!);

  /// The total number of checks in this staging.
  int get total => int.parse(fields[kTotalField]!.integerValue!);

  /// The total number of failing checks.
  int get failed => int.parse(fields[kFailedField]!.integerValue!);

  /// The check_run to complete when this stage is closed.
  String get checkRunGuard => fields[kCheckRunGuardField]!.stringValue!;

  static const keysOfImport = [
    kRemainingField,
    kTotalField,
    kFailedField,
    kCheckRunGuardField,
    fieldRepoFullPath,
    fieldCommitSha,
    fieldStage,
  ];

  /// The recorded check-runs, a map of "test_name": [TaskConclusion].
  Map<String, TaskConclusion> get checkRuns {
    return {
      for (final MapEntry(:key, :value) in fields.entries)
        if (!keysOfImport.contains(key))
          key: TaskConclusion.fromName(value.stringValue),
    };
  }

  /// Mark a [checkRun] for a given [stage] with [conclusion].
  ///
  /// Returns a [PresubmitGuardConclusion] record or throws. If the check_run was
  /// both valid and recorded successfully, the record's `remaining` value
  /// signals how many more tests are running. Otherwise, the record's
  /// [PresubmitGuardConclusion.isOk] is `false`.
  static Future<PresubmitGuardConclusion> markConclusion({
    required FirestoreService firestoreService,
    required RepositorySlug slug,
    required String sha,
    required CiStage stage,
    required String checkRun,
    required TaskConclusion conclusion,
  }) async {
    final changeCrumb = '${slug.owner}_${slug.name}_$sha';
    final logCrumb =
        'markConclusion(${changeCrumb}_$stage, $checkRun, $conclusion)';

    // Marking needs to happen while in a transaction to ensure `remaining` is
    // updated correctly. For that to happen correctly; we need to perform a
    // read of the document in the transaction as well. So start the transaction
    // first thing.
    final transaction = await firestoreService.beginTransaction();

    var remaining = -1;
    var failed = -1;
    var total = -1;
    var valid = false;
    String? checkRunGuard;
    TaskConclusion? recordedConclusion;

    late final Document doc;

    // transaction block
    try {
      // First: read the fields we want to change.
      final documentName = documentNameFor(slug: slug, stage: stage, sha: sha);
      doc = await firestoreService.getDocument(
        documentName,
        transaction: transaction,
      );

      final fields = doc.fields;
      if (fields == null) {
        throw '$logCrumb: missing fields for $transaction / $doc';
      }

      // Fields and remaining _must_ be present.
      final docRemaining = int.tryParse(
        fields[kRemainingField]?.integerValue ?? '',
      );
      if (docRemaining == null) {
        throw '$logCrumb: missing field "$kRemainingField" for $transaction / ${doc.fields}';
      }
      remaining = docRemaining;

      final maybeFailed = int.tryParse(
        fields[kFailedField]?.integerValue ?? '',
      );
      if (maybeFailed == null) {
        throw '$logCrumb: missing field "$kFailedField" for $transaction / ${doc.fields}';
      }
      failed = maybeFailed;

      final maybeTotal = int.tryParse(fields[kTotalField]?.integerValue ?? '');
      if (maybeTotal == null) {
        throw '$logCrumb: missing field "$kTotalField" for $transaction / ${doc.fields}';
      }
      total = maybeTotal;

      // We will have check_runs scheduled after the engine was built successfully, so missing the checkRun field
      // is an OK response to have. All fields should have been written at creation time.
      if (fields[checkRun]?.stringValue case final name?) {
        recordedConclusion = TaskConclusion.fromName(name);
      }
      if (recordedConclusion == null) {
        log.info(
          '$logCrumb: $checkRun not present in doc for $transaction / $doc',
        );
        await firestoreService.rollback(transaction);
        return PresubmitGuardConclusion(
          result: PresubmitGuardConclusionResult.missing,
          remaining: remaining,
          mergeQueueGuard: null,
          failed: failed,
          summary: 'Check run "$checkRun" not present in $stage CI stage',
          details: 'Change $changeCrumb',
        );
      }

      // GitHub sends us 3 "action" messages for check_runs: created, completed, or rerequested.
      //   - We are responsible for the "created" messages.
      //   - The user is responsible for "rerequested"
      //   - LUCI is responsible for the completed.
      // Completed messages are either success / failure.
      // "remaining" should only go down if the previous state was scheduled - this is the first state
      // that is written by the scheduler.
      // "failed_count" can go up or down depending on:
      //   recordedConclusion == failure && conclusion == success: down (-1)
      //   recordedConclusion != failure && conclusion == failure: up (+1)
      // So if the test existed and either remaining or failed_count is changed; the response is valid.
      if (recordedConclusion == .scheduled && conclusion != .scheduled) {
        // Guard against going negative and log enough info so we can debug.
        if (remaining == 0) {
          throw '$logCrumb: field "$kRemainingField" is already zero for $transaction / ${doc.fields}';
        }
        remaining = remaining - 1;
        valid = true;
      }

      // Only rollback the "failed" counter if this is a successful test run,
      // i.e. the test failed, the user requested a rerun, and now it passes.
      if (recordedConclusion.isFailure && conclusion.isSuccess) {
        log.info(
          '$logCrumb: conclusion flipped to positive - assuming test was re-run',
        );
        if (failed == 0) {
          throw '$logCrumb: field "$kFailedField" is already zero for $transaction / ${doc.fields}';
        }
        valid = true;
        failed = failed - 1;
      }

      // Only increment the "failed" counter if the new conclusion flips from positive or neutral to failure.
      if ((recordedConclusion == .scheduled || recordedConclusion.isSuccess) &&
          conclusion.isFailure) {
        log.info('$logCrumb: test failed');
        valid = true;
        failed = failed + 1;
      }

      // Record the json string of the check_run to complete.
      checkRunGuard = fields[kCheckRunGuardField]?.stringValue;

      // All checks pass. "valid" is only set to true if there was a change in either the remaining or failed count.
      log.info(
        '$logCrumb: setting remaining to $remaining, failed to $failed, and changing $recordedConclusion',
      );
      fields[checkRun] = conclusion.name.toValue();
      fields[kRemainingField] = remaining.toValue();
      fields[kFailedField] = failed.toValue();
    } on DetailedApiRequestError catch (e, stack) {
      if (e.status == 404) {
        // An attempt to read a document not in firestore should not be retried.
        log.info('$logCrumb: staging document not found for $transaction');
        await firestoreService.rollback(transaction);
        return PresubmitGuardConclusion(
          result: PresubmitGuardConclusionResult.internalError,
          remaining: -1,
          mergeQueueGuard: null,
          failed: failed,
          summary: 'Internal server error',
          details:
              '''
Staging document not found for CI stage "$stage" for $changeCrumb. Got 404 from
Firestore.

Error:
${e.toString()}
$stack
''',
        );
      }
      // All other errors should bubble up and be retried.
      await firestoreService.rollback(transaction);
      rethrow;
    } catch (e) {
      // All other errors should bubble up and be retried.
      await firestoreService.rollback(transaction);
      rethrow;
    }

    // Commit this write firebase and if no one else was writing at the same time, return success.
    // If this commit fails, that means someone else modified firestore and the caller should try again.
    // We do not need to rollback the transaction; firebase documentation says a failed commit takes care of that.
    final response = await firestoreService.commit(
      transaction,
      documentsToWrites([doc], exists: true),
    );
    log.info(
      '$logCrumb: results = ${response.writeResults?.map((e) => e.toJson())}',
    );
    return PresubmitGuardConclusion(
      result: valid
          ? PresubmitGuardConclusionResult.ok
          : PresubmitGuardConclusionResult.internalError,
      remaining: remaining,
      mergeQueueGuard: checkRunGuard ?? '',
      failed: failed,
      summary: valid
          ? 'All tests passed'
          : 'Not a valid state transition for $checkRun',
      details: valid
          ? '''
For CI stage $stage:
  Total check runs scheduled: $total
  Pending: $remaining
  Failed: $failed
'''
          : ''
                'Attempted to transition the state of check run $checkRun '
                'from "${recordedConclusion.name}" to "${conclusion.name}".',
    );
  }

  /// Initializes a new document for the given [tasks] in Firestore so that stage-tracking can succeed.
  ///
  /// The list of tasks will be written as fields of a document with additional fields for tracking the total
  /// number of tasks, remaining count. It is required to include [checkRunGuard] as a json encoded [CheckRun] as this
  /// will be used to unlock any check runs blocking progress.
  ///
  /// Returns the created document or throws an error.
  static Future<Document> initializeDocument({
    required FirestoreService firestoreService,
    required RepositorySlug slug,
    required String sha,
    required CiStage stage,
    required List<String> tasks,
    required String checkRunGuard,
  }) async {
    final logCrumb =
        'initializeDocument(${slug.owner}_${slug.name}_${sha}_$stage, ${tasks.length} tasks)';

    final fields = <String, Value>{
      kTotalField: tasks.length.toValue(),
      kRemainingField: tasks.length.toValue(),
      kFailedField: 0.toValue(),
      kCheckRunGuardField: checkRunGuard.toValue(),
      fieldRepoFullPath: slug.fullName.toValue(),
      fieldCommitSha: sha.toValue(),
      fieldStage: stage.name.toValue(),
      for (final task in tasks) task: TaskConclusion.scheduled.name.toValue(),
    };

    final document = Document(fields: fields);

    try {
      // Calling createDocument multiple times for the same documentId will return a 409 - ALREADY_EXISTS error;
      // this is good because it means we don't have to do any transactions.
      // curl -X POST -H "Content-Type: application/json" -H "Authorization: Bearer <TOKEN>" "https://firestore.googleapis.com/v1beta1/projects/flutter-dashboard/databases/cocoon/documents/ciStaging?documentId=foo_bar_baz" -d '{"fields": {"test": {"stringValue": "baz"}}}'
      final newDoc = await firestoreService.createDocument(
        document,
        collectionId: _collectionId,
        documentId: documentIdFor(
          slug: slug,
          sha: sha,
          stage: stage, //
        ).documentId,
      );
      log.info('$logCrumb: document created');
      return newDoc;
    } catch (e) {
      log.warn('$logCrumb: failed to create document', e);
      rethrow;
    }
  }
}

/// Represents the conclusion of a [Task] within a [CiStaging] document.
enum TaskConclusion {
  /// An unknown task conclusion.
  unknown,

  /// A task is scheduled to run.
  scheduled,

  /// A task was completed as a success.
  success,

  /// A task was completed, but status is ignored.
  neutral,

  /// A task was completed as a failure.
  failure;

  /// Returns a [TaskConclusion] from a [name].
  factory TaskConclusion.fromName(String? name) {
    for (final value in TaskConclusion.values) {
      if (value.name == name) {
        return value;
      }
    }
    return TaskConclusion.unknown;
  }

  /// Whether the task is completed or not.
  bool get isComplete => this != scheduled;

  /// Whether the task is a success or not.
  bool get isSuccess => this == success || this == neutral;

  /// Whether the task is a failure or not.
  bool get isFailure => this == failure;
}

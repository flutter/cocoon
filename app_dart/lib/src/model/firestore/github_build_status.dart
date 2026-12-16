// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart' hide Status;
import 'package:path/path.dart' as p;

import '../../../cocoon_service.dart';
import 'base.dart';

const String kGithubBuildStatusCollectionId = 'githubBuildStatuses';
const String kGithubBuildStatusPrNumberField = 'prNumber';
const String kGithubBuildStatusRepositoryField = 'repository';
const String kGithubBuildStatusHeadField = 'head';
const String kGithubBuildStatusStatusField = 'status';
const String kGithubBuildStatusUpdateTimeMillisField = 'updateTimeMillis';
const String kGithubBuildStatusUpdatesField = 'updates';

/// A update having been posted to a GitHub PR on the status of the build.
///
/// This documents layout is currently:
/// ```
///  /projects/flutter-dashboard/databases/cocoon/documents/githubBuildStatuses/
///    document: <this.head>_<this.prNumber>
/// ```
final class GithubBuildStatus extends AppDocument<GithubBuildStatus> {
  static AppDocumentId<GithubBuildStatus> documentIdFor({
    required String headSha,
    required int prNumber,
  }) {
    return AppDocumentId.fromDocumentId(
      '${headSha}_$prNumber',
      runtimeMetadata: metadata,
    );
  }

  @override
  AppDocumentMetadata<GithubBuildStatus> get runtimeMetadata => metadata;

  /// Description of the document in Firestore.
  static final metadata = AppDocumentMetadata<GithubBuildStatus>(
    collectionId: kGithubBuildStatusCollectionId,
    fromDocument: GithubBuildStatus.fromDocument,
  );

  /// Lookup [GithubBuildStatus] from Firestore.
  ///
  /// `documentName` follows `/projects/{project}/databases/{database}/documents/{document_path}`
  static Future<GithubBuildStatus> fromFirestore({
    required FirestoreService firestoreService,
    required String documentName,
  }) async {
    final document = await firestoreService.getDocument(documentName);
    return GithubBuildStatus.fromDocument(document);
  }

  factory GithubBuildStatus({
    required String status,
    required String head,
    required String repository,
    required int prNumber,
    required int updateTimeMillis,
    required int updates,
  }) {
    return GithubBuildStatus.fromDocument(
      Document(
        fields: {
          kGithubBuildStatusStatusField: status.toValue(),
          kGithubBuildStatusHeadField: head.toValue(),
          kGithubBuildStatusRepositoryField: repository.toValue(),
          kGithubBuildStatusPrNumberField: prNumber.toValue(),
          kGithubBuildStatusUpdateTimeMillisField: Value(
            integerValue: '$updateTimeMillis',
          ),
          kGithubBuildStatusUpdatesField: updates.toValue(),
        },
        name: p.posix.join(
          kDatabase,
          'documents',
          metadata.collectionId,
          GithubBuildStatus.documentIdFor(
            headSha: head,
            prNumber: prNumber,
          ).documentId,
        ),
      ),
    );
  }

  /// Create [GithubBuildStatus] from a GithubBuildStatus Document.
  GithubBuildStatus.fromDocument(Document other) {
    this
      ..name = other.name
      ..fields = {...?other.fields}
      ..createTime = other.createTime
      ..updateTime = other.updateTime;
  }

  static const String statusSuccess = 'success';

  static const String statusFailure = 'failure';

  /// The [status] of a pull request with the `emergency` label while the tree
  /// is red.
  ///
  /// GitHub has no such state for a status, so it is posted as a
  /// [statusSuccess]. It is kept apart on record so that the pull request is
  /// posted to again when the tree turns green or the label is removed.
  static const String statusNeutral = 'neutral';

  /// The [status] of a pull request while a new status is being posted to it.
  ///
  /// It is recorded before posting, and never matches the status of the tree.
  /// If the run stops before it records what it posted, the next run posts to
  /// the pull request again.
  static const String statusUnknown = 'unknown';

  int get prNumber =>
      int.parse(fields[kGithubBuildStatusPrNumberField]!.integerValue!);

  /// A serializable form of [slug].
  ///
  /// This will be of the form `<org>/<repo>`. e.g. `flutter/flutter`.
  String get repository =>
      fields[kGithubBuildStatusRepositoryField]!.stringValue!;

  /// [RepositorySlug] of where this commit exists.
  RepositorySlug get slug => RepositorySlug.full(repository);

  String get head => fields[kGithubBuildStatusHeadField]!.stringValue!;

  String get status => fields[kGithubBuildStatusStatusField]!.stringValue!;

  /// The last time when the status is updated for the PR.
  int get updateTimeMillis =>
      int.parse(fields[kGithubBuildStatusUpdateTimeMillisField]!.integerValue!);

  int get updates =>
      int.parse(fields[kGithubBuildStatusUpdatesField]!.integerValue!);

  String setStatus(String status) {
    fields[kGithubBuildStatusStatusField] = status.toValue();
    return status;
  }

  int setUpdates(int updates) {
    fields[kGithubBuildStatusUpdatesField] = updates.toValue();
    return updates;
  }

  int setUpdateTimeMillis(int updateTimeMillis) {
    fields[kGithubBuildStatusUpdateTimeMillisField] = updateTimeMillis
        .toValue();
    return updateTimeMillis;
  }
}

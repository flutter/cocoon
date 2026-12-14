// Copyright 2025 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// @docImport 'presubmit_guard.dart';
library;

import 'dart:convert';

import 'package:cocoon_common/guard_status.dart';
import 'package:cocoon_common/task_status.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart' hide Status;
import 'package:path/path.dart' as p;

import '../../../cocoon_service.dart';
import 'base.dart';

final class PresubmitGuardId extends AppDocumentId<PresubmitGuard> {
  PresubmitGuardId({
    required this.slug,
    required this.prNum,
    required this.checkRunId,
    required this.stage,
  });

  /// The repository owner/name.
  final RepositorySlug slug;

  /// The pull request number.
  final int prNum;

  /// The Check Run Id.
  final int checkRunId;

  /// The stage of the CI process.
  final CiStage stage;

  @override
  String get documentId =>
      [slug.owner, slug.name, prNum, checkRunId, stage].join('_');

  @override
  AppDocumentMetadata<PresubmitGuard> get runtimeMetadata =>
      PresubmitGuard.metadata;
}

/// For the Unified Check Run flow, this represents execution details of a
/// 'Merge Queue Guard' GitHub check.
final class PresubmitGuard extends AppDocument<PresubmitGuard> {
  static const collectionId = 'presubmit_guards';
  static const fieldCheckRun = 'check_run';
  static const fieldCheckRunGuard = 'check_run_guard';
  static const fieldCheckRunId = 'check_run_id';
  static const fieldPrNum = 'pr_num';
  static const fieldSlug = 'slug';
  static const fieldStage = 'stage';
  static const fieldHeadSha = 'head_sha';
  static const fieldAuthor = 'author';
  static const fieldCreationTime = 'creation_time';
  static const fieldJobs = 'jobs';

  static AppDocumentId<PresubmitGuard> documentIdFor({
    required RepositorySlug slug,
    required int prNum,
    required int checkRunId,
    required CiStage stage,
  }) {
    return PresubmitGuardId(
      slug: slug,
      prNum: prNum,
      checkRunId: checkRunId,
      stage: stage,
    );
  }

  /// Returns the Firestore document name for the given parameters.
  static String documentNameFor({
    required RepositorySlug slug,
    required int prNum,
    required int checkRunId,
    required CiStage stage,
  }) {
    // Document names cannot have '/' in the document id.
    final docId = documentIdFor(
      slug: slug,
      prNum: prNum,
      checkRunId: checkRunId,
      stage: stage,
    );
    return '$kDocumentParent/$collectionId/${docId.documentId}';
  }

  @override
  AppDocumentMetadata<PresubmitGuard> get runtimeMetadata => metadata;

  static final metadata = AppDocumentMetadata<PresubmitGuard>(
    collectionId: collectionId,
    fromDocument: PresubmitGuard.fromDocument,
  );

  factory PresubmitGuard.init({
    required RepositorySlug slug,
    required int prNum,
    required CheckRun checkRun,
    required CiStage stage,
    required String headSha,
    required int creationTime,
    required String author,
    CheckRun? checkRunGuard,
  }) {
    return PresubmitGuard(
      checkRun: checkRun,
      headSha: headSha,
      slug: slug,
      prNum: prNum,
      stage: stage,
      author: author,
      creationTime: creationTime,
      checkRunGuard: checkRunGuard,
    );
  }

  factory PresubmitGuard.fromDocument(Document document) {
    return PresubmitGuard._(document.fields!, name: document.name!);
  }

  factory PresubmitGuard({
    required CheckRun checkRun,
    required String headSha,
    required RepositorySlug slug,
    required int prNum,
    required CiStage stage,
    required int creationTime,
    required String author,
    CheckRun? checkRunGuard,
    Map<String, TaskStatus>? jobs,
  }) {
    return PresubmitGuard._(
      {
        fieldCheckRunId: checkRun.id!.toValue(),
        fieldPrNum: prNum.toValue(),
        fieldSlug: slug.fullName.toValue(),
        fieldStage: stage.name.toValue(),
        fieldHeadSha: headSha.toValue(),
        fieldCreationTime: creationTime.toValue(),
        fieldAuthor: author.toValue(),
        fieldCheckRun: json.encode(checkRun.toJson()).toValue(),
        if (checkRunGuard != null)
          fieldCheckRunGuard: json.encode(checkRunGuard.toJson()).toValue(),
        if (jobs != null)
          fieldJobs: Value(
            mapValue: MapValue(
              fields: jobs.map((k, v) => MapEntry(k, v.value.toValue())),
            ),
          ),
      },
      name: documentNameFor(
        slug: slug,
        prNum: prNum,
        checkRunId: checkRun.id!,
        stage: stage,
      ),
    );
  }

  PresubmitGuard._(Map<String, Value> fields, {required String name}) {
    this.fields = fields;
    this.name = name;
  }

  String get commitSha => fields[fieldHeadSha]!.stringValue!;
  String get author => fields[fieldAuthor]!.stringValue!;
  int get creationTime => int.parse(fields[fieldCreationTime]!.integerValue!);
  Map<String, TaskStatus> get jobs =>
      fields[fieldJobs]?.mapValue?.fields?.map<String, TaskStatus>(
        (k, v) => MapEntry(k, TaskStatus.from(v.stringValue!)),
      ) ??
      <String, TaskStatus>{};
  GuardStatus get status => GuardStatus.calculate(jobs.values);
  CheckRun get checkRun {
    final jsonData =
        jsonDecode(fields[fieldCheckRun]!.stringValue!) as Map<String, Object?>;
    // Workaround for https://github.com/SpinlockLabs/github.dart/issues/412
    if (jsonData['conclusion'] == 'null') {
      jsonData.remove('conclusion');
    }
    return CheckRun.fromJson(jsonData);
  }

  String get checkRunJson => fields[fieldCheckRun]!.stringValue!;

  CheckRun? get checkRunGuard {
    final raw = checkRunGuardJson;
    if (raw == null) {
      return null;
    }
    final jsonData = jsonDecode(raw) as Map<String, Object?>;
    // Workaround for https://github.com/SpinlockLabs/github.dart/issues/412
    if (jsonData['conclusion'] == 'null') {
      jsonData.remove('conclusion');
    }
    return CheckRun.fromJson(jsonData);
  }

  String? get checkRunGuardJson {
    final raw = fields[fieldCheckRunGuard]?.stringValue;
    return (raw == null || raw.isEmpty) ? null : raw;
  }

  /// Whether this document uses the legacy schema where `check_run` stores
  /// `Dashboard Checks` and `check_run_guard` stores `Merge Queue Guard`.
  bool get hasLegacyCheckRunGuard => checkRunGuardJson != null;

  /// Whether `check_run` directly stores `Merge Queue Guard`.
  bool get isMergeQueueGuardPrimary =>
      !hasLegacyCheckRunGuard && checkRun.name == Config.kMergeQueueLockName;

  /// The repository that this stage is recorded for.
  RepositorySlug get slug {
    if (fields[fieldSlug] != null) {
      return RepositorySlug.full(fields[fieldSlug]!.stringValue!);
    }
    // Read it from the document name.
    final [owner, repo, _, _, _] = p.posix.basename(name!).split('_');
    return RepositorySlug(owner, repo);
  }

  /// The pull request for which this stage is recorded for.
  int get prNum {
    if (fields[fieldPrNum] != null) {
      return int.parse(fields[fieldPrNum]!.integerValue!);
    }
    // Read it from the document name.
    final [_, _, prNum, _, _] = p.posix.basename(name!).split('_');
    return int.parse(prNum);
  }

  /// The check run ID this stage is recorded for.
  int get checkRunId {
    if (fields[fieldCheckRunId] != null) {
      return int.parse(fields[fieldCheckRunId]!.integerValue!);
    }
    // Read it from the document name.
    final [_, _, _, checkRunId, _] = p.posix.basename(name!).split('_');
    return int.parse(checkRunId);
  }

  /// The stage of the CI process.
  CiStage get stage {
    if (fields[fieldStage] != null) {
      return CiStage.values.firstWhere(
        (e) => e.name == fields[fieldStage]!.stringValue!,
      );
    }
    // Read it from the document name.
    final [_, _, _, _, stageName] = p.posix.basename(name!).split('_');
    return CiStage.values.firstWhere((e) => e.name == stageName);
  }

  List<String> get failedJobNames => [
    for (final MapEntry(:key, :value) in jobs.entries)
      if (value.isFailure) key,
  ];

  set jobs(Map<String, TaskStatus> jobs) {
    fields[fieldJobs] = Value(
      mapValue: MapValue(
        fields: jobs.map((k, v) => MapEntry(k, v.value.toValue())),
      ),
    );
  }
}

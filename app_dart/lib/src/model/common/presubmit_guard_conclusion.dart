// Copyright 2025 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// @docImport 'presubmit_guard_conclusion.dart';
library;

import 'package:collection/collection.dart';

/// Explains what happened when attempting to mark the conclusion of a check run
/// using [UnifiedCheckRun.markConclusion] or [CiStaging.markConclusion].
enum PresubmitGuardConclusionResult {
  /// Check run update recorded successfully in the respective CI stage.
  ///
  /// It is OK to evaluate returned results for stage completeness.
  ok,

  /// The check run is not in the specified CI stage.
  ///
  /// Perhaps it's from a different CI stage.
  missing,

  /// An unexpected error happened, and the results of the conclusion are
  /// undefined.
  ///
  /// Examples of situations that can lead to this result:
  ///
  /// * The Firestore document is missing.
  /// * The contents of the Firestore document are inconsistent.
  /// * An unexpected error happened while trying to read from/write to Firestore.
  ///
  /// When this happens, it's best to stop the current transaction, report the
  /// error to the logs, and have someone investigate the issue.
  internalError,
}

/// Results from attempting to mark a staging task as completed.
///
/// See: [UnifiedCheckRun.markConclusion] and [CiStaging.markConclusion]
class PresubmitGuardConclusion {
  final PresubmitGuardConclusionResult result;
  final int remaining;
  final String? dashboardChecks;
  final String? mergeQueueGuard;
  final int failed;
  final bool failedCountChanged;
  final List<String> failedJobNames;
  final String summary;
  final String details;

  const PresubmitGuardConclusion({
    required this.result,
    required this.remaining,
    this.dashboardChecks,
    required this.mergeQueueGuard,
    required this.failed,
    this.failedCountChanged = false,
    this.failedJobNames = const [],
    required this.summary,
    required this.details,
  });

  bool get isOk => result == PresubmitGuardConclusionResult.ok;

  bool get isPending => isOk && remaining > 0;

  bool get isFailed => isOk && failed > 0;

  bool get isSucceeded => isOk && !isPending && !isFailed;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PresubmitGuardConclusion &&
          other.result == result &&
          other.remaining == remaining &&
          other.dashboardChecks == dashboardChecks &&
          other.mergeQueueGuard == mergeQueueGuard &&
          other.failed == failed &&
          other.failedCountChanged == failedCountChanged &&
          const ListEquality<String>().equals(
            other.failedJobNames,
            failedJobNames,
          ) &&
          other.summary == summary &&
          other.details == details);

  @override
  int get hashCode => Object.hashAll([
    result,
    remaining,
    dashboardChecks,
    mergeQueueGuard,
    failed,
    failedCountChanged,
    Object.hashAll(failedJobNames),
    summary,
    details,
  ]);

  @override
  String toString() =>
      'PresubmitGuardConclusion("$result", "$remaining", "$failed", "$failedCountChanged", "$failedJobNames", "$summary", "$details", "$dashboardChecks", "$mergeQueueGuard")';
}

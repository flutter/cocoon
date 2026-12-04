// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math';

import 'package:meta/meta.dart';

import '../model/task_record.dart';

/// Generated synthetic terminal outcome for a completed `dummy_ci` task.
@immutable
final class GeneratedOutcome {
  /// Creates a [GeneratedOutcome].
  const GeneratedOutcome({
    required this.status,
    required this.message,
    required this.details,
  });

  /// Overall terminal RFC 610.0002 task status.
  final TaskStatus status;

  /// Concise Markdown summary describing the simulated outcome.
  final String message;

  /// Consistent terminal per-suite details across all mock test suites.
  final List<TaskDetail> details;
}

/// Generates uniform-random terminal outcomes across all 6 RFC 610.0002
/// terminal statuses with logically consistent suite details and Markdown
/// summaries.
final class OutcomeGenerator {
  /// Creates an [OutcomeGenerator] backed by [random] (defaults to
  /// [Random.secure]).
  OutcomeGenerator({Random? random}) : _random = random ?? Random.secure();

  final Random _random;

  /// Generates a synthetic terminal outcome for [uid].
  GeneratedOutcome generate({
    required String uid,
    required String Function(String uid, String testName) logUrlBuilder,
    List<String> suiteNames = kDefaultMockTestSuites,
  }) {
    if (suiteNames.isEmpty) {
      throw ArgumentError.value(
        suiteNames,
        'suiteNames',
        'Must contain at least one suite name.',
      );
    }

    const terminalStatuses = TaskStatus.terminalValues;
    final overallStatus =
        terminalStatuses[_random.nextInt(terminalStatuses.length)];
    final affectedIndex = _random.nextInt(suiteNames.length);

    final details = <TaskDetail>[];
    for (var i = 0; i < suiteNames.length; i++) {
      final suiteName = suiteNames[i];
      final suiteStatus = _suiteStatusFor(
        overallStatus,
        index: i,
        affectedIndex: affectedIndex,
        totalSuites: suiteNames.length,
      );
      details.add(
        TaskDetail(
          name: suiteName,
          status: suiteStatus,
          url: logUrlBuilder(uid, suiteName),
        ),
      );
    }

    final affectedSuite = suiteNames[affectedIndex];
    final message = _messageFor(
      overallStatus,
      affectedSuite: affectedSuite,
      details: details,
    );

    return GeneratedOutcome(
      status: overallStatus,
      message: message,
      details: details,
    );
  }

  TaskStatus _suiteStatusFor(
    TaskStatus overallStatus, {
    required int index,
    required int affectedIndex,
    required int totalSuites,
  }) {
    switch (overallStatus) {
      case TaskStatus.succeeded:
        return TaskStatus.succeeded;
      case TaskStatus.failed:
        return index == affectedIndex
            ? TaskStatus.failed
            : TaskStatus.succeeded;
      case TaskStatus.infraFailure:
        return index == affectedIndex
            ? TaskStatus.infraFailure
            : TaskStatus.succeeded;
      case TaskStatus.cancelled:
        return index >= affectedIndex
            ? TaskStatus.cancelled
            : TaskStatus.succeeded;
      case TaskStatus.neutral:
        return index == affectedIndex
            ? TaskStatus.neutral
            : TaskStatus.succeeded;
      case TaskStatus.skipped:
        return index >= affectedIndex
            ? TaskStatus.skipped
            : TaskStatus.succeeded;
      case TaskStatus.inProgress:
        throw StateError('Overall outcome status must be terminal.');
    }
  }

  String _messageFor(
    TaskStatus status, {
    required String affectedSuite,
    required List<TaskDetail> details,
  }) {
    final total = details.length;
    switch (status) {
      case TaskStatus.succeeded:
        return 'All $total mock test suites succeeded.';
      case TaskStatus.failed:
        return '**Test failure:** `$affectedSuite` reported a simulated '
            'assertion failure ($total suites executed).';
      case TaskStatus.infraFailure:
        return '**Infrastructure failure:** `$affectedSuite` encountered a '
            'simulated device runner disconnect.';
      case TaskStatus.cancelled:
        final cancelledCount = details
            .where((TaskDetail d) => d.status == TaskStatus.cancelled)
            .length;
        return '**Cancelled:** Run cancelled with $cancelledCount of $total '
            'suites aborted (starting at `$affectedSuite`).';
      case TaskStatus.neutral:
        return 'Completed with neutral warnings in `$affectedSuite`.';
      case TaskStatus.skipped:
        final skippedCount = details
            .where((TaskDetail d) => d.status == TaskStatus.skipped)
            .length;
        return 'Skipped $skippedCount of $total mock test suites.';
      case TaskStatus.inProgress:
        throw StateError('Overall outcome status must be terminal.');
    }
  }
}

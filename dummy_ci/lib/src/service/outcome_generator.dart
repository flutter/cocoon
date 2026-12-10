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

    final details = <TaskDetail>[
      for (var i = 0; i < suiteNames.length; i++)
        TaskDetail(
          name: suiteNames[i],
          status: _suiteStatusFor(
            overallStatus,
            index: i,
            affectedIndex: affectedIndex,
          ),
          url: logUrlBuilder(uid, suiteNames[i]),
        ),
    ];

    final message = _messageFor(
      overallStatus,
      affectedSuite: suiteNames[affectedIndex],
      affectedIndex: affectedIndex,
      totalSuites: suiteNames.length,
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
  }) => switch (overallStatus) {
    .succeeded => .succeeded,
    .failed => index == affectedIndex ? .failed : .succeeded,
    .infraFailure => index == affectedIndex ? .infraFailure : .succeeded,
    .cancelled => index >= affectedIndex ? .cancelled : .succeeded,
    .neutral => index == affectedIndex ? .neutral : .succeeded,
    .skipped => index >= affectedIndex ? .skipped : .succeeded,
    .inProgress => throw StateError('Overall outcome status must be terminal.'),
  };

  String _messageFor(
    TaskStatus status, {
    required String affectedSuite,
    required int affectedIndex,
    required int totalSuites,
  }) {
    final affectedCount = totalSuites - affectedIndex;
    return switch (status) {
      .succeeded => 'All $totalSuites mock test suites succeeded.',
      .failed =>
        '**Test failure:** `$affectedSuite` reported a simulated '
            'assertion failure ($totalSuites suites executed).',
      .infraFailure =>
        '**Infrastructure failure:** `$affectedSuite` encountered a '
            'simulated device runner disconnect.',
      .cancelled =>
        '**Cancelled:** Run cancelled with $affectedCount of $totalSuites '
            'suites aborted (starting at `$affectedSuite`).',
      .neutral => 'Completed with neutral warnings in `$affectedSuite`.',
      .skipped => 'Skipped $affectedCount of $totalSuites mock test suites.',
      .inProgress => throw StateError(
        'Overall outcome status must be terminal.',
      ),
    };
  }
}

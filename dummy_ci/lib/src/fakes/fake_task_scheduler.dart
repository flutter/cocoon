// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:collection';

import 'package:meta/meta.dart';

import '../service/task_scheduler.dart';

/// Recorded scheduled task invocation captured by [FakeTaskScheduler].
@immutable
final class ScheduledTask {
  /// Creates a [ScheduledTask].
  const ScheduledTask({required this.uid, required this.scheduleTime});

  /// Task UID to be completed.
  final String uid;

  /// Scheduled UTC delivery timestamp.
  final DateTime scheduleTime;
}

/// In-memory fake implementation of [TaskScheduler] for tests and local dev.
final class FakeTaskScheduler implements TaskScheduler {
  /// Creates a [FakeTaskScheduler] with an optional [onSchedule] hook.
  FakeTaskScheduler({this.onSchedule});

  final List<ScheduledTask> _scheduled = <ScheduledTask>[];

  /// Optional error thrown by [scheduleCompleteRun].
  Object? scheduleError;

  /// Optional callback invoked when a task is scheduled.
  Future<void> Function(ScheduledTask task)? onSchedule;

  /// Unmodifiable list of scheduled tasks in submission order.
  List<ScheduledTask> get scheduledTasks =>
      UnmodifiableListView<ScheduledTask>(_scheduled);

  /// Clears recorded scheduled tasks.
  void clear() => _scheduled.clear();

  @override
  Future<void> scheduleCompleteRun({
    required String uid,
    required DateTime scheduleTime,
  }) async {
    if (scheduleError != null) {
      Error.throwWithStackTrace(scheduleError!, StackTrace.current);
    }
    final entry = ScheduledTask(uid: uid, scheduleTime: scheduleTime.toUtc());
    _scheduled.add(entry);
    if (onSchedule != null) {
      await onSchedule!(entry);
    }
  }

  @override
  void close() {}
}

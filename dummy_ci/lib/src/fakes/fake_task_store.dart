// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:collection';

import '../model/task_record.dart';
import '../service/task_store.dart';

/// In-memory fake implementation of [TaskStore] for tests and local dev.
final class FakeTaskStore implements TaskStore {
  /// Creates a [FakeTaskStore] optionally pre-populated with [initialRecords].
  FakeTaskStore({Iterable<TaskRecord>? initialRecords}) {
    if (initialRecords != null) {
      for (final record in initialRecords) {
        _records[record.uid] = record;
      }
    }
  }

  final Map<String, TaskRecord> _records = <String, TaskRecord>{};

  /// Optional error thrown by [createIfAbsent].
  Object? createError;

  /// Optional error thrown by [get].
  Object? getError;

  /// Optional error thrown by update operations.
  Object? updateError;

  /// Unmodifiable view of all stored [TaskRecord]s keyed by `uid`.
  Map<String, TaskRecord> get records =>
      UnmodifiableMapView<String, TaskRecord>(_records);

  /// Inserts or replaces [record] directly in the store for test setup.
  void put(TaskRecord record) {
    _records[record.uid] = record;
  }

  /// Removes all stored records.
  void clear() => _records.clear();

  @override
  Future<bool> createIfAbsent(TaskRecord task) async {
    if (createError != null) {
      Error.throwWithStackTrace(createError!, StackTrace.current);
    }
    if (_records.containsKey(task.uid)) {
      return false;
    }
    _records[task.uid] = task;
    return true;
  }

  @override
  Future<TaskRecord?> get(String uid) async {
    if (getError != null) {
      Error.throwWithStackTrace(getError!, StackTrace.current);
    }
    return _records[uid];
  }

  @override
  Future<void> markTaskScheduled(
    String uid, {
    required DateTime updatedAt,
  }) async {
    if (updateError != null) {
      Error.throwWithStackTrace(updateError!, StackTrace.current);
    }
    final existing = _records[uid];
    if (existing == null) {
      throw StateError('Task "$uid" does not exist.');
    }
    _records[uid] = existing.copyWith(
      taskScheduled: true,
      updatedAt: updatedAt.toUtc(),
    );
  }

  @override
  Future<TaskRecord?> saveTerminalOutcome(
    String uid, {
    required TaskStatus status,
    required String? message,
    required List<TaskDetail> details,
    required DateTime completedAt,
    required DateTime updatedAt,
  }) async {
    if (!status.isTerminal) {
      throw ArgumentError.value(
        status,
        'status',
        'Terminal outcome status must be terminal.',
      );
    }
    if (updateError != null) {
      Error.throwWithStackTrace(updateError!, StackTrace.current);
    }
    final existing = _records[uid];
    if (existing == null) {
      return null;
    }
    if (existing.status.isTerminal) {
      return existing;
    }
    final updated = existing.copyWith(
      status: status,
      message: message,
      clearMessage: message == null,
      details: details,
      completedAt: completedAt.toUtc(),
      updatedAt: updatedAt.toUtc(),
    );
    _records[uid] = updated;
    return updated;
  }

  @override
  Future<void> markCallbackDelivered(
    String uid, {
    required DateTime updatedAt,
  }) async {
    if (updateError != null) {
      Error.throwWithStackTrace(updateError!, StackTrace.current);
    }
    final existing = _records[uid];
    if (existing == null) {
      throw StateError('Task "$uid" does not exist.');
    }
    _records[uid] = existing.copyWith(
      callbackDelivered: true,
      updatedAt: updatedAt.toUtc(),
    );
  }

  @override
  Future<void> close() async {}
}

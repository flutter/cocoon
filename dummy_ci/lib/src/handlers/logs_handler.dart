// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../model/task_record.dart';
import '../service/task_store.dart';

final Logger _log = Logger('LogsHandler');

/// Handles unauthenticated `GET /logs/<uid>/<testName>` requests by returning
/// synthetic plain-text execution logs for a stored task and test suite.
final class LogsHandler {
  /// Creates a [LogsHandler] reading task state from [taskStore].
  LogsHandler({required TaskStore taskStore}) : _taskStore = taskStore;

  final TaskStore _taskStore;

  /// Handles `GET /logs/<uid>/<testName>`.
  Future<Response> call(Request request, String uid, String testName) async {
    if (!isValidTaskUid(uid) || testName.isEmpty) {
      return Response.notFound(
        'Log not found.\n',
        headers: const <String, String>{
          HttpHeaders.contentTypeHeader: 'text/plain; charset=utf-8',
        },
      );
    }

    final TaskRecord? task;
    try {
      task = await _taskStore.get(uid);
    } catch (error, stackTrace) {
      _log.severe(
        'Failed to read task "$uid" for log rendering',
        error,
        stackTrace,
      );
      return Response.internalServerError(
        body: 'Failed to load execution log.\n',
        headers: const <String, String>{
          HttpHeaders.contentTypeHeader: 'text/plain; charset=utf-8',
        },
      );
    }

    if (task == null) {
      return Response.notFound(
        'Log not found.\n',
        headers: const <String, String>{
          HttpHeaders.contentTypeHeader: 'text/plain; charset=utf-8',
        },
      );
    }

    TaskDetail? matchingDetail;
    for (final detail in task.details) {
      if (detail.name == testName) {
        matchingDetail = detail;
        break;
      }
    }
    if (matchingDetail == null) {
      return Response.notFound(
        'Log not found.\n',
        headers: const <String, String>{
          HttpHeaders.contentTypeHeader: 'text/plain; charset=utf-8',
        },
      );
    }

    return Response.ok(
      _renderSyntheticLog(task, matchingDetail),
      headers: const <String, String>{
        HttpHeaders.contentTypeHeader: 'text/plain; charset=utf-8',
      },
    );
  }
}

String _renderSyntheticLog(TaskRecord task, TaskDetail detail) {
  final buffer = StringBuffer()
    ..writeln('=== Dummy CI Synthetic Execution Log ===')
    ..writeln('Task UID:     ${task.uid}')
    ..writeln('Repository:   ${task.slug}')
    ..writeln('Branch:       ${task.branch}')
    ..writeln('PR:           #${task.pr}')
    ..writeln('Commit SHA:   ${task.sha}')
    ..writeln('Test Suite:   ${detail.name}')
    ..writeln('Suite Status: ${detail.status.wireValue}')
    ..writeln('Task Status:  ${task.status.wireValue}')
    ..writeln('Created At:   ${task.createdAt.toUtc().toIso8601String()}')
    ..writeln('Updated At:   ${task.updatedAt.toUtc().toIso8601String()}');

  if (task.completedAt != null) {
    buffer.writeln(
      'Completed At: ${task.completedAt!.toUtc().toIso8601String()}',
    );
  }

  buffer
    ..writeln()
    ..writeln('[step 1/3] Provisioning synthetic device environment...')
    ..writeln('[step 2/3] Running test suite "${detail.name}"...');

  switch (detail.status) {
    case TaskStatus.inProgress:
      buffer.writeln('[step 3/3] Execution still in progress...');
    case TaskStatus.succeeded:
      buffer.writeln('[step 3/3] PASS: All synthetic checks succeeded.');
    case TaskStatus.failed:
      buffer.writeln(
        '[step 3/3] FAIL: Synthetic assertion failure in ${detail.name}.',
      );
    case TaskStatus.infraFailure:
      buffer.writeln(
        '[step 3/3] INFRA_FAILURE: Simulated device runner disconnected.',
      );
    case TaskStatus.cancelled:
      buffer.writeln(
        '[step 3/3] CANCELLED: Execution cancelled before completion.',
      );
    case TaskStatus.neutral:
      buffer.writeln(
        '[step 3/3] NEUTRAL: Completed with non-blocking warnings.',
      );
    case TaskStatus.skipped:
      buffer.writeln(
        '[step 3/3] SKIPPED: Suite skipped for this simulated run.',
      );
  }

  return buffer.toString();
}

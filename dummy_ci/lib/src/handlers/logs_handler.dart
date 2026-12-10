// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../model/task_record.dart';
import '../service/task_store.dart';

final Logger _log = Logger('LogsHandler');
final RegExp _invalidPercentEscapePattern = RegExp(r'%(?![0-9A-Fa-f]{2})');

const Map<String, String> _plainTextHeaders = <String, String>{
  HttpHeaders.contentTypeHeader: 'text/plain; charset=utf-8',
  HttpHeaders.cacheControlHeader: 'no-store',
  'x-content-type-options': 'nosniff',
};

/// Handles unauthenticated `GET /logs/<uid>/<testName>` requests by returning
/// synthetic plain-text execution logs for a stored task and test suite.
final class LogsHandler {
  /// Creates a [LogsHandler] reading task state from [taskStore].
  LogsHandler({required TaskStore taskStore}) : _taskStore = taskStore;

  final TaskStore _taskStore;

  /// Handles `GET /logs/<uid>/<testName>`.
  Future<Response> call(Request request, String uid, String testName) async {
    final decodedUid = _decodePathSegment(uid);
    final decodedTestName = _decodePathSegment(testName);
    if (decodedUid == null ||
        decodedTestName == null ||
        !isValidTaskUid(decodedUid) ||
        decodedTestName.isEmpty) {
      return _logNotFound();
    }

    final TaskRecord? task;
    try {
      task = await _taskStore.get(decodedUid);
    } catch (error, stackTrace) {
      _log.severe(
        'Failed to read task "$decodedUid" for log rendering',
        error,
        stackTrace,
      );
      return Response.internalServerError(
        body: 'Failed to load execution log.\n',
        headers: _plainTextHeaders,
      );
    }

    if (task == null) {
      return _logNotFound();
    }

    TaskDetail? matchingDetail;
    for (final detail in task.details) {
      if (detail.name == decodedTestName) {
        matchingDetail = detail;
        break;
      }
    }
    if (matchingDetail == null) {
      return _logNotFound();
    }

    return Response.ok(
      _renderSyntheticLog(task, matchingDetail),
      headers: _plainTextHeaders,
    );
  }
}

Response _logNotFound() =>
    Response.notFound('Log not found.\n', headers: _plainTextHeaders);

String? _decodePathSegment(String segment) {
  if (_invalidPercentEscapePattern.hasMatch(segment)) {
    return null;
  }
  try {
    return Uri.decodeComponent(segment);
  } on FormatException {
    return null;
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

  if (task.completedAt case final completedAt?) {
    buffer.writeln('Completed At: ${completedAt.toUtc().toIso8601String()}');
  }

  buffer
    ..writeln()
    ..writeln('[step 1/3] Provisioning synthetic device environment...')
    ..writeln('[step 2/3] Running test suite "${detail.name}"...');

  final outcome = switch (detail.status) {
    .inProgress => 'Execution still in progress...',
    .succeeded => 'PASS: All synthetic checks succeeded.',
    .failed => 'FAIL: Synthetic assertion failure in ${detail.name}.',
    .infraFailure => 'INFRA_FAILURE: Simulated device runner disconnected.',
    .cancelled => 'CANCELLED: Execution cancelled before completion.',
    .neutral => 'NEUTRAL: Completed with non-blocking warnings.',
    .skipped => 'SKIPPED: Suite skipped for this simulated run.',
  };
  buffer.writeln('[step 3/3] $outcome');

  return buffer.toString();
}

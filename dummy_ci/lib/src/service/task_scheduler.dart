// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:google_cloud_protobuf/protobuf.dart';
import 'package:google_cloud_tasks_v2/cloudtasks.dart' as tasks;
import 'package:googleapis_auth/auth_io.dart' as auth;
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../config/dummy_ci_config.dart';

final Logger _log = Logger('CloudTasksScheduler');

/// Schedules delayed `POST /complete-run` executions for accepted tasks.
abstract interface class TaskScheduler {
  /// Enqueues a delayed callback task for [uid] to fire at [scheduleTime].
  Future<void> scheduleCompleteRun({
    required String uid,
    required DateTime scheduleTime,
  });

  /// Releases any underlying HTTP resources owned by this scheduler.
  void close();
}

/// Google Cloud Tasks implementation of [TaskScheduler] backed by
/// `google_cloud_tasks_v2`.
final class CloudTasksScheduler implements TaskScheduler {
  /// Creates a [CloudTasksScheduler] using the provided [cloudTasks] client.
  CloudTasksScheduler({
    required DummyCiConfig config,
    required tasks.CloudTasks cloudTasks,
  }) : _config = config,
       _cloudTasks = cloudTasks;

  /// Cloud platform OAuth scope required by Cloud Tasks API.
  static const String cloudPlatformScope =
      'https://www.googleapis.com/auth/cloud-platform';

  /// Builds a deterministic, Cloud Tasks-safe task resource name for [uid]
  /// using a SHA-256 hex digest so Cloud Tasks deduplicates concurrent or
  /// retried enqueue attempts even when [uid] contains characters disallowed in
  /// Cloud Tasks IDs (such as `.` or `:`).
  static String taskNameForUid(String queuePath, String uid) {
    final hash = sha256.convert(utf8.encode(uid)).toString();
    return '$queuePath/tasks/complete-$hash';
  }

  /// Creates a [CloudTasksScheduler] authenticated via Application Default
  /// Credentials (ADC).
  static Future<CloudTasksScheduler> fromApplicationDefaultCredentials(
    DummyCiConfig config, {
    http.Client? baseClient,
  }) async {
    final authClient = await auth.clientViaApplicationDefaultCredentials(
      scopes: const <String>[cloudPlatformScope],
      baseClient: baseClient,
    );
    return CloudTasksScheduler(
      config: config,
      cloudTasks: tasks.CloudTasks(client: authClient),
    );
  }

  final DummyCiConfig _config;
  final tasks.CloudTasks _cloudTasks;

  @override
  Future<void> scheduleCompleteRun({
    required String uid,
    required DateTime scheduleTime,
  }) async {
    final bodyBytes = Uint8List.fromList(
      utf8.encode(jsonEncode(<String, String>{'uid': uid})),
    );
    final completeRunUrl = _config.completeRunUrl;
    final taskName = taskNameForUid(_config.cloudTasksQueuePath, uid);

    final request = tasks.CreateTaskRequest(
      parent: _config.cloudTasksQueuePath,
      task: tasks.Task(
        name: taskName,
        scheduleTime: scheduleTime.toUtc().toTimestamp(),
        httpRequest: tasks.HttpRequest(
          url: completeRunUrl,
          httpMethod: tasks.HttpMethod.post,
          headers: const <String, String>{'Content-Type': 'application/json'},
          body: bodyBytes,
          oidcToken: tasks.OidcToken(
            serviceAccountEmail: _config.cloudTasksServiceAccountEmail,
            audience: completeRunUrl,
          ),
        ),
      ),
    );

    try {
      await _cloudTasks.createTask(request);
    } on tasks.ConflictException {
      // Cloud Tasks ALREADY_EXISTS: an identical deterministic task was already
      // enqueued by a concurrent or prior attempt; treat as idempotent success.
      _log.info('Cloud Task already exists for uid="$uid" ($taskName).');
    }
  }

  @override
  void close() => _cloudTasks.close();
}

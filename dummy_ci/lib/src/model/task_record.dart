// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:collection/collection.dart';
import 'package:google_cloud_firestore/google_cloud_firestore.dart'
    as firestore;
import 'package:meta/meta.dart';

/// Default 4 mock test suites reported by `dummy_ci`.
const List<String> kDefaultMockTestSuites = <String>[
  'device_1_test_suite_1',
  'device_1_test_suite_2',
  'device_2_test_suite_1',
  'device_2_test_suite_2',
];

/// Maximum length for a task `uid` / Firestore document ID.
const int kMaxTaskUidLength = 256;

final RegExp _reservedFirestoreDocIdPattern = RegExp(r'^__.*__$');
final RegExp _controlCharsPattern = RegExp(r'[\x00-\x1F\x7F]');

/// Returns whether [uid] is a valid, safe Firestore document ID.
bool isValidTaskUid(String uid) {
  if (uid.isEmpty || uid.length > kMaxTaskUidLength || uid != uid.trim()) {
    return false;
  }
  if (uid == '.' || uid == '..' || uid.contains('/')) {
    return false;
  }
  if (_reservedFirestoreDocIdPattern.hasMatch(uid)) {
    return false;
  }
  if (_controlCharsPattern.hasMatch(uid)) {
    return false;
  }
  return true;
}

/// Pluggable CI task execution states defined by RFC 610.0002.
enum TaskStatus {
  /// Task is currently running.
  inProgress('in_progress', isTerminal: false),

  /// Task completed successfully.
  succeeded('succeeded', isTerminal: true),

  /// Task failed due to test or build failure.
  failed('failed', isTerminal: true),

  /// Task failed due to CI infrastructure error.
  infraFailure('infra_failure', isTerminal: true),

  /// Task execution was cancelled.
  cancelled('cancelled', isTerminal: true),

  /// Task completed with a neutral conclusion.
  neutral('neutral', isTerminal: true),

  /// Task execution was skipped.
  skipped('skipped', isTerminal: true);

  const TaskStatus(this.wireValue, {required this.isTerminal});

  /// JSON/Firestore wire value for this status.
  final String wireValue;

  /// Whether this status is a terminal RFC 610.0002 state.
  final bool isTerminal;

  /// All 6 terminal RFC 610.0002 statuses.
  static const List<TaskStatus> terminalValues = <TaskStatus>[
    succeeded,
    failed,
    infraFailure,
    cancelled,
    neutral,
    skipped,
  ];

  /// Parses [wireValue] into a [TaskStatus], throwing [FormatException] if
  /// unrecognized.
  static TaskStatus fromWireValue(String wireValue) {
    for (final status in values) {
      if (status.wireValue == wireValue) {
        return status;
      }
    }
    throw FormatException('Unknown TaskStatus: "$wireValue".');
  }
}

/// Per-suite status entry in RFC 610.0002 `details[]`.
@immutable
final class TaskDetail {
  /// Creates a [TaskDetail].
  const TaskDetail({
    required this.name,
    required this.status,
    required this.url,
  });

  /// Parses a [TaskDetail] from a Firestore or JSON map.
  factory TaskDetail.fromMap(Map<String, Object?> map) {
    final name = map['name'];
    final rawStatus = map['status'];
    final url = map['url'];
    if (name is! String || name.isEmpty) {
      throw const FormatException('TaskDetail.name must be a non-empty string');
    }
    if (rawStatus is! String) {
      throw const FormatException('TaskDetail.status must be a string');
    }
    if (url is! String || url.isEmpty) {
      throw const FormatException('TaskDetail.url must be a non-empty string');
    }
    return TaskDetail(
      name: name,
      status: TaskStatus.fromWireValue(rawStatus),
      url: url,
    );
  }

  /// Test suite name.
  final String name;

  /// Test suite status.
  final TaskStatus status;

  /// URL to inspect logs for this test suite.
  final String url;

  /// Serializes this detail to an RFC 610.0002 JSON / Firestore map.
  Map<String, Object> toJson() => <String, Object>{
    'name': name,
    'status': status.wireValue,
    'url': url,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TaskDetail &&
          other.name == name &&
          other.status == status &&
          other.url == url);

  @override
  int get hashCode => Object.hash(name, status, url);

  @override
  String toString() =>
      'TaskDetail(name: $name, status: ${status.wireValue}, url: $url)';
}

/// Validated `POST /webhook` JWT payload schema (RFC 610.0002 § 8.1.1).
@immutable
final class WebhookPayload {
  /// Creates a [WebhookPayload].
  const WebhookPayload({
    required this.uid,
    required this.slug,
    required this.branch,
    required this.pr,
    required this.sha,
  });

  /// Validates and extracts a [WebhookPayload] from verified JWT [claims].
  ///
  /// Unrecognized extra fields are ignored for RFC 4.2.1 forward compatibility.
  factory WebhookPayload.fromClaims(Map<String, Object?> claims) {
    final version = claims['version'];
    if (version != 'v1') {
      throw FormatException(
        'Unsupported webhook payload version: expected "v1", got "$version".',
      );
    }

    final rawData = claims['data'];
    if (rawData is! Map<Object?, Object?>) {
      throw const FormatException('Webhook payload "data" must be a JSON map.');
    }

    final uid = _requireNonEmptyString(rawData, 'uid');
    if (!isValidTaskUid(uid)) {
      throw FormatException('Invalid task uid: "$uid".');
    }
    final slug = _requireNonEmptyString(rawData, 'slug');
    final branch = _requireNonEmptyString(rawData, 'branch');
    final rawPr = rawData['pr'];
    if (rawPr is! int || rawPr < 0) {
      throw const FormatException(
        'Field "data.pr" must be a non-negative integer.',
      );
    }
    final sha = _requireNonEmptyString(rawData, 'sha');

    return WebhookPayload(
      uid: uid,
      slug: slug,
      branch: branch,
      pr: rawPr,
      sha: sha,
    );
  }

  /// Unique task identifier assigned by Cocoon.
  final String uid;

  /// Repository slug (e.g., `flutter/flutter`).
  final String slug;

  /// Target branch name.
  final String branch;

  /// Pull request number.
  final int pr;

  /// Commit SHA.
  final String sha;

  @override
  String toString() =>
      'WebhookPayload(uid: $uid, slug: $slug, branch: $branch, '
      'pr: $pr, sha: $sha)';
}

/// Persisted Firestore document representing a Partner CI task run.
@immutable
final class TaskRecord {
  /// Creates a [TaskRecord].
  TaskRecord({
    required this.uid,
    required this.slug,
    required this.branch,
    required this.pr,
    required this.sha,
    required this.status,
    required this.message,
    required List<TaskDetail> details,
    required this.taskScheduled,
    required this.callbackDelivered,
    required this.createdAt,
    required this.updatedAt,
    required this.completedAt,
  }) : details = List<TaskDetail>.unmodifiable(details);

  /// Creates the initial `in_progress` [TaskRecord] from a [WebhookPayload].
  factory TaskRecord.initialFromWebhook(
    WebhookPayload payload, {
    required DateTime now,
    required String Function(String uid, String testName) logUrlBuilder,
  }) {
    final utcNow = now.toUtc();
    return TaskRecord(
      uid: payload.uid,
      slug: payload.slug,
      branch: payload.branch,
      pr: payload.pr,
      sha: payload.sha,
      status: TaskStatus.inProgress,
      message: null,
      details: <TaskDetail>[
        for (final suiteName in kDefaultMockTestSuites)
          TaskDetail(
            name: suiteName,
            status: TaskStatus.inProgress,
            url: logUrlBuilder(payload.uid, suiteName),
          ),
      ],
      taskScheduled: false,
      callbackDelivered: false,
      createdAt: utcNow,
      updatedAt: utcNow,
      completedAt: null,
    );
  }

  /// Parses a [TaskRecord] from a Firestore document data map.
  factory TaskRecord.fromFirestoreMap(Map<String, Object?> data) {
    final uid = _requireNonEmptyString(data, 'uid');
    if (!isValidTaskUid(uid)) {
      throw FormatException('Invalid Firestore task uid: "$uid".');
    }
    final slug = _requireNonEmptyString(data, 'slug');
    final branch = _requireNonEmptyString(data, 'branch');
    final pr = data['pr'];
    if (pr is! int || pr < 0) {
      throw const FormatException(
        'Firestore field "pr" must be a non-negative integer.',
      );
    }
    final sha = _requireNonEmptyString(data, 'sha');
    final rawStatus = _requireNonEmptyString(data, 'status');
    final status = TaskStatus.fromWireValue(rawStatus);

    final rawMessage = data['message'];
    if (rawMessage != null && rawMessage is! String) {
      throw const FormatException(
        'Firestore field "message" must be a string or null.',
      );
    }

    final rawDetails = data['details'];
    if (rawDetails is! List<Object?>) {
      throw const FormatException('Firestore field "details" must be a list.');
    }
    final details = <TaskDetail>[
      for (final entry in rawDetails)
        TaskDetail.fromMap(_asStringKeyMap(entry, 'details[]')),
    ];

    final taskScheduled = data['task_scheduled'];
    if (taskScheduled is! bool) {
      throw const FormatException(
        'Firestore field "task_scheduled" must be a boolean.',
      );
    }
    final callbackDelivered = data['callback_delivered'];
    if (callbackDelivered is! bool) {
      throw const FormatException(
        'Firestore field "callback_delivered" must be a boolean.',
      );
    }

    final createdAt = _parseDateTime(data['created_at'], 'created_at');
    final updatedAt = _parseDateTime(data['updated_at'], 'updated_at');
    final rawCompletedAt = data['completed_at'];
    final completedAt = rawCompletedAt == null
        ? null
        : _parseDateTime(rawCompletedAt, 'completed_at');

    return TaskRecord(
      uid: uid,
      slug: slug,
      branch: branch,
      pr: pr,
      sha: sha,
      status: status,
      message: rawMessage as String?,
      details: details,
      taskScheduled: taskScheduled,
      callbackDelivered: callbackDelivered,
      createdAt: createdAt,
      updatedAt: updatedAt,
      completedAt: completedAt,
    );
  }

  /// Unique task identifier (Firestore document ID).
  final String uid;

  /// Repository slug.
  final String slug;

  /// Target branch name.
  final String branch;

  /// Pull request number.
  final int pr;

  /// Commit SHA.
  final String sha;

  /// Overall task status.
  final TaskStatus status;

  /// Optional Markdown summary message.
  final String? message;

  /// Per-suite test execution details.
  final List<TaskDetail> details;

  /// Whether the delayed Cloud Task has been enqueued.
  final bool taskScheduled;

  /// Whether the terminal callback to Cocoon has been delivered (or settled).
  final bool callbackDelivered;

  /// UTC creation timestamp.
  final DateTime createdAt;

  /// UTC last-updated timestamp.
  final DateTime updatedAt;

  /// UTC completion timestamp, or `null` while `in_progress`.
  final DateTime? completedAt;

  /// Serializes this record to a Firestore document map.
  Map<String, Object?> toFirestoreMap() => <String, Object?>{
    'uid': uid,
    'slug': slug,
    'branch': branch,
    'pr': pr,
    'sha': sha,
    'status': status.wireValue,
    'message': message,
    'details': <Map<String, Object>>[
      for (final detail in details) detail.toJson(),
    ],
    'task_scheduled': taskScheduled,
    'callback_delivered': callbackDelivered,
    'created_at': createdAt.toUtc(),
    'updated_at': updatedAt.toUtc(),
    'completed_at': completedAt?.toUtc(),
  };

  /// Serializes this record to the RFC 610.0002 § 8.1.3 `GET /status` JSON
  /// body, omitting `message` when `null`.
  Map<String, Object?> toStatusResponseJson() => <String, Object?>{
    'status': status.wireValue,
    if (message != null) 'message': message,
    'details': <Map<String, Object>>[
      for (final detail in details) detail.toJson(),
    ],
  };

  /// Serializes this terminal record to the RFC 610.0002 §§ 4.2.1, 8.1.2
  /// callback JWT `data` claim, omitting `message` when `null`.
  ///
  /// Throws a [StateError] if [status] or any entry in [details] is not in a
  /// terminal state.
  Map<String, Object?> toCallbackDataJson() {
    if (!status.isTerminal) {
      throw StateError(
        'Cannot build callback payload for non-terminal task status '
        '"${status.wireValue}".',
      );
    }
    for (final detail in details) {
      if (!detail.status.isTerminal) {
        throw StateError(
          'Cannot build callback payload with non-terminal detail status '
          '"${detail.name}: ${detail.status.wireValue}".',
        );
      }
    }
    return <String, Object?>{
      'uid': uid,
      'status': status.wireValue,
      'message': ?message,
      'details': <Map<String, Object>>[
        for (final detail in details) detail.toJson(),
      ],
    };
  }

  /// Returns a copy of this record with selected fields replaced.
  ///
  /// Set [clearMessage] or [clearCompletedAt] to `true` to reset [message] or
  /// [completedAt] to `null`.
  TaskRecord copyWith({
    TaskStatus? status,
    String? message,
    bool clearMessage = false,
    List<TaskDetail>? details,
    bool? taskScheduled,
    bool? callbackDelivered,
    DateTime? updatedAt,
    DateTime? completedAt,
    bool clearCompletedAt = false,
  }) {
    if (clearMessage && message != null) {
      throw ArgumentError('Cannot provide both message and clearMessage.');
    }
    if (clearCompletedAt && completedAt != null) {
      throw ArgumentError(
        'Cannot provide both completedAt and clearCompletedAt.',
      );
    }
    return TaskRecord(
      uid: uid,
      slug: slug,
      branch: branch,
      pr: pr,
      sha: sha,
      status: status ?? this.status,
      message: clearMessage ? null : (message ?? this.message),
      details: details ?? this.details,
      taskScheduled: taskScheduled ?? this.taskScheduled,
      callbackDelivered: callbackDelivered ?? this.callbackDelivered,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      completedAt: clearCompletedAt ? null : (completedAt ?? this.completedAt),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TaskRecord &&
          other.uid == uid &&
          other.slug == slug &&
          other.branch == branch &&
          other.pr == pr &&
          other.sha == sha &&
          other.status == status &&
          other.message == message &&
          const ListEquality<TaskDetail>().equals(other.details, details) &&
          other.taskScheduled == taskScheduled &&
          other.callbackDelivered == callbackDelivered &&
          other.createdAt == createdAt &&
          other.updatedAt == updatedAt &&
          other.completedAt == completedAt);

  @override
  int get hashCode => Object.hash(
    uid,
    slug,
    branch,
    pr,
    sha,
    status,
    message,
    const ListEquality<TaskDetail>().hash(details),
    taskScheduled,
    callbackDelivered,
    createdAt,
    updatedAt,
    completedAt,
  );

  @override
  String toString() =>
      'TaskRecord(uid: $uid, slug: $slug, branch: $branch, pr: $pr, '
      'sha: $sha, status: ${status.wireValue}, '
      'taskScheduled: $taskScheduled, '
      'callbackDelivered: $callbackDelivered)';
}

String _requireNonEmptyString(Map<Object?, Object?> map, String key) {
  final value = map[key];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('Field "$key" must be a non-empty string.');
  }
  return value;
}

Map<String, Object?> _asStringKeyMap(Object? value, String label) {
  if (value is! Map<Object?, Object?>) {
    throw FormatException('Expected map for "$label".');
  }
  return <String, Object?>{
    for (final entry in value.entries) '${entry.key}': entry.value,
  };
}

DateTime _parseDateTime(Object? value, String fieldName) {
  if (value is DateTime) {
    return value.toUtc();
  }
  if (value is firestore.Timestamp) {
    return value.toDate().toUtc();
  }
  if (value is String) {
    return DateTime.parse(value).toUtc();
  }
  throw FormatException(
    'Firestore field "$fieldName" must be a Timestamp or DateTime.',
  );
}

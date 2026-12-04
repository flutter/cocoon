// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:google_cloud_firestore/google_cloud_firestore.dart';

import '../config/dummy_ci_config.dart';
import '../model/task_record.dart';

/// Persistence interface for `dummy_ci` task documents.
abstract interface class TaskStore {
  /// Atomically creates [task] at document ID `task.uid`.
  ///
  /// Returns `true` if created, or `false` if a document with `task.uid`
  /// already exists.
  Future<bool> createIfAbsent(TaskRecord task);

  /// Fetches the task document for [uid], or `null` if it does not exist.
  Future<TaskRecord?> get(String uid);

  /// Marks the task document [uid] as having its delayed Cloud Task scheduled.
  Future<void> markTaskScheduled(String uid, {required DateTime updatedAt});

  /// Persists the terminal outcome for [uid] prior to invoking Cocoon's
  /// callback endpoint so retries never re-roll a different status.
  Future<void> saveTerminalOutcome(
    String uid, {
    required TaskStatus status,
    required String? message,
    required List<TaskDetail> details,
    required DateTime completedAt,
    required DateTime updatedAt,
  });

  /// Marks the terminal callback for [uid] as delivered (or permanently
  /// settled).
  Future<void> markCallbackDelivered(String uid, {required DateTime updatedAt});

  /// Releases underlying storage client resources.
  Future<void> close();
}

/// Cloud Firestore implementation of [TaskStore] backed by
/// `google_cloud_firestore`.
final class FirestoreTaskStore implements TaskStore {
  /// Creates a [FirestoreTaskStore] writing to [collectionName] on
  /// [firestore].
  FirestoreTaskStore({
    required Firestore firestore,
    required String collectionName,
  }) : _firestore = firestore,
       _collectionName = collectionName;

  /// Creates a [FirestoreTaskStore] configured from [config].
  factory FirestoreTaskStore.fromConfig(
    DummyCiConfig config, {
    Map<String, String>? environmentOverride,
  }) {
    final firestore = Firestore(
      settings: Settings(
        projectId: config.projectId,
        databaseId: config.firestoreDatabaseId,
        environmentOverride: environmentOverride,
      ),
    );
    return FirestoreTaskStore(
      firestore: firestore,
      collectionName: config.firestoreTaskCollection,
    );
  }

  final Firestore _firestore;
  final String _collectionName;

  DocumentReference<DocumentData> _doc(String uid) {
    if (!isValidTaskUid(uid)) {
      throw ArgumentError.value(uid, 'uid', 'Invalid task UID.');
    }
    return _firestore.collection(_collectionName).doc(uid);
  }

  @override
  Future<bool> createIfAbsent(TaskRecord task) async {
    try {
      await _doc(task.uid).create(task.toFirestoreMap());
      return true;
    } on FirestoreException catch (error) {
      if (error.errorCode == FirestoreClientErrorCode.alreadyExists) {
        return false;
      }
      rethrow;
    }
  }

  @override
  Future<TaskRecord?> get(String uid) async {
    final snapshot = await _doc(uid).get();
    if (!snapshot.exists) {
      return null;
    }
    final data = snapshot.data();
    if (data == null) {
      return null;
    }
    return TaskRecord.fromFirestoreMap(data);
  }

  @override
  Future<void> markTaskScheduled(
    String uid, {
    required DateTime updatedAt,
  }) async {
    await _doc(uid).update(<Object?, Object?>{
      'task_scheduled': true,
      'updated_at': updatedAt.toUtc(),
    });
  }

  @override
  Future<void> saveTerminalOutcome(
    String uid, {
    required TaskStatus status,
    required String? message,
    required List<TaskDetail> details,
    required DateTime completedAt,
    required DateTime updatedAt,
  }) async {
    await _doc(uid).update(<Object?, Object?>{
      'status': status.wireValue,
      'message': message,
      'details': <Map<String, Object>>[
        for (final detail in details) detail.toJson(),
      ],
      'completed_at': completedAt.toUtc(),
      'updated_at': updatedAt.toUtc(),
    });
  }

  @override
  Future<void> markCallbackDelivered(
    String uid, {
    required DateTime updatedAt,
  }) async {
    await _doc(uid).update(<Object?, Object?>{
      'callback_delivered': true,
      'updated_at': updatedAt.toUtc(),
    });
  }

  @override
  Future<void> close() => _firestore.terminate();
}

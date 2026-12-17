// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_common/core_extensions.dart';
import 'package:cocoon_common/rpc_model.dart' as rpc_model;
import 'package:github/github.dart';
import 'package:meta/meta.dart';

import '../../cocoon_service.dart';
import '../request_handling/exceptions.dart';
import '../request_handling/public_api_request_handler.dart';
import '../service/build_status_provider/commit_tasks_status.dart';
import '../service/build_status_service.dart';
import '../service/status_row_cache.dart';

final class GetStatus extends PublicApiRequestHandler {
  const GetStatus({
    required super.config,
    required BuildStatusService buildStatusService,
    required FirestoreService firestore,
    @visibleForTesting DateTime Function() now = DateTime.now,
  }) : _now = now,
       _buildStatusService = buildStatusService,
       _firestore = firestore;

  final FirestoreService _firestore;
  final BuildStatusService _buildStatusService;
  final DateTime Function() _now;

  static const String kLastCommitShaParam = 'lastCommitSha';
  static const String kBranchParam = 'branch';
  static const String kRepoParam = 'repo';

  static final RegExp _shaPattern = RegExp(r'^[0-9a-f]{1,64}$');

  @override
  Future<Response> get(Request request) async {
    final lastCommitSha = request.uri.queryParameters[kLastCommitShaParam];

    final repoName =
        request.uri.queryParameters[kRepoParam] ?? Config.flutterSlug.name;
    final slug = RepositorySlug('flutter', repoName);
    final branch =
        request.uri.queryParameters[kBranchParam] ?? Config.defaultBranch(slug);
    final commitNumber = config.commitNumber;

    final DateTime lastCommitCreated;
    if (lastCommitSha != null) {
      if (!_shaPattern.hasMatch(lastCommitSha)) {
        throw const BadRequestException(
          'Invalid "$kLastCommitShaParam" parameter.',
        );
      }
      final commit = await Commit.tryFromFirestoreBySha(
        _firestore,
        sha: lastCommitSha,
      );
      if (commit == null) {
        throw NotFoundException('No commit "$lastCommitSha" found');
      }
      lastCommitCreated = DateTime.fromMillisecondsSinceEpoch(
        commit.createTimestamp,
      );
    } else {
      lastCommitCreated = _now();
    }
    final created = TimeRange.before(lastCommitCreated, exclusive: true);

    if (_firestore.statusRows case final rows?
        when config.flags.statusRowCache) {
      return _getWithRows(
        rows,
        limit: commitNumber,
        created: created,
        branch: branch,
        slug: slug,
      );
    }

    final commits = await _buildStatusService.retrieveCommitStatusFirestore(
      limit: commitNumber,
      created: created,
      branch: branch,
      slug: slug,
    );

    return Response.json({
      'Commits': [
        ...commits.map((status) {
          return rpc_model.CommitStatus(
            commit: _commitOf(status.commit),
            tasks: _tasksOf(status),
          );
        }),
      ],
    });
  }

  /// Answers what [get] answers without rows, byte for byte, but reads the
  /// tasks of a commit from Firestore only when [rows] has no row of them
  /// that may be used.
  ///
  /// The commits themselves are read from Firestore every time: it is one
  /// query, and which commits are on the page is what changes most.
  Future<Response> _getWithRows(
    StatusRowCache rows, {
    required int limit,
    required TimeRange created,
    required String branch,
    required RepositorySlug slug,
  }) async {
    final commits = await _firestore.queryRecentCommits(
      limit: limit,
      created: created,
      branch: branch,
      slug: slug,
    );
    final bySha = {for (final commit in commits) commit.sha: commit};
    final tasks = await rows.rowsOf(
      [for (final commit in commits) commit.sha],
      read: (sha) async {
        final status = CommitTasksStatus(
          bySha[sha]!,
          await _firestore.queryAllTasksForCommit(commitSha: sha),
        );
        return _json.convert(_tasksOf(status)) as Uint8List;
      },
    );

    // {"Commits":[{"Commit":{...},"Tasks":[...]},...]}
    final body = BytesBuilder(copy: false)..add(utf8.encode('{"Commits":['));
    for (final (index, commit) in commits.indexed) {
      body
        ..add(utf8.encode(index == 0 ? '{"Commit":' : ',{"Commit":'))
        ..add(_json.convert(_commitOf(commit)))
        ..add(utf8.encode(',"Tasks":'))
        ..add(tasks[index])
        ..add(utf8.encode('}'));
    }
    body.add(utf8.encode(']}'));
    return Response.stream(
      Stream.value(body.takeBytes()),
      contentType: kContentTypeJson,
    );
  }

  static final _json = JsonUtf8Encoder();

  static rpc_model.Commit _commitOf(Commit commit) {
    return rpc_model.Commit(
      author: rpc_model.CommitAuthor(
        login: commit.author,
        avatarUrl: commit.avatar,
      ),
      branch: commit.branch,
      timestamp: commit.createTimestamp,
      sha: commit.sha,
      message: commit.message,
      repository: commit.repositoryPath,
    );
  }

  /// The tasks of a commit as they are sent. This is what a status row
  /// holds, so it must depend on nothing but the tasks.
  static List<rpc_model.Task> _tasksOf(CommitTasksStatus status) {
    return [
      ...status.collateTasksByTaskName().map((fullTask) {
        return rpc_model.Task(
          attempts: fullTask.task.currentAttempt,
          buildNumberList: fullTask.buildList,
          builderName: fullTask.task.taskName,
          createTimestamp: fullTask.task.createTimestamp,
          startTimestamp: fullTask.task.startTimestamp,
          endTimestamp: fullTask.task.endTimestamp,
          isBringup: fullTask.task.bringup,
          isFlaky:
              fullTask.didAtLeastOneFailureOccur && fullTask.totalSubTasks > 1,
          status: fullTask.task.status,
          lastAttemptFailed: fullTask.lastCompletedAttemptWasFailure,
          currentBuildNumber: fullTask.task.buildNumber,
        );
      }),
    ];
  }
}

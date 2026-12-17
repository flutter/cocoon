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
import '../service/build_status_service.dart';
import '../service/status_row_cache.dart';

final class GetStatus extends PublicApiRequestHandler {
  const GetStatus({
    required super.config,
    required BuildStatusService buildStatusService,
    required FirestoreService firestore,
    StatusRowCache? statusRows,
    @visibleForTesting DateTime Function() now = DateTime.now,
  }) : _now = now,
       _buildStatusService = buildStatusService,
       _firestore = firestore,
       _statusRows = statusRows;

  final FirestoreService _firestore;
  final BuildStatusService _buildStatusService;
  final DateTime Function() _now;

  /// If set and [StatusRowCache.enabled], the tasks of each commit are
  /// read from this cache instead of from Firestore.
  final StatusRowCache? _statusRows;

  static const String kLastCommitShaParam = 'lastCommitSha';
  static const String kBranchParam = 'branch';
  static const String kRepoParam = 'repo';

  /// When `true`, every row of the page is rebuilt from Firestore. The
  /// [CacheRequestHandler] that wraps this handler uses the same parameter
  /// to purge its cached response.
  static const String kFlushCacheParam = 'flushCache';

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

    if (_statusRows case final rows? when rows.enabled) {
      return _getFromRows(
        rows,
        limit: commitNumber,
        created: created,
        branch: branch,
        slug: slug,
        // The first page has the commits whose tasks are still running, so
        // its rows are re-checked against Firestore periodically.
        maxAge: lastCommitSha == null ? StatusRowCache.recheckAfter : null,
        rebuild: request.uri.queryParameters[kFlushCacheParam] == 'true',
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
            tasks: StatusRow.tasksOf(status.collateTasksByTaskName()),
          );
        }),
      ],
    });
  }

  /// Builds the same response as [get] does without rows, byte for byte,
  /// but reads a commit's tasks from Firestore only when [rows] has no
  /// usable row for that commit.
  ///
  /// The list of commits is still read from Firestore on every call: it is
  /// a single query, and which commits are on the page changes more often
  /// than anything else.
  Future<Response> _getFromRows(
    StatusRowCache rows, {
    required int limit,
    required TimeRange created,
    required String branch,
    required RepositorySlug slug,
    required Duration? maxAge,
    required bool rebuild,
  }) async {
    final commits = await _firestore.queryRecentCommits(
      limit: limit,
      created: created,
      branch: branch,
      slug: slug,
    );
    final tasks = await rows.tasksJsonOf(
      [for (final commit in commits) commit.sha],
      maxAge: maxAge,
      rebuild: rebuild,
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
}

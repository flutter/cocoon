// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:github/github.dart';
import 'package:meta/meta.dart';

import '../foundation/github_checks_util.dart';
import '../request_handling/api_request_handler.dart';
import '../request_handling/exceptions.dart';
import '../request_handling/request_handler.dart';
import '../request_handling/response.dart';
import '../service/cache_service.dart';
import '../service/firestore.dart';
import '../service/want_lgtm/want_lgtm_backfiller.dart';
import '../service/want_lgtm/want_lgtm_check_writer.dart';
import '../service/want_lgtm/want_lgtm_graphql.dart';
import '../service/want_lgtm/want_lgtm_reconciler.dart';

/// Admin endpoint that backfills missing `WANT_LGTM` check runs on open pull
/// requests for a repository configured in `wantLgtm.requiredRepos`.
@immutable
final class BackfillWantLgtm extends ApiRequestHandler {
  const BackfillWantLgtm({
    required super.config,
    required super.authenticationProvider,
    required CacheService cache,
    required FirestoreService firestore,
    @visibleForTesting
    GithubChecksUtil githubChecksUtil = const GithubChecksUtil(),
    @visibleForTesting WantLgtmBackfiller? backfiller,
  }) : _cache = cache,
       _firestore = firestore,
       _githubChecksUtil = githubChecksUtil,
       _backfiller = backfiller;

  final CacheService _cache;
  final FirestoreService _firestore;
  final GithubChecksUtil _githubChecksUtil;
  final WantLgtmBackfiller? _backfiller;

  static const _paramRepo = 'repo';
  static const _paramDryRun = 'dry_run';
  static const _paramLimit = 'limit';
  static const _paramCursor = 'cursor';

  static final _kRepoSlugRegExp = RegExp(r'^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$');

  @override
  Future<Response> get(Request request) async {
    final params = request.uri.queryParameters;
    final slug = _parseRepo(params);
    final dryRun = _parseDryRun(params);
    final limit = _parseLimit(params);
    final cursor = _parseCursor(params);
    final appId = await _resolveAppId();

    final backfiller = await _resolveBackfiller();
    final result = await backfiller.backfillRepo(
      slug: slug,
      appId: appId,
      dryRun: dryRun,
      limit: limit,
      cursor: cursor,
    );
    return Response.json(result.toJson());
  }

  RepositorySlug _parseRepo(Map<String, String> params) {
    final rawRepo = params[_paramRepo];
    if (rawRepo == null || rawRepo.isEmpty) {
      throw const BadRequestException(
        'Missing required query parameter: "$_paramRepo".',
      );
    }
    if (!_kRepoSlugRegExp.hasMatch(rawRepo)) {
      throw BadRequestException(
        'Malformed "$_paramRepo" query parameter: "$rawRepo". '
        'Expected "owner/name".',
      );
    }
    final parts = rawRepo.split('/');
    final slug = RepositorySlug(parts[0], parts[1]);
    if (!config.flags.wantLgtm.isRequiredForRepo(slug)) {
      throw BadRequestException(
        'WANT_LGTM is not configured as required for "${slug.fullName}".',
      );
    }
    return slug;
  }

  bool _parseDryRun(Map<String, String> params) {
    final rawDryRun = params[_paramDryRun];
    if (rawDryRun == null) {
      return true;
    }
    return switch (rawDryRun.toLowerCase()) {
      'true' => true,
      'false' => false,
      _ => throw BadRequestException(
        'Invalid "$_paramDryRun" query parameter: "$rawDryRun". '
        'Expected "true" or "false".',
      ),
    };
  }

  int _parseLimit(Map<String, String> params) {
    final rawLimit = params[_paramLimit];
    if (rawLimit == null) {
      return WantLgtmBackfiller.kDefaultLimit;
    }
    final parsed = int.tryParse(rawLimit);
    if (parsed == null || parsed < 1 || parsed > WantLgtmBackfiller.kMaxLimit) {
      throw BadRequestException(
        'Invalid "$_paramLimit" query parameter: "$rawLimit". '
        'Expected an integer between 1 and ${WantLgtmBackfiller.kMaxLimit}.',
      );
    }
    return parsed;
  }

  String? _parseCursor(Map<String, String> params) {
    final rawCursor = params[_paramCursor];
    return (rawCursor == null || rawCursor.isEmpty) ? null : rawCursor;
  }

  Future<int> _resolveAppId() async {
    final rawAppId = await config.githubAppId;
    final appId = int.tryParse(rawAppId.trim());
    if (appId == null || appId <= 0) {
      throw InternalServerError(
        'Invalid configured GitHub App ID: "$rawAppId".',
      );
    }
    return appId;
  }

  Future<WantLgtmBackfiller> _resolveBackfiller() async {
    final injected = _backfiller;
    if (injected != null) {
      return injected;
    }
    final graphQLClient = WantLgtmGraphQLClient(
      await config.createGitHubGraphQLClient(),
    );
    final checkWriter = WantLgtmCheckWriter(
      config: config,
      githubChecksUtil: _githubChecksUtil,
      firestoreService: _firestore,
    );
    final reconciler = WantLgtmReconciler(
      config: config,
      graphQLClient: graphQLClient,
      checkWriter: checkWriter,
      firestoreService: _firestore,
    );
    return WantLgtmBackfiller(
      graphQLClient: graphQLClient,
      checkWriter: checkWriter,
      reconciler: reconciler,
      firestoreService: _firestore,
      cache: _cache,
    );
  }
}

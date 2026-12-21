// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_common/is_dart_internal.dart';
import 'package:cocoon_server/logging.dart';
import 'package:collection/collection.dart';
import 'package:github/github.dart';

import '../../cocoon_service.dart';
import '../model/ci_yaml/ci_yaml.dart';
import '../model/ci_yaml/target.dart';
import '../request_handling/exceptions.dart';
import '../request_handling/public_api_request_handler.dart';
import '../service/content_aware_hash_service.dart';
import '../service/scheduler/ci_yaml_fetcher.dart';

/// Synthesizes and returns a LUCI `led` `job.Definition` JSON object for a
/// builder populated with the properties Cocoon uses when scheduling it.
///
/// ```txt
/// GET /api/public/get-led-job?builder=<name>&bucket=<try|staging|prod>[&repo=<repo>&branch=<branch>]
/// ```
///
/// The returned JSON can be piped directly into `led edit` and `led launch`.
final class GetLedJob extends PublicApiRequestHandler {
  const GetLedJob({
    required super.config,
    required FirestoreService firestore,
    required CiYamlFetcher ciYamlFetcher,
    required LuciBuildService luciBuildService,
    required ContentAwareHashService contentAwareHashService,
  }) : _firestore = firestore,
       _ciYamlFetcher = ciYamlFetcher,
       _luciBuildService = luciBuildService,
       _contentAwareHashService = contentAwareHashService;

  final FirestoreService _firestore;
  final CiYamlFetcher _ciYamlFetcher;
  final LuciBuildService _luciBuildService;
  final ContentAwareHashService _contentAwareHashService;

  static const String kBuilderParam = 'builder';
  static const String kBucketParam = 'bucket';
  static const String kRepoParam = 'repo';
  static const String kBranchParam = 'branch';

  @override
  Future<Response> get(Request request) async {
    final params = request.uri.queryParameters;
    final builder = params[kBuilderParam];
    if (builder == null || builder.isEmpty) {
      throw const BadRequestException(
        'Missing or empty required parameter: "$kBuilderParam"',
      );
    }

    final bucket = params[kBucketParam];
    if (bucket == null || !LuciBuildService.kLedBuckets.contains(bucket)) {
      throw BadRequestException(
        'Invalid "$kBucketParam" parameter: must be one of '
        '${LuciBuildService.kLedBuckets.join(', ')}',
      );
    }

    if (isTaskFromDartInternalBuilder(builderName: builder)) {
      throw BadRequestException(
        'led export is not supported for dart-internal builder "$builder"',
      );
    }

    final repoName = params[kRepoParam] ?? Config.flutterSlug.name;
    final slug = RepositorySlug('flutter', repoName);
    if (!config.supportedRepos.contains(slug)) {
      throw BadRequestException('Unsupported repository: "$repoName"');
    }

    final branch = params[kBranchParam] ?? Config.defaultBranch(slug);
    if (branch.isEmpty) {
      throw const BadRequestException(
        'Query parameter "$kBranchParam" must not be empty',
      );
    }

    final recentCommits = await _firestore.queryRecentCommits(
      slug: slug,
      branch: branch,
      limit: 1,
    );
    if (recentCommits.isEmpty) {
      throw NotFoundException(
        'No commits found for ${slug.fullName} on branch "$branch"',
      );
    }
    final commitRef = recentCommits.first.toRef();

    final ciYaml = await _ciYamlFetcher.getCiYamlByCommit(
      commitRef,
      postsubmit: true,
    );
    final target = _findTarget(ciYaml, builder);
    if (target == null) {
      throw NotFoundException(
        'No target "$builder" found in .ci.yaml for '
        '${slug.fullName} on branch "$branch"',
      );
    }

    final contentHash = bucket == 'try'
        ? null
        : await _contentAwareHashService.getHashByCommitSha(commitRef.sha);

    try {
      final jobDefinition = await _luciBuildService.synthesizeLedJob(
        commit: commitRef,
        target: target,
        bucket: bucket,
        contentHash: contentHash,
      );
      return Response.json(jobDefinition);
    } on BuildBucketException catch (e, s) {
      if (e.statusCode == HttpStatus.notFound) {
        throw NotFoundException(
          'Builder "$builder" not found in bucket "$bucket"',
        );
      }
      log.error(
        'Failed to synthesize led job for flutter/$bucket/$builder',
        e,
        s,
      );
      throw const InternalServerError(
        'Failed to synthesize led job from Buildbucket',
      );
    }
  }

  static Target? _findTarget(CiYamlSet ciYaml, String builderName) {
    final rootTarget = ciYaml.targets().firstWhereOrNull(
      (target) => target.name == builderName,
    );
    if (rootTarget != null) {
      return rootTarget;
    }
    if (ciYaml.configs.containsKey(CiType.fusionEngine)) {
      return ciYaml
          .targets(type: CiType.fusionEngine)
          .firstWhereOrNull((target) => target.name == builderName);
    }
    return null;
  }
}

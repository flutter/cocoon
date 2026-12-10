// Copyright 2021 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_service/src/foundation/github_checks_util.dart';
import 'package:cocoon_service/src/request_handling/pubsub.dart';
import 'package:cocoon_service/src/service/build_bucket_client.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/gerrit_service.dart';
import 'package:cocoon_service/src/service/luci_build_service.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';

import '../utilities/mocks.dart';
import 'fake_build_bucket_client.dart';
import 'fake_gerrit_service.dart';
import 'fake_pubsub.dart';

/// Fake [LuciBuildService] for use in tests.
class FakeLuciBuildService extends LuciBuildService {
  FakeLuciBuildService({
    required super.config,
    required super.firestore,
    BuildBucketClient? buildBucketClient,
    GithubChecksUtil? githubChecksUtil,
    GerritService? gerritService,
    PubSub? pubsub,
  }) : super(
         cache: CacheService.inMemory(),
         buildBucketClient: buildBucketClient ?? FakeBuildBucketClient(),
         githubChecksUtil: githubChecksUtil ?? MockGithubChecksUtil(),
         gerritService: gerritService ?? FakeGerritService(),
         pubsub: pubsub ?? FakePubSub(),
       );

  /// The arguments of every call to [reschedulePresubmitBuild], in order.
  final List<
    ({
      String builderName,
      bbv2.Build build,
      int nextAttempt,
      PresubmitUserData userData,
    })
  >
  rescheduledPresubmitBuilds = [];

  @override
  Future<bbv2.Build> reschedulePresubmitBuild({
    required String builderName,
    required bbv2.Build build,
    required int nextAttempt,
    required PresubmitUserData userData,
  }) {
    rescheduledPresubmitBuilds.add((
      builderName: builderName,
      build: build,
      nextAttempt: nextAttempt,
      userData: userData,
    ));
    return super.reschedulePresubmitBuild(
      builderName: builderName,
      build: build,
      nextAttempt: nextAttempt,
      userData: userData,
    );
  }
}

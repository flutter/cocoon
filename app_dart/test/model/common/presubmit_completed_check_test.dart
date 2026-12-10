// Copyright 2024 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:buildbucket/buildbucket_pb.dart';
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/commit_ref.dart';
import 'package:cocoon_service/src/model/common/presubmit_completed_check.dart';
import 'package:cocoon_service/src/model/firestore/base.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/luci_build_service/build_tags.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  group('PresubmitCompletedJob', () {
    const sha = 'abc';
    final slug = RepositorySlug('flutter', 'flutter');

    test('fromBuild creates correct unified check', () {
      final build = Build(
        id: Int64.MAX_VALUE,
        builder: BuilderID(builder: 'test_builder'),
        status: Status.SUCCESS,
      );

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: slug,
          sha: sha,
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        stage: CiStage.fusionEngineBuild,
        pullRequestNumber: 1,
        guardCheckRunId: 123,
        checkSuiteId: 456,
      );

      final check = PresubmitCompletedJob.fromBuild(build, userData);

      expect(check.name, 'test_builder');
      expect(check.sha, sha);
      expect(check.slug, slug);
      expect(check.status, TaskStatus.succeeded);
      expect(check.isMergeGroup, true);
      expect(check.checkRunId, 123);
      expect(check.checkSuiteId, 456);
      expect(check.headBranch, 'gh-readonly-queue/master/pr-123-abc');
      expect(check.checkRun.name, Config.kDashboardCheckName);
      expect(check.buildNumber, 0);
      expect(check.buildId, Int64.MAX_VALUE);
    });

    test('fromBuild handles custom status and summaryPrepend', () {
      final build = Build(
        id: Int64.MAX_VALUE,
        builder: BuilderID(builder: 'test_builder'),
        status: Status.FAILURE,
        summaryMarkdown: 'Build failed.',
      );

      final userData = PresubmitUserData(
        commit: CommitRef(slug: slug, sha: sha, branch: 'master'),
        stage: CiStage.fusionEngineBuild,
        pullRequestNumber: 1,
        guardCheckRunId: 123,
        checkSuiteId: 456,
      );

      final check = PresubmitCompletedJob.fromBuild(
        build,
        userData,
        status: TaskStatus.neutral,
        summaryPrepend: 'Suppressed message',
      );

      expect(check.status, TaskStatus.neutral);
      expect(check.summary, 'Suppressed message\n---\nBuild failed.');
    });

    test('isMergeQueue detects merge queue via tag or branch', () {
      expect(
        PresubmitCompletedJob.isMergeQueue(
          tags: BuildTags([InMergeQueueBuildTag()]),
          branch: 'master',
        ),
        isTrue,
      );
      expect(
        PresubmitCompletedJob.isMergeQueue(
          tags: BuildTags(),
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        isTrue,
      );
      expect(
        PresubmitCompletedJob.isMergeQueue(tags: BuildTags(), branch: 'master'),
        isFalse,
      );
      expect(
        PresubmitCompletedJob.isMergeQueue(tags: BuildTags(), branch: null),
        isFalse,
      );
    });

    test('fromBuild detects merge queue via InMergeQueueBuildTag', () {
      final build = Build(
        id: Int64(1),
        builder: BuilderID(builder: 'Linux A'),
        status: Status.INFRA_FAILURE,
        tags: [InMergeQueueBuildTag().toStringPair()],
      );
      final userData = PresubmitUserData(
        commit: CommitRef(slug: slug, sha: sha, branch: 'master'),
        checkRunId: 1234,
        checkSuiteId: 10,
      );

      final check = PresubmitCompletedJob.fromBuild(build, userData);
      expect(check.isMergeGroup, isTrue);
    });
  });
}

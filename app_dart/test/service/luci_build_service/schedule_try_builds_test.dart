// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/commit_ref.dart';
import 'package:cocoon_service/src/model/firestore/base.dart';
import 'package:cocoon_service/src/model/firestore/pr_check_runs.dart';
import 'package:cocoon_service/src/model/firestore/presubmit_guard.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/flags/ordered_presubmit_flags.dart';
import 'package:cocoon_service/src/service/github_checks_service.dart';
import 'package:cocoon_service/src/service/luci_build_service.dart';
import 'package:cocoon_service/src/service/luci_build_service/build_tags.dart';
import 'package:cocoon_service/src/service/luci_build_service/engine_artifacts.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

/// Tests [LuciBuildService] public API related to scheduling try-bot builds.
///
/// Specifically:
/// - [LuciBuildService.scheduleTryBuilds]
/// - [LuciBuildService.reschedulePresubmitBuild]
void main() {
  useTestLoggerPerTest();

  // System under test:
  late LuciBuildService luci;

  // Dependencies (mocked/faked if necessary):
  late MockBuildBucketClient mockBuildBucketClient;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late FakeFirestoreService firestore;
  late FakePubSub pubSub;
  late FakeGerritService gerritService;

  setUp(() {
    mockBuildBucketClient = MockBuildBucketClient();
    mockGithubChecksUtil = MockGithubChecksUtil();
    firestore = FakeFirestoreService();
    pubSub = FakePubSub();
    gerritService = FakeGerritService();
    luci = LuciBuildService(
      config: FakeConfig(),
      cache: CacheService.inMemory(),
      buildBucketClient: mockBuildBucketClient,
      githubChecksUtil: mockGithubChecksUtil,
      pubsub: pubSub,
      gerritService: gerritService,
      firestore: firestore,
    );
  });

  test('builds from source', () async {
    final pullRequest = generatePullRequest(
      id: 1,
      repo: 'flutter',
      headSha: 'headsha123',
    );

    final buildTarget = generateTarget(
      1,
      properties: {'os': 'abc'},
      slug: RepositorySlug.full('flutter/flutter'),
      name: 'Linux foo',
    );

    when(mockGithubChecksUtil.createCheckRun(any, any, any, any)).thenAnswer((
      i,
    ) async {
      final [
        _,
        RepositorySlug slug,
        String sha,
        String name, //
      ] = i.positionalArguments;

      expect(slug, RepositorySlug.full('flutter/flutter'));
      expect(sha, 'headsha123');
      expect(name, 'Linux foo');

      return generateCheckRun(1, name: 'Linux foo');
    });

    await expectLater(
      luci.scheduleTryBuilds(
        pullRequest: pullRequest,
        targets: [buildTarget],
        engineArtifacts: EngineArtifacts.builtFromSource(
          commitSha: pullRequest.head!.sha!,
        ),
      ),
      completion([isTarget.hasName('Linux foo')]),
    );

    expect(
      firestore,
      existsInStorage(PrCheckRuns.metadata, [
        isPrCheckRun.hasCheckRuns({'Linux foo': '1'}),
      ]),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }
    expect(
      PresubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PresubmitUserData(
        checkRunId: 1,
        checkSuiteId: 2,
        commit: CommitRef(
          slug: RepositorySlug('flutter', 'flutter'),
          sha: 'headsha123',
          branch: 'master',
        ),
      ),
    );

    expect(scheduleBuild.properties.fields, {
      'os': bbv2.Value(stringValue: 'abc'),
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: false),
      'git_branch': bbv2.Value(stringValue: 'master'),
      'git_url': bbv2.Value(stringValue: 'https://github.com/flutter/flutter'),
      'git_ref': bbv2.Value(stringValue: 'refs/pull/123/head'),
      'git_repo': bbv2.Value(stringValue: 'flutter'),
      'exe_cipd_version': bbv2.Value(stringValue: 'refs/heads/main'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),
      'flutter_prebuilt_engine_version': bbv2.Value(stringValue: 'headsha123'),
      'flutter_realm': bbv2.Value(stringValue: 'flutter_archives_v2'),
    });
    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'abc'),
    ]);
  });

  test('builds using an existing engine', () async {
    final pullRequest = generatePullRequest(
      id: 1,
      repo: 'flutter',
      headSha: 'headsha123',
      baseSha: 'basesha123',
    );

    final buildTarget = generateTarget(
      1,
      properties: {'os': 'abc'},
      slug: RepositorySlug.full('flutter/flutter'),
      name: 'Linux foo',
    );

    when(mockGithubChecksUtil.createCheckRun(any, any, any, any)).thenAnswer((
      i,
    ) async {
      final [
        _,
        RepositorySlug slug,
        String sha,
        String name, //
      ] = i.positionalArguments;

      expect(slug, RepositorySlug.full('flutter/flutter'));
      expect(sha, 'headsha123');
      expect(name, 'Linux foo');

      return generateCheckRun(1, name: 'Linux foo');
    });

    await expectLater(
      luci.scheduleTryBuilds(
        pullRequest: pullRequest,
        targets: [buildTarget],
        engineArtifacts: EngineArtifacts.usingExistingEngine(
          commitSha: pullRequest.base!.sha!,
        ),
      ),
      completion([isTarget.hasName('Linux foo')]),
    );

    expect(
      firestore,
      existsInStorage(PrCheckRuns.metadata, [
        isPrCheckRun.hasCheckRuns({'Linux foo': '1'}),
      ]),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      PresubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PresubmitUserData(
        checkRunId: 1,
        checkSuiteId: 2,
        commit: CommitRef(
          slug: RepositorySlug('flutter', 'flutter'),
          sha: 'headsha123',
          branch: 'master',
        ),
      ),
    );

    expect(scheduleBuild.properties.fields, {
      'os': bbv2.Value(stringValue: 'abc'),
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: false),
      'git_branch': bbv2.Value(stringValue: 'master'),
      'git_url': bbv2.Value(stringValue: 'https://github.com/flutter/flutter'),
      'git_ref': bbv2.Value(stringValue: 'refs/pull/123/head'),
      'git_repo': bbv2.Value(stringValue: 'flutter'),
      'exe_cipd_version': bbv2.Value(stringValue: 'refs/heads/main'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),
      'flutter_realm': bbv2.Value(stringValue: ''),
    });
    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'abc'),
    ]);
  });

  test('builds using an existing engine for a release branch', () async {
    final pullRequest = generatePullRequest(
      id: 1,
      repo: 'flutter',
      branch: 'flutter-3.35-candidate.0',
      headSha: 'headsha123',
      baseSha: 'basesha123',
    );

    final buildTarget = generateTarget(
      1,
      properties: {'os': 'abc'},
      slug: RepositorySlug.full('flutter/flutter'),
      name: 'Linux foo',
    );

    when(mockGithubChecksUtil.createCheckRun(any, any, any, any)).thenAnswer((
      i,
    ) async {
      final [
        _,
        RepositorySlug slug,
        String sha,
        String name, //
      ] = i.positionalArguments;

      expect(slug, RepositorySlug.full('flutter/flutter'));
      expect(sha, 'headsha123');
      expect(name, 'Linux foo');

      return generateCheckRun(1, name: 'Linux foo');
    });

    await expectLater(
      luci.scheduleTryBuilds(
        pullRequest: pullRequest,
        targets: [buildTarget],
        engineArtifacts: EngineArtifacts.usingExistingEngine(
          commitSha: pullRequest.base!.sha!,
        ),
      ),
      completion([isTarget.hasName('Linux foo')]),
    );

    expect(
      firestore,
      existsInStorage(PrCheckRuns.metadata, [
        isPrCheckRun.hasCheckRuns({'Linux foo': '1'}),
      ]),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      PresubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PresubmitUserData(
        checkRunId: 1,
        checkSuiteId: 2,
        commit: CommitRef(
          slug: RepositorySlug('flutter', 'flutter'),
          sha: 'headsha123',
          branch: 'flutter-3.35-candidate.0',
        ),
      ),
    );

    expect(scheduleBuild.properties.fields, {
      'os': bbv2.Value(stringValue: 'abc'),
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: false),
      'git_branch': bbv2.Value(stringValue: 'flutter-3.35-candidate.0'),
      'git_url': bbv2.Value(stringValue: 'https://github.com/flutter/flutter'),
      'git_ref': bbv2.Value(stringValue: 'refs/pull/123/head'),
      'git_repo': bbv2.Value(stringValue: 'flutter'),
      'exe_cipd_version': bbv2.Value(stringValue: 'refs/heads/main'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),
      'flutter_realm': bbv2.Value(stringValue: ''),
    });
    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'abc'),
    ]);
  });

  // Regression test for https://github.com/flutter/flutter/issues/166014.
  test('provides override labels for flutter/packages', () async {
    final pullRequest = generatePullRequest(
      id: 1,
      repo: 'packages',
      headSha: 'headsha123',
      baseSha: 'basesha123',
      labels: [
        IssueLabel(name: 'override: no versioning needed'),
        IssueLabel(name: 'override: no changelog needed'),
      ],
    );

    final buildTarget = generateTarget(
      1,
      properties: {'os': 'abc'},
      slug: RepositorySlug.full('flutter/packages'),
      name: 'Linux foo',
    );

    when(mockGithubChecksUtil.createCheckRun(any, any, any, any)).thenAnswer((
      i,
    ) async {
      final [
        _,
        RepositorySlug slug,
        String sha,
        String name, //
      ] = i.positionalArguments;

      expect(slug, RepositorySlug.full('flutter/packages'));
      expect(sha, 'headsha123');
      expect(name, 'Linux foo');

      return generateCheckRun(1, name: 'Linux foo');
    });

    await luci.scheduleTryBuilds(
      pullRequest: pullRequest,
      targets: [buildTarget],
      engineArtifacts: const EngineArtifacts.noFrameworkTests(
        reason: 'Not a flutter/flutter PR',
      ),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      scheduleBuild.properties.fields,
      containsPair(
        'overrides',
        isA<bbv2.Value>().having(
          (v) => v.listValue.values.map((v) => v.stringValue),
          'listValue',
          ['override: no versioning needed', 'override: no changelog needed'],
        ),
      ),
    );
  });

  group('Unified Check Run Flow', () {
    test(
      'schedules try builds with unified check run flow and guard',
      () async {
        final pullRequest = generatePullRequest(
          id: 1,
          repo: 'flutter',
          headSha: 'headsha123',
        );

        final buildTarget = generateTarget(
          1,
          properties: {'os': 'abc'},
          slug: RepositorySlug.full('flutter/flutter'),
          name: 'Linux foo',
        );

        // Use default flags; the unified check run flow is selected by passing
        // dashboardChecks.
        luci = LuciBuildService(
          config: FakeConfig(dynamicConfig: DynamicConfig()),
          cache: CacheService.inMemory(),
          buildBucketClient: mockBuildBucketClient,
          githubChecksUtil: mockGithubChecksUtil,
          pubsub: pubSub,
          gerritService: gerritService,
          firestore: firestore,
        );

        final checkRunGuard = generateCheckRun(1234, name: 'Guard');

        await expectLater(
          luci.scheduleTryBuilds(
            pullRequest: pullRequest,
            targets: [buildTarget],
            engineArtifacts: EngineArtifacts.builtFromSource(
              commitSha: pullRequest.head!.sha!,
            ),
            dashboardChecks: checkRunGuard,
            stage: CiStage.fusionTests,
          ),
          completion([isTarget.hasName('Linux foo')]),
        );

        // Should NOT create individual check runs
        verifyNever(mockGithubChecksUtil.createCheckRun(any, any, any, any));

        final bbv2.ScheduleBuildRequest scheduleBuild;
        {
          final batchRequest = bbv2.BatchRequest().createEmptyInstance();
          batchRequest.mergeFromProto3Json(pubSub.messages.single);
          scheduleBuild = batchRequest.requests.single.scheduleBuild;
        }

        final userData = PresubmitUserData.fromBytes(
          scheduleBuild.notify.userData,
        );
        expect(userData.guardCheckRunId, 1234);
        expect(userData.stage, CiStage.fusionTests);
        expect(userData.checkRunId, isNull);
      },
    );

    test(
      'dual-writes legacy Dashboard Checks alias in PrCheckRuns for Merge Queue Guard',
      () async {
        final pullRequest = generatePullRequest(
          id: 1,
          repo: 'flutter',
          headSha: 'headsha123',
        );
        final buildTarget = generateTarget(
          1,
          properties: {'os': 'abc'},
          slug: RepositorySlug.full('flutter/flutter'),
          name: 'Linux foo',
        );
        luci = LuciBuildService(
          config: FakeConfig(dynamicConfig: DynamicConfig()),
          cache: CacheService.inMemory(),
          buildBucketClient: mockBuildBucketClient,
          githubChecksUtil: mockGithubChecksUtil,
          pubsub: pubSub,
          gerritService: gerritService,
          firestore: firestore,
        );

        final mergeQueueGuard = generateCheckRun(
          1234,
          name: Config.kMergeQueueLockName,
        );

        await luci.scheduleTryBuilds(
          pullRequest: pullRequest,
          targets: [buildTarget],
          engineArtifacts: EngineArtifacts.builtFromSource(
            commitSha: pullRequest.head!.sha!,
          ),
          mergeQueueGuard: mergeQueueGuard,
          stage: CiStage.fusionTests,
        );

        expect(
          firestore,
          existsInStorage(PrCheckRuns.metadata, [
            isPrCheckRun.hasCheckRuns({
              Config.kMergeQueueLockName: '1234',
              Config.kDashboardCheckName: '1234',
            }),
          ]),
        );

        final foundByGuard = await PrCheckRuns.findPullRequestFor(
          firestore,
          1234,
          Config.kMergeQueueLockName,
        );
        final foundByLegacy = await PrCheckRuns.findPullRequestFor(
          firestore,
          1234,
          Config.kDashboardCheckName,
        );
        expect(foundByGuard.number, pullRequest.number);
        expect(foundByLegacy.number, pullRequest.number);
      },
    );

    test('falls back to individual check runs when guard is missing', () async {
      final pullRequest = generatePullRequest(
        id: 1,
        repo: 'flutter',
        headSha: 'headsha123',
      );

      final buildTarget = generateTarget(
        1,
        properties: {'os': 'abc'},
        slug: RepositorySlug.full('flutter/flutter'),
        name: 'Linux foo',
      );

      // Use default flags and provide NO guard (dashboardChecks: null).
      luci = LuciBuildService(
        config: FakeConfig(dynamicConfig: DynamicConfig()),
        cache: CacheService.inMemory(),
        buildBucketClient: mockBuildBucketClient,
        githubChecksUtil: mockGithubChecksUtil,
        pubsub: pubSub,
        gerritService: gerritService,
        firestore: firestore,
      );

      when(
        mockGithubChecksUtil.createCheckRun(any, any, any, any),
      ).thenAnswer((_) async => generateCheckRun(456, name: 'Linux foo'));

      await expectLater(
        luci.scheduleTryBuilds(
          pullRequest: pullRequest,
          targets: [buildTarget],
          engineArtifacts: EngineArtifacts.builtFromSource(
            commitSha: pullRequest.head!.sha!,
          ),
          dashboardChecks: null, // No guard provided
        ),
        completion([isTarget.hasName('Linux foo')]),
      );

      // Should create individual check run as fallback
      verify(
        mockGithubChecksUtil.createCheckRun(
          any,
          RepositorySlug.full('flutter/flutter'),
          'headsha123',
          'Linux foo',
        ),
      ).called(1);

      verifyNever(
        mockGithubChecksUtil.updateCheckRun(
          any,
          any,
          any,
          status: anyNamed('status'),
          conclusion: anyNamed('conclusion'),
        ),
      );

      final bbv2.ScheduleBuildRequest scheduleBuild;
      {
        final batchRequest = bbv2.BatchRequest().createEmptyInstance();
        batchRequest.mergeFromProto3Json(pubSub.messages.single);
        scheduleBuild = batchRequest.requests.single.scheduleBuild;
      }

      final userData = PresubmitUserData.fromBytes(
        scheduleBuild.notify.userData,
      );
      expect(userData.checkRunId, 456);
      expect(userData.guardCheckRunId, isNull);
    });
    test(
      'does not reRequest check run for re-run failed checks when failedJobs > 0',
      () async {
        final pullRequest = generatePullRequest(
          id: 1,
          repo: 'flutter',
          headSha: 'headsha123',
        );

        final buildTarget = generateTarget(
          1,
          properties: {'os': 'abc'},
          slug: RepositorySlug.full('flutter/flutter'),
          name: 'Linux foo',
        );

        final mockGithubClient = MockGitHub();
        final mockChecksService = MockChecksService();
        final mockCheckRunsService = MockCheckRunsService();

        when(mockGithubClient.checks).thenReturn(mockChecksService);
        when(mockChecksService.checkRuns).thenReturn(mockCheckRunsService);

        luci = LuciBuildService(
          config: FakeConfig(
            githubClient: mockGithubClient,
            dynamicConfig: DynamicConfig(),
          ),
          cache: CacheService.inMemory(),
          buildBucketClient: mockBuildBucketClient,
          githubChecksUtil: mockGithubChecksUtil,
          pubsub: pubSub,
          gerritService: gerritService,
          firestore: firestore,
        );

        final checkRunGuard = generateCheckRun(1234, name: 'Guard');

        final guard = PresubmitGuard(
          checkRun: checkRunGuard,
          headSha: 'headsha123',
          slug: RepositorySlug.full('flutter/flutter'),
          prNum: pullRequest.number!,
          stage: CiStage.fusionTests,
          creationTime: 123456789,
          author: 'dash',
          jobs: {'Linux foo': TaskStatus.failed},
        );
        await firestore.writeViaTransaction(
          documentsToWrites([guard], exists: false),
        );

        await expectLater(
          luci.reScheduleTryBuilds(
            pullRequest: pullRequest,
            targets: {buildTarget: 2},
            engineArtifacts: EngineArtifacts.builtFromSource(
              commitSha: pullRequest.head!.sha!,
            ),
            dashboardChecks: checkRunGuard,
            stage: CiStage.fusionTests,
          ),
          completion([isTarget.hasName('Linux foo')]),
        );

        verifyNever(
          mockCheckRunsService.reRequestCheckRun(
            any,
            checkRunId: anyNamed('checkRunId'),
          ),
        );

        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
          ),
        );
      },
    );

    test(
      're-creates Presubmit check run on reScheduleTryBuilds for Merge Queue Guard-only PR when failedJobs == 0',
      () async {
        final pullRequest = generatePullRequest(
          id: 1,
          repo: 'flutter',
          headSha: 'headsha123',
        );

        final buildTarget = generateTarget(
          1,
          properties: {'os': 'abc'},
          slug: RepositorySlug.full('flutter/flutter'),
          name: 'Linux foo',
        );

        final checkRunGuard = generateCheckRun(
          1234,
          name: Config.kMergeQueueLockName,
        );

        final guard = PresubmitGuard(
          checkRun: checkRunGuard,
          headSha: 'headsha123',
          slug: RepositorySlug.full('flutter/flutter'),
          prNum: pullRequest.number!,
          stage: CiStage.fusionTests,
          creationTime: 123456789,
          author: pullRequest.user!.login!,
          jobs: {'Linux foo': TaskStatus.waitingForBackfill},
        );
        await firestore.writeViaTransaction(
          documentsToWrites([guard], exists: false),
        );

        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
            conclusion: anyNamed('conclusion'),
            status: anyNamed('status'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).thenAnswer(
          (_) async => generateCheckRun(999, name: Config.kPresubmitCheckName),
        );

        await expectLater(
          luci.reScheduleTryBuilds(
            pullRequest: pullRequest,
            targets: {buildTarget: 2},
            engineArtifacts: EngineArtifacts.builtFromSource(
              commitSha: pullRequest.head!.sha!,
            ),
            mergeQueueGuard: checkRunGuard,
            stage: CiStage.fusionTests,
          ),
          completion([isTarget.hasName('Linux foo')]),
        );

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            RepositorySlug.full('flutter/flutter'),
            'headsha123',
            Config.kPresubmitCheckName,
            output: const CheckRunOutput(
              title: Config.kPresubmitCheckName,
              summary: GithubChecksService.kPresubmitCheckDescription,
            ),
            status: CheckRunStatus.inProgress,
            detailsUrl:
                'https://flutter-dashboard.appspot.com/#/presubmit?repo=flutter&sha=headsha123',
          ),
        ).called(1);
      },
    );

    test(
      're-creates Presubmit check run on reScheduleTryBuilds for legacy Dashboard Checks PR when failedJobs == 0',
      () async {
        final pullRequest = generatePullRequest(
          id: 1,
          repo: 'flutter',
          headSha: 'headsha123',
        );

        final buildTarget = generateTarget(
          1,
          properties: {'os': 'abc'},
          slug: RepositorySlug.full('flutter/flutter'),
          name: 'Linux foo',
        );

        luci = LuciBuildService(
          config: FakeConfig(dynamicConfig: DynamicConfig()),
          cache: CacheService.inMemory(),
          buildBucketClient: mockBuildBucketClient,
          githubChecksUtil: mockGithubChecksUtil,
          pubsub: pubSub,
          gerritService: gerritService,
          firestore: firestore,
        );

        final dashboardChecks = generateCheckRun(
          1234,
          name: Config.kDashboardCheckName,
        );
        final mergeQueueGuard = generateCheckRun(
          5678,
          name: Config.kMergeQueueLockName,
        );

        final guard = PresubmitGuard(
          checkRun: dashboardChecks,
          checkRunGuard: mergeQueueGuard,
          headSha: 'headsha123',
          slug: RepositorySlug.full('flutter/flutter'),
          prNum: pullRequest.number!,
          stage: CiStage.fusionTests,
          creationTime: 123456789,
          author: pullRequest.user!.login!,
          jobs: {'Linux foo': TaskStatus.waitingForBackfill},
        );
        await firestore.writeViaTransaction(
          documentsToWrites([guard], exists: false),
        );

        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
            conclusion: anyNamed('conclusion'),
            status: anyNamed('status'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).thenAnswer(
          (_) async => generateCheckRun(999, name: Config.kPresubmitCheckName),
        );

        await expectLater(
          luci.reScheduleTryBuilds(
            pullRequest: pullRequest,
            targets: {buildTarget: 2},
            engineArtifacts: EngineArtifacts.builtFromSource(
              commitSha: pullRequest.head!.sha!,
            ),
            dashboardChecks: dashboardChecks,
            mergeQueueGuard: mergeQueueGuard,
            stage: CiStage.fusionTests,
          ),
          completion([isTarget.hasName('Linux foo')]),
        );

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            RepositorySlug.full('flutter/flutter'),
            'headsha123',
            Config.kPresubmitCheckName,
            output: const CheckRunOutput(
              title: Config.kPresubmitCheckName,
              summary: GithubChecksService.kPresubmitCheckDescription,
            ),
            status: CheckRunStatus.inProgress,
            detailsUrl:
                'https://flutter-dashboard.appspot.com/#/presubmit?repo=flutter&sha=headsha123',
          ),
        ).called(1);
      },
    );

    test(
      'does not re-create Presubmit check run on reScheduleTryBuilds when failedJobs > 0',
      () async {
        final pullRequest = generatePullRequest(
          id: 1,
          repo: 'flutter',
          headSha: 'headsha123',
        );

        final buildTarget = generateTarget(
          1,
          properties: {'os': 'abc'},
          slug: RepositorySlug.full('flutter/flutter'),
          name: 'Linux foo',
        );

        final checkRunGuard = generateCheckRun(
          1234,
          name: Config.kMergeQueueLockName,
        );

        final guard = PresubmitGuard(
          checkRun: checkRunGuard,
          headSha: 'headsha123',
          slug: RepositorySlug.full('flutter/flutter'),
          prNum: pullRequest.number!,
          stage: CiStage.fusionTests,
          creationTime: 123456789,
          author: pullRequest.user!.login!,
          jobs: {
            'Linux foo': TaskStatus.waitingForBackfill,
            'Linux bar': TaskStatus.failed,
          },
        );
        await firestore.writeViaTransaction(
          documentsToWrites([guard], exists: false),
        );

        await expectLater(
          luci.reScheduleTryBuilds(
            pullRequest: pullRequest,
            targets: {buildTarget: 2},
            engineArtifacts: EngineArtifacts.builtFromSource(
              commitSha: pullRequest.head!.sha!,
            ),
            mergeQueueGuard: checkRunGuard,
            stage: CiStage.fusionTests,
          ),
          completion([isTarget.hasName('Linux foo')]),
        );

        verifyNever(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            Config.kPresubmitCheckName,
            output: anyNamed('output'),
            conclusion: anyNamed('conclusion'),
            status: anyNamed('status'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        );
      },
    );
  });

  group('Ordered Presubmit', () {
    test('adds OrderingKeyTag when ordered presubmit is enabled', () async {
      final pullRequest = generatePullRequest(
        id: 1,
        repo: 'flutter',
        headSha: 'headsha123',
      );

      final buildTarget = generateTarget(
        1,
        properties: {'os': 'abc'},
        slug: RepositorySlug.full('flutter/flutter'),
        name: 'Linux foo',
      );

      luci = LuciBuildService(
        config: FakeConfig(
          dynamicConfig: DynamicConfig(
            orderedPresubmit: OrderedPresubmit(useForAll: true),
          ),
        ),
        cache: CacheService.inMemory(),
        buildBucketClient: mockBuildBucketClient,
        githubChecksUtil: mockGithubChecksUtil,
        pubsub: pubSub,
        gerritService: gerritService,
        firestore: firestore,
      );

      when(
        mockGithubChecksUtil.createCheckRun(any, any, any, any),
      ).thenAnswer((_) async => generateCheckRun(1, name: 'Linux foo'));

      await expectLater(
        luci.scheduleTryBuilds(
          pullRequest: pullRequest,
          targets: [buildTarget],
          engineArtifacts: EngineArtifacts.builtFromSource(
            commitSha: pullRequest.head!.sha!,
          ),
          stage: CiStage.fusionTests,
        ),
        completion([isTarget.hasName('Linux foo')]),
      );

      final bbv2.ScheduleBuildRequest scheduleBuild;
      {
        final batchRequest = bbv2.BatchRequest().createEmptyInstance();
        batchRequest.mergeFromProto3Json(pubSub.messages.single);
        scheduleBuild = batchRequest.requests.single.scheduleBuild;
      }

      final tags = BuildTags.fromStringPairs(scheduleBuild.tags);
      expect(
        tags.buildTags.contains(
          OrderingKeyTag(orderingKey: pullRequest.head!.sha!),
        ),
        isTrue,
        reason: 'Should have OrderingKeyTag with commit sha',
      );
    });
  });

  group('CIPD', () {
    final loggedFallingBackToDefaultRecipe = bufferedLoggerOf(
      contains(logThat(message: contains('Falling back to default recipe'))),
    );

    setUp(() {
      when(
        mockGithubChecksUtil.createCheckRun(any, any, any, any),
      ).thenAnswer((_) async => generateCheckRun(1, name: 'Linux 1'));
    });

    test(
      'uses the default recipe without warning outside of flutter/flutter',
      () async {
        await luci.scheduleTryBuilds(
          pullRequest: generatePullRequest(repo: 'packages'),
          targets: [generateTarget(1)],
          engineArtifacts: const EngineArtifacts.noFrameworkTests(
            reason: 'Not flutter/flutter',
          ),
        );

        expect(log, isNot(loggedFallingBackToDefaultRecipe));

        final bbv2.ScheduleBuildRequest scheduleBuild;
        {
          final batchRequest = bbv2.BatchRequest().createEmptyInstance();
          batchRequest.mergeFromProto3Json(pubSub.messages.single);

          expect(batchRequest.requests, hasLength(1));
          scheduleBuild = batchRequest.requests.single.scheduleBuild;
        }

        expect(
          scheduleBuild.properties.fields,
          containsPair(
            'exe_cipd_version',
            isA<bbv2.Value>().having(
              (v) => v.stringValue,
              'stringValue',
              'refs/heads/main',
            ),
          ),
        );
      },
    );

    test(
      'uses the default recipe without warning when using flutter/flutter master',
      () async {
        await luci.scheduleTryBuilds(
          pullRequest: generatePullRequest(repo: 'flutter', branch: 'master'),
          targets: [generateTarget(1)],
          engineArtifacts: const EngineArtifacts.builtFromSource(
            commitSha: 'abc123',
          ),
        );

        expect(log, isNot(loggedFallingBackToDefaultRecipe));

        final bbv2.ScheduleBuildRequest scheduleBuild;
        {
          final batchRequest = bbv2.BatchRequest().createEmptyInstance();
          batchRequest.mergeFromProto3Json(pubSub.messages.single);

          expect(batchRequest.requests, hasLength(1));
          scheduleBuild = batchRequest.requests.single.scheduleBuild;
        }

        expect(
          scheduleBuild.properties.fields,
          containsPair(
            'exe_cipd_version',
            isA<bbv2.Value>().having(
              (v) => v.stringValue,
              'stringValue',
              'refs/heads/main',
            ),
          ),
        );
      },
    );

    test(
      'falls back to the default recipe if the branch is not found on gerrit',
      () async {
        await luci.scheduleTryBuilds(
          pullRequest: generatePullRequest(
            repo: 'flutter',
            branch: '3.7.0-19.0.pre',
          ),
          targets: [generateTarget(1)],
          engineArtifacts: const EngineArtifacts.builtFromSource(
            commitSha: 'abc123',
          ),
        );

        expect(log, loggedFallingBackToDefaultRecipe);

        final bbv2.ScheduleBuildRequest scheduleBuild;
        {
          final batchRequest = bbv2.BatchRequest().createEmptyInstance();
          batchRequest.mergeFromProto3Json(pubSub.messages.single);

          expect(batchRequest.requests, hasLength(1));
          scheduleBuild = batchRequest.requests.single.scheduleBuild;
        }

        expect(
          scheduleBuild.properties.fields,
          containsPair(
            'exe_cipd_version',
            isA<bbv2.Value>().having(
              (v) => v.stringValue,
              'stringValue',
              'refs/heads/main',
            ),
          ),
        );
      },
    );

    test('uses the CIPD branch if the branch is found on gerrit', () async {
      gerritService.branchesValue = [
        'refs/heads/master',
        'refs/heads/3.7.0-19.0.pre',
      ];
      await luci.scheduleTryBuilds(
        pullRequest: generatePullRequest(
          repo: 'flutter',
          branch: '3.7.0-19.0.pre',
        ),
        targets: [generateTarget(1)],
        engineArtifacts: const EngineArtifacts.builtFromSource(
          commitSha: 'abc123',
        ),
      );

      expect(log, isNot(loggedFallingBackToDefaultRecipe));

      final bbv2.ScheduleBuildRequest scheduleBuild;
      {
        final batchRequest = bbv2.BatchRequest().createEmptyInstance();
        batchRequest.mergeFromProto3Json(pubSub.messages.single);

        expect(batchRequest.requests, hasLength(1));
        scheduleBuild = batchRequest.requests.single.scheduleBuild;
      }

      expect(
        scheduleBuild.properties.fields,
        containsPair(
          'exe_cipd_version',
          isA<bbv2.Value>().having(
            (v) => v.stringValue,
            'stringValue',
            'refs/heads/3.7.0-19.0.pre',
          ),
        ),
      );
    });
  });

  group('reschedulePresubmitBuild', () {
    test('reschedule an existing build', () async {
      late final bbv2.ScheduleBuildRequest scheduleBuildRequest;
      when(mockBuildBucketClient.scheduleBuild(any)).thenAnswer((i) async {
        [scheduleBuildRequest] = i.positionalArguments;
        return generateBbv2Build(Int64(1));
      });

      await expectLater(
        luci.reschedulePresubmitBuild(
          builderName: 'mybuild',
          build: generateBbv2Build(
            Int64(1),
            status: bbv2.Status.FAILURE,
            name: 'Linux Host Engine',
          ),
          nextAttempt: 2,
          userData: PresubmitUserData(
            checkRunId: 1234,
            checkSuiteId: 5678,
            commit: CommitRef(
              slug: RepositorySlug('flutter', 'flutter'),
              sha: 'abc123',
              branch: 'master',
            ),
          ),
        ),
        completion(
          isA<bbv2.Build>()
              .having((b) => b.id, 'id', Int64(1))
              .having((b) => b.status, 'status', bbv2.Status.SUCCESS),
        ),
      );

      expect(scheduleBuildRequest.hasGitilesCommit(), isFalse);
      expect(
        scheduleBuildRequest.tags,
        contains(bbv2.StringPair(key: 'current_attempt', value: '2')),
      );
    });

    test('reschedule a merge queue with gitiles', () async {
      late final bbv2.ScheduleBuildRequest scheduleBuildRequest;
      when(mockBuildBucketClient.scheduleBuild(any)).thenAnswer((i) async {
        [scheduleBuildRequest] = i.positionalArguments;
        return generateBbv2Build(Int64(1));
      });

      await expectLater(
        luci.reschedulePresubmitBuild(
          builderName: 'mybuild',
          nextAttempt: 2,
          userData: PresubmitUserData(
            checkRunId: 1234,
            checkSuiteId: 5678,
            commit: CommitRef(
              slug: RepositorySlug('flutter', 'flutter'),
              sha: 'abc123',
              branch: 'master',
            ),
          ),
          build: generateBbv2Build(
            Int64(1),
            status: bbv2.Status.FAILURE,
            name: 'Linux Host Engine',
            input: bbv2.Build_Input(
              gitilesCommit: bbv2.GitilesCommit(
                project: 'mirrors/flutter',
                host: 'flutter.googlesource.com',
                ref:
                    'refs/heads/gh-readonly-queue/master/'
                    'pr-160690-021b2b36275342ad94a1ef44f9748b1e6153b0a3',
                id: '3dc695d1ad9a76a56420efc09fd66abd501fc691',
              ),
            ),
          ),
        ),
        completion(
          isA<bbv2.Build>()
              .having((b) => b.id, 'id', Int64(1))
              .having((b) => b.status, 'status', bbv2.Status.SUCCESS),
        ),
      );

      expect(
        scheduleBuildRequest.gitilesCommit,
        bbv2.GitilesCommit(
          project: 'mirrors/flutter',
          host: 'flutter.googlesource.com',
          ref:
              'refs/heads/gh-readonly-queue/master/'
              'pr-160690-021b2b36275342ad94a1ef44f9748b1e6153b0a3',
          id: '3dc695d1ad9a76a56420efc09fd66abd501fc691',
        ),
      );
      expect(
        scheduleBuildRequest.tags,
        contains(bbv2.StringPair(key: 'current_attempt', value: '2')),
      );
    });
  });
}

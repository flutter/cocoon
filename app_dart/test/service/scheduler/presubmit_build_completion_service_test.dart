// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/model/ci_yaml/target.dart';
import 'package:cocoon_service/src/model/commit_ref.dart';
import 'package:cocoon_service/src/model/common/presubmit_completed_check.dart';
import 'package:cocoon_service/src/model/firestore/ci_staging.dart';
import 'package:cocoon_service/src/service/big_query.dart';
import 'package:cocoon_service/src/service/luci_build_service/engine_artifacts.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import 'ci_yaml_strings.dart';
import 'create_check_run.dart';

void main() {
  useTestLoggerPerTest();

  late FakeConfig config;
  late FakeFirestoreService firestore;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late FakeContentAwareHashService fakeContentAwareHash;
  late MockScheduler mockScheduler;
  late PresubmitBuildCompletionService service;

  PresubmitBuildCompletionService createService({
    Scheduler? schedulerOverride,
  }) {
    return PresubmitBuildCompletionService(
      config: config,
      firestore: firestore,
      githubChecksService: GithubChecksService(
        config,
        githubChecksUtil: mockGithubChecksUtil,
      ),
      contentAwareHash: fakeContentAwareHash,
      scheduler: schedulerOverride ?? mockScheduler,
    );
  }

  setUp(() {
    firestore = FakeFirestoreService();
    config = FakeConfig(
      githubService: FakeGithubService(),
      githubClient: MockGitHub(),
      supportedReposValue: <RepositorySlug>{
        Config.flutterSlug,
        Config.packagesSlug,
      },
      maxFilesChangedForSkippingEnginePhaseValue: 0,
    );
    config.dynamicConfig = DynamicConfig();
    fakeContentAwareHash = FakeContentAwareHashService(config: config);
    mockGithubChecksUtil = MockGithubChecksUtil();
    mockScheduler = MockScheduler();
    service = createService();
  });

  group('PresubmitBuildCompletionService', () {
    test('ignores default check runs that have no side effects', () async {
      for (final ignored
          in PresubmitBuildCompletionService.kCheckRunsToIgnore) {
        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob(
              name: ignored,
              sha: 'abc123',
              slug: createGithubRepository().slug(),
              status: TaskStatus.succeeded,
              isMergeGroup: false,
              checkRunId: 1,
              checkSuiteId: 668083231,
              headBranch: 'master',
            ),
          ),
          isTrue,
        );
      }
      verifyZeroInteractions(mockGithubChecksUtil);
      verifyZeroInteractions(mockScheduler);
    });

    test('ignores non-fusion merge group check runs', () async {
      final check = PresubmitCompletedJob(
        name: 'Linux test',
        sha: 'abc123',
        slug: Config.packagesSlug,
        status: TaskStatus.succeeded,
        isMergeGroup: true,
        checkRunId: 1,
        checkSuiteId: 2,
        headBranch: 'gh-readonly-queue/main/pr-123-abc123',
      );

      expect(await service.processBuildCompleted(check), isTrue);
      verifyZeroInteractions(mockGithubChecksUtil);
      verifyZeroInteractions(mockScheduler);
    });

    test('ignores non-complete merge group check runs', () async {
      final check = PresubmitCompletedJob(
        name: 'Linux engine_build',
        sha: 'abc123',
        slug: Config.flutterSlug,
        status: TaskStatus.inProgress,
        isMergeGroup: true,
        checkRunId: 1,
        checkSuiteId: 2,
        headBranch: 'gh-readonly-queue/master/pr-123-abc123',
      );

      expect(await service.processBuildCompleted(check), isTrue);
      verifyZeroInteractions(mockGithubChecksUtil);
      verifyZeroInteractions(mockScheduler);
    });

    test('schedules tests after engine stage', () async {
      final ciYamlFetcher = FakeCiYamlFetcher()
        ..setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
      final fakeLuciBuildService = _CapturingFakeLuciBuildService();
      final realScheduler = Scheduler(
        githubService: config.githubService ?? FakeGithubService(),
        cache: CacheService.inMemory(),
        config: config,
        githubChecksService: GithubChecksService(
          config,
          githubChecksUtil: mockGithubChecksUtil,
        ),
        getFilesChanged: FakeGetFilesChanged.inconclusive(),
        ciYamlFetcher: ciYamlFetcher,
        luciBuildService: fakeLuciBuildService,
        contentAwareHash: fakeContentAwareHash,
        firestore: firestore,
        bigQuery: BigQueryService.forTesting(
          MockTabledataResource(),
          MockJobsResource(),
        ),
      );
      service = createService(schedulerOverride: realScheduler);

      final pullRequest = generatePullRequest();
      final checkRunGuard = generateCheckRun(
        1234,
        name: Config.kDashboardCheckName,
      );

      await PrCheckRuns.initializeDocument(
        firestoreService: firestore,
        checks: [checkRunGuard],
        pullRequest: pullRequest,
      );

      // Initialize presubmit guard for engine stage
      firestore.putDocument(
        PresubmitGuard(
          checkRun: checkRunGuard,
          headSha: pullRequest.head!.sha!,
          slug: pullRequest.base!.repo!.slug(),
          prNum: pullRequest.number!,
          stage: CiStage.fusionEngineBuild,
          author: pullRequest.user!.login!,
          creationTime: DateTime.now().millisecondsSinceEpoch,
          jobs: {'Linux engine_build': TaskStatus.waitingForBackfill},
        ),
      );

      // Initialize check run for the task
      firestore.putDocument(
        PresubmitJob.init(
          slug: pullRequest.base!.repo!.slug(),
          jobName: 'Linux engine_build',
          checkRunId: checkRunGuard.id!,
          creationTime: DateTime.now().millisecondsSinceEpoch,
        ),
      );

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: pullRequest.base!.repo!.slug(),
          sha: pullRequest.head!.sha!,
          branch: pullRequest.head!.ref!,
        ),
        guardCheckRunId: checkRunGuard.id,
        stage: CiStage.fusionEngineBuild,
        checkSuiteId: 2,
        pullRequestNumber: pullRequest.number,
      );

      final build = generateBbv2Build(
        Int64(1),
        name: 'Linux engine_build',
        tags: [
          bbv2.StringPair(key: 'current_attempt', value: '1'),
          bbv2.StringPair(
            key: 'buildset',
            value: 'sha/git/${pullRequest.head!.sha!}',
          ),
        ],
      );

      final check = PresubmitCompletedJob.fromBuild(build, userData);

      expect(await service.processBuildCompleted(check), isTrue);

      // Should schedule tests for the next stage (fusionTests)
      expect(fakeLuciBuildService.scheduledTryBuilds, isNotEmpty);
      expect(fakeLuciBuildService.stage, CiStage.fusionTests);
      // Verify state update in Firestore
      final guards = await firestore.query(PresubmitGuard.collectionId, {});
      final guard = guards
          .map(PresubmitGuard.fromDocument)
          .firstWhere((g) => g.stage == CiStage.fusionEngineBuild);
      expect(guard.jobs['Linux engine_build'], TaskStatus.succeeded);
    });

    test(
      'schedules tests after engine stage using Merge Queue Guard-only record',
      () async {
        final ciYamlFetcher = FakeCiYamlFetcher()
          ..setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
        final fakeLuciBuildService = _CapturingFakeLuciBuildService();
        final realScheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: CacheService.inMemory(),
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: FakeGetFilesChanged.inconclusive(),
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: fakeLuciBuildService,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: BigQueryService.forTesting(
            MockTabledataResource(),
            MockJobsResource(),
          ),
        );
        service = createService(schedulerOverride: realScheduler);

        final pullRequest = generatePullRequest();
        final mergeQueueGuard = generateCheckRun(
          1234,
          name: Config.kMergeQueueLockName,
        );

        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          checks: [mergeQueueGuard],
          pullRequest: pullRequest,
        );

        firestore.putDocument(
          PresubmitGuard(
            checkRun: mergeQueueGuard,
            headSha: pullRequest.head!.sha!,
            slug: pullRequest.base!.repo!.slug(),
            prNum: pullRequest.number!,
            stage: CiStage.fusionEngineBuild,
            author: pullRequest.user!.login!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
            jobs: {'Linux engine_build': TaskStatus.waitingForBackfill},
          ),
        );

        firestore.putDocument(
          PresubmitJob.init(
            slug: pullRequest.base!.repo!.slug(),
            jobName: 'Linux engine_build',
            checkRunId: mergeQueueGuard.id!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: pullRequest.base!.repo!.slug(),
            sha: pullRequest.head!.sha!,
            branch: pullRequest.head!.ref!,
          ),
          guardCheckRunId: mergeQueueGuard.id,
          stage: CiStage.fusionEngineBuild,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );

        final build = generateBbv2Build(
          Int64(1),
          name: 'Linux engine_build',
          tags: [
            bbv2.StringPair(key: 'current_attempt', value: '1'),
            bbv2.StringPair(
              key: 'buildset',
              value: 'sha/git/${pullRequest.head!.sha!}',
            ),
          ],
        );

        final check = PresubmitCompletedJob.fromBuild(build, userData);

        expect(await service.processBuildCompleted(check), isTrue);

        expect(fakeLuciBuildService.scheduledTryBuilds, isNotEmpty);
        expect(fakeLuciBuildService.stage, CiStage.fusionTests);
        expect(fakeLuciBuildService.dashboardChecks, isNull);
        expect(fakeLuciBuildService.mergeQueueGuard?.id, mergeQueueGuard.id);
      },
    );

    test(
      'fails the merge queue guard when a test check run fails (merge group)',
      () async {
        final pullRequest = generatePullRequest();
        final dashboardChecks = generateCheckRun(
          1234,
          name: Config.kDashboardCheckName,
          startedAt: DateTime.now(),
        );
        final mergeQueueGuard = generateCheckRun(
          5678,
          name: Config.kMergeQueueLockName,
          startedAt: DateTime.now(),
        );

        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          checks: [dashboardChecks, mergeQueueGuard],
          pullRequest: pullRequest,
        );

        await CiStaging.initializeDocument(
          firestoreService: firestore,
          slug: pullRequest.base!.repo!.slug(),
          sha: pullRequest.head!.sha!,
          stage: CiStage.fusionEngineBuild,
          tasks: [],
          checkRunGuard: '$mergeQueueGuard',
        );

        await CiStaging.initializeDocument(
          firestoreService: firestore,
          slug: pullRequest.base!.repo!.slug(),
          sha: pullRequest.head!.sha!,
          stage: CiStage.fusionTests,
          tasks: ['Linux test'],
          checkRunGuard: '$mergeQueueGuard',
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: pullRequest.base!.repo!.slug(),
            sha: pullRequest.head!.sha!,
            branch: 'gh-readonly-queue/master/pr-123-abc',
          ),
          guardCheckRunId: dashboardChecks.id,
          stage: CiStage.fusionTests,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );

        final build = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.FAILURE,
          tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
        );

        final check = PresubmitCompletedJob.fromBuild(build, userData);

        expect(await service.processBuildCompleted(check), isTrue);

        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            argThat(
              isA<CheckRun>().having(
                (c) => c.name,
                'name',
                Config.kMergeQueueLockName,
              ),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.failure,
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
          ),
        ).called(1);

        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            argThat(
              isA<CheckRun>().having(
                (c) => c.name,
                'name',
                Config.kDashboardCheckName,
              ),
            ),
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
          ),
        );

        expect(
          firestore,
          existsInStorage(CiStaging.metadata, [
            isCiStaging.hasStage(CiStage.fusionEngineBuild),
            isCiStaging.hasStage(CiStage.fusionTests).hasFailed(1).hasCheckRuns(
              {'Linux test': TaskConclusion.failure},
            ),
          ]),
        );
      },
    );

    test('closes merge queue guard in merge group success', () async {
      final pullRequest = generatePullRequest();
      final checkRunGuard = generateCheckRun(
        1234,
        name: Config.kMergeQueueLockName,
        startedAt: DateTime.now(),
      );

      await PrCheckRuns.initializeDocument(
        firestoreService: firestore,
        checks: [checkRunGuard],
        pullRequest: pullRequest,
      );

      await CiStaging.initializeDocument(
        firestoreService: firestore,
        slug: pullRequest.base!.repo!.slug(),
        sha: pullRequest.head!.sha!,
        stage: CiStage.fusionEngineBuild,
        tasks: [],
        checkRunGuard: '$checkRunGuard',
      );

      await CiStaging.initializeDocument(
        firestoreService: firestore,
        slug: pullRequest.base!.repo!.slug(),
        sha: pullRequest.head!.sha!,
        stage: CiStage.fusionTests,
        tasks: ['Linux test', 'Mac test'],
        checkRunGuard: '$checkRunGuard',
      );

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: pullRequest.base!.repo!.slug(),
          sha: pullRequest.head!.sha!,
          branch: 'gh-readonly-queue/master/pr-123-abc',
        ),
        guardCheckRunId: checkRunGuard.id,
        stage: CiStage.fusionTests,
        checkSuiteId: 2,
        pullRequestNumber: pullRequest.number,
      );

      final linuxBuild = generateBbv2Build(
        Int64(1),
        name: 'Linux test',
        status: bbv2.Status.SUCCESS,
        tags: [
          bbv2.StringPair(key: 'current_attempt', value: '1'),
          bbv2.StringPair(
            key: 'buildset',
            value: 'sha/git/${pullRequest.head!.sha!}',
          ),
        ],
      );

      // First test succeeds: merge queue guard remains locked while 'Mac test' is still pending.
      expect(
        await service.processBuildCompleted(
          PresubmitCompletedJob.fromBuild(linuxBuild, userData),
        ),
        isFalse,
      );
      verifyNever(
        mockGithubChecksUtil.updateCheckRun(
          any,
          any,
          any,
          status: anyNamed('status'),
          conclusion: anyNamed('conclusion'),
          output: anyNamed('output'),
        ),
      );

      final macBuild = generateBbv2Build(
        Int64(2),
        name: 'Mac test',
        status: bbv2.Status.SUCCESS,
        tags: [
          bbv2.StringPair(key: 'current_attempt', value: '1'),
          bbv2.StringPair(
            key: 'buildset',
            value: 'sha/git/${pullRequest.head!.sha!}',
          ),
        ],
      );

      // Second (final) test succeeds: all tests succeeded, so merge queue guard is unlocked.
      expect(
        await service.processBuildCompleted(
          PresubmitCompletedJob.fromBuild(macBuild, userData),
        ),
        isTrue,
      );

      verify(
        mockGithubChecksUtil.updateCheckRun(
          any,
          pullRequest.base!.repo!.slug(),
          argThat(
            isA<CheckRun>().having(
              (c) => c.name,
              'name',
              Config.kMergeQueueLockName,
            ),
          ),
          status: CheckRunStatus.completed,
          conclusion: CheckRunConclusion.success,
          output: anyNamed('output'),
        ),
      ).called(1);

      expect(
        firestore,
        existsInStorage(CiStaging.metadata, [
          isCiStaging.hasStage(CiStage.fusionEngineBuild),
          isCiStaging
              .hasStage(CiStage.fusionTests)
              .hasRemaining(0)
              .hasFailed(0)
              .hasCheckRuns({
                'Linux test': TaskConclusion.success,
                'Mac test': TaskConclusion.success,
              }),
        ]),
      );
    });

    test(
      'fails Presubmit immediately on first build failure and keeps Merge Queue Guard in progress',
      () async {
        final pullRequest = generatePullRequest(repo: 'packages');
        final mergeQueueGuard = generateCheckRun(
          1234,
          name: Config.kMergeQueueLockName,
          checkSuite: 2,
          startedAt: DateTime.now(),
        );
        final presubmitCheckRun = generateCheckRun(
          5678,
          name: Config.kPresubmitCheckName,
          checkSuite: 2,
          startedAt: DateTime.now(),
        );

        when(mockGithubChecksUtil.allCheckRuns(any, any, 2)).thenAnswer(
          (_) async => {
            Config.kMergeQueueLockName: mergeQueueGuard,
            Config.kPresubmitCheckName: presubmitCheckRun,
          },
        );

        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          checks: [mergeQueueGuard],
          pullRequest: pullRequest,
        );

        firestore.putDocument(
          PresubmitGuard(
            checkRun: mergeQueueGuard,
            headSha: pullRequest.head!.sha!,
            slug: pullRequest.base!.repo!.slug(),
            prNum: pullRequest.number!,
            stage: CiStage.genericTests,
            author: pullRequest.user!.login!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
            jobs: {
              'Linux test': TaskStatus.waitingForBackfill,
              'Mac test': TaskStatus.waitingForBackfill,
            },
          ),
        );

        firestore.putDocument(
          PresubmitJob.init(
            slug: pullRequest.base!.repo!.slug(),
            jobName: 'Linux test',
            checkRunId: mergeQueueGuard.id!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        firestore.putDocument(
          PresubmitJob.init(
            slug: pullRequest.base!.repo!.slug(),
            jobName: 'Mac test',
            checkRunId: mergeQueueGuard.id!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: pullRequest.base!.repo!.slug(),
            sha: pullRequest.head!.sha!,
            branch: 'main',
          ),
          guardCheckRunId: mergeQueueGuard.id,
          stage: CiStage.genericTests,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );

        // 1. First build ('Linux test') fails while 'Mac test' is still pending.
        final linuxFailedBuild = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.FAILURE,
          tags: [
            bbv2.StringPair(key: 'current_attempt', value: '1'),
            bbv2.StringPair(key: 'author', value: pullRequest.user!.login!),
          ],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(linuxFailedBuild, userData),
          ),
          isTrue,
        );

        // Presubmit check run must be failed immediately on first failure.
        final verification = verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            pullRequest.base!.repo!.slug(),
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', presubmitCheckRun.id)
                  .having((c) => c.name, 'name', Config.kPresubmitCheckName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.actionRequired,
            detailsUrl: anyNamed('detailsUrl'),
            output: captureAnyNamed('output'),
            actions: anyNamed('actions'),
          ),
        );
        verification.called(1);
        final output = verification.captured.single as CheckRunOutput;
        expect(output.title, Config.kPresubmitCheckName);
        expect(
          output.summary,
          contains(GithubChecksService.kPresubmitCheckDescription),
        );
        expect(output.text, 'Failed presubmit jobs:\n- `Linux test`');

        // Merge Queue Guard must remain in progress (not updated).
        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            argThat(
              isA<CheckRun>().having(
                (c) => c.name,
                'name',
                Config.kMergeQueueLockName,
              ),
            ),
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
            actions: anyNamed('actions'),
          ),
        );

        // 2. Second build ('Mac test') succeeds -> stage finishes with 1 failed check,
        // neither Presubmit nor Merge Queue Guard is updated since failed count did not change.
        final macSucceededBuild = generateBbv2Build(
          Int64(2),
          name: 'Mac test',
          status: bbv2.Status.SUCCESS,
          tags: [
            bbv2.StringPair(key: 'current_attempt', value: '1'),
            bbv2.StringPair(key: 'author', value: pullRequest.user!.login!),
          ],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(macSucceededBuild, userData),
          ),
          isTrue,
        );

        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            argThat(
              isA<CheckRun>().having(
                (c) => c.name,
                'name',
                Config.kPresubmitCheckName,
              ),
            ),
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
            actions: anyNamed('actions'),
          ),
        );

        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            argThat(
              isA<CheckRun>().having(
                (c) => c.name,
                'name',
                Config.kMergeQueueLockName,
              ),
            ),
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
            actions: anyNamed('actions'),
          ),
        );

        // 3. If 'Mac test' fails, failed count changes from 1 to 2 -> Presubmit check is updated.
        final macFailedBuild = generateBbv2Build(
          Int64(3),
          name: 'Mac test',
          status: bbv2.Status.FAILURE,
          tags: [
            bbv2.StringPair(key: 'current_attempt', value: '1'),
            bbv2.StringPair(key: 'author', value: pullRequest.user!.login!),
          ],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(macFailedBuild, userData),
          ),
          isTrue,
        );

        final secondVerification = verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            pullRequest.base!.repo!.slug(),
            argThat(
              isA<CheckRun>().having(
                (c) => c.name,
                'name',
                Config.kPresubmitCheckName,
              ),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.actionRequired,
            detailsUrl: anyNamed('detailsUrl'),
            output: captureAnyNamed('output'),
            actions: anyNamed('actions'),
          ),
        );
        secondVerification.called(1);
        final secondOutput =
            secondVerification.captured.single as CheckRunOutput;
        expect(
          secondOutput.text,
          'Failed presubmit jobs:\n- `Linux test`\n- `Mac test`',
        );
      },
    );

    test(
      'completes both Presubmit and Merge Queue Guard when all tests pass',
      () async {
        final pullRequest = generatePullRequest(repo: 'packages');
        final presubmitCheckRun = generateCheckRun(
          5678,
          name: Config.kPresubmitCheckName,
          checkSuite: 2,
          startedAt: DateTime.now(),
        );
        final mergeQueueGuard = generateCheckRun(
          9012,
          name: Config.kMergeQueueLockName,
          checkSuite: 2,
          startedAt: DateTime.now(),
        );

        when(mockGithubChecksUtil.allCheckRuns(any, any, 2)).thenAnswer(
          (_) async => {
            Config.kPresubmitCheckName: presubmitCheckRun,
            Config.kMergeQueueLockName: mergeQueueGuard,
          },
        );

        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          checks: [mergeQueueGuard],
          pullRequest: pullRequest,
        );

        firestore.putDocument(
          PresubmitGuard(
            checkRun: mergeQueueGuard,
            headSha: pullRequest.head!.sha!,
            slug: pullRequest.base!.repo!.slug(),
            prNum: pullRequest.number!,
            stage: CiStage.genericTests,
            author: pullRequest.user!.login!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
            jobs: {'Linux test': TaskStatus.waitingForBackfill},
          ),
        );

        firestore.putDocument(
          PresubmitJob.init(
            slug: pullRequest.base!.repo!.slug(),
            jobName: 'Linux test',
            checkRunId: mergeQueueGuard.id!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: pullRequest.base!.repo!.slug(),
            sha: pullRequest.head!.sha!,
            branch: 'main',
          ),
          guardCheckRunId: mergeQueueGuard.id,
          stage: CiStage.genericTests,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );

        final build = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.SUCCESS,
          tags: [
            bbv2.StringPair(key: 'current_attempt', value: '1'),
            bbv2.StringPair(key: 'author', value: pullRequest.user!.login!),
            bbv2.StringPair(
              key: 'buildset',
              value: 'sha/git/${pullRequest.head!.sha!}',
            ),
          ],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(build, userData),
          ),
          isTrue,
        );

        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            pullRequest.base!.repo!.slug(),
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', presubmitCheckRun.id)
                  .having((c) => c.name, 'name', Config.kPresubmitCheckName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.success,
          ),
        ).called(1);

        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            pullRequest.base!.repo!.slug(),
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', mergeQueueGuard.id)
                  .having((c) => c.name, 'name', Config.kMergeQueueLockName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.success,
          ),
        ).called(1);

        final guards = await firestore.query(PresubmitGuard.collectionId, {});
        final guard = PresubmitGuard.fromDocument(guards.single);
        expect(guard.jobs['Linux test'], TaskStatus.succeeded);
      },
    );

    test(
      'retries requireActionForPresubmit on Pub/Sub redelivery after transient GitHub failure',
      () async {
        final pullRequest = generatePullRequest(repo: 'packages');
        final slug = pullRequest.base!.repo!.slug();
        final dashboardCheck = generateCheckRun(
          1234,
          name: Config.kDashboardCheckName,
          checkSuite: 2,
        );
        final presubmitCheck = generateCheckRun(
          5678,
          name: Config.kPresubmitCheckName,
          checkSuite: 2,
        );

        var attempts = 0;
        when(mockGithubChecksUtil.allCheckRuns(any, any, 2)).thenAnswer((
          _,
        ) async {
          attempts++;
          if (attempts == 1) {
            throw GitHubError(MockGitHub(), '502 Bad Gateway');
          }
          return {
            Config.kDashboardCheckName: dashboardCheck,
            Config.kPresubmitCheckName: presubmitCheck,
          };
        });

        firestore.putDocument(
          PresubmitGuard(
            checkRun: dashboardCheck,
            headSha: pullRequest.head!.sha!,
            slug: slug,
            prNum: pullRequest.number!,
            stage: CiStage.genericTests,
            author: pullRequest.user!.login!,
            creationTime: 1000,
            jobs: {'Linux test': TaskStatus.waitingForBackfill},
          ),
        );
        firestore.putDocument(
          PresubmitJob.init(
            slug: slug,
            jobName: 'Linux test',
            checkRunId: dashboardCheck.id!,
            creationTime: 1000,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: slug,
            sha: pullRequest.head!.sha!,
            branch: 'main',
          ),
          guardCheckRunId: dashboardCheck.id,
          stage: CiStage.genericTests,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );
        final failedBuild = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.FAILURE,
          tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
        );
        final check = PresubmitCompletedJob.fromBuild(failedBuild, userData);

        await expectLater(
          service.processBuildCompleted(check),
          throwsA(isA<GitHubError>()),
        );

        expect(await service.processBuildCompleted(check), isTrue);
        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            slug,
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', presubmitCheck.id)
                  .having((c) => c.name, 'name', Config.kPresubmitCheckName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.actionRequired,
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
            actions: anyNamed('actions'),
          ),
        ).called(1);
      },
    );

    test(
      'falls back to dashboardChecks.checkSuiteId when check.checkSuiteId is null',
      () async {
        final pullRequest = generatePullRequest(repo: 'packages');
        final slug = pullRequest.base!.repo!.slug();
        final dashboardCheck = generateCheckRun(
          1234,
          name: Config.kDashboardCheckName,
          checkSuite: 2,
        );
        final presubmitCheck = generateCheckRun(
          5678,
          name: Config.kPresubmitCheckName,
          checkSuite: 2,
        );

        when(mockGithubChecksUtil.allCheckRuns(any, any, 2)).thenAnswer(
          (_) async => {
            Config.kDashboardCheckName: dashboardCheck,
            Config.kPresubmitCheckName: presubmitCheck,
          },
        );

        firestore.putDocument(
          PresubmitGuard(
            checkRun: dashboardCheck,
            headSha: pullRequest.head!.sha!,
            slug: slug,
            prNum: pullRequest.number!,
            stage: CiStage.genericTests,
            author: pullRequest.user!.login!,
            creationTime: 1000,
            jobs: {'Linux test': TaskStatus.waitingForBackfill},
          ),
        );
        firestore.putDocument(
          PresubmitJob.init(
            slug: slug,
            jobName: 'Linux test',
            checkRunId: dashboardCheck.id!,
            creationTime: 1000,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: slug,
            sha: pullRequest.head!.sha!,
            branch: 'main',
          ),
          guardCheckRunId: dashboardCheck.id,
          stage: CiStage.genericTests,
          checkSuiteId: null,
          pullRequestNumber: pullRequest.number,
        );
        final failedBuild = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.FAILURE,
          tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(failedBuild, userData),
          ),
          isTrue,
        );
        verify(mockGithubChecksUtil.allCheckRuns(any, slug, 2)).called(1);
        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            slug,
            argThat(
              isA<CheckRun>().having(
                (c) => c.name,
                'name',
                Config.kPresubmitCheckName,
              ),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.actionRequired,
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
            actions: anyNamed('actions'),
          ),
        ).called(1);
      },
    );

    test(
      'logs warning and skips GitHub calls when both checkSuiteIds are null',
      () async {
        final pullRequest = generatePullRequest(repo: 'packages');
        final slug = pullRequest.base!.repo!.slug();
        final dashboardCheckWithoutSuite = CheckRun.fromJson({
          'id': 1234,
          'name': Config.kDashboardCheckName,
          'status': 'in_progress',
          'started_at': '2026-01-01T00:00:00Z',
          'head_sha': pullRequest.head!.sha!,
          'check_suite': {'id': null},
        });

        firestore.putDocument(
          PresubmitGuard(
            checkRun: dashboardCheckWithoutSuite,
            headSha: pullRequest.head!.sha!,
            slug: slug,
            prNum: pullRequest.number!,
            stage: CiStage.genericTests,
            author: pullRequest.user!.login!,
            creationTime: 1000,
            jobs: {'Linux test': TaskStatus.waitingForBackfill},
          ),
        );
        firestore.putDocument(
          PresubmitJob.init(
            slug: slug,
            jobName: 'Linux test',
            checkRunId: dashboardCheckWithoutSuite.id!,
            creationTime: 1000,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: slug,
            sha: pullRequest.head!.sha!,
            branch: 'main',
          ),
          guardCheckRunId: dashboardCheckWithoutSuite.id,
          stage: CiStage.genericTests,
          checkSuiteId: null,
          pullRequestNumber: pullRequest.number,
        );
        final failedBuild = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.FAILURE,
          tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(failedBuild, userData),
          ),
          isTrue,
        );
        verifyZeroInteractions(mockGithubChecksUtil);
        expect(
          log,
          bufferedLoggerOf(
            containsOnce(
              logThat(
                severity: atLeastWarning,
                message: contains('Missing checkSuiteId'),
              ),
            ),
          ),
        );
      },
    );

    test(
      'logs warning when Presubmit check run is missing on success',
      () async {
        final pullRequest = generatePullRequest(repo: 'packages');
        final slug = pullRequest.base!.repo!.slug();
        final dashboardCheck = generateCheckRun(
          1234,
          name: Config.kDashboardCheckName,
          checkSuite: 2,
        );

        when(
          mockGithubChecksUtil.allCheckRuns(any, any, 2),
        ).thenAnswer((_) async => {Config.kDashboardCheckName: dashboardCheck});

        firestore.putDocument(
          PresubmitGuard(
            checkRun: dashboardCheck,
            headSha: pullRequest.head!.sha!,
            slug: slug,
            prNum: pullRequest.number!,
            stage: CiStage.genericTests,
            author: pullRequest.user!.login!,
            creationTime: 1000,
            jobs: {'Linux test': TaskStatus.waitingForBackfill},
          ),
        );
        firestore.putDocument(
          PresubmitJob.init(
            slug: slug,
            jobName: 'Linux test',
            checkRunId: dashboardCheck.id!,
            creationTime: 1000,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: slug,
            sha: pullRequest.head!.sha!,
            branch: 'main',
          ),
          guardCheckRunId: dashboardCheck.id,
          stage: CiStage.genericTests,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );
        final build = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.SUCCESS,
          tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(build, userData),
          ),
          isTrue,
        );
        expect(
          log,
          bufferedLoggerOf(
            containsOnce(
              logThat(
                severity: atLeastWarning,
                message: contains(Config.kPresubmitCheckName),
              ),
            ),
          ),
        );
      },
    );

    test(
      'unlocks Merge Queue Guard, Dashboard Checks, and Presubmit for legacy guard with check_run_guard',
      () async {
        final pullRequest = generatePullRequest();
        final dashboardChecksRun = generateCheckRun(
          1111,
          name: Config.kDashboardCheckName,
          startedAt: DateTime.now(),
        );
        final mergeQueueGuard = generateCheckRun(
          2222,
          name: Config.kMergeQueueLockName,
          startedAt: DateTime.now(),
        );
        final presubmitCheckRun = generateCheckRun(
          3333,
          name: Config.kPresubmitCheckName,
          checkSuite: 2,
          startedAt: DateTime.now(),
        );

        when(mockGithubChecksUtil.allCheckRuns(any, any, 2)).thenAnswer(
          (_) async => {
            Config.kDashboardCheckName: dashboardChecksRun,
            Config.kMergeQueueLockName: mergeQueueGuard,
            Config.kPresubmitCheckName: presubmitCheckRun,
          },
        );

        final guard = PresubmitGuard(
          checkRun: dashboardChecksRun,
          checkRunGuard: mergeQueueGuard,
          headSha: pullRequest.head!.sha!,
          slug: pullRequest.base!.repo!.slug(),
          prNum: pullRequest.number!,
          stage: CiStage.genericTests,
          author: pullRequest.user!.login!,
          creationTime: DateTime.now().millisecondsSinceEpoch,
          jobs: {'Linux test': TaskStatus.waitingForBackfill},
        );
        firestore.putDocument(guard);

        firestore.putDocument(
          PresubmitJob.init(
            slug: pullRequest.base!.repo!.slug(),
            jobName: 'Linux test',
            checkRunId: dashboardChecksRun.id!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: pullRequest.base!.repo!.slug(),
            sha: pullRequest.head!.sha!,
            branch: 'main',
          ),
          guardCheckRunId: dashboardChecksRun.id,
          stage: CiStage.genericTests,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );

        final build = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.SUCCESS,
          tags: [
            bbv2.StringPair(key: 'current_attempt', value: '1'),
            bbv2.StringPair(
              key: 'buildset',
              value: 'sha/git/${pullRequest.head!.sha!}',
            ),
          ],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(build, userData),
          ),
          isTrue,
        );

        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            pullRequest.base!.repo!.slug(),
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', mergeQueueGuard.id)
                  .having((c) => c.name, 'name', Config.kMergeQueueLockName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.success,
          ),
        ).called(1);

        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            pullRequest.base!.repo!.slug(),
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', dashboardChecksRun.id)
                  .having((c) => c.name, 'name', Config.kDashboardCheckName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.success,
          ),
        ).called(1);

        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            pullRequest.base!.repo!.slug(),
            argThat(
              isA<CheckRun>()
                  .having((c) => c.id, 'id', presubmitCheckRun.id)
                  .having((c) => c.name, 'name', Config.kPresubmitCheckName),
            ),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.success,
          ),
        ).called(1);
      },
    );

    test(
      'propagates errors when unlocking legacy Dashboard Checks check run fails',
      () async {
        final pullRequest = generatePullRequest();
        final dashboardChecksRun = generateCheckRun(
          1111,
          name: Config.kDashboardCheckName,
          startedAt: DateTime.now(),
        );
        final mergeQueueGuard = generateCheckRun(
          2222,
          name: Config.kMergeQueueLockName,
          startedAt: DateTime.now(),
        );

        firestore.putDocument(
          PresubmitGuard(
            checkRun: dashboardChecksRun,
            checkRunGuard: mergeQueueGuard,
            headSha: pullRequest.head!.sha!,
            slug: pullRequest.base!.repo!.slug(),
            prNum: pullRequest.number!,
            stage: CiStage.genericTests,
            author: pullRequest.user!.login!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
            jobs: {'Linux test': TaskStatus.waitingForBackfill},
          ),
        );
        firestore.putDocument(
          PresubmitJob.init(
            slug: pullRequest.base!.repo!.slug(),
            jobName: 'Linux test',
            checkRunId: dashboardChecksRun.id!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
          ),
        );

        when(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            argThat(isA<CheckRun>().having((c) => c.id, 'id', 1111)),
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
          ),
        ).thenThrow(Exception('legacy check run update failed'));

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: pullRequest.base!.repo!.slug(),
            sha: pullRequest.head!.sha!,
            branch: 'main',
          ),
          guardCheckRunId: dashboardChecksRun.id,
          stage: CiStage.genericTests,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );
        final build = generateBbv2Build(
          Int64(1),
          name: 'Linux test',
          status: bbv2.Status.SUCCESS,
          tags: [
            bbv2.StringPair(key: 'current_attempt', value: '1'),
            bbv2.StringPair(
              key: 'buildset',
              value: 'sha/git/${pullRequest.head!.sha!}',
            ),
          ],
        );

        await expectLater(
          service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(build, userData),
          ),
          throwsA(isA<Exception>()),
        );
      },
    );

    test('handles missing checkSuiteId without throwing', () async {
      final pullRequest = generatePullRequest();

      final mergeQueueGuard = CheckRun.fromJson({
        'id': 2222,
        'name': Config.kMergeQueueLockName,
        'head_sha': pullRequest.head!.sha!,
        'started_at': DateTime.now().toIso8601String(),
        'check_suite': <String, Object?>{},
      });

      firestore.putDocument(
        PresubmitGuard(
          checkRun: mergeQueueGuard,
          headSha: pullRequest.head!.sha!,
          slug: pullRequest.base!.repo!.slug(),
          prNum: pullRequest.number!,
          stage: CiStage.genericTests,
          author: pullRequest.user!.login!,
          creationTime: DateTime.now().millisecondsSinceEpoch,
          jobs: {'Linux test': TaskStatus.waitingForBackfill},
        ),
      );
      firestore.putDocument(
        PresubmitJob.init(
          slug: pullRequest.base!.repo!.slug(),
          jobName: 'Linux test',
          checkRunId: mergeQueueGuard.id!,
          creationTime: DateTime.now().millisecondsSinceEpoch,
        ),
      );

      final userData = PresubmitUserData(
        commit: CommitRef(
          slug: pullRequest.base!.repo!.slug(),
          sha: pullRequest.head!.sha!,
          branch: 'main',
        ),
        guardCheckRunId: mergeQueueGuard.id,
        stage: CiStage.genericTests,
        checkSuiteId: null,
        pullRequestNumber: pullRequest.number,
      );
      final build = generateBbv2Build(
        Int64(1),
        name: 'Linux test',
        status: bbv2.Status.FAILURE,
        tags: [
          bbv2.StringPair(key: 'current_attempt', value: '1'),
          bbv2.StringPair(key: 'author', value: pullRequest.user!.login!),
        ],
      );

      expect(
        await service.processBuildCompleted(
          PresubmitCompletedJob.fromBuild(build, userData),
        ),
        isTrue,
      );
      verifyZeroInteractions(mockGithubChecksUtil);
    });

    test(
      'preserves legacy Dashboard Checks and check_run_guard across engine to test stage transition',
      () async {
        final ciYamlFetcher = FakeCiYamlFetcher()
          ..setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
        final fakeLuciBuildService = _CapturingFakeLuciBuildService();
        final realScheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: CacheService.inMemory(),
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: FakeGetFilesChanged.inconclusive(),
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: fakeLuciBuildService,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: BigQueryService.forTesting(
            MockTabledataResource(),
            MockJobsResource(),
          ),
        );
        service = createService(schedulerOverride: realScheduler);

        final pullRequest = generatePullRequest();
        final dashboardChecksRun = generateCheckRun(
          1111,
          name: Config.kDashboardCheckName,
        );
        final mergeQueueGuard = generateCheckRun(
          2222,
          name: Config.kMergeQueueLockName,
        );

        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          checks: [dashboardChecksRun, mergeQueueGuard],
          pullRequest: pullRequest,
        );

        firestore.putDocument(
          PresubmitGuard(
            checkRun: dashboardChecksRun,
            checkRunGuard: mergeQueueGuard,
            headSha: pullRequest.head!.sha!,
            slug: pullRequest.base!.repo!.slug(),
            prNum: pullRequest.number!,
            stage: CiStage.fusionEngineBuild,
            author: pullRequest.user!.login!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
            jobs: {'Linux engine_build': TaskStatus.waitingForBackfill},
          ),
        );
        firestore.putDocument(
          PresubmitJob.init(
            slug: pullRequest.base!.repo!.slug(),
            jobName: 'Linux engine_build',
            checkRunId: dashboardChecksRun.id!,
            creationTime: DateTime.now().millisecondsSinceEpoch,
          ),
        );

        final userData = PresubmitUserData(
          commit: CommitRef(
            slug: pullRequest.base!.repo!.slug(),
            sha: pullRequest.head!.sha!,
            branch: pullRequest.head!.ref!,
          ),
          guardCheckRunId: dashboardChecksRun.id,
          stage: CiStage.fusionEngineBuild,
          checkSuiteId: 2,
          pullRequestNumber: pullRequest.number,
        );

        final build = generateBbv2Build(
          Int64(1),
          name: 'Linux engine_build',
          tags: [
            bbv2.StringPair(key: 'current_attempt', value: '1'),
            bbv2.StringPair(
              key: 'buildset',
              value: 'sha/git/${pullRequest.head!.sha!}',
            ),
          ],
        );

        expect(
          await service.processBuildCompleted(
            PresubmitCompletedJob.fromBuild(build, userData),
          ),
          isTrue,
        );

        expect(fakeLuciBuildService.stage, CiStage.fusionTests);
        expect(fakeLuciBuildService.dashboardChecks?.id, dashboardChecksRun.id);
        expect(fakeLuciBuildService.mergeQueueGuard?.id, mergeQueueGuard.id);

        final guards = await firestore.query(PresubmitGuard.collectionId, {});
        final testGuard = guards
            .map(PresubmitGuard.fromDocument)
            .firstWhere((g) => g.stage == CiStage.fusionTests);
        expect(testGuard.checkRunId, dashboardChecksRun.id);
        expect(testGuard.checkRun.id, dashboardChecksRun.id);
        expect(testGuard.checkRunGuard?.id, mergeQueueGuard.id);
        expect(testGuard.hasLegacyCheckRunGuard, isTrue);
      },
    );
  });
}

final class _CapturingFakeLuciBuildService extends Fake
    implements LuciBuildService {
  List<Target> scheduledTryBuilds = [];
  EngineArtifacts? engineArtifacts;
  PullRequest? pullRequest;
  CheckRun? dashboardChecks;
  CheckRun? mergeQueueGuard;
  CiStage? stage;

  @override
  Future<List<Target>> scheduleTryBuilds({
    required List<Target> targets,
    required PullRequest pullRequest,
    required EngineArtifacts engineArtifacts,
    CheckRun? dashboardChecks,
    CheckRun? mergeQueueGuard,
    CiStage? stage,
  }) async {
    scheduledTryBuilds.addAll(targets);
    this.pullRequest = pullRequest;
    this.engineArtifacts = engineArtifacts;
    this.dashboardChecks = dashboardChecks;
    this.mergeQueueGuard = mergeQueueGuard;
    this.stage = stage;
    return targets;
  }
}

// Copyright 2025 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/model/ci_yaml/target.dart';
import 'package:cocoon_service/src/request_handlers/rerun_all_failed_jobs.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/luci_build_service/engine_artifacts.dart';
import 'package:github/github.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../src/request_handling/api_request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late RerunAllFailedJobs handler;
  late FakeConfig config;
  late MockLuciBuildService mockLuciBuildService;
  late FakeFirestoreService firestore;
  late ApiRequestHandlerTester tester;
  late TestScheduler scheduler;

  setUp(() {
    final clientContext = FakeClientContext();
    firestore = FakeFirestoreService();
    config = FakeConfig();
    final authContext = FakeAuthenticatedContext(
      clientContext: clientContext,
      email: 'user@google.com',
    );
    tester = ApiRequestHandlerTester(context: authContext);
    mockLuciBuildService = MockLuciBuildService();
    scheduler = TestScheduler(
      config: config,
      firestore: firestore,
      bigQuery: MockBigQueryService(),
    );
    handler = RerunAllFailedJobs(
      config: config,
      authenticationProvider: FakeDashboardAuthentication(
        clientContext: clientContext,
      ),
      scheduler: scheduler,
      luciBuildService: mockLuciBuildService,
      firestore: firestore,
    );
  });

  test('Re-run all failed jobs successful', () async {
    final checkRun = generateCheckRun(1, name: 'Guard');
    final guard = generatePresubmitGuard(
      checkRun: checkRun,
      jobs: {'Linux A': TaskStatus.failed, 'Linux B': TaskStatus.succeeded},
    );
    firestore.putDocument(guard);

    final pullRequest = generatePullRequest(headSha: guard.commitSha);
    scheduler.pullRequest = pullRequest;
    await PrCheckRuns.initializeDocument(
      firestoreService: firestore,
      pullRequest: pullRequest,
      checks: [
        generateCheckRun(guard.checkRunId, name: Config.kDashboardCheckName),
      ],
    );

    final failedCheck = PresubmitJob(
      slug: Config.flutterSlug,
      checkRunId: 1,
      jobName: 'Linux A',
      status: TaskStatus.failed,
      attemptNumber: 1,
      creationTime: 1,
      buildNumber: 456,
    );
    firestore.putDocument(failedCheck);

    final targetA = generateTarget(1, name: 'Linux A');
    final targetB = generateTarget(2, name: 'Linux B');
    scheduler.targets = [targetA, targetB];
    scheduler.engineArtifacts = const EngineArtifacts.noFrameworkTests(
      reason: '',
    );

    when(
      mockLuciBuildService.reScheduleTryBuilds(
        targets: anyNamed('targets'),
        pullRequest: anyNamed('pullRequest'),
        engineArtifacts: anyNamed('engineArtifacts'),
        dashboardChecks: anyNamed('dashboardChecks'),
        stage: anyNamed('stage'),
      ),
    ).thenAnswer((_) async => []);

    tester.requestData = {
      'owner': 'flutter',
      'repo': 'flutter',
      'pr': pullRequest.number!,
    };

    final response = await tester.post(handler);
    expect(response.statusCode, HttpStatus.ok);

    verify(
      mockLuciBuildService.reScheduleTryBuilds(
        targets: argThat(containsPair(targetA, 2), named: 'targets'),
        pullRequest: anyNamed('pullRequest'),
        engineArtifacts: anyNamed('engineArtifacts'),
        dashboardChecks: anyNamed('dashboardChecks'),
        stage: anyNamed('stage'),
      ),
    ).called(1);

    final updatedGuard = PresubmitGuard.fromDocument(
      await firestore.getDocument(guard.name!),
    );
    expect(updatedGuard.jobs['Linux A'], TaskStatus.waitingForBackfill);
  });

  test('Re-run all failed jobs successful with default owner/repo', () async {
    final checkRun = generateCheckRun(1, name: 'Guard');
    final guard = generatePresubmitGuard(
      checkRun: checkRun,
      jobs: {'Linux A': TaskStatus.failed},
    );
    firestore.putDocument(guard);

    final pullRequest = generatePullRequest(headSha: guard.commitSha);
    scheduler.pullRequest = pullRequest;
    await PrCheckRuns.initializeDocument(
      firestoreService: firestore,
      pullRequest: pullRequest,
      checks: [
        generateCheckRun(guard.checkRunId, name: Config.kDashboardCheckName),
      ],
    );

    final failedCheck = PresubmitJob(
      slug: Config.flutterSlug,
      checkRunId: 1,
      jobName: 'Linux A',
      status: TaskStatus.failed,
      attemptNumber: 1,
      creationTime: 1,
      buildNumber: 456,
    );
    firestore.putDocument(failedCheck);

    final targetA = generateTarget(1, name: 'Linux A');
    scheduler.targets = [targetA];
    scheduler.engineArtifacts = const EngineArtifacts.noFrameworkTests(
      reason: '',
    );

    when(
      mockLuciBuildService.reScheduleTryBuilds(
        targets: anyNamed('targets'),
        pullRequest: anyNamed('pullRequest'),
        engineArtifacts: anyNamed('engineArtifacts'),
        dashboardChecks: anyNamed('dashboardChecks'),
        stage: anyNamed('stage'),
      ),
    ).thenAnswer((_) async => []);

    tester.requestData = {'pr': pullRequest.number!};

    final response = await tester.post(handler);
    expect(response.statusCode, HttpStatus.ok);
  });

  test('Re-run all failed jobs - bad request', () async {
    final checkRun = generateCheckRun(1, name: 'Guard');
    final guard = generatePresubmitGuard(
      checkRun: checkRun,
      jobs: {'Linux A': TaskStatus.succeeded},
    );
    firestore.putDocument(guard);

    final pullRequest = generatePullRequest(headSha: guard.commitSha);
    scheduler.pullRequest = pullRequest;
    await PrCheckRuns.initializeDocument(
      firestoreService: firestore,
      pullRequest: pullRequest,
      checks: [
        generateCheckRun(guard.checkRunId, name: Config.kDashboardCheckName),
      ],
    );

    tester.requestData = {
      'owner': 'flutter',
      'repo': 'flutter',
      'pr': guard.prNum,
    };

    await expectLater(
      tester.post(handler),
      throwsA(isA<BadRequestException>()),
    );
  });

  // Regression test: a second PR at the same head SHA overwrote the
  // PrCheckRuns entry, so the re-run scheduled refs/pull/<other>/head.
  test('Re-run all failed jobs fails when stored PR differs', () async {
    final guard = generatePresubmitGuard(
      checkRun: generateCheckRun(1, name: 'Guard'),
      jobs: {'Linux A': TaskStatus.failed},
    );
    firestore.putDocument(guard);
    firestore.putDocument(
      PresubmitJob(
        slug: Config.flutterSlug,
        checkRunId: 1,
        jobName: 'Linux A',
        status: TaskStatus.failed,
        attemptNumber: 1,
        creationTime: 1,
        buildNumber: 456,
      ),
    );
    scheduler.targets = [generateTarget(1, name: 'Linux A')];
    scheduler.engineArtifacts = const EngineArtifacts.noFrameworkTests(
      reason: '',
    );

    await PrCheckRuns.initializeDocument(
      firestoreService: firestore,
      pullRequest: generatePullRequest(
        number: guard.prNum + 1,
        headSha: guard.commitSha,
      ),
      checks: [
        generateCheckRun(guard.checkRunId, name: Config.kDashboardCheckName),
      ],
    );

    tester.requestData = {
      'owner': 'flutter',
      'repo': 'flutter',
      'pr': guard.prNum,
    };

    await expectLater(
      tester.post(handler),
      throwsA(isA<BadRequestException>()),
    );

    verifyNever(
      mockLuciBuildService.reScheduleTryBuilds(
        targets: anyNamed('targets'),
        pullRequest: anyNamed('pullRequest'),
        engineArtifacts: anyNamed('engineArtifacts'),
        dashboardChecks: anyNamed('dashboardChecks'),
        stage: anyNamed('stage'),
      ),
    );

    final unchanged = PresubmitGuard.fromDocument(
      await firestore.getDocument(guard.name!),
    );
    expect(unchanged.jobs['Linux A'], TaskStatus.failed);
  });

  test(
    'Re-run all failed jobs uses Merge Queue Guard when guard has no check_run_guard',
    () async {
      final checkRun = generateCheckRun(1, name: Config.kMergeQueueLockName);
      final guard = generatePresubmitGuard(
        checkRun: checkRun,
        jobs: {'Linux A': TaskStatus.failed},
      );
      firestore.putDocument(guard);

      final pullRequest = generatePullRequest(headSha: guard.commitSha);
      scheduler.pullRequest = pullRequest;
      await PrCheckRuns.initializeDocument(
        firestoreService: firestore,
        pullRequest: pullRequest,
        checks: [
          generateCheckRun(guard.checkRunId, name: Config.kMergeQueueLockName),
        ],
      );

      firestore.putDocument(
        PresubmitJob(
          slug: Config.flutterSlug,
          checkRunId: 1,
          jobName: 'Linux A',
          status: TaskStatus.failed,
          attemptNumber: 1,
          creationTime: 1,
          buildNumber: 456,
        ),
      );

      final targetA = generateTarget(1, name: 'Linux A');
      scheduler.targets = [targetA];
      scheduler.engineArtifacts = const EngineArtifacts.noFrameworkTests(
        reason: '',
      );

      when(
        mockLuciBuildService.reScheduleTryBuilds(
          targets: anyNamed('targets'),
          pullRequest: anyNamed('pullRequest'),
          engineArtifacts: anyNamed('engineArtifacts'),
          dashboardChecks: anyNamed('dashboardChecks'),
          mergeQueueGuard: anyNamed('mergeQueueGuard'),
          stage: anyNamed('stage'),
        ),
      ).thenAnswer((_) async => []);

      tester.requestData = {
        'owner': 'flutter',
        'repo': 'flutter',
        'pr': guard.prNum,
      };

      final response = await tester.post(handler);
      expect(response.statusCode, 200);

      verify(
        mockLuciBuildService.reScheduleTryBuilds(
          targets: argThat(containsPair(targetA, 2), named: 'targets'),
          pullRequest: anyNamed('pullRequest'),
          engineArtifacts: anyNamed('engineArtifacts'),
          dashboardChecks: null,
          mergeQueueGuard: argThat(
            isA<CheckRun>().having((c) => c.id, 'id', checkRun.id),
            named: 'mergeQueueGuard',
          ),
          stage: anyNamed('stage'),
        ),
      ).called(1);
    },
  );

  test(
    'Re-run all failed jobs uses legacy Dashboard Checks PrCheckRuns key when check_run_guard is present',
    () async {
      final checkRun = generateCheckRun(1, name: Config.kDashboardCheckName);
      final guardCheckRun = generateCheckRun(
        2,
        name: Config.kMergeQueueLockName,
      );
      final guard = generatePresubmitGuard(
        checkRun: checkRun,
        checkRunGuard: guardCheckRun,
        jobs: {'Linux A': TaskStatus.failed},
      );
      firestore.putDocument(guard);

      final pullRequest = generatePullRequest(headSha: guard.commitSha);
      scheduler.pullRequest = pullRequest;
      await PrCheckRuns.initializeDocument(
        firestoreService: firestore,
        pullRequest: pullRequest,
        checks: [
          generateCheckRun(guard.checkRunId, name: Config.kDashboardCheckName),
        ],
      );

      firestore.putDocument(
        PresubmitJob(
          slug: Config.flutterSlug,
          checkRunId: 1,
          jobName: 'Linux A',
          status: TaskStatus.failed,
          attemptNumber: 1,
          creationTime: 1,
          buildNumber: 456,
        ),
      );

      final targetA = generateTarget(1, name: 'Linux A');
      scheduler.targets = [targetA];
      scheduler.engineArtifacts = const EngineArtifacts.noFrameworkTests(
        reason: '',
      );

      when(
        mockLuciBuildService.reScheduleTryBuilds(
          targets: anyNamed('targets'),
          pullRequest: anyNamed('pullRequest'),
          engineArtifacts: anyNamed('engineArtifacts'),
          dashboardChecks: anyNamed('dashboardChecks'),
          mergeQueueGuard: anyNamed('mergeQueueGuard'),
          stage: anyNamed('stage'),
        ),
      ).thenAnswer((_) async => []);

      tester.requestData = {
        'owner': 'flutter',
        'repo': 'flutter',
        'pr': guard.prNum,
      };

      final response = await tester.post(handler);
      expect(response.statusCode, 200);

      verify(
        mockLuciBuildService.reScheduleTryBuilds(
          targets: argThat(containsPair(targetA, 2), named: 'targets'),
          pullRequest: anyNamed('pullRequest'),
          engineArtifacts: anyNamed('engineArtifacts'),
          dashboardChecks: argThat(
            isA<CheckRun>().having((c) => c.id, 'id', checkRun.id),
            named: 'dashboardChecks',
          ),
          mergeQueueGuard: argThat(
            isA<CheckRun>().having((c) => c.id, 'id', guardCheckRun.id),
            named: 'mergeQueueGuard',
          ),
          stage: anyNamed('stage'),
        ),
      ).called(1);
    },
  );
}

class TestScheduler extends FakeScheduler {
  TestScheduler({
    required super.config,
    required super.firestore,
    required super.bigQuery,
  });

  PullRequest? pullRequest;
  @override
  Future<PullRequest?> findPullRequestCached(
    int checkRunId,
    String checkRunName,
    RepositorySlug slug,
    String headSha,
    int checkSuiteId,
  ) async => pullRequest;

  List<Target>? targets;
  EngineArtifacts? engineArtifacts;
  @override
  Future<(List<Target>, EngineArtifacts)> getAllTargetsForPullRequest(
    RepositorySlug slug,
    PullRequest pullRequest,
  ) async => (targets!, engineArtifacts!);
}

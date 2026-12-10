// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/model/commit_ref.dart';
import 'package:cocoon_service/src/model/common/presubmit_completed_check.dart';
import 'package:cocoon_service/src/model/luci/pubsub_message.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/request_handling/http_io.dart';
import 'package:cocoon_service/src/service/luci_build_service/build_tags.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart' as github;
import 'package:github/github.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../src/request_handling/subscription_tester.dart';

void main() {
  useTestLoggerPerTest();

  late PresubmitLuciSubscription handler;
  late FakeConfig config;
  late MockGitHub mockGitHubClient;
  late FakeHttpRequest request;
  late SubscriptionTester tester;
  late MockRepositoriesService mockRepositoriesService;
  late MockGithubChecksService mockGithubChecksService;
  late MockLuciBuildService mockLuciBuildService;
  late FakeCiYamlFetcher ciYamlFetcher;
  late MockPresubmitBuildCompletionService mockPresubmitBuildCompletionService;
  late FakeFirestoreService firestore;
  late FakePubSub pubSub;
  late FakeBuildBucketClient buildBucketClient;

  setUp(() async {
    firestore = FakeFirestoreService();
    pubSub = FakePubSub();

    config = FakeConfig();
    mockLuciBuildService = MockLuciBuildService();
    mockGithubChecksService = MockGithubChecksService();
    mockPresubmitBuildCompletionService = MockPresubmitBuildCompletionService();

    ciYamlFetcher = FakeCiYamlFetcher(
      ciYaml: examplePresubmitRescheduleFusionConfig,
    );

    buildBucketClient = FakeBuildBucketClient();
    handler = PresubmitLuciSubscription(
      cache: CacheService.inMemory(),
      config: config,
      luciBuildService: FakeLuciBuildService(
        config: config,
        firestore: firestore,
        buildBucketClient: buildBucketClient,
      ),
      githubChecksService: mockGithubChecksService,
      authProvider: FakeDashboardAuthentication(),
      presubmitBuildCompletionService: mockPresubmitBuildCompletionService,
      ciYamlFetcher: ciYamlFetcher,
      firestore: firestore,
      pubsub: pubSub,
    );
    request = FakeHttpRequest();

    tester = SubscriptionTester(request: request);

    mockGitHubClient = MockGitHub();
    mockRepositoriesService = MockRepositoriesService();
    when(mockGitHubClient.repositories).thenReturn(mockRepositoriesService);
    config.githubClient = mockGitHubClient;
  });

  test('In merge queue update check status', () async {
    when(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
      ),
    ).thenAnswer((_) async => true);

    when(
      mockGithubChecksService.conclusionForResult(any),
    ).thenAnswer((_) => github.CheckRunConclusion.empty);
    when(
      mockPresubmitBuildCompletionService.processBuildCompleted(any),
    ).thenAnswer((_) async => true);

    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.SUCCESS,
      builder: 'Linux Host Engine',
      extraTags: [InMergeQueueBuildTag().toStringPair()],
      userData: PresubmitUserData(
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'cocoon'),
        ),
        checkRunId: 1,
        checkSuiteId: 2,
      ),
    );

    await tester.post(handler);
    verify(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
      ),
    ).called(1);

    verify(
      mockPresubmitBuildCompletionService.processBuildCompleted(any),
    ).called(1);
  });

  test(
    'In merge queue, update check status when task failed but need to reschedule',
    () async {
      when(
        mockGithubChecksService.updateCheckStatus(
          build: anyNamed('build'),
          checkRunId: anyNamed('checkRunId'),
          luciBuildService: anyNamed('luciBuildService'),
          slug: anyNamed('slug'),
          rescheduled: true,
        ),
      ).thenAnswer((_) async => true);

      tester.message = createPushMessage(
        Int64(1),
        status: bbv2.Status.FAILURE,
        builder: 'Linux presubmit_max_attempts=2',
        extraTags: [InMergeQueueBuildTag().toStringPair()],
        userData: PresubmitUserData(
          commit: CommitRef(
            sha: 'abc',
            branch: 'master',
            slug: RepositorySlug('flutter', 'flutter'),
          ),
          checkRunId: 1,
          checkSuiteId: 2,
        ),
      );
      await tester.post(handler);

      verify(
        mockGithubChecksService.updateCheckStatus(
          build: anyNamed('build'),
          checkRunId: anyNamed('checkRunId'),
          luciBuildService: anyNamed('luciBuildService'),
          slug: anyNamed('slug'),
          rescheduled: true,
        ),
      ).called(1);
      verifyNever(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      );
    },
  );

  test('In merge queue build rescheduled', () async {
    when(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        rescheduled: true,
      ),
    ).thenAnswer((_) async => true);
    when(
      mockLuciBuildService.getBuildById(any, buildMask: anyNamed('buildMask')),
    ).thenAnswer((_) async => bbv2.Build(summaryMarkdown: 'test summary'));

    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.INFRA_FAILURE,
      builder: 'Linux A',
      userData: PresubmitUserData(
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'flutter'),
        ),
        checkRunId: 1,
        checkSuiteId: 2,
      ),
      // Merge queue should get extra requeues by default, even without presubmit_max_attempts > 1.
      extraTags: [InMergeQueueBuildTag().toStringPair()],
    );

    when(
      mockLuciBuildService.reschedulePresubmitBuild(
        build: anyNamed('build'),
        builderName: anyNamed('builderName'),
        nextAttempt: anyNamed('nextAttempt'),
        userData: anyNamed('userData'),
      ),
    ).thenAnswer(
      (_) async => bbv2.Build(
        id: Int64(8905920700440101120),
        builder: bbv2.BuilderID(
          bucket: 'luci.flutter.prod',
          project: 'flutter',
          builder: 'Linux B',
        ),
      ),
    );

    /// Create a handler using the mock LuciBuildService instead of the fake.
    final luciHandler = PresubmitLuciSubscription(
      cache: CacheService.inMemory(),
      config: config,
      luciBuildService: mockLuciBuildService,
      githubChecksService: mockGithubChecksService,
      authProvider: FakeDashboardAuthentication(),
      presubmitBuildCompletionService: mockPresubmitBuildCompletionService,
      ciYamlFetcher: ciYamlFetcher,
      firestore: firestore,
    );

    await tester.post(luciHandler);
    verify(
      mockLuciBuildService.reschedulePresubmitBuild(
        build: anyNamed('build'),
        builderName: 'Linux A',
        nextAttempt: 2,
        userData: anyNamed('userData'),
      ),
    ).called(1);
    verify(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        rescheduled: true,
      ),
    ).called(1);
    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));
  });

  test(
    'In merge queue, build not rescheduled if not found in ciYaml list.',
    () async {
      when(
        mockGithubChecksService.updateCheckStatus(
          build: anyNamed('build'),
          checkRunId: anyNamed('checkRunId'),
          luciBuildService: anyNamed('luciBuildService'),
          slug: anyNamed('slug'),
          rescheduled: false,
        ),
      ).thenAnswer((_) async => true);

      when(
        mockGithubChecksService.conclusionForResult(any),
      ).thenAnswer((_) => github.CheckRunConclusion.empty);
      when(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      ).thenAnswer((_) async => true);

      final userData = PresubmitUserData(
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'flutter'),
        ),
        checkRunId: 1,
        checkSuiteId: 2,
      );

      tester.message = createPushMessage(
        Int64(1),
        status: bbv2.Status.FAILURE,
        builder: 'Linux C',
        extraTags: [InMergeQueueBuildTag().toStringPair()],
        userData: userData,
      );

      final buildsPubSub = createBuild(
        Int64(1),
        status: bbv2.Status.FAILURE,
        builder: 'Linux C',
      );

      await tester.post(handler);
      verifyNever(
        mockLuciBuildService.reschedulePresubmitBuild(
          build: buildsPubSub.build,
          builderName: 'Linux C',
          userData: userData,
          nextAttempt: 1,
        ),
      );
      verify(
        mockGithubChecksService.updateCheckStatus(
          build: anyNamed('build'),
          checkRunId: anyNamed('checkRunId'),
          luciBuildService: anyNamed('luciBuildService'),
          slug: anyNamed('slug'),
          rescheduled: false,
        ),
      ).called(1);

      verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      ).called(1);
    },
  );

  test(
    'In merge queue, build not rescheduled if ci.yaml fails validation.',
    () async {
      when(
        mockGithubChecksService.updateCheckStatus(
          build: anyNamed('build'),
          checkRunId: anyNamed('checkRunId'),
          luciBuildService: anyNamed('luciBuildService'),
          slug: anyNamed('slug'),
          rescheduled: false,
        ),
      ).thenAnswer((_) async => true);

      when(
        mockGithubChecksService.conclusionForResult(any),
      ).thenAnswer((_) => github.CheckRunConclusion.empty);
      when(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      ).thenAnswer((_) async => true);

      final userData = PresubmitUserData(
        checkRunId: 1,
        checkSuiteId: 2,
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'flutter'),
        ),
      );
      tester.message = createPushMessage(
        Int64(1),
        status: bbv2.Status.FAILURE,
        builder: 'Linux C',
        extraTags: [InMergeQueueBuildTag().toStringPair()],
        userData: userData,
      );

      final buildsPubSub = createBuild(
        Int64(1),
        status: bbv2.Status.FAILURE,
        builder: 'Linux C',
      );

      await tester.post(handler);
      verifyNever(
        mockLuciBuildService.reschedulePresubmitBuild(
          build: buildsPubSub.build,
          builderName: 'Linux C',
          userData: userData,
          nextAttempt: 1,
        ),
      );
      verify(
        mockGithubChecksService.updateCheckStatus(
          build: anyNamed('build'),
          checkRunId: anyNamed('checkRunId'),
          luciBuildService: anyNamed('luciBuildService'),
          slug: anyNamed('slug'),
          rescheduled: false,
        ),
      ).called(1);
      verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      ).called(1);
    },
  );

  test('Pubsub rejected if branch is not enabled.', () async {
    final userData = PresubmitUserData(
      checkRunId: 1,
      checkSuiteId: 2,
      commit: CommitRef(
        sha: 'abc',
        branch: 'main',
        slug: RepositorySlug('flutter', 'flutter'),
      ),
    );
    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.FAILURE,
      builder: 'Linux C',
      userData: userData,
    );

    await expectLater(
      tester.post(handler),
      throwsA(
        isA<BadRequestException>().having(
          (e) => e.message,
          'message',
          contains('main is not enabled for this .ci.yaml'),
        ),
      ),
    );
  });

  test('In merge queue, build contains data from build_large_fields', () async {
    when(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        rescheduled: anyNamed('rescheduled'),
      ),
    ).thenAnswer((_) async => true);
    when(
      mockLuciBuildService.getBuildById(any, buildMask: anyNamed('buildMask')),
    ).thenAnswer((_) async => bbv2.Build(summaryMarkdown: 'test summary'));

    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.FAILURE,
      builder: 'Linux presubmit_max_attempts=2',
      extraTags: [InMergeQueueBuildTag().toStringPair()],
      userData: PresubmitUserData(
        checkRunId: 1,
        checkSuiteId: 2,
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'flutter'),
        ),
      ),
    );

    when(
      mockLuciBuildService.reschedulePresubmitBuild(
        build: captureAnyNamed('build'),
        builderName: anyNamed('builderName'),
        nextAttempt: anyNamed('nextAttempt'),
        userData: anyNamed('userData'),
      ),
    ).thenAnswer((_) async {
      return bbv2.Build(
        id: Int64(8905920700440101120),
        builder: bbv2.BuilderID(
          bucket: 'luci.flutter.prod',
          project: 'flutter',
          builder: 'Linux Coverage',
        ),
      );
    });

    /// Create a handler using the mock LuciBuildService instead of the fake.
    final luciHandler = PresubmitLuciSubscription(
      cache: CacheService.inMemory(),
      config: config,
      luciBuildService: mockLuciBuildService,
      githubChecksService: mockGithubChecksService,
      authProvider: FakeDashboardAuthentication(),
      presubmitBuildCompletionService: mockPresubmitBuildCompletionService,
      ciYamlFetcher: ciYamlFetcher,
      firestore: firestore,
    );

    await tester.post(luciHandler);

    final build =
        verify(
              mockLuciBuildService.reschedulePresubmitBuild(
                build: captureAnyNamed('build'),
                builderName: anyNamed('builderName'),
                nextAttempt: anyNamed('nextAttempt'),
                userData: anyNamed('userData'),
              ),
            ).captured[0]
            as bbv2.Build;

    // Check that the build.input.properties extracted from build_large_fields
    // contains the git_ref property encoded in the test data.
    expect(build.input.properties.fields, contains('git_ref'));
    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));
  });

  test('Close the MQ guard once presubmit completed', () async {
    when(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        rescheduled: anyNamed('rescheduled'),
      ),
    ).thenAnswer((_) async => true);

    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.SUCCESS,
      builder: 'Linux C',
      userData: PresubmitUserData(
        checkRunId: 1,
        checkSuiteId: 2,
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'flutter'),
        ),
      ),
    );

    when(
      mockGithubChecksService.conclusionForResult(bbv2.Status.SUCCESS),
    ).thenAnswer((_) => github.CheckRunConclusion.success);
    when(
      mockPresubmitBuildCompletionService.processBuildCompleted(any),
    ).thenAnswer((_) async => true);

    await tester.post(handler);

    final captured = verify(
      mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
    ).captured;
    expect(captured, hasLength(1));
    expect(
      captured[0],
      isA<PresubmitCompletedJob>()
          .having((e) => e.name, 'name', 'Linux C')
          .having((e) => e.sha, 'sha', 'abc')
          .having((e) => e.checkRunId, 'checkRunId', 1)
          .having((e) => e.status, 'status', TaskStatus.succeeded)
          .having((e) => e.checkSuiteId, 'checkSuiteId', 2)
          .having((e) => e.headBranch, 'headBranch', 'master'),
    );
  });

  test('In merge queue, requests when task failed and is suppressed', () async {
    final userData = PresubmitUserData(
      commit: CommitRef(
        sha: 'abc',
        branch: 'master',
        slug: RepositorySlug('flutter', 'flutter'),
      ),
      checkRunId: 1,
      checkSuiteId: 2,
    );

    // Setup Firestore
    firestore.putDocument(
      SuppressedTest(
          name: 'Linux A',
          repository: 'flutter/flutter',
          issueLink: 'https://github.com/flutter/flutter/issues/123',
          isSuppressed: true,
          createTimestamp: DateTime.now(),
        )
        ..name = firestore.resolveDocumentName(
          SuppressedTest.kCollectionId,
          'suppressed_1',
        ),
    );

    when(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        conclusionOverride: github.CheckRunConclusion.neutral,
        summaryPrepend: argThat(
          contains('marked as suppressed'),
          named: 'summaryPrepend',
        ),
      ),
    ).thenAnswer((_) async => true);

    when(
      mockPresubmitBuildCompletionService.processBuildCompleted(any),
    ).thenAnswer((_) async => true);

    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.FAILURE,
      builder: 'Linux A',
      extraTags: [
        InMergeQueueBuildTag().toStringPair(),
        CurrentAttemptBuildTag(attemptNumber: 4).toStringPair(),
      ],
      userData: userData,
    );

    await tester.post(handler);

    verify(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        conclusionOverride: github.CheckRunConclusion.neutral,
        summaryPrepend: argThat(
          contains('### ⚠️ Test failed but marked as suppressed on dashboard'),
          named: 'summaryPrepend',
        ),
      ),
    ).called(1);

    final captured = verify(
      mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
    ).captured;
    expect(captured, hasLength(1));
    expect(
      captured[0],
      isA<PresubmitCompletedJob>()
          .having((e) => e.status, 'status', TaskStatus.neutral)
          .having(
            (e) => e.summary,
            'summary',
            contains(
              '### ⚠️ Test failed but marked as suppressed on dashboard',
            ),
          ),
    );
  });

  test('Requests when unified check run failed and is suppressed', () async {
    final userData = PresubmitUserData(
      commit: CommitRef(
        sha: 'abc',
        branch: 'master',
        slug: RepositorySlug('flutter', 'flutter'),
      ),
      guardCheckRunId: 1,
      checkSuiteId: 2,
    );

    // Setup Firestore
    firestore.putDocument(
      SuppressedTest(
          name: 'Linux A',
          repository: 'flutter/flutter',
          issueLink: 'https://github.com/flutter/flutter/issues/123',
          isSuppressed: true,
          createTimestamp: DateTime.now(),
        )
        ..name = firestore.resolveDocumentName(
          SuppressedTest.kCollectionId,
          'suppressed_1',
        ),
    );

    buildBucketClient.getBuildResponse = Future.value(
      bbv2.Build()
        ..id = Int64(1)
        ..builder = (bbv2.BuilderID()..builder = 'Linux A')
        ..status = bbv2.Status.FAILURE
        ..summaryMarkdown = 'test summary',
    );

    when(
      mockPresubmitBuildCompletionService.processBuildCompleted(any),
    ).thenAnswer((_) async => true);

    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.FAILURE,
      builder: 'Linux A',
      userData: userData,
    );

    await tester.post(handler);

    verifyNever(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        conclusionOverride: anyNamed('conclusionOverride'),
        summaryPrepend: anyNamed('summaryPrepend'),
      ),
    );

    final captured = verify(
      mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
    ).captured;
    expect(captured, hasLength(1));
    expect(
      captured[0],
      isA<PresubmitCompletedJob>()
          .having((e) => e.status, 'status', TaskStatus.neutral)
          .having(
            (e) => e.summary,
            'summary',
            contains(
              '### ⚠️ Test failed but marked as suppressed on dashboard',
            ),
          ),
    );
  });

  test(
    'Requests when unified check run failed and is NOT suppressed',
    () async {
      final userData = PresubmitUserData(
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'flutter'),
        ),
        guardCheckRunId: 1,
        checkSuiteId: 2,
      );

      buildBucketClient.getBuildResponse = Future.value(
        bbv2.Build()
          ..id = Int64(1)
          ..builder = (bbv2.BuilderID()..builder = 'Linux A')
          ..status = bbv2.Status.FAILURE
          ..summaryMarkdown = 'test summary',
      );

      when(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      ).thenAnswer((_) async => true);

      tester.message = createPushMessage(
        Int64(1),
        status: bbv2.Status.FAILURE,
        builder: 'Linux A',
        userData: userData,
      );

      await tester.post(handler);

      verifyNever(
        mockGithubChecksService.updateCheckStatus(
          build: anyNamed('build'),
          checkRunId: anyNamed('checkRunId'),
          luciBuildService: anyNamed('luciBuildService'),
          slug: anyNamed('slug'),
          conclusionOverride: anyNamed('conclusionOverride'),
          summaryPrepend: anyNamed('summaryPrepend'),
        ),
      );

      final captured = verify(
        mockPresubmitBuildCompletionService.processBuildCompleted(captureAny),
      ).captured;
      expect(captured, hasLength(1));
      expect(
        captured[0],
        isA<PresubmitCompletedJob>()
            .having((e) => e.status, 'status', TaskStatus.failed)
            .having(
              (e) => e.summary,
              'summary',
              isNot(contains('marked as suppressed')),
            ),
      );
    },
  );

  test('In Merge Queue suppression check skipped when rescheduled', () async {
    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.FAILURE,
      builder: 'Linux presubmit_max_attempts=2',
      extraTags: [InMergeQueueBuildTag().toStringPair()],
      userData: PresubmitUserData(
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'flutter'),
        ),
        checkRunId: 1,
        checkSuiteId: 2,
      ),
    );

    when(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        rescheduled: true,
        conclusionOverride: null,
        summaryPrepend: null,
      ),
    ).thenAnswer((_) async => true);

    await tester.post(handler);

    verify(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        rescheduled: true,
        conclusionOverride: null,
        summaryPrepend: null,
      ),
    ).called(1);
  });

  test('Unified Suppression check skipped when rescheduled', () async {
    buildBucketClient.getBuildResponse = Future.value(
      bbv2.Build()
        ..id = Int64(1)
        ..builder = (bbv2.BuilderID()
          ..builder = 'Linux presubmit_max_attempts=2')
        ..status = bbv2.Status.FAILURE
        ..summaryMarkdown = 'test summary',
    );

    tester.message = createPushMessage(
      Int64(1),
      status: bbv2.Status.FAILURE,
      builder: 'Linux presubmit_max_attempts=2',
      userData: PresubmitUserData(
        commit: CommitRef(
          sha: 'abc',
          branch: 'master',
          slug: RepositorySlug('flutter', 'flutter'),
        ),
        guardCheckRunId: 1,
        checkSuiteId: 2,
      ),
    );

    firestore.putDocument(
      PresubmitJob.init(
        slug: RepositorySlug('flutter', 'flutter'),
        jobName: 'Linux presubmit_max_attempts=2',
        checkRunId: 1,
        creationTime: 12345,
        attemptNumber: 1,
      ),
    );

    await tester.post(handler);

    verifyNever(
      mockGithubChecksService.updateCheckStatus(
        build: anyNamed('build'),
        checkRunId: anyNamed('checkRunId'),
        luciBuildService: anyNamed('luciBuildService'),
        slug: anyNamed('slug'),
        conclusionOverride: anyNamed('conclusionOverride'),
        summaryPrepend: anyNamed('summaryPrepend'),
      ),
    );

    verifyNever(mockPresubmitBuildCompletionService.processBuildCompleted(any));

    final updatedCurrentJob = await PresubmitJob.fromFirestore(
      firestore,
      PresubmitJobId(
        slug: RepositorySlug('flutter', 'flutter'),
        checkRunId: 1,
        jobName: 'Linux presubmit_max_attempts=2',
        attemptNumber: 1,
      ),
    );

    expect(updatedCurrentJob.status, TaskStatus.failed);
    expect(
      updatedCurrentJob.summary,
      '### ⚠️ Test failed but automatically rescheduled\n---\ntest summary',
    );

    final newJob = await PresubmitJob.fromFirestore(
      firestore,
      PresubmitJobId(
        slug: RepositorySlug('flutter', 'flutter'),
        checkRunId: 1,
        jobName: 'Linux presubmit_max_attempts=2',
        attemptNumber: 2,
      ),
    );

    expect(newJob.status, TaskStatus.waitingForBackfill);
    expect(newJob.attemptNumber, 2);
  });

  test(
    'Publishes build message to ordered-presubmit topic with orderingKey when ordering_key flag exists',
    () async {
      tester.message = createPushMessage(
        Int64(1),
        status: bbv2.Status.SUCCESS,
        builder: 'Linux Host Engine',
        userData: PresubmitUserData(
          commit: CommitRef(
            sha: 'abc',
            branch: 'master',
            slug: RepositorySlug('flutter', 'cocoon'),
          ),
          checkRunId: 1,
          checkSuiteId: 2,
        ),
        extraTags: [
          OrderingKeyTag(orderingKey: 'abc123ordering').toStringPair(),
        ],
      );

      final response = await tester.post(handler);

      expect(response, Response.emptyOk);
      expect(pubSub.topics.single, 'ordered-presubmit');
      expect(pubSub.orderingKeys.single, 'abc123ordering');
      expect(pubSub.messages.single, tester.message.data!);
      verifyNever(
        mockGithubChecksService.updateCheckStatus(
          build: anyNamed('build'),
          checkRunId: anyNamed('checkRunId'),
          luciBuildService: anyNamed('luciBuildService'),
          slug: anyNamed('slug'),
        ),
      );
    },
  );

  test(
    'Throws InternalServerError when publishing to ordered-presubmit fails',
    () async {
      pubSub.exceptionFlag = true;
      pubSub.exceptionRepetition = 1;

      tester.message = createPushMessage(
        Int64(1),
        status: bbv2.Status.SUCCESS,
        builder: 'Linux Host Engine',
        userData: PresubmitUserData(
          commit: CommitRef(
            sha: 'abc',
            branch: 'master',
            slug: RepositorySlug('flutter', 'cocoon'),
          ),
          checkRunId: 1,
          checkSuiteId: 2,
        ),
        extraTags: [
          OrderingKeyTag(orderingKey: 'abc123ordering').toStringPair(),
        ],
      );

      await expectLater(
        tester.post(handler),
        throwsA(isA<InternalServerError>()),
      );
      expect(pubSub.topics, isEmpty);
      verifyNever(
        mockPresubmitBuildCompletionService.processBuildCompleted(any),
      );
    },
  );

  test(
    'NACKs (HTTP 500) and retries successfully when publishing to ordered-presubmit fails',
    () async {
      pubSub.exceptionFlag = true;
      pubSub.exceptionRepetition = 1;

      final pushMessage = createPushMessage(
        Int64(1),
        status: bbv2.Status.SUCCESS,
        builder: 'Linux Host Engine',
        userData: PresubmitUserData(
          commit: CommitRef(
            sha: 'abc',
            branch: 'master',
            slug: RepositorySlug('flutter', 'cocoon'),
          ),
          checkRunId: 1,
          checkSuiteId: 2,
        ),
        extraTags: [
          OrderingKeyTag(orderingKey: 'abc123ordering').toStringPair(),
        ],
      );
      final envelopeJson = jsonEncode(
        PubSubPushMessage(
          message: PushMessage(
            data: pushMessage.data,
            messageId: 'msg-retry-1',
          ),
          subscription: 'build-bucket-presubmit-sub',
        ).toJson(),
      );

      // 1st delivery fails to publish to ordered-presubmit -> must NACK (500)
      // and purge write lock before responding.
      final firstRequest = FakeHttpRequest(method: 'POST', body: envelopeJson);
      await handler.service(firstRequest.toRequest());
      expect(firstRequest.response.statusCode, HttpStatus.internalServerError);
      expect(pubSub.topics, isEmpty);

      // 2nd delivery (Pub/Sub retry with same messageId) must succeed (200)
      // and publish to ordered-presubmit.
      final retryRequest = FakeHttpRequest(method: 'POST', body: envelopeJson);
      await handler.service(retryRequest.toRequest());
      expect(retryRequest.response.statusCode, HttpStatus.ok);
      expect(pubSub.topics, ['ordered-presubmit']);
      expect(pubSub.orderingKeys, ['abc123ordering']);
      expect(pubSub.messages, [pushMessage.data!]);
    },
  );
}

// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/cocoon_common.dart';
import 'package:cocoon_common/core_extensions.dart';
import 'package:cocoon_common/labels.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/protos.dart' as pb;
import 'package:cocoon_service/src/model/firestore/commit.dart' as fs;
import 'package:cocoon_service/src/model/github/checks.dart' hide CheckRun;
import 'package:cocoon_service/src/model/luci/pubsub_message.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/big_query.dart';
import 'package:cocoon_service/src/service/content_aware_hash_service.dart';
import 'package:cocoon_service/src/service/firestore/unified_check_run.dart';
import 'package:cocoon_service/src/service/flags/reset_failed_check_run.dart';
import 'package:cocoon_service/src/service/github_service.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart' hide Branch;
import 'package:googleapis/bigquery/v2.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../../model/github/workflow_job_data.dart';
import '../../src/request_handling/subscription_tester.dart';

final labelEventMap = <String, Object?>{
  'name': Config.kCicdLabel,
  'id': Config.kCicdLabelIdFlutter,
  'node_id': 'abcd',
  'url': 'https://api.github.com/repos/flutter/flutter/labels/CICD',
  'color': '008820',
  'default': false,
  'description': 'CICD label',
};

void main() {
  useTestLoggerPerTest();

  late GithubWebhookSubscription webhook;
  late CacheService cache;
  late FakeBuildBucketClient fakeBuildBucketClient;
  late FakeConfig config;
  late FakeContentAwareHashService contentAwareHash;
  late FakeGithubService githubService;
  late FakeHttpRequest request;
  late FakeScheduler scheduler;
  late FakeGerritService gerritService;
  late MockCommitService commitService;
  late MockGitHub gitHubClient;
  late FakeFirestoreService firestore;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late MockIssuesService issuesService;
  late MockPullRequestsService pullRequestsService;
  late SubscriptionTester tester;
  late MockPullRequestLabelProcessor mockPullRequestLabelProcessor;

  /// Name of an example release base branch name.
  const kReleaseBaseRef = 'flutter-2.12-candidate.4';

  /// Name of an example release head branch name.
  const kReleaseHeadRef = 'cherrypicks-flutter-2.12-candidate.4';

  late DateTime fakeNow;
  late TestSuppression suppressionService;
  late IssueService issueService;

  setUp(() {
    request = FakeHttpRequest();
    firestore = FakeFirestoreService();

    gitHubClient = MockGitHub();
    githubService = FakeGithubService();
    commitService = MockCommitService();
    final tabledataResource = MockTabledataResource();
    when(
      // ignore: discarded_futures
      tabledataResource.insertAll(any, any, any, any),
    ).thenAnswer((_) async => TableDataInsertAllResponse());
    config = FakeConfig(
      githubClient: gitHubClient,
      githubService: githubService,
      githubOAuthTokenValue: 'githubOAuthKey',
      missingTestsPullRequestMessageValue: 'missingTestPullRequestMessage',
      releaseBranchPullRequestMessageValue: 'releaseBranchPullRequestMessage',
      rollerAccountsValue: const <String>{
        'engine-flutter-autoroll',
        'dependabot',
        'dependabot[bot]',
        'flutter-pub-roller-bot',
      },
      wrongHeadBranchPullRequestMessageValue:
          'wrongHeadBranchPullRequestMessage',
      wrongBaseBranchPullRequestMessageValue:
          '{{target_branch}} -> {{default_branch}}',
    );
    config.dynamicConfig = DynamicConfig();
    issuesService = MockIssuesService();
    when(
      // ignore: discarded_futures
      issuesService.addLabelsToIssue(any, any, any),
    ).thenAnswer((_) async => <IssueLabel>[]);
    when(
      // ignore: discarded_futures
      issuesService.removeLabelForIssue(any, any, any),
    ).thenAnswer((_) async => true);
    when(
      // ignore: discarded_futures
      issuesService.createComment(any, any, any),
    ).thenAnswer((_) async => IssueComment());
    when(issuesService.listCommentsByIssue(any, any)).thenAnswer(
      (_) => Stream<IssueComment>.fromIterable(<IssueComment>[IssueComment()]),
    );
    pullRequestsService = MockPullRequestsService();
    when(
      pullRequestsService.listFiles(Config.flutterSlug, any),
    ).thenAnswer((_) => const Stream<PullRequestFile>.empty());
    when(
      // ignore: discarded_futures
      pullRequestsService.edit(
        any,
        any,
        title: anyNamed('title'),
        state: anyNamed('state'),
        base: anyNamed('base'),
      ),
    ).thenAnswer((_) async => PullRequest());
    fakeBuildBucketClient = FakeBuildBucketClient();
    mockGithubChecksUtil = MockGithubChecksUtil();
    contentAwareHash = FakeContentAwareHashService(config: config);
    scheduler = FakeScheduler(
      config: config,
      buildbucket: fakeBuildBucketClient,
      githubChecksUtil: mockGithubChecksUtil,
      contentAwareHash: contentAwareHash,
      firestore: firestore,
      bigQuery: BigQueryService.forTesting(
        tabledataResource,
        MockJobsResource(),
      ),
    );
    tester = SubscriptionTester(request: request);

    when(gitHubClient.issues).thenReturn(issuesService);
    when(gitHubClient.pullRequests).thenReturn(pullRequestsService);
    when(
      // ignore: discarded_futures
      mockGithubChecksUtil.createCheckRun(
        any,
        any,
        any,
        any,
        output: anyNamed('output'),
        conclusion: anyNamed('conclusion'),
        detailsUrl: anyNamed('detailsUrl'),
      ),
    ).thenAnswer((Invocation invocation) async {
      return CheckRun.fromJson(<String, dynamic>{
        'id': 1,
        'name': invocation.positionalArguments[3],
        'started_at': '2020-05-10T02:49:31Z',
        'check_suite': <String, dynamic>{'id': 2},
      });
    });

    mockPullRequestLabelProcessor = MockPullRequestLabelProcessor();
    gerritService = FakeGerritService();

    fakeNow = DateTime.now();
    cache = CacheService.inMemory();
    suppressionService = TestSuppression(firestore: firestore, cache: cache);
    issueService = IssueService(
      firestore: firestore,
      suppressionService: suppressionService,
    );
    webhook = GithubWebhookSubscription(
      config: config,
      cache: cache,
      gerritService: gerritService,
      scheduler: scheduler,
      commitService: commitService,
      firestore: firestore,
      issueService: issueService,
      pullRequestLabelProcessorProvider:
          ({
            required Config config,
            required GithubService githubService,
            required PullRequest pullRequest,
          }) => mockPullRequestLabelProcessor,
      now: () => fakeNow,
    );
  });

  group('github webhook pull_request event', () {
    test('Closes PR opened from dev', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        headRef: 'dev',
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verify(
        pullRequestsService.edit(
          Config.flutterSlug,
          issueNumber,
          state: 'closed',
        ),
      ).called(1);

      verify(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.wrongHeadBranchPullRequestMessageValue)),
        ),
      ).called(1);
    });

    test('No action against candidate branches', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        baseRef: 'flutter-2.13-candidate.0',
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verifyNever(
        pullRequestsService.edit(
          Config.flutterSlug,
          issueNumber,
          base: kDefaultBranchName,
        ),
      );

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains('-> master')),
        ),
      );
    });

    test('Acts on opened against dev', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        baseRef: 'dev',
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verify(
        pullRequestsService.edit(
          Config.flutterSlug,
          issueNumber,
          base: kDefaultBranchName,
        ),
      ).called(1);

      verify(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains('dev -> master')),
        ),
      ).called(1);
    });

    test('Acts on closed, cancels presubmit targets', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'closed',
        number: issueNumber,
        baseRef: 'dev',
        merged: false,
      );

      await tester.post(webhook);
      expect(scheduler.cancelPreSubmitTargetsCallCnt, 1);
      expect(scheduler.addPullRequestCallCnt, 0);
    });

    test(
      'Acts on closed, cancels presubmit targets, add pr for postsubmit target create',
      () async {
        const issueNumber = 123;

        firestore.putDocument(generateFirestoreCommit(1));

        tester.message = generateGithubWebhookMessage(
          action: 'closed',
          number: issueNumber,
          baseRef: 'dev',
          merged: true,
          baseSha: 'abc',
          mergeCommitSha: 'cde',
        );

        await tester.post(webhook);

        expect(scheduler.cancelPreSubmitTargetsCallCnt, 1);
        expect(scheduler.addPullRequestCallCnt, 1);

        // This was not a revert PR, so no branches deleted.
        expect(githubService.deletedBranches, isEmpty);
      },
    );

    test('Acts on opened against master when default is main', () async {
      const issueNumber = 123;

      final pushMessage = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        baseRef: 'master',
        slug: Config.packagesSlug,
      );

      tester.message = pushMessage;

      when(
        pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verify(
        pullRequestsService.edit(
          Config.packagesSlug,
          issueNumber,
          base: 'main',
        ),
      ).called(1);

      verify(
        issuesService.createComment(
          Config.packagesSlug,
          issueNumber,
          argThat(contains('master -> main')),
        ),
      ).called(1);

      expect(scheduler.triggerPresubmitTargetsCallCount, 0);
      scheduler.resetTriggerPresubmitTargetsCallCount();
    });

    test('Acts on edited against master when default is main', () async {
      const issueNumber = 123;

      final pushMessage = generateGithubWebhookMessage(
        action: 'edited',
        number: issueNumber,
        baseRef: 'master',
        slug: Config.packagesSlug,
        includeChanges: true,
      );

      tester.message = pushMessage;

      when(
        pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verify(
        pullRequestsService.edit(
          Config.packagesSlug,
          issueNumber,
          base: 'main',
        ),
      ).called(1);

      verify(
        issuesService.createComment(
          Config.packagesSlug,
          issueNumber,
          argThat(contains('master -> main')),
        ),
      ).called(1);

      expect(scheduler.triggerPresubmitTargetsCallCount, 0);
      scheduler.resetTriggerPresubmitTargetsCallCount();
    });

    // We already schedule checks when a draft is opened, don't need to re-test
    // just because it was marked ready for review
    test('Does nothing on ready_for_review', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'ready_for_review',
        number: issueNumber,
      );
      var batchRequestCalled = false;

      Future<bbv2.BatchResponse> getBatchResponse(_, _) async {
        batchRequestCalled = true;
        fail('Marking a draft ready for review should not trigger new builds');
      }

      fakeBuildBucketClient.batchResponse = getBatchResponse;

      await tester.post(webhook);

      expect(batchRequestCalled, isFalse);
    });

    test('Triggers builds when opening a draft PR', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        isDraft: true,
      );

      var batchRequestCalled = false;

      Future<bbv2.BatchResponse> getBatchResponse(_, _) async {
        batchRequestCalled = true;
        return bbv2.BatchResponse(
          responses: <bbv2.BatchResponse_Response>[
            bbv2.BatchResponse_Response(
              searchBuilds: bbv2.SearchBuildsResponse(
                builds: <bbv2.Build>[
                  bbv2.Build(
                    number: 999,
                    builder: bbv2.BuilderID(builder: 'Linux'),
                    status: bbv2.Status.SUCCESS,
                  ),
                ],
              ),
            ),
            bbv2.BatchResponse_Response(
              searchBuilds: bbv2.SearchBuildsResponse(
                builds: <bbv2.Build>[
                  bbv2.Build(
                    number: 998,
                    builder: bbv2.BuilderID(builder: 'Linux'),
                    status: bbv2.Status.SUCCESS,
                  ),
                ],
              ),
            ),
          ],
        );
      }

      fakeBuildBucketClient.batchResponse = getBatchResponse;

      await tester.post(webhook);

      expect(batchRequestCalled, isFalse);
      expect(scheduler.cancelPreSubmitTargetsCallCnt, 0);
    });

    test('Does nothing against cherry pick PR', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        baseRef: 'flutter-1.20-candidate.7',
        headRef: 'cherrypicks-flutter-1.20-candidate.7',
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verifyNever(
        pullRequestsService.edit(
          Config.flutterSlug,
          issueNumber,
          base: kDefaultBranchName,
        ),
      );

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.wrongBaseBranchPullRequestMessage)),
        ),
      );
    });

    test('Does nothing against non supported repository', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        baseRef: 'master',
        slug: RepositorySlug.full('flutter/engine'),
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      // Unsupported repos return 200 OK instead of throwing 500 so Pub/Sub
      // ACKs the message instead of retrying it for 7 days.
      final response = await tester.post(webhook);
      expect(response, same(Response.emptyOk));

      verifyNever(
        pullRequestsService.edit(
          Config.flutterSlug,
          issueNumber,
          base: kDefaultBranchName,
        ),
      );

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.wrongBaseBranchPullRequestMessage)),
        ),
      );
    });

    test('release PRs are approved', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        // Base is where the PR will merge into
        baseRef: 'flutter-2.13-candidate.0',
        login: 'dart-flutter-releaser',
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer((_) => const Stream<PullRequestFile>.empty());
      when(
        pullRequestsService.createReview(Config.flutterSlug, any),
      ).thenAnswer((_) async => PullRequestReview(id: 123, user: User()));

      await tester.post(webhook);

      final reviews = verify(
        pullRequestsService.createReview(Config.flutterSlug, captureAny),
      ).captured;
      expect(reviews.length, 1);
      final review = reviews.single as CreatePullRequestReview;
      expect(review.event, 'APPROVE');
    });

    test('fake release PRs are not approved', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        // Base is where the PR will merge into
        baseRef: 'master',
        // Head is the branch from the fork
        headRef: 'flutter-2.13-candidate.0',
        login: 'dart-flutter-releaser',
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer((_) => const Stream<PullRequestFile>.empty());
      when(
        pullRequestsService.createReview(Config.flutterSlug, any),
      ).thenAnswer((_) async => PullRequestReview(id: 123, user: User()));

      await tester.post(webhook);

      verifyNever(
        pullRequestsService.createReview(Config.flutterSlug, captureAny),
      );
    });

    test('release PRs are not approved for outsider PRs', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        headRef: 'flutter-2.13-candidate.0',
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer((_) => const Stream<PullRequestFile>.empty());
      when(
        pullRequestsService.createReview(Config.flutterSlug, any),
      ).thenAnswer((_) async => PullRequestReview(id: 123, user: User()));

      await tester.post(webhook);

      verifyNever(pullRequestsService.createReview(Config.flutterSlug, any));
    });

    test('Framework labels PRs, comment if no tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verify(
        issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, [
          kMissingTestsLabel,
        ]),
      ).called(1);

      verify(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      ).called(1);
    });

    test('Fusion labels engine PRs, comment if no tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable([
          PullRequestFile()..filename = 'engine/src/flutter/fu.cc',
        ]),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verify(
        issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, [
          kMissingTestsLabel,
        ]),
      ).called(1);

      verify(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      ).called(1);
    });

    test('Fusion labels engine PRs, comment if no tests for Swift', () async {
      const issueNumber = 124;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable([
          PullRequestFile()..filename = 'engine/src/flutter/fu.swift',
        ]),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verify(
        issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, [
          kMissingTestsLabel,
        ]),
      ).called(1);

      verify(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      ).called(1);
    });

    test('Fusion labels engine PRs, no comment for tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable([
          PullRequestFile()..filename = 'engine/src/flutter/fu.cc',
          PullRequestFile()..filename = 'engine/src/flutter/fu_benchmarks.cc',
        ]),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, any),
      );

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('logs pull_request/labeled events', () async {
      const prNumber = 123;

      await PrCheckRuns.initializeDocument(
        firestoreService: firestore,
        pullRequest: generatePullRequest(
          number: prNumber,
          headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
        ),
        checks: [generateCheckRun(1, name: 'Linux repo_checks')],
      );

      tester.message = generateGithubWebhookMessage(
        action: 'labeled',
        headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
        number: prNumber,
      );

      await tester.post(webhook);

      expect(
        log,
        bufferedLoggerOf(
          containsAll([
            logThat(message: equals('Processing pull_request')),
            logThat(
              message: equals(
                'GithubWebhookSubscription._handlePullRequest(123): processing labeled for https://github.com/flutter/flutter/pull/123',
              ),
            ),
            logThat(
              message: equals(
                'GithubWebhookSubscription._handlePullRequest(123): PR labels = ["framework", "tool"]',
              ),
            ),
          ]),
        ),
      );
    });

    group(
      'Auto-roller accounts label Framework PR with CICD label, but no comment',
      () {
        final inputs = <String>{
          'dependabot',
          'engine-flutter-autoroll',
          'flutter-pub-roller-bot',
        };

        for (var element in inputs) {
          test('if author is $element', () async {
            const issueNumber = 123;

            tester.message = generateGithubWebhookMessage(
              action: 'opened',
              number: issueNumber,
              login: element,
            );

            final slug = RepositorySlug('flutter', 'flutter');

            when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
              (_) => Stream<PullRequestFile>.value(
                PullRequestFile()..filename = 'packages/flutter/blah.dart',
              ),
            );

            when(
              issuesService.listCommentsByIssue(slug, issueNumber),
            ).thenAnswer(
              (_) => Stream<IssueComment>.value(
                IssueComment()..body = 'some other comment',
              ),
            );

            await tester.post(webhook);

            verify(issuesService.addLabelsToIssue(slug, issueNumber, ['CICD']));

            verifyNever(
              issuesService.createComment(
                slug,
                issueNumber,
                argThat(contains(config.missingTestsPullRequestMessageValue)),
              ),
            );
          });
        }
      },
    );

    test(
      'Framework does not label PR with no tests label if file is test exempt',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );
        final slug = RepositorySlug('flutter', 'flutter');

        when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()
              ..filename = 'dev/devicelab/lib/versions/gallery.dart',
            PullRequestFile()
              ..filename =
                  'dev/integration_tests/some_package/android/build.gradle',
            PullRequestFile()..filename = 'docs/app_anatomy.svg',
            PullRequestFile()
              ..filename = 'example/test/flutter_test_config.dart',
            PullRequestFile()..filename = 'impeller/fixtures/dart_tests.dart',
            PullRequestFile()
              ..filename = 'impeller/golden_tests/golden_tests.cc',
            PullRequestFile()..filename = 'impeller/playground/playground.cc',
            PullRequestFile()
              ..filename =
                  'shell/platform/embedder/tests/embedder_test_context.cc',
            PullRequestFile()
              ..filename = 'shell/platform/embedder/fixtures/main.dart',
            PullRequestFile()..filename = 'testing/test_gl_surface.h',
            PullRequestFile()..filename = 'tools/clangd_check/bin/main.dart',
            PullRequestFile()..filename = 'test/flutter_test_config.dart',
          ]),
        );

        when(issuesService.listCommentsByIssue(slug, issueNumber)).thenAnswer(
          (_) => Stream<IssueComment>.value(
            IssueComment()..body = 'some other comment',
          ),
        );

        await tester.post(webhook);

        verifyNever(issuesService.addLabelsToIssue(slug, issueNumber, any));

        verifyNever(
          issuesService.createComment(
            slug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test(
      'Framework labels PRs, comment if no tests. Verify a trailing slash was added to the path prefix',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );
        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.value(
            PullRequestFile()..filename = 'testingénieux/davoir/trouvé/ce/truc',
          ),
        );

        when(
          issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<IssueComment>.value(
            IssueComment()..body = 'some other comment',
          ),
        );

        await tester.post(webhook);

        verify(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        ).called(1);
      },
    );

    test(
      'Framework labels PRs, comment if no tests including hit_test.dart file',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );
        final slug = RepositorySlug('flutter', 'flutter');

        when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
          (_) => Stream<PullRequestFile>.value(
            PullRequestFile()
              ..additionsCount = 10
              ..changesCount = 10
              ..filename = 'packages/flutter/lib/src/gestures/hit_test.dart',
          ),
        );

        when(issuesService.listCommentsByIssue(slug, issueNumber)).thenAnswer(
          (_) => Stream<IssueComment>.value(
            IssueComment()..body = 'some other comment',
          ),
        );

        await tester.post(webhook);

        verify(
          issuesService.createComment(
            slug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        ).called(1);
      },
    );

    test('Framework labels PRs, no dart files', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.md',
        ),
      );

      await tester.post(webhook);

      verifyNever(issuesService.addLabelsToIssue(slug, issueNumber, any));

      verifyNever(issuesService.createComment(slug, issueNumber, any));
    });

    test('Framework labels PRs, no comment if tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'packages/flutter/semantics_test.dart',
          PullRequestFile()..filename = 'packages/flutter_tools/blah.dart',
          PullRequestFile()..filename = 'packages/flutter_driver/blah.dart',
          PullRequestFile()..filename = 'examples/flutter_gallery/blah.dart',
          PullRequestFile()..filename = 'dev/bots/test.dart',
          PullRequestFile()
            ..filename = 'dev/devicelab/bin/tasks/analyzer_benchmark.dart',
          PullRequestFile()..filename = 'bin/internal/engine.version',
          PullRequestFile()
            ..filename = 'packages/flutter/lib/src/cupertino/blah.dart',
          PullRequestFile()
            ..filename = 'packages/flutter/lib/src/material/blah.dart',
          PullRequestFile()
            ..filename = 'packages/flutter_localizations/blah.dart',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          slug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework labels dart fix PRs, no comment if tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename = 'packages/flutter/test_fixes/material.dart',
          PullRequestFile()
            ..filename = 'packages/flutter/test_fixes/material.expect',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          slug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework labels bot PR, no comment', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        login: 'fluttergithubbot',
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'packages/flutter_tools/blah.dart',
          PullRequestFile()..filename = 'packages/flutter_driver/blah.dart',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          slug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework labels deletion only PR, no test request', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename = 'packages/flutter/blah.dart'
            ..deletionsCount = 20
            ..additionsCount = 0
            ..changesCount = 20,
        ]),
      );

      await tester.post(webhook);

      // The PR here is only deleting code, so no test comment.
      verifyNever(
        issuesService.createComment(
          slug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('PR with additions and deletions is commented and labeled', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename = 'packages/flutter/blah.dart'
            ..deletionsCount = 20
            ..additionsCount = 1
            ..changesCount = 21,
        ]),
      );

      await tester.post(webhook);

      verify(
        issuesService.createComment(
          slug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      ).called(1);
    });

    test('Framework no comment if code has only devicelab test', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename = 'packages/flutter_tools/lib/src/ios/devices.dart',
          PullRequestFile()
            ..filename = 'dev/devicelab/lib/tasks/plugin_tests.dart',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          slug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework no comment if only dev bots or devicelab changed', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'dev/bots/test.dart',
          PullRequestFile()
            ..filename = 'dev/devicelab/bin/tasks/analyzer_benchmark.dart',
          PullRequestFile()
            ..filename = 'dev/devicelab/lib/tasks/plugin_tests.dart',
          PullRequestFile()
            ..filename =
                'dev/benchmarks/microbenchmarks/lib/foundation/all_elements_bench.dart',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework no comment if only .gitignore changed', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = '.gitignore',
          PullRequestFile()
            ..filename = 'dev/integration_tests/foo_app/.gitignore',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          any,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework no test comment if Objective-C test changed', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          // Example of real behavior code change.
          PullRequestFile()
            ..filename =
                'packages/flutter_tools/templates/app_shared/macos.tmpl/Runner/Base.lproj/MainMenu.xib',
          // Example of Objective-C test.
          PullRequestFile()
            ..filename =
                'dev/integration_tests/flutter_gallery/macos/RunnerTests/RunnerTests.m',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework no test comment if Kotlin test changed', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          // Example of real behavior code change.
          PullRequestFile()
            ..filename =
                'packages/flutter_tools/gradle/src/main/kotlin/Deeplink.kt',
          // Example of Kotlin test.
          PullRequestFile()
            ..filename =
                'packages/flutter_tools/gradle/src/test/kotlin/DeeplinkTest.kt',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test(
      'Framework no test comment if customer testing version changed',
      () async {
        const issueNumber = 123;
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            // Change to the customer version file.
            PullRequestFile()..filename = 'dev/customer_testing/tests.version',
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test('Framework no comment if only AUTHORS changed', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'AUTHORS',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework no comment if only ci.yaml changed', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = '.ci.yaml',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          slug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Framework no comment if only analysis options changed', () async {
      const issueNumber = 123;
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );
      final slug = RepositorySlug('flutter', 'flutter');

      when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'analysis_options.yaml',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          slug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test(
      'Framework no comment if only CODEOWNERS or TESTOWNERS or .gemini/ changed',
      () async {
        const issueNumber = 123;
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );
        final slug = RepositorySlug('flutter', 'flutter');

        when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()..filename = 'CODEOWNERS',
            PullRequestFile()..filename = 'TESTOWNERS',
            PullRequestFile()..filename = '.gemini/styleguide.md',
            PullRequestFile()..filename = '.gemini/config.yaml',
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            slug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test(
      'Framework no comment or missing-tests label if only .agents/ changed',
      () async {
        const issueNumber = 123;
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );
        final slug = RepositorySlug('flutter', 'flutter');
        const codePatch = '@@ -1,1 +1,2 @@\n+void main() {}\n';

        when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()
              ..filename =
                  '.agents/skills/flutter-cherry-pick/scripts/flutter_cp.dart'
              ..additionsCount = 1
              ..patch = codePatch,
            PullRequestFile()
              ..filename = '.agents/agents/android-agent/config.yaml'
              ..additionsCount = 1
              ..patch = '@@ -1,1 +1,2 @@\n+model: gemini\n',
            PullRequestFile()
              ..filename = 'packages/foo/.agents/skills/bar/scripts/helper.dart'
              ..additionsCount = 1
              ..patch = codePatch,
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            slug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
        verifyNever(
          issuesService.addLabelsToIssue(
            slug,
            issueNumber,
            argThat(contains(kMissingTestsLabel)),
          ),
        );
      },
    );

    test(
      'Framework comments when non-exempt path resembles .agents/',
      () async {
        const issueNumber = 123;
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );
        final slug = RepositorySlug('flutter', 'flutter');

        when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()
              ..filename = 'foo.agents/skills/helper.dart'
              ..additionsCount = 1
              ..patch = '@@ -1,1 +1,2 @@\n+void main() {}\n',
          ]),
        );

        await tester.post(webhook);

        verify(
          issuesService.createComment(
            slug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        ).called(1);
        verify(
          issuesService.addLabelsToIssue(
            slug,
            issueNumber,
            argThat(contains(kMissingTestsLabel)),
          ),
        ).called(1);
      },
    );

    for (var extention in knownCommentCodeExtensions) {
      test(
        'Framework no comment if only comments changed .$extention',
        () async {
          const issueNumber = 123;
          tester.message = generateGithubWebhookMessage(
            action: 'opened',
            number: issueNumber,
          );
          final slug = RepositorySlug('flutter', 'flutter');

          const patch = '''
@@ -128,7 +128,7 @@

/// Insert interesting comment here.
///
-/// More details here, but some of them are wrong.
+/// These are the right details!
void foo() {
  int bar = 0;
  String baz = '';
''';

          when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
            (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
              PullRequestFile()
                ..filename = 'packages/foo/lib/foo.$extention'
                ..additionsCount = 1
                ..deletionsCount = 1
                ..changesCount = 2
                ..patch = patch,
            ]),
          );

          await tester.post(webhook);

          verifyNever(
            issuesService.createComment(
              slug,
              issueNumber,
              argThat(contains(config.missingTestsPullRequestMessageValue)),
            ),
          );
        },
      );
    }

    test(
      'Framework labels PRs, no comment if tests (dev/bots/test.dart)',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()..filename = 'dev/bots/test.dart',
            PullRequestFile()..filename = 'packages/flutter_tools/blah.dart',
            PullRequestFile()..filename = 'packages/flutter_driver/blah.dart',
            PullRequestFile()..filename = 'examples/flutter_gallery/blah.dart',
            PullRequestFile()
              ..filename = 'packages/flutter/lib/src/material/blah.dart',
            PullRequestFile()
              ..filename = 'packages/flutter_localizations/blah.dart',
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test(
      'Framework labels PRs, no comment if tests (dev/bots/analyze.dart)',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );
        final slug = RepositorySlug('flutter', 'flutter');

        when(pullRequestsService.listFiles(slug, issueNumber)).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()..filename = 'dev/bots/analyze.dart',
            PullRequestFile()..filename = 'packages/flutter_tools/blah.dart',
            PullRequestFile()..filename = 'packages/flutter_driver/blah.dart',
            PullRequestFile()..filename = 'examples/flutter_gallery/blah.dart',
            PullRequestFile()
              ..filename = 'packages/flutter/lib/src/material/blah.dart',
            PullRequestFile()
              ..filename = 'packages/flutter_localizations/blah.dart',
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            slug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test(
      'Framework labels PRs, no comment if tests (flutter_tools/test/helper.dart)',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()..filename = 'packages/flutter_tools/blah.dart',
            PullRequestFile()
              ..filename = 'packages/flutter_tools/test/helper.dart',
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test(
      'Framework labels PRs, apply label but no comment when rolling engine version',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
          baseRef: kReleaseBaseRef,
          headRef: kReleaseHeadRef,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()
              ..filename = 'bin/internal/engine.version'
              ..deletionsCount = 20
              ..additionsCount = 1
              ..changesCount = 21,
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, any),
        );

        verifyNever(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    group(
      'Auto-roller accounts do not label Engine PR with test label or comment.',
      () {
        final inputs = <String>{
          'engine-flutter-autoroll',
          'dependabot',
          'dependabot[bot]',
          'flutter-pub-roller-bot',
        };

        for (var element in inputs) {
          test(
            'Engine does not label PR for no tests if author is $element',
            () async {
              const issueNumber = 123;

              tester.message = generateGithubWebhookMessage(
                action: 'opened',
                number: issueNumber,
                slug: Config.flutterSlug,
                login: element,
              );

              when(
                pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
              ).thenAnswer(
                (_) => Stream<PullRequestFile>.value(
                  PullRequestFile()
                    ..filename =
                        'engine/src/flutter/shell/platform/darwin/ios/framework/Source/boost.mm',
                ),
              );

              when(
                issuesService.listCommentsByIssue(
                  Config.flutterSlug,
                  issueNumber,
                ),
              ).thenAnswer(
                (_) => Stream<IssueComment>.value(
                  IssueComment()..body = 'some other comment',
                ),
              );

              await tester.post(webhook);

              verifyNever(
                issuesService.createComment(
                  Config.flutterSlug,
                  issueNumber,
                  argThat(contains(config.missingTestsPullRequestMessageValue)),
                ),
              );
            },
          );
        }
      },
    );

    test('Engine labels PRs, no comment if DEPS-only', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        baseRef: 'master',
        slug: Config.flutterSlug,
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) =>
            Stream<PullRequestFile>.value(PullRequestFile()..filename = 'DEPS'),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, any),
      );

      verifyNever(
        issuesService.createComment(Config.flutterSlug, issueNumber, any),
      );
    });

    test('Engine labels PRs, no comment if build-file-only', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        baseRef: 'master',
        slug: Config.flutterSlug,
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'engine/src/flutter/shell/config.gni',
          PullRequestFile()..filename = 'engine/src/flutter/shell/BUILD.gn',
          PullRequestFile()
            ..filename = 'engine/src/flutter/sky/tools/create_ios_framework.py',
          PullRequestFile()
            ..filename = 'engine/src/flutter/ci/builders/mac_host_engine.json',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, any),
      );

      verifyNever(
        issuesService.createComment(Config.flutterSlug, issueNumber, any),
      );
    });

    test(
      'Engine labels PRs, no comment for license goldens or build configs',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
          baseRef: 'master',
          slug: Config.flutterSlug,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()
              ..filename =
                  'engine/src/flutter/ci/licenses_golden/licenses_dart',
            PullRequestFile()
              ..filename = 'engine/src/flutter/ci/builders/linux_unopt.json',
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, any),
        );

        verifyNever(
          issuesService.createComment(Config.flutterSlug, issueNumber, any),
        );
      },
    );

    test('Engine labels PRs, no comment if tested', () async {
      final pullRequestFileList = <List<String>>[
        <String>[
          // Java tests.
          'engine/src/flutter/shell/platform/android/io/flutter/Blah.java',
          'engine/src/flutter/shell/platform/android/test/io/flutter/BlahTest.java',
        ],
        <String>[
          // Swift tests.
          'engine/src/flutter/shell/platform/darwin/ios/framework/Source/Blah.swift',
          'engine/src/flutter/shell/platform/darwin/ios/framework/Source/BlahTest.swift',
        ],
        <String>[
          // Script tests.
          'engine/src/flutter/fml/blah.cc',
          'engine/src/flutter/fml/testing/blah_test.sh',
        ],
        <String>[
          // cc tests.
          'engine/src/flutter/fml/blah.cc',
          'engine/src/flutter/fml/blah_unittests.cc',
        ],
        <String>[
          // cc benchmarks.
          'engine/src/flutter/fml/blah.cc',
          'engine/src/flutter/fml/blah_benchmarks.cc',
        ],
        <String>[
          // py tests.
          'engine/src/flutter/tools/font-subset/main.cc',
          'engine/src/flutter/tools/font-subset/test.py',
        ],
        <String>[
          // scenario app is a test.
          'engine/src/flutter/testing/scenario_app/project.pbxproj',
          'engine/src/flutter/testing/scenario_app/Info_Impeller.plist',
        ],
      ];

      for (
        var issueNumber = 0;
        issueNumber < pullRequestFileList.length;
        issueNumber++
      ) {
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
          slug: Config.flutterSlug,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(
            pullRequestFileList[issueNumber].map(
              (String filename) => PullRequestFile()..filename = filename,
            ),
          ),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      }
    });

    test('bot does not comment for whitespace only changes', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        slug: Config.flutterSlug,
      );
      const patch = '''
@@ -128,7 +128,7 @@

  int bar = 0;
+
  int baz = 0;
''';

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename = 'flutter/lib/ui/foo.dart'
            ..additionsCount = 1
            ..deletionsCount = 1
            ..changesCount = 2
            ..patch = patch,
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Engine does not comment for comment-only changes', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        slug: Config.flutterSlug,
      );
      const patch = '''
@@ -128,7 +128,7 @@

/// Insert interesting comment here.
///
-/// More details here, but some of them are wrong.
+/// These are the right details!
void foo() {
  int bar = 0;
  String baz = '';
''';

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename = 'flutter/lib/ui/foo.dart'
            ..additionsCount = 1
            ..deletionsCount = 1
            ..changesCount = 2
            ..patch = patch,
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Engine labels deletion only PR, no test request', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        slug: Config.flutterSlug,
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename = 'engine/src/flutter/lib/ui/foo.dart'
            ..deletionsCount = 20
            ..additionsCount = 0
            ..changesCount = 20,
          PullRequestFile()
            ..filename =
                'engine/src/flutter/shell/platform/darwin/ios/platform_view_ios.mm'
            ..deletionsCount = 20
            ..additionsCount = 0
            ..changesCount = 20,
        ]),
      );

      await tester.post(webhook);

      // The PR here is only deleting code, so no test comment.
      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('No labels when only pubspec.yaml changes', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'packages/flutter/pubspec.yaml',
          PullRequestFile()..filename = 'packages/flutter_tools/pubspec.yaml',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Packages does not comment if Pigeon native tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        slug: Config.packagesSlug,
        baseRef: Config.defaultBranch(Config.packagesSlug),
      );
      when(
        pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename = 'packages/pigeon/lib/swift_generator.dart',
          PullRequestFile()
            ..filename =
                'packages/pigeon/platform_tests/shared_test_plugin_code/lib/integration_tests.dart',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.packagesSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Packages does not comment if shared Darwin native tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        slug: Config.packagesSlug,
        baseRef: Config.defaultBranch(Config.packagesSlug),
      );
      when(
        pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()
            ..filename =
                'packages/foo/foo_foundation/darwin/Classes/SomeClass.m',
          PullRequestFile()
            ..filename =
                'packages/foo/foo_foundation/darwin/Tests/SomeClassTest.m',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.packagesSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test(
      'Packages does not comment if editing test files in go_router',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
          slug: Config.packagesSlug,
          baseRef: Config.defaultBranch(Config.packagesSlug),
        );
        when(
          pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()
              ..filename =
                  'packages/packages/go_router/test_fixes/go_router.dart'
              ..additionsCount = 10,
            PullRequestFile()
              ..filename = 'packages/packages/go_router/lib/fix_data.yaml'
              ..additionsCount = 10,
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            Config.packagesSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test(
      'Packages does not comment if editing test files in go_router_builder',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
          slug: Config.packagesSlug,
          baseRef: Config.defaultBranch(Config.packagesSlug),
        );
        when(
          pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()
              ..filename =
                  'packages/packages/go_router_builder/lib/src/route_config.dart'
              ..additionsCount = 10,
            PullRequestFile()
              ..filename =
                  'packages/packages/go_router_builder/test_inputs/bad_path_pattern.dart'
              ..additionsCount = 10,
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            Config.packagesSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test('Packages comments and labels if no tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        slug: Config.packagesSlug,
        baseRef: Config.defaultBranch(Config.packagesSlug),
      );
      when(
        pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/foo/lib/foo.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = 'some other comment',
        ),
      );

      await tester.post(webhook);

      verify(
        issuesService.addLabelsToIssue(Config.packagesSlug, issueNumber, [
          kMissingTestsLabel,
        ]),
      ).called(1);

      verify(
        issuesService.createComment(
          Config.packagesSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      ).called(1);
    });

    test(
      'Packages do not comment or label if pr is for release branches',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
          baseRef: kReleaseBaseRef,
          headRef: kReleaseHeadRef,
          slug: Config.packagesSlug,
        );

        when(
          pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.value(
            PullRequestFile()..filename = 'packages/foo/lib/foo.dart',
          ),
        );

        when(
          issuesService.listCommentsByIssue(Config.packagesSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<IssueComment>.value(
            IssueComment()..body = 'some other comment',
          ),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.createComment(
            Config.packagesSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );

        verifyNever(
          issuesService.addLabelsToIssue(Config.packagesSlug, issueNumber, any),
        );
      },
    );

    test('Packages does not comment if Dart tests', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        slug: Config.packagesSlug,
      );

      when(
        pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'packages/foo/lib/foo.dart',
          PullRequestFile()..filename = 'packages/foo/test/foo_test.dart',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.packagesSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test('Packages does not comment for custom test driver', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        slug: Config.packagesSlug,
      );

      when(
        pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
          PullRequestFile()..filename = 'packages/foo/tool/run_tests.dart',
          PullRequestFile()..filename = 'packages/foo/run_tests.sh',
        ]),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.createComment(
          Config.packagesSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test(
      'Packages does not comment or label for pending changelog entries',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
          slug: Config.packagesSlug,
        );

        when(
          pullRequestsService.listFiles(Config.packagesSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()..filename = 'packages/foo/README.md',
            PullRequestFile()
              ..filename = 'packages/foo/pending_changelogs/fix_readme.yaml',
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.addLabelsToIssue(Config.packagesSlug, issueNumber, [
            kMissingTestsLabel,
          ]),
        );

        verifyNever(
          issuesService.createComment(
            Config.packagesSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test('Schedule tasks when pull request is closed and merged', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'closed',
        number: issueNumber,
        merged: true,
        baseSha: 'abc', // Found in pre-populated commits in FakeGerritService.
        mergeCommitSha: 'cde',
        slug: Config.packagesSlug,
      );

      expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));

      await tester.post(webhook);

      expect(firestore, existsInStorage(fs.Commit.metadata, hasLength(1)));
    });

    test(
      'fail (allow retries) when pull request is closed and merged, but merged commit is not found on GoB',
      () async {
        const issueNumber = 123;

        final mergedSha = 'fd6b46416c18de36ce87d0241994b2da180cab4c';
        tester.message = generateGithubWebhookMessage(
          action: 'closed',
          number: issueNumber,
          merged: true,
          baseSha: 'unknown_sha',
          closedAt: fakeNow.subtract(const Duration(minutes: 1)),
          mergeCommitSha: mergedSha,
        );

        expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));

        final response = await tester.post(webhook);

        expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));

        expect(response.statusCode, HttpStatus.serviceUnavailable);

        await expectLater(
          response.body.collectBytes(),
          completion(
            decodedAsJson(
              containsPair(
                'error',
                contains('$mergedSha was not found on GoB'),
              ),
            ),
          ),
        );
      },
    );

    test(
      'fail (do not retry, it is very old) when pull request is closed and merged, but merged commit is not found on GoB',
      () async {
        const issueNumber = 123;

        final mergedSha = 'fd6b46416c18de36ce87d0241994b2da180cab4c';
        tester.message = generateGithubWebhookMessage(
          action: 'closed',
          number: issueNumber,
          merged: true,
          baseSha: 'unknown_sha',
          closedAt: fakeNow.subtract(const Duration(minutes: 15)),
          mergeCommitSha: mergedSha,
        );

        expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));
        final response = await tester.post(webhook);

        expect(response.statusCode, HttpStatus.notFound);
        await expectLater(
          response.body.collectBytes(),
          completion(
            decodedAsJson(
              containsPair(
                'error',
                contains('$mergedSha was not found on GoB'),
              ),
            ),
          ),
        );
        expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));
      },
    );

    test(
      'Labels draft pull requests with missing-tests but does not comment.',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
          isDraft: true,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.value(
            PullRequestFile()..filename = 'some_change.dart',
          ),
        );

        await tester.post(webhook);

        verify(
          issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, [
            kMissingTestsLabel,
          ]),
        ).called(1);

        verifyNever(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test('Will not spawn comments if they have already been made.', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        additionalLabels: [kMissingTestsLabel],
      );

      when(
        pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<PullRequestFile>.value(
          PullRequestFile()..filename = 'packages/flutter/blah.dart',
        ),
      );

      when(
        issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
      ).thenAnswer(
        (_) => Stream<IssueComment>.value(
          IssueComment()..body = config.missingTestsPullRequestMessageValue,
        ),
      );

      await tester.post(webhook);

      verifyNever(
        issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, any),
      );

      verifyNever(
        issuesService.createComment(
          Config.flutterSlug,
          issueNumber,
          argThat(contains(config.missingTestsPullRequestMessageValue)),
        ),
      );
    });

    test(
      'Synchronize adds missing-tests label and comments when push has no tests',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'synchronize',
          number: issueNumber,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.value(
            PullRequestFile()..filename = 'packages/flutter/blah.dart',
          ),
        );

        when(
          issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<IssueComment>.value(
            IssueComment()..body = 'some other comment',
          ),
        );

        await tester.post(webhook);

        verify(
          issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, [
            kMissingTestsLabel,
          ]),
        ).called(1);

        verify(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        ).called(1);
      },
    );

    test(
      'Synchronize removes missing-tests label when tests are added',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'synchronize',
          number: issueNumber,
          additionalLabels: [kMissingTestsLabel],
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()..filename = 'packages/flutter/blah.dart',
            PullRequestFile()..filename = 'packages/flutter/blah_test.dart',
          ]),
        );

        await tester.post(webhook);

        verify(
          issuesService.removeLabelForIssue(
            Config.flutterSlug,
            issueNumber,
            kMissingTestsLabel,
          ),
        ).called(1);
      },
    );

    test(
      'Synchronize removes missing-tests label when untested code is removed',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'synchronize',
          number: issueNumber,
          additionalLabels: [kMissingTestsLabel],
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.value(
            PullRequestFile()..filename = 'packages/flutter/blah.md',
          ),
        );

        await tester.post(webhook);

        verify(
          issuesService.removeLabelForIssue(
            Config.flutterSlug,
            issueNumber,
            kMissingTestsLabel,
          ),
        ).called(1);
      },
    );

    test(
      'Ready for review comments on PR when missing-tests label is already present',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'ready_for_review',
          number: issueNumber,
          additionalLabels: [kMissingTestsLabel],
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.value(
            PullRequestFile()..filename = 'packages/flutter/blah.dart',
          ),
        );

        when(
          issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<IssueComment>.value(
            IssueComment()..body = 'some other comment',
          ),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, [
            kMissingTestsLabel,
          ]),
        );

        verify(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        ).called(1);
      },
    );

    test(
      'Requires tests when a code change is followed by a comment-only change',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );

        const commentPatch = '''
@@ -128,7 +128,7 @@

 /// Insert interesting comment here.
 ///
-/// More details here, but some of them are wrong.
+/// These are the right details!
 void foo() {
   int bar = 0;
   String baz = '';
''';

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()..filename = 'packages/flutter/blah.dart',
            PullRequestFile()
              ..filename = 'packages/flutter/comment_only.dart'
              ..additionsCount = 1
              ..deletionsCount = 1
              ..changesCount = 2
              ..patch = commentPatch,
          ]),
        );

        when(
          issuesService.listCommentsByIssue(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<IssueComment>.value(
            IssueComment()..body = 'some other comment',
          ),
        );

        await tester.post(webhook);

        verify(
          issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, [
            kMissingTestsLabel,
          ]),
        ).called(1);

        verify(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        ).called(1);
      },
    );

    test(
      'Does not mark missing-tests when engine code has engine tests and framework has only exempt files',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: issueNumber,
        );

        when(
          pullRequestsService.listFiles(Config.flutterSlug, issueNumber),
        ).thenAnswer(
          (_) => Stream<PullRequestFile>.fromIterable(<PullRequestFile>[
            PullRequestFile()..filename = 'engine/src/flutter/fml/blah.cc',
            PullRequestFile()
              ..filename = 'engine/src/flutter/fml/blah_unittests.cc',
            PullRequestFile()..filename = 'packages/flutter/README.md',
          ]),
        );

        await tester.post(webhook);

        verifyNever(
          issuesService.addLabelsToIssue(Config.flutterSlug, issueNumber, [
            kMissingTestsLabel,
          ]),
        );

        verifyNever(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            argThat(contains(config.missingTestsPullRequestMessageValue)),
          ),
        );
      },
    );

    test('Skips labeling or commenting on autorolls', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: issueNumber,
        login: 'engine-flutter-autoroll',
      );

      await tester.post(webhook);

      verifyNever(issuesService.createComment(any, issueNumber, any));
    });

    test(
      'Comments on PR but does not schedule builds for unmergeable PRs',
      () async {
        const issueNumber = 12345;
        tester.message = generateGithubWebhookMessage(
          action: 'labeled',
          number: issueNumber,
          // This PR is unmergeable (probably merge conflict)
          mergeable: false,
          labeledLabel: labelEventMap,
        );

        await tester.post(webhook);
        verify(
          issuesService.createComment(
            Config.flutterSlug,
            issueNumber,
            config.mergeConflictPullRequestMessage,
          ),
        );
      },
    );

    test('When synchronized, does nothing', () async {
      const issueNumber = 12345;
      var batchRequestCalled = false;

      Future<bbv2.BatchResponse> getBatchResponse(
        bbv2.BatchRequest _,
        String _,
      ) async {
        batchRequestCalled = true;
        return bbv2.BatchResponse(
          responses: <bbv2.BatchResponse_Response>[
            bbv2.BatchResponse_Response(
              searchBuilds: bbv2.SearchBuildsResponse(
                builds: <bbv2.Build>[
                  bbv2.Build(
                    number: 999,
                    builder: bbv2.BuilderID(builder: 'Linux'),
                    status: bbv2.Status.SUCCESS,
                  ),
                ],
              ),
            ),
            bbv2.BatchResponse_Response(
              searchBuilds: bbv2.SearchBuildsResponse(
                builds: <bbv2.Build>[
                  bbv2.Build(
                    number: 998,
                    builder: bbv2.BuilderID(builder: 'Linux'),
                    status: bbv2.Status.SUCCESS,
                  ),
                ],
              ),
            ),
          ],
        );
      }

      fakeBuildBucketClient.batchResponse = getBatchResponse;

      tester.message = generateGithubWebhookMessage(
        action: 'synchronize',
        number: issueNumber,
      );

      final mockRepositoriesService = MockRepositoriesService();
      when(gitHubClient.repositories).thenReturn(mockRepositoriesService);

      await tester.post(webhook);
      expect(batchRequestCalled, isFalse);
    });

    test('Removes the "autosubmit" label on dequeued', () async {
      const issueNumber = 123;

      tester.message = generateGithubWebhookMessage(
        action: 'dequeued',
        number: issueNumber,
        withAutosubmit: true,
      );

      await tester.post(webhook);

      expect(githubService.removedLabels, [
        (RepositorySlug('flutter', 'flutter'), 123, 'autosubmit'),
      ]);
    });

    test(
      'Does not try to remove the "autosubmit" label on dequeued if it is not there',
      () async {
        const issueNumber = 123;

        tester.message = generateGithubWebhookMessage(
          action: 'dequeued',
          number: issueNumber,
          withAutosubmit: false,
        );

        await tester.post(webhook);

        expect(githubService.removedLabels, isEmpty);
      },
    );

    group('BuildBucket', () {
      const issueNumber = 123;

      Future<void> testActions(
        String action, {
        String headSha = 'be6ff099a4ee56e152a5fa2f37edd10f79d1269a',
      }) async {
        when(issuesService.listLabelsByIssue(any, issueNumber)).thenAnswer((_) {
          return Stream<IssueLabel>.fromIterable(<IssueLabel>[
            IssueLabel()..name = 'Random Label',
          ]);
        });

        fakeBuildBucketClient.batchResponse = (_, _) =>
            Future<bbv2.BatchResponse>.value(
              bbv2.BatchResponse(
                responses: <bbv2.BatchResponse_Response>[
                  bbv2.BatchResponse_Response(
                    searchBuilds: bbv2.SearchBuildsResponse(
                      builds: <bbv2.Build>[],
                    ),
                  ),
                  bbv2.BatchResponse_Response(
                    searchBuilds: bbv2.SearchBuildsResponse(
                      builds: <bbv2.Build>[],
                    ),
                  ),
                ],
              ),
            );

        tester.message = generateGithubWebhookMessage(
          action: action,
          number: 1,
          headSha: headSha,
          labeledLabel: action == 'labeled' ? labelEventMap : null,
        );

        await tester.post(webhook);
      }

      test('Edited Action works properly', () async {
        await testActions('edited');
      });

      test('Opened Action works properly', () async {
        await testActions('opened');
      });

      test('Ready_for_review Action works properly', () async {
        await testActions('ready_for_review');
      });

      test('Reopened Action works properly and issues a warning', () async {
        await testActions('reopened');
        verify(
          issuesService.createComment(
            any,
            any,
            argThat(contains('push a blank commit')),
          ),
        );
      });

      test('Labeled Action works properly', () async {
        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          pullRequest: generatePullRequest(
            number: 1,
            headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
          ),
          checks: [],
        );
        await testActions(
          'labeled',
          headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
        );
      });

      test('Synchronize Action works properly', () async {
        await testActions('synchronize');
      });

      test('Tries to schedule tests for a duplicate SHA warns', () async {
        final pr = generatePullRequest(
          number: 1,
          headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
        );
        final checkRunGuard = generateCheckRun(
          1,
          name: Config.kDashboardCheckName,
        );
        await UnifiedCheckRun.initializeCiStagingDocument(
          firestoreService: firestore,
          slug: Config.flutterSlug,
          sha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
          stage: CiStage.fusionEngineBuild,
          tasks: [],
          config: config,
          pullRequest: pr,
          dashboardChecks: checkRunGuard,
        );
        config.maxFilesChangedForSkippingEnginePhaseValue = 1;
        await testActions(
          'labeled',
          headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
        );
        verify(
          issuesService.createComment(
            any,
            any,
            argThat(contains('push a blank commit')),
          ),
        );
      });

      test(
        'When synchronized, cancels existing builds and schedules new ones',
        () async {
          fakeBuildBucketClient.batchResponse = (_, _) =>
              Future<bbv2.BatchResponse>.value(
                bbv2.BatchResponse(
                  responses: <bbv2.BatchResponse_Response>[
                    bbv2.BatchResponse_Response(
                      searchBuilds: bbv2.SearchBuildsResponse(
                        builds: <bbv2.Build>[
                          bbv2.Build(
                            number: 999,
                            builder: bbv2.BuilderID(builder: 'Linux'),
                            status: bbv2.Status.ENDED_MASK,
                          ),
                        ],
                      ),
                    ),
                    bbv2.BatchResponse_Response(
                      searchBuilds: bbv2.SearchBuildsResponse(
                        builds: <bbv2.Build>[
                          bbv2.Build(
                            number: 998,
                            builder: bbv2.BuilderID(builder: 'Linux'),
                            status: bbv2.Status.ENDED_MASK,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );

          tester.message = generateGithubWebhookMessage(
            action: 'synchronize',
            number: issueNumber,
          );
          final mockRepositoriesService = MockRepositoriesService();
          when(gitHubClient.repositories).thenReturn(mockRepositoriesService);

          await tester.post(webhook);
        },
      );
    });

    test(
      'on "pull_request/labeled" refreshes pull request info and calls PullRequestLabelProcessor',
      () async {
        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          pullRequest: generatePullRequest(
            number: 123,
            headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
            repo: 'packages',
            labels: [/*Intentionally left empty*/],
          ),
          checks: [generateCheckRun(1, name: 'Linux repo_checks')],
        );

        tester.message = generateGithubWebhookMessage(
          action: 'labeled',
          number: 123,
          baseRef: 'master',
          headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
          slug: Config.flutterSlug,
          includeChanges: true,
        );

        await tester.post(webhook);

        verify(mockPullRequestLabelProcessor.processLabels()).called(1);
      },
    );

    // Regression test for https://github.com/flutter/flutter/issues/170300.
    test('on "labeled" updates the stored PR in Firestore', () async {
      // Store an "older" version of a PR without `override: ...` labels.
      await PrCheckRuns.initializeDocument(
        firestoreService: firestore,
        pullRequest: generatePullRequest(
          number: 123,
          headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
          repo: 'packages',
          labels: [/*Intentionally left empty*/],
        ),
        checks: [generateCheckRun(1, name: 'Linux repo_checks')],
      );

      tester.message = generateGithubWebhookMessage(
        action: 'labeled',
        number: 123,
        baseRef: 'main',
        headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
        slug: Config.packagesSlug,
        additionalLabels: ['override: do-things'],
      );

      await tester.post(webhook);

      verify(mockPullRequestLabelProcessor.processLabels()).called(1);

      expect(
        firestore,
        existsInStorage(PrCheckRuns.metadata, [
          isPrCheckRun
              .hasSha('66d6bd9a3f79a36fe4f5178ccefbc781488a596c')
              .hasPullRequest(
                isA<PullRequest>()
                    .having((r) => r.number, 'number', 123)
                    .having(
                      (r) => r.labels,
                      'labels',
                      contains(
                        isA<IssueLabel>().having(
                          (r) => r.name,
                          'name',
                          'override: do-things',
                        ),
                      ),
                    ),
              ),
        ]),
      );
    });

    // Regression test for https://github.com/flutter/flutter/issues/171092.
    test('on "labeled" for a new SHA, does not crash', () async {
      // Intentionally do not store a PrCheckRun.
      expect(firestore, existsInStorage(PrCheckRuns.metadata, isEmpty));

      tester.message = generateGithubWebhookMessage(
        action: 'labeled',
        number: 123,
        baseRef: 'main',
        headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
        slug: Config.packagesSlug,
        additionalLabels: ['override: do-things'],
      );

      await tester.post(webhook);

      verify(mockPullRequestLabelProcessor.processLabels()).called(1);

      expect(firestore, existsInStorage(PrCheckRuns.metadata, isEmpty));
      expect(
        log,
        bufferedLoggerOf(
          contains(logThat(message: contains('No PR found for SHA'))),
        ),
      );
    });

    group('PullRequestLabelProcessor.processLabels', () {
      test('applies emergency label on approved PRs', () async {
        final pullRequest = generatePullRequest(
          number: 123,
          headSha: '6dcb09b5b57875f334f61aebed695e2e4193db5e',
          labels: [IssueLabel(name: 'emergency')],
        );

        githubService.checkRunsMock = '''{
  "total_count": 1,
  "check_runs": [
    {
      "id": 2,
      "head_sha": "6dcb09b5b57875f334f61aebed695e2e4193db5e",
      "external_id": "",
      "details_url": "https://example.com",
      "status": "in_progress",
      "started_at": "2018-05-04T01:14:52Z",
      "name": "Merge Queue Guard",
      "check_suite": {
        "id": 5
      }
    }
  ]
}''';

        final pullRequestLabelProcessor = PullRequestLabelProcessor(
          config: config,
          githubService: githubService,
          pullRequest: pullRequest,
        );

        await pullRequestLabelProcessor.processLabels();

        expect(
          log,
          bufferedLoggerOf(
            containsAll([
              logThat(
                message: equals(
                  'PullRequestLabelProcessor(flutter/flutter/pull/123): attempting to unlock the Merge Queue Guard for emergency',
                ),
              ),
              logThat(
                message: equals(
                  'PullRequestLabelProcessor(flutter/flutter/pull/123): unlocked "Merge Queue Guard", allowing it to land as an emergency.',
                ),
              ),
            ]),
          ),
        );
      });

      test(
        'logs and gracefully skips emergency label on missing checkruns',
        () async {
          final pullRequest = generatePullRequest(
            number: 123,
            headSha: '6dcb09b5b57875f334f61aebed695e2e4193db5e',
            labels: [IssueLabel(name: 'emergency')],
          );

          githubService.checkRunsMock = '''{
  "total_count": 1,
  "check_runs": [
    {
      "id": 2,
      "head_sha": "6dcb09b5b57875f334f61aebed695e2e4193db5e",
      "external_id": "",
      "details_url": "https://example.com",
      "status": "in_progress",
      "started_at": "2018-05-04T01:14:52Z",
      "name": "Not A Guard For Sure",
      "check_suite": {
        "id": 5
      }
    }
  ]
}''';

          final pullRequestLabelProcessor = PullRequestLabelProcessor(
            config: config,
            githubService: githubService,
            pullRequest: pullRequest,
          );

          await pullRequestLabelProcessor.processLabels();

          expect(
            log,
            bufferedLoggerOf(
              containsAll([
                logThat(
                  message: contains(
                    'attempting to unlock the Merge Queue Guard for emergency',
                  ),
                ),
                logThat(
                  message: contains(
                    'failed to process the emergency label. "Merge Queue Guard" check run is missing.',
                  ),
                ),
              ]),
            ),
          );
        },
      );

      test(
        'does nothing w.r.t. emergency label when the label is missing',
        () async {
          final pullRequest = generatePullRequest(number: 123);

          final pullRequestLabelProcessor = PullRequestLabelProcessor(
            config: config,
            githubService: githubService,
            pullRequest: pullRequest,
          );

          await pullRequestLabelProcessor.processLabels();

          expect(
            log,
            bufferedLoggerOf(
              containsAll([
                logThat(
                  message: equals(
                    'PullRequestLabelProcessor(flutter/flutter/pull/123): no emergency label; moving on.',
                  ),
                ),
              ]),
            ),
          );
        },
      );

      test('leaves educational comment for new emergency PRs', () async {
        final pullRequest = generatePullRequest(
          number: 123,
          headSha: '6dcb09b5b57875f334f61aebed695e2e4193db5e',
          labels: [IssueLabel(name: 'emergency')],
        );
        githubService.createdComments.clear();
        githubService.checkRunsMock = '''{
  "total_count": 1,
  "check_runs": [
    {
      "id": 2,
      "head_sha": "6dcb09b5b57875f334f61aebed695e2e4193db5e",
      "external_id": "",
      "details_url": "https://example.com",
      "status": "in_progress",
      "started_at": "2018-05-04T01:14:52Z",
      "name": "Merge Queue Guard",
      "check_suite": {
        "id": 5
      }
    }
  ]
}''';

        final pullRequestLabelProcessor = PullRequestLabelProcessor(
          config: config,
          githubService: githubService,
          pullRequest: pullRequest,
        );

        await pullRequestLabelProcessor.processLabels();

        expect(githubService.createdComments, [
          (
            RepositorySlug.full('flutter/flutter'),
            issueNumber: 123,
            body: PullRequestLabelProcessor.kEmergencyLabelEducation,
          ),
        ]);
      });

      test(
        'leaves only one educational comment for new emergency PRs',
        () async {
          final pullRequest = generatePullRequest(
            number: 123,
            headSha: '6dcb09b5b57875f334f61aebed695e2e4193db5e',
            labels: [IssueLabel(name: 'emergency')],
          );
          githubService.createdComments.clear();
          githubService.checkRunsMock = '''{
  "total_count": 1,
  "check_runs": [
    {
      "id": 2,
      "head_sha": "6dcb09b5b57875f334f61aebed695e2e4193db5e",
      "external_id": "",
      "details_url": "https://example.com",
      "status": "in_progress",
      "started_at": "2018-05-04T01:14:52Z",
      "name": "Merge Queue Guard",
      "check_suite": {
        "id": 5
      }
    }
  ]
}''';

          final pullRequestLabelProcessor = PullRequestLabelProcessor(
            config: config,
            githubService: githubService,
            pullRequest: pullRequest,
          );

          githubService.commentExistsCalls.clear();
          githubService.commentExistsMock = false;
          await pullRequestLabelProcessor.processLabels();
          githubService.commentExistsMock = true;
          await pullRequestLabelProcessor.processLabels();

          expect(githubService.createdComments, [
            (
              RepositorySlug.full('flutter/flutter'),
              issueNumber: 123,
              body: PullRequestLabelProcessor.kEmergencyLabelEducation,
            ),
          ]);
          expect(githubService.commentExistsCalls, hasLength(2));
        },
      );
    });
  });

  group('github webhook check_run event', () {
    test('processes check run event', () async {
      tester.message = generateCheckRunEvent();

      await tester.post(webhook);
    });

    test('processes completed check run event', () async {
      tester.message = generateCheckRunEvent(
        action: 'completed',
        numberOfPullRequests: 0,
      );

      await tester.post(webhook);
    });
  });

  group('github webhook push event', () {
    test('handles push events for flutter/flutter beta branch', () async {
      tester.message = generatePushMessage('beta', 'flutter', 'flutter');

      await tester.post(webhook);

      verify(commitService.handlePushGithubRequest(any)).called(1);
    });

    test('handles push events for flutter/flutter stable branch', () async {
      tester.message = generatePushMessage('stable', 'flutter', 'flutter');

      await tester.post(webhook);

      verify(commitService.handlePushGithubRequest(any)).called(1);
    });

    test(
      'does not handle push events for branches that are not beta|stable',
      () async {
        tester.message = generatePushMessage('main', 'flutter', 'flutter');

        await tester.post(webhook);

        verifyNever(commitService.handlePushGithubRequest(any)).called(0);
      },
    );

    test(
      'does not handle push events for repositories that are not flutter/flutter',
      () async {
        tester.message = generatePushMessage('beta', 'flutter', 'packages');

        await tester.post(webhook);

        verifyNever(commitService.handlePushGithubRequest(any)).called(0);
      },
    );
  });

  group('github webhook create event', () {
    test(
      'Does not create a new commit due to not being a candidate branch',
      () async {
        tester.message = generateCreateBranchMessage(
          'cool-branch',
          'flutter/flutter',
        );

        await tester.post(webhook);

        verifyNever(commitService.handleCreateGithubRequest(any)).called(0);
      },
    );

    test('Creates a new commit due to being a candidate branch', () async {
      tester.message = generateCreateBranchMessage(
        'flutter-1.2-candidate.3',
        'flutter/flutter',
      );

      await tester.post(webhook);

      verify(commitService.handleCreateGithubRequest(any)).called(1);
    });
  });

  group('github webhook issues event', () {
    test('handles issues closed event to unsuppress tests', () async {
      const issueLink = 'https://github.com/flutter/flutter/issues/999';
      final testDoc = SuppressedTest(
        name: 'Linux fu',
        repository: 'flutter/flutter',
        issueLink: issueLink,
        isSuppressed: true,
        createTimestamp: DateTime.utc(2026, 1, 1),
      );
      await firestore.createDocument(
        testDoc,
        collectionId: SuppressedTest.kCollectionId,
      );

      tester.message = generateIssueMessage(
        action: 'closed',
        htmlUrl: issueLink,
        login: 'octocat',
      );

      await tester.post(webhook);

      final latest = await SuppressedTest.getLatest(
        firestore,
        'flutter/flutter',
        'Linux fu',
      );
      expect(latest, isNotNull);
      expect(latest!.isSuppressed, isFalse);
      expect(latest.updates.last['user'], 'octocat');
      expect(
        latest.updates.last['note'],
        contains('Automatic unsuppression: issue $issueLink was closed.'),
      );
    });

    test('handles issues reopened event to re-suppress tests', () async {
      const issueLink = 'https://github.com/flutter/flutter/issues/999';
      final testDoc = SuppressedTest(
        name: 'Linux fu',
        repository: 'flutter/flutter',
        issueLink: issueLink,
        isSuppressed: false,
        createTimestamp: DateTime.utc(2026, 1, 1),
      );
      await firestore.createDocument(
        testDoc,
        collectionId: SuppressedTest.kCollectionId,
      );

      tester.message = generateIssueMessage(
        action: 'reopened',
        htmlUrl: issueLink,
        login: 'octocat',
      );

      await tester.post(webhook);

      final latest = await SuppressedTest.getLatest(
        firestore,
        'flutter/flutter',
        'Linux fu',
      );
      expect(latest, isNotNull);
      expect(latest!.isSuppressed, isTrue);
      expect(latest.updates.last['user'], 'octocat');
      expect(
        latest.updates.last['note'],
        contains('Automatic re-suppression: issue $issueLink was reopened.'),
      );
    });
  });

  group('github webhook merge_group event', () {
    setUpAll(() {
      Scheduler.debugCheckPretendDelay = Duration.zero;
    });

    setUp(() {
      gerritService.commitsValue = [
        generateGerritCommit('c9affbbb12aa40cb3afbe94b9ea6b119a256bebf', 1),
      ];
    });

    test('checks_requested success for non-fusion repository (simulated)', () async {
      tester.message = generateMergeGroupMessage(
        repository: 'flutter/packages',
        action: 'checks_requested',
        message: 'Implement an amazing feature',
      );

      await tester.post(webhook);

      verify(
        mockGithubChecksUtil.updateCheckRun(
          any,
          any,
          any,
          status: CheckRunStatus.completed,
          conclusion: CheckRunConclusion.success,
        ),
      ).called(2);

      expect(
        log,
        bufferedLoggerOf(
          containsAllInOrder([
            logThat(message: equals('Processing merge_group')),
            logThat(
              message: equals(
                'Processing checks_requested for merge queue @ c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              ),
            ),
            logThat(
              message: equals(
                'Checks requests for merge queue @ c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              ),
            ),
            logThat(
              message: equals(
                'flutter/packages/c9affbbb12aa40cb3afbe94b9ea6b119a256bebf was found on GoB mirror. Scheduling merge group tasks',
              ),
            ),
            logThat(
              message: equals(
                'triggerTargetsForMergeGroup(flutter/packages, c9affbbb12aa40cb3afbe94b9ea6b119a256bebf, simulated): scheduling merge group checks',
              ),
            ),
            logThat(
              message: equals(
                'Unlocking check-run: Merge Queue Guard for flutter/packages/c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              ),
            ),
          ]),
        ),
      );
    });

    test(
      'checks_requested success for non-fusion repository when resetFailedCheckRun is enabled',
      () async {
        config.dynamicConfig = DynamicConfig(
          resetFailedCheckRun: ResetFailedCheckRun(useForAll: true),
        );
        tester.message = generateMergeGroupMessage(
          repository: 'flutter/packages',
          action: 'checks_requested',
          message: 'Implement an amazing feature',
        );

        await tester.post(webhook);

        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.success,
          ),
        ).called(1);
      },
    );

    test(
      '<15m merge_group/checks_requested messages are rejected (500) to signal retry',
      () async {
        tester.message = generateMergeGroupMessage(
          repository: 'flutter/flutter',
          action: 'checks_requested',
          message: 'test message',
          reason: MergeGroupEvent.dequeued,
          publishTime: fakeNow.subtract(const Duration(minutes: 5)),
          headSha: 'aaaffbbb12aa40cb3afbe94b9ea6b119a256bebf',
          headRef: 'refs/heads/gh-readonly-queue/main/some-pr',
        );

        final response = await tester.post(webhook);

        expect(response.statusCode, HttpStatus.serviceUnavailable);

        await expectLater(
          response.body.collectBytes(),
          completion(
            decodedAsJson(
              containsPair('error', contains('was not found on GoB')),
            ),
          ),
        );
      },
    );

    test(
      '>=15m merge_group/checks_requested messages are rejected (500) if branch exists to signal retry',
      () async {
        gerritService.branchesValue = [
          'refs/heads/gh-readonly-queue/main/some-pr',
        ];
        tester.message = generateMergeGroupMessage(
          repository: 'flutter/flutter',
          action: 'checks_requested',
          message: 'test message',
          reason: MergeGroupEvent.dequeued,
          publishTime: fakeNow.subtract(const Duration(minutes: 20)),
          headSha: 'aaaffbbb12aa40cb3afbe94b9ea6b119a256bebf',
          headRef: 'refs/heads/gh-readonly-queue/main/some-pr',
        );

        final response = await tester.post(webhook);

        expect(response.statusCode, HttpStatus.serviceUnavailable);
        await expectLater(
          response.body.collectBytes(),
          completion(
            decodedAsJson(
              containsPair('error', contains('was not found on GoB')),
            ),
          ),
        );
        expect(
          log,
          bufferedLoggerOf(
            contains(logThat(message: contains('but was found on GitHub'))),
          ),
        );
      },
    );

    test(
      '>=15m merge_group/checks_requested messages are rejected (404) if branch does not exist',
      () async {
        githubService.getReferenceValue = () {
          throw NotFound(githubService.github, 'Not Found');
        };
        tester.message = generateMergeGroupMessage(
          repository: 'flutter/flutter',
          action: 'checks_requested',
          message: 'test message',
          reason: MergeGroupEvent.dequeued,
          publishTime: fakeNow.subtract(const Duration(minutes: 20)),
          headSha: 'aaaffbbb12aa40cb3afbe94b9ea6b119a256bebf',
          headRef: 'refs/heads/gh-readonly-queue/main/some-pr',
        );

        final response = await tester.post(webhook);

        expect(response.statusCode, HttpStatus.notFound);
        await expectLater(
          response.body.collectBytes(),
          completion(
            decodedAsJson(
              containsPair('error', contains('was not found on GoB')),
            ),
          ),
        );
        expect(
          log,
          bufferedLoggerOf(
            contains(logThat(message: contains('appears deleted on GitHub'))),
          ),
        );
      },
    );

    test('destroyed', () async {
      tester.message = generateMergeGroupMessage(
        repository: 'flutter/flutter',
        action: 'destroyed',
        message: 'test message',
        reason: MergeGroupEvent.dequeued,
      );

      final luciLog = <String>[];

      fakeBuildBucketClient.batchResponse = (batchRequest, uri) async {
        final batchResponseRc = bbv2.BatchResponse.create();
        final batchResponseResponses = batchResponseRc.responses;

        for (final request in batchRequest.requests) {
          if (request.hasSearchBuilds()) {
            final requestSha = request.searchBuilds.predicate.tags
                .singleWhere((tag) => tag.key == 'buildset')
                .value;
            final userAgent = request.searchBuilds.predicate.tags
                .singleWhere((tag) => tag.key == 'user_agent')
                .value;
            luciLog.add('search builds for $requestSha by $userAgent');
            batchResponseResponses.add(
              bbv2.BatchResponse_Response(
                searchBuilds: bbv2.SearchBuildsResponse(
                  builds: <bbv2.Build>[
                    for (final status in bbv2.Status.values)
                      bbv2.Build(
                        id: Int64(status.value),
                        status: status,
                        builder: bbv2.BuilderID(
                          builder: 'builder_abc',
                          bucket: 'try',
                          project: 'flutter',
                        ),
                        tags: <bbv2.StringPair>[
                          bbv2.StringPair(
                            key: 'buildset',
                            value: 'pr/git/12345',
                          ),
                          bbv2.StringPair(
                            key: 'cipd_version',
                            value: 'refs/heads/main',
                          ),
                          bbv2.StringPair(
                            key: 'github_link',
                            value: 'https://github/flutter/flutter/pull/1',
                          ),
                        ],
                        input: bbv2.Build_Input(
                          properties: bbv2.Struct(
                            fields: {
                              'bringup': bbv2.Value(stringValue: 'false'),
                            },
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            );
          } else if (request.hasCancelBuild()) {
            final cancelBuildRequest = request.cancelBuild;
            luciLog.add('cancel ${cancelBuildRequest.id}');
            batchResponseResponses.add(
              bbv2.BatchResponse_Response(
                cancelBuild: bbv2.Build(id: cancelBuildRequest.id),
              ),
            );
          } else {
            throw UnimplementedError();
          }
        }
        return batchResponseRc;
      };

      await tester.post(webhook);

      expect(luciLog, <String>[
        'search builds for commit/git/c9affbbb12aa40cb3afbe94b9ea6b119a256bebf by flutter-cocoon',
        // Even though there are 8 builds in total, only 2 of them are eligible
        // for cancellation.
        'cancel ${bbv2.Status.SCHEDULED.value}',
        'cancel ${bbv2.Status.STARTED.value}',
      ]);

      expect(
        log,
        bufferedLoggerOf(
          containsAllInOrder([
            logThat(message: equals('Processing merge_group')),
            logThat(
              message: equals(
                'Processing destroyed for merge queue @ c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              ),
            ),
            logThat(
              message: equals(
                'Merge group destroyed for flutter/flutter/c9affbbb12aa40cb3afbe94b9ea6b119a256bebf because it was dequeued.',
              ),
            ),
            logThat(
              message: equals(
                'Cancelling merge group targets for c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              ),
            ),
            logThat(
              message: equals(
                'Attempting to cancel builds (v2) for git SHA c9affbbb12aa40cb3afbe94b9ea6b119a256bebf because Merge group was destroyed',
              ),
            ),
            logThat(
              message: equals('Responses from get builds batch request = 1'),
            ),
            logThat(message: contains('Found a response: searchBuilds:')),
            logThat(message: equals('Found 8 builds.')),
            logThat(message: equals('Cancelling build with build id 1.')),
            logThat(message: equals('Cancelling build with build id 2.')),
          ]),
        ),
      );
    });

    test('destroyed with no builds', () async {
      tester.message = generateMergeGroupMessage(
        repository: 'flutter/flutter',
        action: 'destroyed',
        message: 'test message',
        reason: MergeGroupEvent.invalidated,
      );

      final luciLog = <String>[];

      fakeBuildBucketClient.batchResponse = (batchRequest, uri) async {
        final batchResponseRc = bbv2.BatchResponse.create();
        final batchResponseResponses = batchResponseRc.responses;

        for (final request in batchRequest.requests) {
          if (request.hasSearchBuilds()) {
            final requestSha = request.searchBuilds.predicate.tags
                .singleWhere((tag) => tag.key == 'buildset')
                .value;
            final userAgent = request.searchBuilds.predicate.tags
                .singleWhere((tag) => tag.key == 'user_agent')
                .value;
            luciLog.add('search builds for $requestSha by $userAgent');
            batchResponseResponses.add(
              bbv2.BatchResponse_Response(
                searchBuilds: bbv2.SearchBuildsResponse(builds: <bbv2.Build>[]),
              ),
            );
          } else {
            throw UnimplementedError();
          }
        }
        return batchResponseRc;
      };

      await tester.post(webhook);

      expect(luciLog, <String>[
        'search builds for commit/git/c9affbbb12aa40cb3afbe94b9ea6b119a256bebf by flutter-cocoon',
      ]);

      expect(
        log,
        bufferedLoggerOf(
          containsAllInOrder([
            logThat(message: equals('Processing merge_group')),
            logThat(
              message: equals(
                'Processing destroyed for merge queue @ c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              ),
            ),
            logThat(
              message: equals(
                'Merge group destroyed for flutter/flutter/c9affbbb12aa40cb3afbe94b9ea6b119a256bebf because it was invalidated.',
              ),
            ),
            logThat(
              message: equals(
                'Cancelling merge group targets for c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              ),
            ),
            logThat(
              message: equals(
                'Attempting to cancel builds (v2) for git SHA c9affbbb12aa40cb3afbe94b9ea6b119a256bebf because Merge group was destroyed',
              ),
            ),
            logThat(
              message: equals('Responses from get builds batch request = 1'),
            ),
            logThat(message: contains('Found a response: searchBuilds:')),
            logThat(
              message: equals(
                'No builds found. Will not request cancellation from LUCI.',
              ),
            ),
          ]),
        ),
      );
    });

    test('does not cancel builds if destroyed because merged successfully', () async {
      tester.message = generateMergeGroupMessage(
        repository: 'flutter/flutter',
        action: 'destroyed',
        message: 'test message',
        reason: MergeGroupEvent.merged,
      );

      fakeBuildBucketClient.batchResponse = (batchRequest, uri) async {
        fail('Must not attempt to cancel builds.');
      };

      await tester.post(webhook);

      expect(
        log,
        bufferedLoggerOf(
          containsAllInOrder([
            logThat(message: equals('Processing merge_group')),
            logThat(
              message: equals(
                'Processing destroyed for merge queue @ c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              ),
            ),
            logThat(
              message: equals(
                'Merge group destroyed for flutter/flutter/c9affbbb12aa40cb3afbe94b9ea6b119a256bebf because it was merged.',
              ),
            ),
            logThat(
              message: equals(
                'Merge group for flutter/flutter/c9affbbb12aa40cb3afbe94b9ea6b119a256bebf was merged successfully.',
              ),
            ),
          ]),
        ),
      );
    });
  });

  group('CICD label', () {
    test('opened PR without CICD label does not schedule tests', () async {
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        withCicdLabel: false,
      );

      await tester.post(webhook);
      expect(scheduler.triggerPresubmitTargetsCnt, 0);
    });

    test('opened PR with CICD label does not schedule tests', () async {
      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        withCicdLabel: true,
      );

      await tester.post(webhook);

      expect(scheduler.triggerPresubmitTargetsCnt, 0);
    });

    test(
      'opened PR adds CICD label if author is member of flutter-hackers',
      () async {
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          login: 'test-flutter-hacker',
        );

        await tester.post(webhook);

        verify(
          issuesService.addLabelsToIssue(Config.flutterSlug, 123, ['CICD']),
        );
      },
    );
    test(
      'opened PR does not add CICD label if author is not member of flutter-hackers',
      () async {
        tester.message = generateGithubWebhookMessage(action: 'opened');

        await tester.post(webhook);

        verifyNever(
          issuesService.addLabelsToIssue(Config.flutterSlug, 123, any),
        );
      },
    );

    test(
      'labeled event with CICD label schedules tests on flutter/flutter',
      () async {
        tester.message = generateGithubWebhookMessage(
          action: 'labeled',
          labeledLabel: labelEventMap,
          withCicdLabel:
              true, // PR already has it, but the event is what triggers it
        );

        await tester.post(webhook);

        expect(
          log,
          bufferedLoggerOf(
            contains(
              logThat(
                message: contains('new CICD label added - scheduling tests'),
              ),
            ),
          ),
        );
        expect(scheduler.triggerPresubmitTargetsCnt, 1);
      },
    );

    test(
      'labeled event with CICD label schedules tests on flutter/packages',
      () async {
        tester.message = generateGithubWebhookMessage(
          action: 'labeled',
          labeledLabel: {...labelEventMap, 'id': Config.kCicdLabelIdPackages},
          withCicdLabel:
              true, // PR already has it, but the event is what triggers it
        );

        await tester.post(webhook);

        expect(
          log,
          bufferedLoggerOf(
            contains(
              logThat(
                message: contains('new CICD label added - scheduling tests'),
              ),
            ),
          ),
        );
        expect(scheduler.triggerPresubmitTargetsCnt, 1);
      },
    );

    test(
      'labeled event with CICD label schedules tests on flutter/cocoon',
      () async {
        tester.message = generateGithubWebhookMessage(
          action: 'labeled',
          labeledLabel: {...labelEventMap, 'id': Config.kCicdLabelIdCocoon},
          withCicdLabel:
              true, // PR already has it, but the event is what triggers it
        );

        await tester.post(webhook);

        expect(
          log,
          bufferedLoggerOf(
            contains(
              logThat(
                message: contains('new CICD label added - scheduling tests'),
              ),
            ),
          ),
        );
        expect(scheduler.triggerPresubmitTargetsCnt, 1);
      },
    );

    test(
      'synchronize event by non-privileged user removes CICD label and creates awaiting checkrun',
      () async {
        githubService.checkRunsMock = '{"total_count": 0, "check_runs": [{}]}';
        tester.message = generateGithubWebhookMessage(
          action: 'synchronize',
          withCicdLabel: true,
        );

        await tester.post(webhook);

        expect(githubService.removedLabels, [
          (Config.flutterSlug, 123, Config.kCicdLabel),
        ]);
        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            'Awaiting CICD label',
            output: anyNamed('output'),
          ),
        ).called(1);
        expect(scheduler.triggerPresubmitTargetsCnt, 0);
      },
    );

    test(
      'synchronize event by non-privileged user without label creates awaiting checkrun',
      () async {
        githubService.checkRunsMock = '{"total_count": 0, "check_runs": [{}]}';
        tester.message = generateGithubWebhookMessage(
          action: 'synchronize',
          withCicdLabel: false,
        );

        await tester.post(webhook);

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            'Awaiting CICD label',
            output: anyNamed('output'),
          ),
        ).called(1);
        expect(scheduler.triggerPresubmitTargetsCnt, 0);
      },
    );

    test(
      'synchronize event by privileged user with label schedules tests',
      () async {
        // Setup: Open PR as privileged user to populate state
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          login: 'test-flutter-hacker',
        );
        await tester.post(webhook);
        expect(scheduler.triggerPresubmitTargetsCnt, 1);

        // Act: Synchronize with label
        tester.message = generateGithubWebhookMessage(
          action: 'synchronize',
          login: 'test-flutter-hacker',
          withCicdLabel: true,
        );

        await tester.post(webhook);

        expect(scheduler.triggerPresubmitTargetsCnt, 1);
        verifyNever(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            'Awaiting CICD label',
            output: anyNamed('output'),
          ),
        );
      },
    );

    test(
      'synchronize event by privileged user without label creates awaiting checkrun',
      () async {
        githubService.checkRunsMock = '{"total_count": 0, "check_runs": [{}]}';
        tester.message = generateGithubWebhookMessage(
          action: 'synchronize',
          login: 'test-flutter-hacker',
          withCicdLabel: false,
        );

        await tester.post(webhook);

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            'Awaiting CICD label',
            output: anyNamed('output'),
          ),
        ).called(1);
        expect(scheduler.triggerPresubmitTargetsCnt, 0);
      },
    );

    test(
      'opened PR without CICD label creates "Awaiting CICD label" checkrun',
      () async {
        githubService.checkRunsMock = '{"total_count": 0, "check_runs": [{}]}';
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          withCicdLabel: false,
        );

        await tester.post(webhook);

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            'Awaiting CICD label',
            output: anyNamed('output'),
          ),
        ).called(1);
      },
    );

    test(
      'opened PR with CICD label STILL creates "Awaiting CICD label" checkrun if not exists',
      () async {
        githubService.checkRunsMock = '{"total_count": 0, "check_runs": [{}]}';
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          withCicdLabel: true,
        );

        await tester.post(webhook);

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            'Awaiting CICD label',
            output: anyNamed('output'),
          ),
        ).called(1);
      },
    );

    test(
      'labeled event with CICD label resolves "Awaiting CICD label" checkrun',
      () async {
        githubService.checkRunsMock = '''{
        "total_count": 1,
        "check_runs": [
          {
            "id": 1,
            "name": "Awaiting CICD label",
            "head_sha": "be6ff099a4ee56e152a5fa2f37edd10f79d1269a",
            "status": "in_progress",
            "started_at": "2018-05-04T01:14:52Z",
            "conclusion": null,
            "check_suite": {
              "id": 5
            }
          }
        ]
      }''';

        tester.message = generateGithubWebhookMessage(
          action: 'labeled',
          labeledLabel: labelEventMap,
          withCicdLabel: true,
        );

        await tester.post(webhook);

        expect(githubService.checkRunUpdates.length, 1);
        expect(
          githubService.checkRunUpdates.first.status,
          CheckRunStatus.completed,
        );
        expect(
          githubService.checkRunUpdates.first.conclusion,
          CheckRunConclusion.success,
        );
      },
    );
  });

  group('Redis locks', () {
    test('fails with 503 when PR is locked', () async {
      final slug = Config.flutterSlug;
      const prNumber = 123;
      final lockKey = 'pr_lock_${slug.owner}_${slug.name}_$prNumber';

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: prNumber,
      );

      // Pre-acquire lock to simulate lock held by another instance
      var lockAcquired = false;
      await cache.tryLock(lockKey, () async {
        lockAcquired = true;
        try {
          await tester.post(webhook);
          fail('Should have thrown ServiceUnavailable');
        } on ServiceUnavailable catch (e) {
          expect(e.statusCode, HttpStatus.serviceUnavailable);
          expect(e.message, contains('PR is locked by another instance'));
        }
      }, const Duration(minutes: 5));

      expect(lockAcquired, isTrue);
    });
  });

  group('github webhook workflow_job event', () {
    PushMessage workflowJobMessage({
      required String payload,
      String? publishTime,
    }) {
      final msg = pb.GithubWebhookMessage(
        event: 'workflow_job',
        payload: payload,
      );
      return PushMessage(
        data: msg.writeToJson(),
        messageId: 'abc123',
        publishTime: publishTime,
      );
    }

    void expectWarning(String substring) {
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              message: contains(substring),
              severity: equals(Severity.warning),
            ),
          ),
        ),
      );
    }

    test('returns 200 for ignored workflow_job events', () async {
      contentAwareHash.nextStatusReturn = (
        status: MergeQueueHashStatus.ignoreJob,
        contentHash: '',
      );
      tester.message = workflowJobMessage(
        payload: workflowJobTemplate(action: 'in_progress'),
        publishTime: fakeNow.toUtc().toIso8601String(),
      );

      expect((await tester.post(webhook)).statusCode, HttpStatus.ok);
    });

    test('<15m hashUnavailable returns 503 for Pub/Sub retry', () async {
      contentAwareHash.nextStatusReturn = (
        status: MergeQueueHashStatus.hashUnavailable,
        contentHash: '',
      );
      tester.message = workflowJobMessage(
        payload: workflowJobTemplate(),
        publishTime: fakeNow
            .subtract(const Duration(minutes: 5))
            .toUtc()
            .toIso8601String(),
      );

      final response = await tester.post(webhook);
      expect(response.statusCode, HttpStatus.serviceUnavailable);
      await expectLater(
        response.body.collectBytes(),
        completion(
          decodedAsJson(
            containsPair(
              'error',
              contains('Content-aware hash not yet available'),
            ),
          ),
        ),
      );
    });

    test('>=15m hashUnavailable ACKs with 200 and warns', () async {
      contentAwareHash.nextStatusReturn = (
        status: MergeQueueHashStatus.hashUnavailable,
        contentHash: '',
      );
      tester.message = workflowJobMessage(
        payload: workflowJobTemplate(),
        publishTime: fakeNow
            .subtract(const Duration(minutes: 20))
            .toUtc()
            .toIso8601String(),
      );

      expect((await tester.post(webhook)).statusCode, HttpStatus.ok);
      expectWarning('exceeded retry window');
    });

    test('missing or malformed publishTime ACKs with 200 and warns', () async {
      for (final publishTime in [null, 'not-a-timestamp']) {
        contentAwareHash.nextStatusReturn = (
          status: MergeQueueHashStatus.hashUnavailable,
          contentHash: '',
        );
        tester.message = workflowJobMessage(
          payload: workflowJobTemplate(),
          publishTime: publishTime,
        );
        expect((await tester.post(webhook)).statusCode, HttpStatus.ok);
      }
      expectWarning('missing or unparseable publishTime; not retrying');
    });

    test('malformed workflow_job payload ACKs with 200 and warns', () async {
      tester.message = workflowJobMessage(
        payload: 'not valid json',
        publishTime: fakeNow.toUtc().toIso8601String(),
      );

      expect((await tester.post(webhook)).statusCode, HttpStatus.ok);
      expectWarning('Failed to parse workflow_job event');
    });
  });
}

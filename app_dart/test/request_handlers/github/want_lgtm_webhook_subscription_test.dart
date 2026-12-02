// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/protos.dart' as pb;
import 'package:cocoon_service/src/model/luci/pubsub_message.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/github_service.dart';
import 'package:cocoon_service/src/service/scheduler/process_check_run_result.dart';
import 'package:github/github.dart' hide Branch, CheckRun;
import 'package:github/github.dart' as github show CheckRun;
import 'package:googleapis/firestore/v1.dart'
    show BatchWriteRequest, BatchWriteResponse, CommitResponse, Document, Write;
import 'package:graphql/client.dart' show GraphQLClient;
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../../src/request_handling/subscription_tester.dart';

final class _PrCall {
  const _PrCall(this.slug, this.prNumber, this.triggerReason);
  final RepositorySlug slug;
  final int prNumber;
  final String? triggerReason;
}

final class _MgCall {
  const _MgCall(this.slug, this.prNumber, this.mergeGroupSha);
  final RepositorySlug slug;
  final int prNumber;
  final String mergeGroupSha;
}

final class _FakeWantLgtmReconciler implements WantLgtmReconciler {
  final List<_PrCall> prCalls = [];
  final List<_MgCall> mgCalls = [];

  @override
  Future<WantLgtmReconcileResult> reconcilePullRequest(
    RepositorySlug slug,
    int prNumber, {
    PullRequest? pullRequest,
    String? triggerReason,
  }) async {
    prCalls.add(_PrCall(slug, prNumber, triggerReason));
    return const WantLgtmReconcileSkipped(reason: 'fake');
  }

  @override
  Future<github.CheckRun> reconcileMergeGroup({
    required RepositorySlug slug,
    required int prNumber,
    required String mergeGroupSha,
  }) async {
    mgCalls.add(_MgCall(slug, prNumber, mergeGroupSha));
    return WantLgtmCheckWriter.checkRunWithId(999);
  }
}

final class _TrackingConfig extends FakeConfig {
  _TrackingConfig({
    super.githubClient,
    super.githubService,
    super.githubGraphQLClient,
    super.rollerAccountsValue,
    required this.events,
    this.throwOnGraphQLClient = false,
  });

  final List<String> events;
  final bool throwOnGraphQLClient;

  @override
  Future<GraphQLClient> createGitHubGraphQLClient() async {
    events.add('createGitHubGraphQLClient');
    if (throwOnGraphQLClient) {
      throw StateError('Secret manager unavailable');
    }
    return super.createGitHubGraphQLClient();
  }
}

final class _TrackingCacheService extends InMemoryCacheService {
  _TrackingCacheService(this.events);

  final List<String> events;

  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) {
    return super.tryLock(
      key,
      () async {
        events.add('lock_acquired:$key');
        try {
          await block();
        } finally {
          events.add('lock_released:$key');
        }
      },
      ttl,
      retries,
    );
  }
}

final class _TrackingFirestoreService extends Fake implements FirestoreService {
  _TrackingFirestoreService(this._delegate, this.events);

  final FakeFirestoreService _delegate;
  final List<String> events;

  @override
  Future<Document?> getDocumentOrNull(
    String name, {
    Transaction? transaction,
  }) async {
    if (name.contains('/${WantLgtmState.kCollectionId}/')) {
      events.add('wantLgtmState_read');
    }
    return _delegate.getDocumentOrNull(name, transaction: transaction);
  }

  @override
  Future<Document> getDocument(String name, {Transaction? transaction}) =>
      _delegate.getDocument(name, transaction: transaction);

  @override
  Future<Document> createDocument(
    Document document, {
    required String collectionId,
    String? documentId,
  }) => _delegate.createDocument(
    document,
    collectionId: collectionId,
    documentId: documentId,
  );

  @override
  Future<BatchWriteResponse> batchWriteDocuments(
    BatchWriteRequest request,
    String database,
  ) => _delegate.batchWriteDocuments(request, database);

  @override
  Future<CommitResponse> writeViaTransaction(List<Write> writes) =>
      _delegate.writeViaTransaction(writes);

  @override
  Future<Transaction> beginTransaction() => _delegate.beginTransaction();

  @override
  Future<CommitResponse> commit(Transaction transaction, List<Write> writes) =>
      _delegate.commit(transaction, writes);

  @override
  Future<void> rollback(Transaction transaction) =>
      _delegate.rollback(transaction);

  @override
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    Transaction? transaction,
  }) => _delegate.query(
    collectionId,
    filterMap,
    limit: limit,
    orderMap: orderMap,
    compositeFilterOp: compositeFilterOp,
    transaction: transaction,
  );
}

void main() {
  useTestLoggerPerTest();

  setUpAll(() {
    provideDummy<ProcessCheckRunResult>(const ProcessCheckRunResult.success());
  });

  final slug = RepositorySlug('flutter', 'flutter');
  const prNumber = 123;
  const headSha = 'abc';

  late FakeConfig config;
  late MockGitHub gitHubClient;
  late FakeGithubService githubService;
  late MockCommitService commitService;
  late MockScheduler scheduler;
  late FakeGerritService gerritService;
  late FakeFirestoreService firestore;
  late MockIssuesService issuesService;
  late MockPullRequestsService pullRequestsService;
  late MockPullRequestLabelProcessor pullRequestLabelProcessor;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late _FakeWantLgtmReconciler fakeReconciler;
  late SubscriptionTester tester;
  late GithubWebhookSubscription webhook;

  setUp(() {
    gitHubClient = MockGitHub();
    githubService = FakeGithubService();
    commitService = MockCommitService();
    scheduler = MockScheduler();
    gerritService = FakeGerritService();
    firestore = FakeFirestoreService();
    issuesService = MockIssuesService();
    pullRequestsService = MockPullRequestsService();
    pullRequestLabelProcessor = MockPullRequestLabelProcessor();
    mockGithubChecksUtil = MockGithubChecksUtil();
    fakeReconciler = _FakeWantLgtmReconciler();

    config = FakeConfig(
      githubClient: gitHubClient,
      githubService: githubService,
      rollerAccountsValue: const <String>{'dependabot'},
    );
    config.dynamicConfig = DynamicConfig(
      wantLgtm: WantLgtmFlags(
        enabled: true,
        enabledRepos: const <String>['flutter/flutter'],
      ),
    );

    when(gitHubClient.issues).thenReturn(issuesService);
    when(gitHubClient.pullRequests).thenReturn(pullRequestsService);
    when(
      pullRequestsService.listFiles(slug, prNumber),
    ).thenAnswer((_) => const Stream<PullRequestFile>.empty());
    when(
      issuesService.listCommentsByIssue(slug, prNumber),
    ).thenAnswer((_) => const Stream<IssueComment>.empty());
    when(
      issuesService.createComment(any, any, any),
    ).thenAnswer((_) async => IssueComment());
    when(pullRequestLabelProcessor.processLabels()).thenAnswer((_) async {});
    when(
      scheduler.createAwaitingCicdLabelCheckRun(any, any),
    ).thenAnswer((_) async => null);

    when(
      scheduler.processCheckRun(any),
    ).thenAnswer((_) async => const ProcessCheckRunResult.success());
    when(
      scheduler.handleMergeGroupEvent(
        mergeGroupEvent: anyNamed('mergeGroupEvent'),
      ),
    ).thenAnswer((_) async => true);
    when(
      mockGithubChecksUtil.updateCheckRun(
        any,
        any,
        any,
        status: anyNamed('status'),
        conclusion: anyNamed('conclusion'),
        detailsUrl: anyNamed('detailsUrl'),
        output: anyNamed('output'),
      ),
    ).thenAnswer((_) async {});

    tester = SubscriptionTester(request: FakeHttpRequest());
    webhook = GithubWebhookSubscription(
      cache: CacheService.inMemory(),
      config: config,
      scheduler: scheduler,
      gerritService: gerritService,
      commitService: commitService,
      firestore: firestore,
      pullRequestLabelProcessorProvider:
          ({
            required Config config,
            required GithubService githubService,
            required PullRequest pullRequest,
          }) => pullRequestLabelProcessor,
      wantLgtmReconciler: fakeReconciler,
      githubChecksUtil: mockGithubChecksUtil,
    );
  });

  group('pull_request routing to WANT_LGTM reconciler', () {
    for (final action in const <String>[
      'opened',
      'synchronize',
      'edited',
      'ready_for_review',
      'reopened',
      'review_requested',
      'review_request_removed',
    ]) {
      test('routes action $action to reconciler', () async {
        tester.message = generateGithubWebhookMessage(
          action: action,
          number: prNumber,
          slug: slug,
          headSha: headSha,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, hasLength(1));
        final call = fakeReconciler.prCalls.single;
        expect(call.slug, slug);
        expect(call.prNumber, prNumber);
        expect(call.triggerReason, action);
      });
    }

    test(
      'waives in_progress check run to neutral on GitHub and Firestore on closed event',
      () async {
        firestore.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: prNumber,
            headSha: 'stored_check_run_sha',
            checkRunId: 9001,
            checkRunStatus: 'in_progress',
            checkRunTitle: 'Waiting on alice',
            directive: 'alice',
          ),
        );

        tester.message = generateGithubWebhookMessage(
          action: 'closed',
          number: prNumber,
          slug: slug,
          headSha: headSha,
          merged: false,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, isEmpty);

        verify(
          mockGithubChecksUtil.updateCheckRun(
            config,
            slug,
            argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 9001)),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.neutral,
            detailsUrl: 'https://github.com/flutter/flutter/pull/$prNumber',
            output: anyNamed('output'),
          ),
        ).called(1);

        final state = await WantLgtmState.fromFirestoreOrNull(
          firestoreService: firestore,
          slug: slug,
          pr: prNumber,
        );
        expect(state?.headSha, 'stored_check_run_sha');
        expect(state?.checkRunStatus, 'completed');
        expect(state?.checkRunConclusion, 'neutral');
        expect(state?.checkRunTitle, 'WANT_LGTM: waived (PR closed)');
        expect(state?.directive, isNull);
      },
    );

    test(
      'skips GitHub check run update on closed event when state is already completed',
      () async {
        firestore.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: prNumber,
            headSha: headSha,
            checkRunId: 9002,
            checkRunStatus: 'completed',
            checkRunConclusion: 'success',
            checkRunTitle: 'WANT_LGTM: satisfied',
          ),
        );

        tester.message = generateGithubWebhookMessage(
          action: 'closed',
          number: prNumber,
          slug: slug,
          headSha: headSha,
          merged: false,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
          ),
        );
      },
    );

    test(
      'isolates GitHub error when waiving WANT_LGTM check run on closed event',
      () async {
        firestore.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: prNumber,
            headSha: headSha,
            checkRunId: 9003,
            checkRunStatus: 'in_progress',
            checkRunTitle: 'Waiting on alice',
          ),
        );
        when(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
          ),
        ).thenThrow(Exception('GitHub 500'));

        tester.message = generateGithubWebhookMessage(
          action: 'closed',
          number: prNumber,
          slug: slug,
          headSha: headSha,
          merged: false,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        verify(
          mockGithubChecksUtil.updateCheckRun(
            config,
            slug,
            argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 9003)),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.neutral,
            detailsUrl: 'https://github.com/flutter/flutter/pull/$prNumber',
            output: anyNamed('output'),
          ),
        ).called(1);

        final state = await WantLgtmState.fromFirestoreOrNull(
          firestoreService: firestore,
          slug: slug,
          pr: prNumber,
        );
        expect(state?.checkRunStatus, 'in_progress');
        expect(state?.checkRunConclusion, isNull);
      },
    );
  });

  group('pull_request lazy reconciler resolution', () {
    GithubWebhookSubscription buildTrackingWebhook({
      required List<String> events,
      required WantLgtmFlags wantLgtmFlags,
      bool throwOnGraphQLClient = false,
    }) {
      final trackingConfig = _TrackingConfig(
        githubClient: gitHubClient,
        githubService: githubService,
        githubGraphQLClient: FakeGraphQLClient(),
        rollerAccountsValue: const <String>{'dependabot'},
        events: events,
        throwOnGraphQLClient: throwOnGraphQLClient,
      )..dynamicConfig = DynamicConfig(wantLgtm: wantLgtmFlags);
      return GithubWebhookSubscription(
        cache: _TrackingCacheService(events),
        config: trackingConfig,
        scheduler: scheduler,
        gerritService: gerritService,
        commitService: commitService,
        firestore: _TrackingFirestoreService(firestore, events),
        pullRequestLabelProcessorProvider:
            ({
              required Config config,
              required GithubService githubService,
              required PullRequest pullRequest,
            }) => pullRequestLabelProcessor,
      );
    }

    for (final action in const <String>[
      'labeled',
      'unlabeled',
      'dequeued',
      'assigned',
      'unassigned',
    ]) {
      test(
        'disabled repo skips WANT_LGTM Firestore lookup on $action',
        () async {
          final events = <String>[];
          final uninjectedWebhook = buildTrackingWebhook(
            events: events,
            wantLgtmFlags: WantLgtmFlags(enabled: false),
          );
          tester.message = generateGithubWebhookMessage(
            action: action,
            number: prNumber,
            slug: slug,
            headSha: headSha,
            merged: false,
          );

          final response = await tester.post(uninjectedWebhook);
          expect(response, same(Response.emptyOk));
          expect(events, isNot(contains('wantLgtmState_read')));
          expect(events, isNot(contains('createGitHubGraphQLClient')));
        },
      );
    }

    test(
      'disabled repo reads WANT_LGTM state only inside PR lock on closed',
      () async {
        final events = <String>[];
        final uninjectedWebhook = buildTrackingWebhook(
          events: events,
          wantLgtmFlags: WantLgtmFlags(enabled: false),
        );
        tester.message = generateGithubWebhookMessage(
          action: 'closed',
          number: prNumber,
          slug: slug,
          headSha: headSha,
          merged: false,
        );

        final response = await tester.post(uninjectedWebhook);
        expect(response, same(Response.emptyOk));
        expect(
          events,
          containsAllInOrder(<String>[
            'lock_acquired:pr_lock_flutter_flutter_$prNumber',
            'wantLgtmState_read',
            'lock_released:pr_lock_flutter_flutter_$prNumber',
          ]),
        );
        expect(events, isNot(contains('createGitHubGraphQLClient')));
      },
    );

    for (final action in const <String>[
      'labeled',
      'unlabeled',
      'closed',
      'dequeued',
      'assigned',
      'unassigned',
    ]) {
      test('enabled repo skips GraphQL client creation on $action', () async {
        final events = <String>[];
        final uninjectedWebhook = buildTrackingWebhook(
          events: events,
          wantLgtmFlags: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter'],
          ),
        );
        tester.message = generateGithubWebhookMessage(
          action: action,
          number: prNumber,
          slug: slug,
          headSha: headSha,
          merged: false,
        );

        final response = await tester.post(uninjectedWebhook);
        expect(response, same(Response.emptyOk));
        expect(events, isNot(contains('createGitHubGraphQLClient')));
      });
    }

    for (final action in const <String>['opened', 'review_requested']) {
      test(
        'resolves _getReconciler inside PR lock on $action when disabled',
        () async {
          final events = <String>[];
          final uninjectedWebhook = buildTrackingWebhook(
            events: events,
            wantLgtmFlags: WantLgtmFlags(enabled: false),
          );
          tester.message = generateGithubWebhookMessage(
            action: action,
            number: prNumber,
            slug: slug,
            headSha: headSha,
          );

          final response = await tester.post(uninjectedWebhook);
          expect(response, same(Response.emptyOk));
          expect(
            events,
            containsAllInOrder(<String>[
              'lock_acquired:pr_lock_flutter_flutter_$prNumber',
              'wantLgtmState_read',
              'lock_released:pr_lock_flutter_flutter_$prNumber',
            ]),
          );
        },
      );
    }

    test(
      'isolates _getReconciler failure so opened webhook still returns ok',
      () async {
        final events = <String>[];
        final uninjectedWebhook = buildTrackingWebhook(
          events: events,
          wantLgtmFlags: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter'],
          ),
          throwOnGraphQLClient: true,
        );
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: prNumber,
          slug: slug,
          headSha: headSha,
        );

        final response = await tester.post(uninjectedWebhook);
        expect(response, same(Response.emptyOk));
        expect(
          events,
          containsAllInOrder(<String>[
            'lock_acquired:pr_lock_flutter_flutter_$prNumber',
            'createGitHubGraphQLClient',
            'lock_released:pr_lock_flutter_flutter_$prNumber',
          ]),
        );
      },
    );
  });

  group('pull_request_review routing to WANT_LGTM reconciler', () {
    for (final action in const <String>['submitted', 'dismissed']) {
      test('routes review action $action to reconciler', () async {
        tester.message = _createReviewMessage(
          action: action,
          slug: slug,
          prNumber: prNumber,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, hasLength(1));
        final call = fakeReconciler.prCalls.single;
        expect(call.slug, slug);
        expect(call.prNumber, prNumber);
        expect(call.triggerReason, 'review_$action');
      });
    }

    test('ignores non-review actions such as commented or edited', () async {
      tester.message = _createReviewMessage(
        action: 'edited',
        slug: slug,
        prNumber: prNumber,
      );

      final response = await tester.post(webhook);
      expect(response, same(Response.emptyOk));
      expect(fakeReconciler.prCalls, isEmpty);
    });

    test('throws InternalServerError on unsupported repository', () async {
      final unsupported = RepositorySlug('flutter', 'unsupported_repo');
      tester.message = _createReviewMessage(
        action: 'submitted',
        slug: unsupported,
        prNumber: prNumber,
      );

      expect(tester.post(webhook), throwsA(isA<InternalServerError>()));
      expect(fakeReconciler.prCalls, isEmpty);
    });
  });

  group('check_run routing with WANT_LGTM check run', () {
    test(
      'rerequested WANT_LGTM triggers reconciler and skips scheduler',
      () async {
        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: Config.kWantLgtmCheckName,
          slug: slug,
          prNumber: prNumber,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, hasLength(1));
        final call = fakeReconciler.prCalls.single;
        expect(call.slug, slug);
        expect(call.prNumber, prNumber);
        expect(call.triggerReason, 'check_run_rerequested');
        verifyNever(scheduler.processCheckRun(any));
      },
    );

    test(
      'non-rerequested WANT_LGTM returns emptyOk without calling scheduler',
      () async {
        tester.message = _createCheckRunMessage(
          action: 'completed',
          checkName: Config.kWantLgtmCheckName,
          slug: slug,
          prNumber: prNumber,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, isEmpty);
        verifyNever(scheduler.processCheckRun(any));
      },
    );

    test('other check runs forward to scheduler', () async {
      tester.message = _createCheckRunMessage(
        action: 'completed',
        checkName: 'Linux build',
        slug: slug,
        prNumber: prNumber,
      );

      final response = await tester.post(webhook);
      expect(response, same(Response.emptyOk));
      expect(fakeReconciler.prCalls, isEmpty);
      verify(scheduler.processCheckRun(any)).called(1);
    });

    test(
      'rerequested WANT_LGTM on disabled repo with prNumber 0 skips Firestore lookup',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(enabled: false),
        );
        final uninjectedWebhook = GithubWebhookSubscription(
          cache: CacheService.inMemory(),
          config: config,
          scheduler: scheduler,
          gerritService: gerritService,
          commitService: commitService,
          firestore: firestore,
        );
        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: Config.kWantLgtmCheckName,
          slug: slug,
          prNumber: 0,
        );

        final response = await tester.post(uninjectedWebhook);
        expect(response, same(Response.emptyOk));
        verifyNever(scheduler.processCheckRun(any));
      },
    );
  });

  group('merge_group routing with WANT_LGTM', () {
    test(
      'checks_requested waives WANT_LGTM on merge group headSha for enrolled repo',
      () async {
        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/flutter',
          headSha: headSha,
          headRef: 'refs/heads/gh-readonly-queue/master/pr-42-deadbeef1234',
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        verify(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        ).called(1);
        expect(fakeReconciler.mgCalls, hasLength(1));
        final call = fakeReconciler.mgCalls.single;
        expect(call.slug, slug);
        expect(call.prNumber, 42);
        expect(call.mergeGroupSha, headSha);
      },
    );

    test(
      'checks_requested does not waive WANT_LGTM if repo is not enrolled',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(enabledRepos: const <String>[]),
        );

        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/flutter',
          headSha: headSha,
          headRef: 'refs/heads/gh-readonly-queue/master/pr-42-deadbeef1234',
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.mgCalls, isEmpty);
      },
    );
  });
}

Map<String, dynamic> _repoJson(RepositorySlug slug) => <String, dynamic>{
  'id': 186853002,
  'name': slug.name,
  'owner': <String, dynamic>{
    'id': 1,
    'login': slug.owner,
    'avatar_url': 'https://avatars.example.com/u/1',
    'html_url': 'https://github.com/${slug.owner}',
  },
};

PushMessage _createReviewMessage({
  required String action,
  required RepositorySlug slug,
  required int prNumber,
}) {
  final payload = jsonEncode(<String, dynamic>{
    'action': action,
    'repository': _repoJson(slug),
    'pull_request': <String, dynamic>{
      'id': 279147437,
      'number': prNumber,
      'head': <String, dynamic>{
        'ref': 'changes',
        'sha': 'head_sha',
        'repo': _repoJson(slug),
      },
      'base': <String, dynamic>{
        'ref': 'master',
        'sha': 'base_sha',
        'repo': _repoJson(slug),
      },
    },
    'review': <String, dynamic>{
      'id': 1001,
      'state': 'APPROVED',
      'user': <String, dynamic>{'id': 101, 'login': 'codefu'},
    },
  });
  final msg = pb.GithubWebhookMessage.create()
    ..event = 'pull_request_review'
    ..payload = payload;
  return PushMessage(data: msg.writeToJson());
}

PushMessage _createCheckRunMessage({
  required String action,
  required String checkName,
  required RepositorySlug slug,
  int? prNumber,
}) {
  final payload = jsonEncode(<String, dynamic>{
    'action': action,
    'repository': _repoJson(slug),
    'check_run': <String, dynamic>{
      'id': 2002,
      'name': checkName,
      'head_sha': 'head_sha',
      if (prNumber != null)
        'pull_requests': [
          <String, dynamic>{'number': prNumber},
        ],
    },
  });
  final msg = pb.GithubWebhookMessage.create()
    ..event = 'check_run'
    ..payload = payload;
  return PushMessage(data: msg.writeToJson());
}

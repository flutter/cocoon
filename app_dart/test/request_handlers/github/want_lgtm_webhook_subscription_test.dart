// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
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
import 'package:graphql/client.dart'
    show GraphQLClient, QueryResult, QueryResultSource;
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

final class _RecordingGithubServiceConfig extends FakeConfig {
  _RecordingGithubServiceConfig({required super.githubService});

  final List<RepositorySlug> requestedSlugs = <RepositorySlug>[];

  @override
  Future<GithubService> createGithubService(RepositorySlug slug) async {
    requestedSlugs.add(slug);
    return super.createGithubService(slug);
  }
}

final class _UnexpectedQueryFirestore extends Fake implements FirestoreService {
  @override
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    Transaction? transaction,
  }) => throw StateError('Unexpected Firestore query on $collectionId');
}

final class _ContendedLockCacheService extends InMemoryCacheService {
  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) async => false;
}

final class _FailOnceOnPrefixCacheService extends InMemoryCacheService {
  _FailOnceOnPrefixCacheService(this.prefix);

  final String prefix;
  var _failed = false;

  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) async {
    if (!_failed && key.startsWith(prefix)) {
      _failed = true;
      return false;
    }
    return super.tryLock(key, block, ttl, retries);
  }
}

final class _RecordingLockCacheService extends InMemoryCacheService {
  _RecordingLockCacheService(this.acquiredKeys);

  final List<String> acquiredKeys;
  final Map<String, Duration> setTtls = <String, Duration>{};

  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) {
    acquiredKeys.add(key);
    return super.tryLock(key, block, ttl, retries);
  }

  @override
  Future<Uint8List?> set(
    String subcacheName,
    String key,
    Uint8List? value, {
    Duration ttl = const Duration(minutes: 1),
  }) {
    setTtls[key] = ttl;
    return super.set(subcacheName, key, value, ttl: ttl);
  }
}

final class _FailOnceReconciler extends _FakeWantLgtmReconciler {
  var _failed = false;

  @override
  Future<WantLgtmReconcileResult> reconcilePullRequest(
    RepositorySlug slug,
    int prNumber, {
    PullRequest? pullRequest,
    String? triggerReason,
  }) async {
    if (!_failed) {
      _failed = true;
      throw StateError('transient WANT_LGTM failure');
    }
    return super.reconcilePullRequest(
      slug,
      prNumber,
      pullRequest: pullRequest,
      triggerReason: triggerReason,
    );
  }
}

final class _FailingMergeGroupReconciler extends _FakeWantLgtmReconciler {
  _FailingMergeGroupReconciler({this.failCount, Object? error, this.onFail})
    : error = error ?? Exception('transient merge_group WANT_LGTM failure');

  final int? failCount;
  final Object error;
  final Never Function()? onFail;
  var _attempts = 0;

  int get attempts => _attempts;

  @override
  Future<github.CheckRun> reconcileMergeGroup({
    required RepositorySlug slug,
    required int prNumber,
    required String mergeGroupSha,
  }) async {
    _attempts++;
    if (failCount == null || _attempts <= failCount!) {
      if (onFail != null) {
        onFail!();
      }
      throw error;
    }
    return super.reconcileMergeGroup(
      slug: slug,
      prNumber: prNumber,
      mergeGroupSha: mergeGroupSha,
    );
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
  late IssueService issueService;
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
    final guardedFirestore = _UnexpectedQueryFirestore();
    issueService = IssueService(
      firestore: guardedFirestore,
      suppressionService: TestSuppression(
        firestore: guardedFirestore,
        cache: CacheService.inMemory(),
      ),
    );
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
      issueService: issueService,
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
            'lock_acquired:want_lgtm_lock_flutter_flutter_$prNumber',
            'wantLgtmState_read',
            'lock_released:want_lgtm_lock_flutter_flutter_$prNumber',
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
              'lock_acquired:want_lgtm_lock_flutter_flutter_$prNumber',
              'wantLgtmState_read',
              'lock_released:want_lgtm_lock_flutter_flutter_$prNumber',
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
            'lock_acquired:want_lgtm_lock_flutter_flutter_$prNumber',
            'createGitHubGraphQLClient',
            'lock_released:want_lgtm_lock_flutter_flutter_$prNumber',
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

    test('returns 200 OK no-op on unconfigured repository', () async {
      final unsupported = RepositorySlug('flutter', 'unsupported_repo');
      tester.message = _createReviewMessage(
        action: 'submitted',
        slug: unsupported,
        prNumber: prNumber,
      );

      final response = await tester.post(webhook);
      expect(response, same(Response.emptyOk));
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

    test(
      'rerequested WANT_LGTM with empty pull_requests resolves PR from Firestore without GitHub lookup',
      () async {
        const checkRunId = 2010;
        firestore.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: 456,
            headSha: headSha,
            checkRunId: checkRunId,
            checkRunStatus: 'in_progress',
            checkRunTitle: 'Waiting on alice',
            directive: 'alice',
          ),
        );
        final mockGithubService = MockGithubService();
        final trackingConfig = _RecordingGithubServiceConfig(
          githubService: mockGithubService,
        )..dynamicConfig = config.dynamicConfig;
        final trackedWebhook = GithubWebhookSubscription(
          cache: CacheService.inMemory(),
          config: trackingConfig,
          scheduler: scheduler,
          gerritService: gerritService,
          commitService: commitService,
          firestore: firestore,
          wantLgtmReconciler: fakeReconciler,
          githubChecksUtil: mockGithubChecksUtil,
        );
        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: Config.kWantLgtmCheckName,
          slug: slug,
          checkRunId: checkRunId,
          checkSuiteId: 9001,
          headSha: headSha,
        );

        final response = await tester.post(trackedWebhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, hasLength(1));
        expect(fakeReconciler.prCalls.single.slug, slug);
        expect(fakeReconciler.prCalls.single.prNumber, 456);
        expect(
          fakeReconciler.prCalls.single.triggerReason,
          WantLgtmReconciler.kCheckRunRerequestedTriggerReason,
        );
        expect(trackingConfig.requestedSlugs, isEmpty);
      },
    );

    test(
      'rerequested stateless WANT_LGTM resolves PR via slug-scoped client and checkSuiteId',
      () async {
        final rfcSlug = RepositorySlug('flutter', 'rfc');
        final mockGithubService = MockGithubService();
        final rfcGitHubClient = MockGitHub();
        when(mockGithubService.github).thenReturn(rfcGitHubClient);
        when(
          mockGithubService.searchIssuesAndPRs(
            rfcSlug,
            '$headSha type:pr',
            sort: anyNamed('sort'),
            pages: anyNamed('pages'),
          ),
        ).thenAnswer(
          (_) async => <Issue>[Issue(number: 10), Issue(number: 12)],
        );
        when(
          mockGithubChecksUtil.listCheckSuitesForRef(
            rfcGitHubClient,
            rfcSlug,
            ref: 'refs/pull/10/head',
          ),
        ).thenAnswer(
          (_) async => const <CheckSuite>[
            CheckSuite(
              id: 8000,
              conclusion: CheckRunConclusion.neutral,
              headBranch: null,
              headSha: headSha,
              pullRequests: <PullRequest>[],
            ),
          ],
        );
        when(
          mockGithubChecksUtil.listCheckSuitesForRef(
            rfcGitHubClient,
            rfcSlug,
            ref: 'refs/pull/12/head',
          ),
        ).thenAnswer(
          (_) async => const <CheckSuite>[
            CheckSuite(
              id: 9002,
              conclusion: CheckRunConclusion.neutral,
              headBranch: null,
              headSha: headSha,
              pullRequests: <PullRequest>[],
            ),
          ],
        );
        final trackingConfig =
            _RecordingGithubServiceConfig(githubService: mockGithubService)
              ..supportedReposValue = <RepositorySlug>{slug}
              ..dynamicConfig = DynamicConfig(
                wantLgtm: WantLgtmFlags(
                  enabled: true,
                  enabledRepos: const <String>['flutter/rfc'],
                  requiredRepos: const <String>['flutter/rfc'],
                ),
              );
        final trackedWebhook = GithubWebhookSubscription(
          cache: CacheService.inMemory(),
          config: trackingConfig,
          scheduler: scheduler,
          gerritService: gerritService,
          commitService: commitService,
          firestore: firestore,
          wantLgtmReconciler: fakeReconciler,
          githubChecksUtil: mockGithubChecksUtil,
        );
        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: Config.kWantLgtmCheckName,
          slug: rfcSlug,
          checkSuiteId: 9002,
          headSha: headSha,
        );

        final response = await tester.post(trackedWebhook);
        expect(response, same(Response.emptyOk));
        expect(trackingConfig.requestedSlugs, <RepositorySlug>[rfcSlug]);
        expect(fakeReconciler.prCalls, hasLength(1));
        expect(fakeReconciler.prCalls.single.slug, rfcSlug);
        expect(fakeReconciler.prCalls.single.prNumber, 12);
        expect(
          fakeReconciler.prCalls.single.triggerReason,
          WantLgtmReconciler.kCheckRunRerequestedTriggerReason,
        );
      },
    );

    test(
      'rerequested stateless WANT_LGTM ignores unmatched checkSuiteId (e.g. merge group)',
      () async {
        final mockGithubService = MockGithubService();
        when(mockGithubService.github).thenReturn(gitHubClient);
        when(
          mockGithubService.searchIssuesAndPRs(
            slug,
            '$headSha type:pr',
            sort: anyNamed('sort'),
            pages: anyNamed('pages'),
          ),
        ).thenAnswer((_) async => <Issue>[Issue(number: 10)]);
        when(
          mockGithubChecksUtil.listCheckSuitesForRef(
            gitHubClient,
            slug,
            ref: 'refs/pull/10/head',
          ),
        ).thenAnswer(
          (_) async => const <CheckSuite>[
            CheckSuite(
              id: 8000,
              conclusion: CheckRunConclusion.neutral,
              headBranch: null,
              headSha: headSha,
              pullRequests: <PullRequest>[],
            ),
          ],
        );
        final trackingConfig = _RecordingGithubServiceConfig(
          githubService: mockGithubService,
        )..dynamicConfig = config.dynamicConfig;
        final trackedWebhook = GithubWebhookSubscription(
          cache: CacheService.inMemory(),
          config: trackingConfig,
          scheduler: scheduler,
          gerritService: gerritService,
          commitService: commitService,
          firestore: firestore,
          wantLgtmReconciler: fakeReconciler,
          githubChecksUtil: mockGithubChecksUtil,
        );
        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: Config.kWantLgtmCheckName,
          slug: slug,
          checkSuiteId: 9999,
          headSha: headSha,
        );

        final response = await tester.post(trackedWebhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, isEmpty);
      },
    );

    test(
      'rerequested stateless WANT_LGTM skips GitHub lookup when repo is disabled',
      () async {
        final mockGithubService = MockGithubService();
        final trackingConfig =
            _RecordingGithubServiceConfig(githubService: mockGithubService)
              ..dynamicConfig = DynamicConfig(
                wantLgtm: WantLgtmFlags(enabled: false),
              );
        final trackedWebhook = GithubWebhookSubscription(
          cache: CacheService.inMemory(),
          config: trackingConfig,
          scheduler: scheduler,
          gerritService: gerritService,
          commitService: commitService,
          firestore: firestore,
          wantLgtmReconciler: fakeReconciler,
          githubChecksUtil: mockGithubChecksUtil,
        );
        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: Config.kWantLgtmCheckName,
          slug: slug,
          checkSuiteId: 9003,
          headSha: headSha,
        );

        final response = await tester.post(trackedWebhook);
        expect(response, same(Response.emptyOk));
        expect(trackingConfig.requestedSlugs, isEmpty);
        expect(fakeReconciler.prCalls, isEmpty);
      },
    );

    test(
      'rerequested stateless WANT_LGTM logs and returns emptyOk when GitHub lookup throws Exception',
      () async {
        final mockGithubService = MockGithubService();
        when(
          mockGithubService.searchIssuesAndPRs(
            slug,
            '$headSha type:pr',
            sort: anyNamed('sort'),
            pages: anyNamed('pages'),
          ),
        ).thenThrow(Exception('rate limited'));
        final trackingConfig = _RecordingGithubServiceConfig(
          githubService: mockGithubService,
        )..dynamicConfig = config.dynamicConfig;
        final trackedWebhook = GithubWebhookSubscription(
          cache: CacheService.inMemory(),
          config: trackingConfig,
          scheduler: scheduler,
          gerritService: gerritService,
          commitService: commitService,
          firestore: firestore,
          wantLgtmReconciler: fakeReconciler,
          githubChecksUtil: mockGithubChecksUtil,
        );
        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: Config.kWantLgtmCheckName,
          slug: slug,
          checkSuiteId: 9004,
          headSha: headSha,
        );

        final response = await tester.post(trackedWebhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, isEmpty);
        expect(
          log,
          bufferedLoggerOf(
            contains(
              logThat(
                message: contains(
                  'Failed to resolve PR for WANT_LGTM check_run rerequest on $slug',
                ),
              ),
            ),
          ),
        );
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

    test(
      'checks_requested skips WANT_LGTM on CI repo while waiting for GoB mirror',
      () async {
        gerritService.commitsValue = const [];
        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/flutter',
          headSha: headSha,
          headRef: 'refs/heads/gh-readonly-queue/master/pr-42-deadbeef1234',
        );

        final response = await tester.post(webhook);
        expect(response.statusCode, 503);
        expect(fakeReconciler.mgCalls, isEmpty);
      },
    );
  });

  GithubWebhookSubscription buildWebhook({
    CacheService? cacheOverride,
    WantLgtmReconciler? reconcilerOverride,
    DateTime Function()? nowOverride,
  }) => GithubWebhookSubscription(
    cache: cacheOverride ?? CacheService.inMemory(),
    config: config,
    scheduler: scheduler,
    gerritService: gerritService,
    commitService: commitService,
    firestore: firestore,
    issueService: issueService,
    pullRequestLabelProcessorProvider:
        ({
          required Config config,
          required GithubService githubService,
          required PullRequest pullRequest,
        }) => pullRequestLabelProcessor,
    wantLgtmReconciler: reconcilerOverride ?? fakeReconciler,
    githubChecksUtil: mockGithubChecksUtil,
    now: nowOverride ?? DateTime.now,
  );

  group('merge_group WANT_LGTM retry resilience and dedupe', () {
    final fixedNow = DateTime.utc(2026, 12, 14, 12);
    const mergeGroupHeadRef =
        'refs/heads/gh-readonly-queue/master/pr-42-deadbeef1234';

    test(
      'required CI repo merge_group failure within 15m returns 503 and skips scheduler',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter'],
            requiredRepos: const <String>['flutter/flutter'],
          ),
        );
        final recordingCache = _RecordingLockCacheService(<String>[]);
        final failingReconciler = _FailingMergeGroupReconciler(failCount: 1);
        final retryWebhook = buildWebhook(
          cacheOverride: recordingCache,
          reconcilerOverride: failingReconciler,
          nowOverride: () => fixedNow,
        );

        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/flutter',
          headSha: headSha,
          headRef: mergeGroupHeadRef,
          publishTime: fixedNow.subtract(const Duration(minutes: 5)),
        );

        final firstResponse = await tester.post(retryWebhook);
        expect(firstResponse.statusCode, 503);
        expect(failingReconciler.mgCalls, isEmpty);
        expect(
          recordingCache.setTtls.containsKey(
            'want_lgtm_mg_done:flutter_flutter_$headSha',
          ),
          isFalse,
        );
        verifyNever(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        );

        // Subsequent retry succeeds, caches done key, and schedules LUCI tasks.
        final secondResponse = await tester.post(retryWebhook);
        expect(secondResponse, same(Response.emptyOk));
        expect(failingReconciler.mgCalls, hasLength(1));
        expect(
          recordingCache.setTtls['want_lgtm_mg_done:flutter_flutter_$headSha'],
          const Duration(days: 7),
        );
        verify(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        ).called(1);
      },
    );

    test(
      'required non-CI repo (flutter/rfc) merge_group failure within 15m returns 503',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/rfc'],
            requiredRepos: const <String>['flutter/rfc'],
          ),
        );
        gerritService.commitsValue = const [];
        final failingReconciler = _FailingMergeGroupReconciler();
        final retryWebhook = buildWebhook(
          reconcilerOverride: failingReconciler,
          nowOverride: () => fixedNow,
        );

        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/rfc',
          headSha: headSha,
          headRef: 'refs/heads/gh-readonly-queue/main/pr-7-deadbeef1234',
          publishTime: fixedNow.subtract(const Duration(minutes: 5)),
        );

        final response = await tester.post(retryWebhook);
        expect(response.statusCode, 503);
        expect(failingReconciler.attempts, 1);
        verifyNever(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        );
      },
    );

    test(
      'required repo merge_group failure after >= 15m ACKs 200 OK and proceeds on CI repo',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter', 'flutter/rfc'],
            requiredRepos: const <String>['flutter/flutter', 'flutter/rfc'],
          ),
        );
        final recordingCache = _RecordingLockCacheService(<String>[]);
        final failingReconciler = _FailingMergeGroupReconciler();
        final expiredWebhook = buildWebhook(
          cacheOverride: recordingCache,
          reconcilerOverride: failingReconciler,
          nowOverride: () => fixedNow,
        );

        // Exact 15-minute boundary on CI repo: ACKs 200 and schedules CI tasks.
        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/flutter',
          headSha: headSha,
          headRef: mergeGroupHeadRef,
          publishTime: fixedNow.subtract(const Duration(minutes: 15)),
        );

        final ciResponse = await tester.post(expiredWebhook);
        expect(ciResponse, same(Response.emptyOk));
        expect(failingReconciler.attempts, 1);
        expect(
          recordingCache.setTtls.containsKey(
            'want_lgtm_mg_done:flutter_flutter_$headSha',
          ),
          isFalse,
        );
        verify(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        ).called(1);

        // Expired window on non-CI repo: ACKs 200 without looping or scheduling CI.
        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/rfc',
          headSha: headSha,
          headRef: 'refs/heads/gh-readonly-queue/main/pr-7-deadbeef1234',
          publishTime: fixedNow.subtract(const Duration(minutes: 16)),
        );

        final nonCiResponse = await tester.post(expiredWebhook);
        expect(nonCiResponse, same(Response.emptyOk));
        expect(failingReconciler.attempts, 2);
        expect(
          recordingCache.setTtls.containsKey(
            'want_lgtm_mg_done:flutter_rfc_$headSha',
          ),
          isFalse,
        );
        verifyNoMoreInteractions(scheduler);
      },
    );

    test(
      'retry after WANT_LGTM succeeded hits want_lgtm_mg_done cache and skips duplicate reconcileMergeGroup',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter'],
            requiredRepos: const <String>['flutter/flutter'],
          ),
        );
        var schedulerAttempts = 0;
        when(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        ).thenAnswer((_) async {
          schedulerAttempts++;
          if (schedulerAttempts == 1) {
            throw StateError('LUCI scheduling transient failure');
          }
        });

        final recordingCache = _RecordingLockCacheService(<String>[]);
        final retryWebhook = buildWebhook(
          cacheOverride: recordingCache,
          nowOverride: () => fixedNow,
        );

        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/flutter',
          headSha: headSha,
          headRef: mergeGroupHeadRef,
          publishTime: fixedNow.subtract(const Duration(minutes: 1)),
        );

        // Attempt 1: WANT_LGTM succeeds and writes cache key, then scheduler throws.
        await expectLater(
          tester.post(retryWebhook),
          throwsA(isA<StateError>()),
        );
        expect(fakeReconciler.mgCalls, hasLength(1));
        expect(
          recordingCache.setTtls['want_lgtm_mg_done:flutter_flutter_$headSha'],
          const Duration(days: 7),
        );

        // Attempt 2: Pub/Sub retry hits cache and skips reconcileMergeGroup.
        final retryResponse = await tester.post(retryWebhook);
        expect(retryResponse, same(Response.emptyOk));
        expect(fakeReconciler.mgCalls, hasLength(1));
        expect(schedulerAttempts, 2);
      },
    );

    test(
      'non-required repo merge_group failure preserves best-effort 200 OK behavior',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter', 'flutter/rfc'],
            requiredRepos: const <String>[],
          ),
        );
        final bestEffortWebhook = buildWebhook(
          reconcilerOverride: _FailingMergeGroupReconciler(),
          nowOverride: () => fixedNow,
        );

        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/flutter',
          headSha: headSha,
          headRef: mergeGroupHeadRef,
          publishTime: fixedNow.subtract(const Duration(minutes: 2)),
        );

        final ciResponse = await tester.post(bestEffortWebhook);
        expect(ciResponse, same(Response.emptyOk));
        verify(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        ).called(1);

        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/rfc',
          headSha: headSha,
          headRef: 'refs/heads/gh-readonly-queue/main/pr-7-deadbeef1234',
          publishTime: fixedNow.subtract(const Duration(minutes: 2)),
        );

        final nonCiResponse = await tester.post(bestEffortWebhook);
        expect(nonCiResponse, same(Response.emptyOk));
      },
    );

    test(
      'required repo merge_group permanent errors short-circuit to 200 OK and proceed',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter'],
            requiredRepos: const <String>['flutter/flutter'],
          ),
        );
        final dummyGitHub = GitHub();
        final permanentErrors = <Object>[
          NotFound(dummyGitHub, 'merge group not found'),
          BadRequest(dummyGitHub, 'bad request'),
          ValidationFailed(dummyGitHub, 'validation failed'),
          StateError('missing githubAppInstallations entry'),
        ];

        for (final error in permanentErrors) {
          final recordingCache = _RecordingLockCacheService(<String>[]);
          final failingReconciler = _FailingMergeGroupReconciler(error: error);
          final webhook = buildWebhook(
            cacheOverride: recordingCache,
            reconcilerOverride: failingReconciler,
            nowOverride: () => fixedNow,
          );
          tester.message = generateMergeGroupMessage(
            action: 'checks_requested',
            message: 'Checks requested for merge group',
            repository: 'flutter/flutter',
            headSha: headSha,
            headRef: mergeGroupHeadRef,
            publishTime: fixedNow.subtract(const Duration(minutes: 1)),
          );

          final response = await tester.post(webhook);
          expect(
            response,
            same(Response.emptyOk),
            reason: 'Permanent error ${error.runtimeType} must not retry',
          );
          expect(failingReconciler.attempts, 1);
          expect(
            recordingCache.setTtls.containsKey(
              'want_lgtm_mg_done:flutter_flutter_$headSha',
            ),
            isFalse,
          );
        }

        verify(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        ).called(permanentErrors.length);
      },
    );

    test(
      'required repo merge_group retries AccessForbidden (HTTP 401) and TypeError with 503',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter'],
            requiredRepos: const <String>['flutter/flutter'],
          ),
        );
        final dummyGitHub = GitHub();
        final retryableCases = <String, _FailingMergeGroupReconciler>{
          'AccessForbidden (HTTP 401)': _FailingMergeGroupReconciler(
            error: AccessForbidden(dummyGitHub),
          ),
          'TypeError (headerless 5xx)': _FailingMergeGroupReconciler(
            onFail: () {
              // Simulates package:github null-asserting a missing content-type header.
              const Object raw = 'not-a-map';
              throw (raw as Map<String, Object?>);
            },
          ),
        };

        for (final MapEntry(:key, :value) in retryableCases.entries) {
          final webhook = buildWebhook(
            reconcilerOverride: value,
            nowOverride: () => fixedNow,
          );
          tester.message = generateMergeGroupMessage(
            action: 'checks_requested',
            message: 'Checks requested for merge group',
            repository: 'flutter/flutter',
            headSha: headSha,
            headRef: mergeGroupHeadRef,
            publishTime: fixedNow.subtract(const Duration(minutes: 1)),
          );

          final response = await tester.post(webhook);
          expect(
            response.statusCode,
            503,
            reason: 'Retryable error $key must return 503',
          );
        }

        verifyNever(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        );
      },
    );
  });

  group('WANT_LGTM-only repository routing (flutter/rfc)', () {
    final rfcSlug = RepositorySlug('flutter', 'rfc');

    setUp(() {
      config.dynamicConfig = DynamicConfig(
        wantLgtm: WantLgtmFlags(
          enabled: true,
          enabledRepos: const <String>['flutter/flutter', 'flutter/rfc'],
        ),
      );
    });

    for (final action in const <String>[
      'opened',
      'edited',
      'reopened',
      'synchronize',
      'ready_for_review',
      'review_requested',
      'review_request_removed',
    ]) {
      test('pull_request $action runs WANT_LGTM without CI work', () async {
        tester.message = generateGithubWebhookMessage(
          action: action,
          number: prNumber,
          slug: rfcSlug,
          headSha: headSha,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        expect(fakeReconciler.prCalls, hasLength(1));
        expect(fakeReconciler.prCalls.single.slug, rfcSlug);
        expect(fakeReconciler.prCalls.single.prNumber, prNumber);
        expect(fakeReconciler.prCalls.single.triggerReason, action);
        verifyNever(scheduler.createAwaitingCicdLabelCheckRun(any, any));
        verifyNever(
          scheduler.triggerPresubmitTargets(
            pullRequest: anyNamed('pullRequest'),
          ),
        );
        expect(firestore.documents, isEmpty);
      });
    }

    test('pull_request labeled is a 200 OK no-op', () async {
      tester.message = generateGithubWebhookMessage(
        action: 'labeled',
        number: prNumber,
        slug: rfcSlug,
        headSha: headSha,
      );

      final response = await tester.post(webhook);
      expect(response, same(Response.emptyOk));
      expect(fakeReconciler.prCalls, isEmpty);
      verifyNever(scheduler.resolveAwaitingCicdLabelCheckRun(any, any));
    });

    test(
      'pull_request closed waives open WANT_LGTM without CI or GoB',
      () async {
        firestore.putDocument(
          WantLgtmState.initialize(
            slug: rfcSlug,
            pr: prNumber,
            headSha: headSha,
            checkRunId: 5001,
            checkRunStatus: 'in_progress',
            checkRunTitle: 'Waiting on reviewer',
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
        ).thenAnswer((_) async {});

        tester.message = generateGithubWebhookMessage(
          action: 'closed',
          number: prNumber,
          slug: rfcSlug,
          headSha: headSha,
          merged: true,
        );

        final response = await tester.post(webhook);
        expect(response, same(Response.emptyOk));
        verifyNever(
          scheduler.cancelPreSubmitTargets(
            pullRequest: anyNamed('pullRequest'),
            reason: anyNamed('reason'),
          ),
        );
        verifyNever(scheduler.addPullRequest(any));
        verify(
          mockGithubChecksUtil.updateCheckRun(
            config,
            rfcSlug,
            argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 5001)),
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.neutral,
            detailsUrl: 'https://github.com/flutter/rfc/pull/$prNumber',
            output: anyNamed('output'),
          ),
        ).called(1);
      },
    );

    test('pull_request_review reconciles WANT_LGTM', () async {
      tester.message = _createReviewMessage(
        action: 'submitted',
        slug: rfcSlug,
        prNumber: prNumber,
      );

      final response = await tester.post(webhook);
      expect(response, same(Response.emptyOk));
      expect(fakeReconciler.prCalls, hasLength(1));
      expect(fakeReconciler.prCalls.single.slug, rfcSlug);
      expect(fakeReconciler.prCalls.single.triggerReason, 'review_submitted');
    });

    test(
      'check_run routes WANT_LGTM rerequested and ignores other checks',
      () async {
        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: Config.kWantLgtmCheckName,
          slug: rfcSlug,
          prNumber: prNumber,
        );
        expect(await tester.post(webhook), same(Response.emptyOk));
        expect(fakeReconciler.prCalls, hasLength(1));

        tester.message = _createCheckRunMessage(
          action: 'rerequested',
          checkName: 'github-actions-lint',
          slug: rfcSlug,
          prNumber: prNumber,
        );
        expect(await tester.post(webhook), same(Response.emptyOk));
        verifyNever(scheduler.processCheckRun(any));
      },
    );

    test(
      'merge_group checks_requested waives WANT_LGTM without GoB and destroyed is no-op',
      () async {
        gerritService.commitsValue = const [];
        tester.message = generateMergeGroupMessage(
          action: 'checks_requested',
          message: 'Checks requested for merge group',
          repository: 'flutter/rfc',
          headSha: headSha,
          headRef: 'refs/heads/gh-readonly-queue/main/pr-7-deadbeef1234',
        );

        expect(await tester.post(webhook), same(Response.emptyOk));
        expect(fakeReconciler.mgCalls, hasLength(1));
        expect(fakeReconciler.mgCalls.single.slug, rfcSlug);
        expect(fakeReconciler.mgCalls.single.prNumber, 7);
        verifyNever(
          scheduler.handleMergeGroupEvent(
            mergeGroupEvent: anyNamed('mergeGroupEvent'),
          ),
        );

        tester.message = generateMergeGroupMessage(
          action: 'destroyed',
          message: 'Merge group destroyed',
          repository: 'flutter/rfc',
          headSha: headSha,
          headRef: 'refs/heads/gh-readonly-queue/main/pr-7-deadbeef1234',
          reason: 'dequeued',
        );
        expect(await tester.post(webhook), same(Response.emptyOk));
        verifyNever(
          scheduler.cancelDestroyedMergeGroupTargets(
            headSha: anyNamed('headSha'),
          ),
        );
      },
    );

    test('issues, create, and workflow_job are 200 OK no-ops', () async {
      tester.message = _webhookPush('issues', <String, Object?>{
        'action': 'closed',
        'repository': _repoJson(rfcSlug),
        'issue': <String, Object?>{
          'number': 1,
          'html_url': 'https://github.com/flutter/rfc/issues/1',
        },
      });
      expect(await tester.post(webhook), same(Response.emptyOk));

      tester.message = _webhookPush('create', <String, Object?>{
        'ref': 'flutter-3.27-candidate.0',
        'ref_type': 'branch',
        'repository': _repoJson(rfcSlug),
      });
      expect(await tester.post(webhook), same(Response.emptyOk));
      verifyNever(commitService.handleCreateGithubRequest(any));

      tester.message = _webhookPush('create', <String, Object?>{
        'ref': null,
        'ref_type': 'branch',
        'repository': _repoJson(slug),
      });
      expect(await tester.post(webhook), same(Response.emptyOk));
      verifyNever(commitService.handleCreateGithubRequest(any));

      when(
        commitService.handleCreateGithubRequest(any),
      ).thenAnswer((_) async {});
      tester.message = _webhookPush('create', <String, Object?>{
        'ref': 'flutter-3.27-candidate.0',
        'ref_type': 'branch',
        'repository': _repoJson(slug),
      });
      expect(await tester.post(webhook), same(Response.emptyOk));
      verify(commitService.handleCreateGithubRequest(any)).called(1);

      tester.message = _webhookPush('create', '{not valid json');
      expect(await tester.post(webhook), same(Response.emptyOk));
      verifyNever(commitService.handleCreateGithubRequest(any));

      tester.message = _webhookPush('workflow_job', <String, Object?>{
        'action': 'completed',
        'repository': _repoJson(rfcSlug),
        'workflow_job': <String, Object?>{
          'id': 1,
          'name': 'lint',
          'head_sha': headSha,
        },
      });
      expect(await tester.post(webhook), same(Response.emptyOk));
      verifyNever(scheduler.processWorkflowJob(any));
    });

    test(
      'workflow_job forwards CI-enabled repo and survives malformed payload',
      () async {
        when(
          scheduler.processWorkflowJob(any),
        ).thenAnswer((_) async => const ProcessCheckRunResult.success());
        tester.message = _webhookPush('workflow_job', <String, Object?>{
          'action': 'completed',
          'repository': _repoJson(slug),
          'workflow_job': <String, Object?>{
            'id': 1,
            'name': 'lint',
            'head_sha': headSha,
          },
        });
        expect(await tester.post(webhook), same(Response.emptyOk));
        verify(scheduler.processWorkflowJob(any)).called(1);

        tester.message = _webhookPush('workflow_job', '{not valid json');
        expect(await tester.post(webhook), same(Response.emptyOk));
      },
    );

    test(
      'per-repo rollback returns 200 OK and still waives open in_progress PRs',
      () async {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            enabledRepos: const <String>['flutter/flutter'],
          ),
        );

        // New PR with no Firestore state: 200 OK no-op.
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: prNumber,
          slug: rfcSlug,
          headSha: headSha,
        );
        expect(await tester.post(webhook), same(Response.emptyOk));
        expect(fakeReconciler.prCalls, isEmpty);

        // Existing PR with open in_progress state: still reaches reconciler to waive.
        firestore.putDocument(
          WantLgtmState.initialize(
            slug: rfcSlug,
            pr: prNumber,
            headSha: headSha,
            checkRunId: 5002,
            checkRunStatus: 'in_progress',
            checkRunTitle: 'Waiting on reviewer',
          ),
        );
        expect(await tester.post(webhook), same(Response.emptyOk));
        expect(fakeReconciler.prCalls, hasLength(1));
        expect(fakeReconciler.prCalls.single.slug, rfcSlug);
      },
    );

    test('normalizes mixed-case slug in distributed lock key', () async {
      final acquiredKeys = <String>[];
      final recordingWebhook = buildWebhook(
        cacheOverride: _RecordingLockCacheService(acquiredKeys),
      );

      tester.message = generateGithubWebhookMessage(
        action: 'opened',
        number: prNumber,
        slug: RepositorySlug('Flutter', 'Rfc'),
        headSha: headSha,
      );
      expect(await tester.post(recordingWebhook), same(Response.emptyOk));
      expect(acquiredKeys, contains('want_lgtm_lock_flutter_rfc_$prNumber'));
    });
  });

  group('WANT_LGTM lock, retry, and dedupe on CI repositories', () {
    setUp(() {
      config.dynamicConfig = DynamicConfig(
        wantLgtm: WantLgtmFlags(
          enabled: true,
          enabledRepos: const <String>['flutter/flutter', 'flutter/rfc'],
        ),
      );
    });

    GithubWebhookSubscription buildRealReconcilerRetryWebhook({
      required String snapshotHeadSha,
    }) {
      var nextCheckRunId = 9000;
      when(
        mockGithubChecksUtil.createCheckRun(
          any,
          any,
          any,
          any,
          status: anyNamed('status'),
          conclusion: anyNamed('conclusion'),
          detailsUrl: anyNamed('detailsUrl'),
          output: anyNamed('output'),
        ),
      ).thenAnswer(
        (_) async => WantLgtmCheckWriter.checkRunWithId(++nextCheckRunId),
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
      ).thenAnswer((_) async {});

      final fakeGraphQLClient = FakeGraphQLClient()
        ..queryResultForOptions = (options) => QueryResult(
          options: options,
          source: QueryResultSource.network,
          data: _openPrSnapshotData(
            headSha: snapshotHeadSha,
            body: 'WANT_LGTM=@alice',
            requestedReviewer: 'alice',
          ),
        );

      return buildWebhook(
        cacheOverride: _FailOnceOnPrefixCacheService('pr_lock_'),
        reconcilerOverride: WantLgtmReconciler(
          config: config,
          graphQLClient: WantLgtmGraphQLClient(fakeGraphQLClient),
          checkWriter: WantLgtmCheckWriter(
            config: config,
            githubChecksUtil: mockGithubChecksUtil,
            firestoreService: firestore,
          ),
          firestoreService: firestore,
        ),
      );
    }

    test(
      'want_lgtm_lock contention throws ServiceUnavailable before running CI',
      () async {
        final contendedWebhook = buildWebhook(
          cacheOverride: _ContendedLockCacheService(),
        );
        tester.message = generateGithubWebhookMessage(
          action: 'opened',
          number: prNumber,
          slug: slug,
          headSha: headSha,
        );

        await expectLater(
          tester.post(contendedWebhook),
          throwsA(isA<ServiceUnavailable>()),
        );
        expect(fakeReconciler.prCalls, isEmpty);
        verifyNever(scheduler.createAwaitingCicdLabelCheckRun(any, any));
        verifyNever(
          scheduler.triggerPresubmitTargets(
            pullRequest: anyNamed('pullRequest'),
          ),
        );
      },
    );

    test(
      'reopened retry after CI pr_lock contention does not create duplicate WANT_LGTM check runs',
      () async {
        firestore.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: prNumber,
            headSha: headSha,
            checkRunId: 8000,
            checkRunStatus: 'completed',
            checkRunConclusion: 'neutral',
            checkRunTitle: 'WANT_LGTM: waived (PR closed)',
          ),
        );
        final retryWebhook = buildRealReconcilerRetryWebhook(
          snapshotHeadSha: headSha,
        );

        tester.message = _withPrBody(
          generateGithubWebhookMessage(
            action: 'reopened',
            number: prNumber,
            slug: slug,
            headSha: headSha,
          ),
          'WANT_LGTM=@alice',
        );

        await expectLater(
          tester.post(retryWebhook),
          throwsA(isA<ServiceUnavailable>()),
        );
        expect(await tester.post(retryWebhook), same(Response.emptyOk));

        verify(
          mockGithubChecksUtil.createCheckRun(
            config,
            slug,
            headSha,
            Config.kWantLgtmCheckName,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
          ),
        ).called(1);
      },
    );

    test(
      'stale synchronize retry after CI failure does not waive newer WANT_LGTM check run',
      () async {
        const nextSha = 'fedcba9876543210';
        final retryWebhook = buildRealReconcilerRetryWebhook(
          snapshotHeadSha: nextSha,
        );

        final staleSyncMsg = _withPrBody(
          generateGithubWebhookMessage(
            action: 'synchronize',
            number: prNumber,
            slug: slug,
            headSha: headSha,
          ),
          'No directive yet',
          messageId: 'msg-sync-1',
        );
        final editWithDirectiveMsg = _withPrBody(
          generateGithubWebhookMessage(
            action: 'edited',
            number: prNumber,
            slug: slug,
            headSha: nextSha,
          ),
          'WANT_LGTM=@alice',
          messageId: 'msg-edit-2',
        );

        // Attempt 1 of msg-sync-1: WANT_LGTM completes (no-op), CI fails on pr_lock_.
        tester.message = staleSyncMsg;
        await expectLater(
          tester.post(retryWebhook),
          throwsA(isA<ServiceUnavailable>()),
        );

        // Newer webhook creates an active in_progress WANT_LGTM check run.
        tester.message = editWithDirectiveMsg;
        expect(await tester.post(retryWebhook), same(Response.emptyOk));
        final activeState = await WantLgtmState.fromFirestoreOrNull(
          firestoreService: firestore,
          slug: slug,
          pr: prNumber,
        );
        expect(activeState?.checkRunId, 9001);
        expect(activeState?.checkRunStatus, 'in_progress');

        // Pub/Sub retries msg-sync-1 with its stale body (no directive).
        tester.message = staleSyncMsg;
        expect(await tester.post(retryWebhook), same(Response.emptyOk));

        final afterRetry = await WantLgtmState.fromFirestoreOrNull(
          firestoreService: firestore,
          slug: slug,
          pr: prNumber,
        );
        expect(afterRetry?.checkRunId, 9001);
        expect(afterRetry?.checkRunStatus, 'in_progress');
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
      'stale closed retry after CI failure does not waive reopened WANT_LGTM check run',
      () async {
        firestore.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: prNumber,
            headSha: headSha,
            checkRunId: 8001,
            checkRunStatus: 'in_progress',
            checkRunTitle: 'Waiting on alice',
          ),
        );
        final retryWebhook = buildRealReconcilerRetryWebhook(
          snapshotHeadSha: headSha,
        );

        final staleClosedMsg = _withPrBody(
          generateGithubWebhookMessage(
            action: 'closed',
            number: prNumber,
            slug: slug,
            headSha: headSha,
            merged: false,
          ),
          'WANT_LGTM=@alice',
          messageId: 'msg-close-1',
        );
        final reopenedMsg = _withPrBody(
          generateGithubWebhookMessage(
            action: 'reopened',
            number: prNumber,
            slug: slug,
            headSha: headSha,
          ),
          'WANT_LGTM=@alice',
          messageId: 'msg-reopen-2',
        );

        // Attempt 1 of msg-close-1 waives 8001, then CI fails on pr_lock_.
        tester.message = staleClosedMsg;
        await expectLater(
          tester.post(retryWebhook),
          throwsA(isA<ServiceUnavailable>()),
        );

        // PR is reopened and creates a fresh in_progress check run (9001).
        tester.message = reopenedMsg;
        expect(await tester.post(retryWebhook), same(Response.emptyOk));
        final reopenedState = await WantLgtmState.fromFirestoreOrNull(
          firestoreService: firestore,
          slug: slug,
          pr: prNumber,
        );
        expect(reopenedState?.checkRunId, 9001);
        expect(reopenedState?.checkRunStatus, 'in_progress');

        // Pub/Sub retries msg-close-1.
        tester.message = staleClosedMsg;
        expect(await tester.post(retryWebhook), same(Response.emptyOk));

        final afterRetry = await WantLgtmState.fromFirestoreOrNull(
          firestoreService: firestore,
          slug: slug,
          pr: prNumber,
        );
        expect(afterRetry?.checkRunId, 9001);
        expect(afterRetry?.checkRunStatus, 'in_progress');
      },
    );

    test(
      'retries WANT_LGTM after caught error and sets 7-day want_lgtm_done TTL on success',
      () async {
        final flakyReconciler = _FailOnceReconciler();
        final retryWebhook = buildWebhook(
          cacheOverride: _FailOnceOnPrefixCacheService('pr_lock_'),
          reconcilerOverride: flakyReconciler,
        );

        final msg = _withPrBody(
          generateGithubWebhookMessage(
            action: 'opened',
            number: prNumber,
            slug: slug,
            headSha: headSha,
          ),
          'WANT_LGTM=@alice',
          messageId: 'msg-flaky-1',
        );

        // Attempt 1: WANT_LGTM catches transient error, CI fails on pr_lock_.
        tester.message = msg;
        await expectLater(
          tester.post(retryWebhook),
          throwsA(isA<ServiceUnavailable>()),
        );
        expect(flakyReconciler.prCalls, isEmpty);

        // Attempt 2: want_lgtm_done was not cached on error, so WANT_LGTM retries and succeeds.
        tester.message = msg;
        expect(await tester.post(retryWebhook), same(Response.emptyOk));
        expect(flakyReconciler.prCalls, hasLength(1));

        // Verify 7-day TTL on successful CI message caching.
        final ttlCache = _RecordingLockCacheService(<String>[]);
        final ttlWebhook = buildWebhook(cacheOverride: ttlCache);
        tester.message = _withPrBody(
          generateGithubWebhookMessage(
            action: 'opened',
            number: prNumber,
            slug: slug,
            headSha: headSha,
          ),
          'WANT_LGTM=@alice',
          messageId: 'msg-ttl-1',
        );
        expect(await tester.post(ttlWebhook), same(Response.emptyOk));
        expect(
          ttlCache.setTtls['want_lgtm_done:msg-ttl-1'],
          const Duration(days: 7),
        );
      },
    );
  });
}

PushMessage _webhookPush(String event, Object payload) {
  final msg = pb.GithubWebhookMessage.create()
    ..event = event
    ..payload = payload is String ? payload : jsonEncode(payload);
  return PushMessage(data: msg.writeToJson());
}

Map<String, dynamic> _repoJson(RepositorySlug slug) => <String, dynamic>{
  'id': 186853002,
  'name': slug.name,
  'full_name': slug.fullName,
  'owner': <String, dynamic>{
    'id': 1,
    'login': slug.owner,
    'avatar_url': 'https://avatars.example.com/u/1',
    'html_url': 'https://github.com/${slug.owner}',
  },
};

PushMessage _withPrBody(PushMessage message, String body, {String? messageId}) {
  final decoded = pb.GithubWebhookMessage.fromJson(message.data!);
  final payload = jsonDecode(decoded.payload) as Map<String, Object?>;
  (payload['pull_request'] as Map<String, Object?>)['body'] = body;
  final updated = pb.GithubWebhookMessage.create()
    ..event = decoded.event
    ..payload = jsonEncode(payload);
  return PushMessage(data: updated.writeToJson(), messageId: messageId);
}

Map<String, Object?> _openPrSnapshotData({
  required String headSha,
  required String body,
  required String requestedReviewer,
}) {
  const emptyPage = <String, Object?>{'hasNextPage': false, 'endCursor': null};
  return <String, Object?>{
    'repository': <String, Object?>{
      'pullRequest': <String, Object?>{
        'state': 'OPEN',
        'body': body,
        'headRefOid': headSha,
        'author': const <String, Object?>{'login': 'author1'},
        'reviewRequests': <String, Object?>{
          'pageInfo': emptyPage,
          'nodes': <Object?>[
            <String, Object?>{
              'requestedReviewer': <String, Object?>{
                'login': requestedReviewer,
              },
            },
          ],
        },
        'reviews': const <String, Object?>{
          'pageInfo': emptyPage,
          'nodes': <Object?>[],
        },
        'timelineItems': const <String, Object?>{
          'pageInfo': emptyPage,
          'nodes': <Object?>[],
        },
      },
    },
  };
}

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
  int? checkSuiteId,
  int checkRunId = 2002,
  String headSha = 'head_sha',
}) {
  final payload = jsonEncode(<String, dynamic>{
    'action': action,
    'repository': _repoJson(slug),
    'check_run': <String, dynamic>{
      'id': checkRunId,
      'name': checkName,
      'head_sha': headSha,
      if (checkSuiteId != null)
        'check_suite': <String, dynamic>{
          'id': checkSuiteId,
          'head_sha': headSha,
          'conclusion': 'neutral',
          'pull_requests': const <Object?>[],
        },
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

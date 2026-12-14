// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/want_lgtm_state.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/flags/want_lgtm_flags.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_backfiller.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_check_writer.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_graphql.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_models.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_reconciler.dart';
import 'package:github/github.dart' as github;
import 'package:github/github.dart';
import 'package:graphql/client.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

final class _FakeReconciler implements WantLgtmReconciler {
  _FakeReconciler(this._handler);

  final Future<WantLgtmReconcileResult> Function(
    RepositorySlug slug,
    int prNumber,
    PullRequest? pullRequest,
    String? triggerReason,
  )
  _handler;

  final List<
    ({
      RepositorySlug slug,
      int prNumber,
      PullRequest? pullRequest,
      String? triggerReason,
    })
  >
  calls = [];

  @override
  Future<WantLgtmReconcileResult> reconcilePullRequest(
    RepositorySlug slug,
    int prNumber, {
    PullRequest? pullRequest,
    String? triggerReason,
  }) {
    calls.add((
      slug: slug,
      prNumber: prNumber,
      pullRequest: pullRequest,
      triggerReason: triggerReason,
    ));
    return _handler(slug, prNumber, pullRequest, triggerReason);
  }

  @override
  Future<github.CheckRun> reconcileMergeGroup({
    required RepositorySlug slug,
    required int prNumber,
    required String mergeGroupSha,
  }) => throw UnimplementedError();
}

final class _ContendedLockCache extends InMemoryCacheService {
  _ContendedLockCache({this.contendedKeys = const {}});

  final Set<String> contendedKeys;
  final List<String> lockKeys = [];

  @override
  Future<bool> tryLock(
    String key,
    FutureOr<void> Function() block,
    Duration ttl, [
    int retries = 5,
  ]) async {
    lockKeys.add(key);
    if (contendedKeys.contains(key)) {
      return false;
    }
    await block();
    return true;
  }
}

Map<String, Object?> _openPrsResponse({
  required List<Map<String, Object?>> nodes,
  bool hasNextPage = false,
  String? endCursor,
}) => {
  'repository': {
    'pullRequests': {
      'pageInfo': {'hasNextPage': hasNextPage, 'endCursor': endCursor},
      'nodes': nodes,
    },
  },
};

Map<String, Object?> _openPrNode({
  required int number,
  String headRefOid = 'sha_default',
  String body = '',
  String authorLogin = 'author1',
  bool hasCheckRun = false,
}) => {
  'number': number,
  'headRefOid': headRefOid,
  'body': body,
  'author': {'login': authorLogin},
  'commits': {
    'nodes': [
      {
        'commit': {
          'checkSuites': {
            'nodes': [
              if (hasCheckRun)
                {
                  'checkRuns': {
                    'nodes': [
                      {'name': Config.kWantLgtmCheckName},
                    ],
                  },
                },
            ],
          },
        },
      },
    ],
  },
};

void main() {
  useTestLoggerPerTest();

  final slug = RepositorySlug('flutter', 'cocoon');
  const appId = 64368;

  late FakeConfig config;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late FakeFirestoreService firestoreService;
  late FakeGraphQLClient fakeGraphQLClient;
  late WantLgtmGraphQLClient graphQLClient;
  late WantLgtmCheckWriter checkWriter;
  late _ContendedLockCache cache;

  setUp(() {
    config = FakeConfig(
      rollerAccountsValue: const {'engine-flutter-autoroll'},
      dynamicConfig: DynamicConfig(
        wantLgtm: WantLgtmFlags(
          enabled: true,
          enabledRepos: ['flutter/cocoon'],
          requiredRepos: ['flutter/cocoon'],
        ),
      ),
    );
    mockGithubChecksUtil = MockGithubChecksUtil();
    firestoreService = FakeFirestoreService();
    fakeGraphQLClient = FakeGraphQLClient();
    graphQLClient = WantLgtmGraphQLClient(fakeGraphQLClient);
    checkWriter = WantLgtmCheckWriter(
      config: config,
      githubChecksUtil: mockGithubChecksUtil,
      firestoreService: firestoreService,
    );
    cache = _ContendedLockCache();

    var nextCheckRunId = 1000;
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
      (_) async => WantLgtmCheckWriter.checkRunWithId(nextCheckRunId++),
    );
  });

  group('WantLgtmBackfiller', () {
    test(
      'dryRun: true counts mixed batch without locks, GitHub writes, or Firestore writes',
      () async {
        fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
          data: _openPrsResponse(
            nodes: [
              _openPrNode(number: 1, headRefOid: 'sha_1', hasCheckRun: true),
              _openPrNode(
                number: 2,
                headRefOid: 'sha_2',
                body: 'Regular PR without directive',
              ),
              _openPrNode(
                number: 3,
                headRefOid: 'sha_3',
                body: 'WANT_LGTM=alice',
              ),
              _openPrNode(
                number: 4,
                headRefOid: 'sha_4',
                body: 'WANT_LGTM=@flutter/engine',
              ),
              _openPrNode(
                number: 5,
                headRefOid: 'sha_5',
                body: 'WANT_LGTM=@author1',
                authorLogin: 'author1',
              ),
            ],
          ),
        );

        final reconciler = _FakeReconciler(
          (_, _, _, _) async =>
              throw StateError('must not reconcile in dryRun'),
        );
        final backfiller = WantLgtmBackfiller(
          graphQLClient: graphQLClient,
          checkWriter: checkWriter,
          reconciler: reconciler,
          firestoreService: firestoreService,
          cache: cache,
        );

        final result = await backfiller.backfillRepo(
          slug: slug,
          appId: appId,
          dryRun: true,
        );

        expect(result.toJson(), {
          'repo': 'flutter/cocoon',
          'dry_run': true,
          'scanned': 5,
          'skipped_existing': 1,
          'backfilled_neutral': 2,
          'backfilled_directive': 2,
          'failed': 0,
          'has_next_page': false,
          'next_cursor': null,
        });
        expect(cache.lockKeys, isEmpty);
        expect(reconciler.calls, isEmpty);
        verifyZeroInteractions(mockGithubChecksUtil);
        expect(firestoreService.documents, isEmpty);
      },
    );

    test(
      'dryRun: false backfills mixed batch under want_lgtm_lock with zero Firestore writes for non-directive PRs',
      () async {
        fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
          data: _openPrsResponse(
            nodes: [
              _openPrNode(number: 1, headRefOid: 'sha_1', hasCheckRun: true),
              _openPrNode(
                number: 2,
                headRefOid: 'sha_2',
                body: 'No directive here',
              ),
              _openPrNode(
                number: 3,
                headRefOid: 'sha_3',
                body: 'WANT_LGTM=alice',
              ),
              _openPrNode(
                number: 4,
                headRefOid: 'sha_4',
                body: 'WANT_LGTM=@flutter/engine',
              ),
            ],
          ),
        );

        final reconciler = _FakeReconciler((_, prNumber, _, _) async {
          return WantLgtmReconcileSuccess(
            verdict: const WantLgtmPending(
              waitingOn: ['alice'],
              changesRequestedBy: [],
              title: 'Waiting on alice',
              summary: 'Waiting',
            ),
            state: WantLgtmState.initialize(
              slug: slug,
              pr: prNumber,
              headSha: 'sha_$prNumber',
              checkRunId: 5000 + prNumber,
              checkRunStatus: 'in_progress',
              checkRunTitle: 'Waiting on alice',
            ),
          );
        });

        final backfiller = WantLgtmBackfiller(
          graphQLClient: graphQLClient,
          checkWriter: checkWriter,
          reconciler: reconciler,
          firestoreService: firestoreService,
          cache: cache,
        );

        final result = await backfiller.backfillRepo(
          slug: slug,
          appId: appId,
          dryRun: false,
        );

        expect(result.toJson(), {
          'repo': 'flutter/cocoon',
          'dry_run': false,
          'scanned': 4,
          'skipped_existing': 1,
          'backfilled_neutral': 1,
          'backfilled_directive': 2,
          'failed': 0,
          'has_next_page': false,
          'next_cursor': null,
        });

        expect(
          cache.lockKeys,
          unorderedEquals([
            'want_lgtm_lock_flutter_cocoon_2',
            'want_lgtm_lock_flutter_cocoon_3',
            'want_lgtm_lock_flutter_cocoon_4',
          ]),
        );

        // PR #2 got stateless neutral check run and zero Firestore docs.
        verify(
          mockGithubChecksUtil.createCheckRun(
            config,
            slug,
            'sha_2',
            Config.kWantLgtmCheckName,
            status: github.CheckRunStatus.completed,
            conclusion: github.CheckRunConclusion.neutral,
            detailsUrl: 'https://github.com/flutter/cocoon/pull/2',
            output: anyNamed('output'),
          ),
        ).called(1);
        expect(
          await WantLgtmState.fromFirestoreOrNull(
            firestoreService: firestoreService,
            slug: slug,
            pr: 2,
          ),
          isNull,
        );

        // PR #3 and #4 delegated to reconciler with triggerReason='backfill'
        // and pullRequest=null (never passing stale PR payload).
        expect(reconciler.calls, hasLength(2));
        for (final call in reconciler.calls) {
          expect(call.slug, slug);
          expect(call.pullRequest, isNull);
          expect(call.triggerReason, 'backfill');
        }
        expect([
          for (final c in reconciler.calls) c.prNumber,
        ], unorderedEquals([3, 4]));
      },
    );

    test(
      'delegates to reconciler when WantLgtmState exists inside lock despite NoWantLgtmDirective scan',
      () async {
        // Concurrent `edited` webhook wrote WantLgtmState between scan and lock.
        firestoreService.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: 42,
            headSha: 'sha_42',
            checkRunId: 777,
            checkRunStatus: 'in_progress',
            checkRunTitle: 'Waiting on alice',
          ),
        );

        fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
          data: _openPrsResponse(
            nodes: [
              _openPrNode(
                number: 42,
                headRefOid: 'sha_42',
                body: 'Scanned before directive was added',
              ),
            ],
          ),
        );

        final reconciler = _FakeReconciler((_, prNumber, _, _) async {
          return WantLgtmReconcileSuccess(
            verdict: const WantLgtmPending(
              waitingOn: ['alice'],
              changesRequestedBy: [],
              title: 'Waiting on alice',
              summary: 'Waiting',
            ),
            state: WantLgtmState.initialize(
              slug: slug,
              pr: prNumber,
              headSha: 'sha_42',
              checkRunId: 777,
              checkRunStatus: 'in_progress',
              checkRunTitle: 'Waiting on alice',
            ),
          );
        });

        final backfiller = WantLgtmBackfiller(
          graphQLClient: graphQLClient,
          checkWriter: checkWriter,
          reconciler: reconciler,
          firestoreService: firestoreService,
          cache: cache,
        );

        final result = await backfiller.backfillRepo(
          slug: slug,
          appId: appId,
          dryRun: false,
        );

        expect(result.scanned, 1);
        expect(result.backfilledNeutral, 0);
        expect(result.backfilledDirective, 1);
        expect(result.failed, 0);
        verifyZeroInteractions(mockGithubChecksUtil);
        expect(reconciler.calls, hasLength(1));
        expect(reconciler.calls.single.prNumber, 42);
        expect(reconciler.calls.single.pullRequest, isNull);
        expect(reconciler.calls.single.triggerReason, 'backfill');
      },
    );

    test(
      'counts exhaustive WantLgtmReconcileResult variants (Success, Neutral, Skipped)',
      () async {
        fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
          data: _openPrsResponse(
            nodes: [
              _openPrNode(
                number: 10,
                headRefOid: 'sha_10',
                body: 'WANT_LGTM=a',
              ),
              _openPrNode(
                number: 11,
                headRefOid: 'sha_11',
                body: 'WANT_LGTM=b',
              ),
              _openPrNode(
                number: 12,
                headRefOid: 'sha_12',
                body: 'WANT_LGTM=c',
              ),
            ],
          ),
        );

        final reconciler = _FakeReconciler((_, prNumber, _, _) async {
          return switch (prNumber) {
            10 => WantLgtmReconcileSuccess(
              verdict: const WantLgtmSatisfied(
                approvedBy: ['a'],
                latestApprovalAt: null,
                title: 'Satisfied',
                summary: 'ok',
              ),
              state: WantLgtmState.initialize(
                slug: slug,
                pr: 10,
                headSha: 'sha_10',
                checkRunId: 100,
                checkRunStatus: 'completed',
                checkRunConclusion: 'success',
                checkRunTitle: 'Satisfied',
              ),
            ),
            11 => WantLgtmReconcileNeutral(
              checkRun: WantLgtmCheckWriter.checkRunWithId(101),
            ),
            _ => const WantLgtmReconcileSkipped(
              reason: 'PR is closed or merged',
            ),
          };
        });

        final backfiller = WantLgtmBackfiller(
          graphQLClient: graphQLClient,
          checkWriter: checkWriter,
          reconciler: reconciler,
          firestoreService: firestoreService,
          cache: cache,
        );

        final result = await backfiller.backfillRepo(
          slug: slug,
          appId: appId,
          dryRun: false,
        );

        expect(result.scanned, 3);
        expect(result.backfilledDirective, 1);
        expect(result.backfilledNeutral, 1);
        expect(result.skippedExisting, 1);
        expect(result.failed, 0);
      },
    );

    test(
      'paginates across multiple pages clamping pageSize to min(100, remaining) and returns exact nextCursor',
      () async {
        final requestedPages = <({int pageSize, String? cursor})>[];

        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          final pageSize = options.variables['pageSize'] as int;
          final cursor = options.variables['cursor'] as String?;
          requestedPages.add((pageSize: pageSize, cursor: cursor));

          if (cursor == 'start_cursor') {
            return createFakeQueryResult(
              data: _openPrsResponse(
                hasNextPage: true,
                endCursor: 'cursor_after_100',
                nodes: [
                  for (var i = 1; i <= 100; i++)
                    _openPrNode(
                      number: i,
                      headRefOid: 'sha_$i',
                      hasCheckRun: i.isEven,
                    ),
                ],
              ),
            );
          }

          return createFakeQueryResult(
            data: _openPrsResponse(
              hasNextPage: true,
              endCursor: 'cursor_after_125',
              nodes: [
                for (var i = 101; i <= 125; i++)
                  _openPrNode(
                    number: i,
                    headRefOid: 'sha_$i',
                    hasCheckRun: false,
                  ),
              ],
            ),
          );
        };

        final reconciler = _FakeReconciler(
          (_, _, _, _) async =>
              const WantLgtmReconcileSkipped(reason: 'unused'),
        );
        final backfiller = WantLgtmBackfiller(
          graphQLClient: graphQLClient,
          checkWriter: checkWriter,
          reconciler: reconciler,
          firestoreService: firestoreService,
          cache: cache,
        );

        final result = await backfiller.backfillRepo(
          slug: slug,
          appId: appId,
          dryRun: true,
          limit: 125,
          cursor: 'start_cursor',
        );

        expect(requestedPages, [
          (pageSize: 100, cursor: 'start_cursor'),
          (pageSize: 25, cursor: 'cursor_after_100'),
        ]);
        expect(result.scanned, 125);
        expect(result.skippedExisting, 50);
        expect(result.backfilledNeutral, 75);
        expect(result.hasNextPage, isTrue);
        expect(result.nextCursor, 'cursor_after_125');
      },
    );

    test('skips PRs with empty headRefOid cleanly with warning', () async {
      fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
        data: _openPrsResponse(
          nodes: [
            _openPrNode(number: 7, headRefOid: '', body: 'No SHA'),
            _openPrNode(number: 8, headRefOid: 'sha_8', body: 'Has SHA'),
          ],
        ),
      );

      final reconciler = _FakeReconciler(
        (_, _, _, _) async => const WantLgtmReconcileSkipped(reason: 'unused'),
      );
      final backfiller = WantLgtmBackfiller(
        graphQLClient: graphQLClient,
        checkWriter: checkWriter,
        reconciler: reconciler,
        firestoreService: firestoreService,
        cache: cache,
      );

      final result = await backfiller.backfillRepo(
        slug: slug,
        appId: appId,
        dryRun: false,
      );

      expect(result.scanned, 2);
      expect(result.skippedExisting, 1);
      expect(result.backfilledNeutral, 1);
      expect(result.failed, 0);
      expect(cache.lockKeys, ['want_lgtm_lock_flutter_cocoon_8']);
    });

    test(
      'continues remaining PRs on per-PR GitHub failure and lock contention',
      () async {
        cache = _ContendedLockCache(
          contendedKeys: {'want_lgtm_lock_flutter_cocoon_2'},
        );
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            'sha_1',
            any,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
          ),
        ).thenThrow(Exception('GitHub 502 Bad Gateway'));

        fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
          data: _openPrsResponse(
            nodes: [
              _openPrNode(number: 1, headRefOid: 'sha_1'),
              _openPrNode(number: 2, headRefOid: 'sha_2'),
              _openPrNode(number: 3, headRefOid: 'sha_3'),
            ],
          ),
        );

        final reconciler = _FakeReconciler(
          (_, _, _, _) async =>
              const WantLgtmReconcileSkipped(reason: 'unused'),
        );
        final backfiller = WantLgtmBackfiller(
          graphQLClient: graphQLClient,
          checkWriter: checkWriter,
          reconciler: reconciler,
          firestoreService: firestoreService,
          cache: cache,
        );

        final result = await backfiller.backfillRepo(
          slug: slug,
          appId: appId,
          dryRun: false,
        );

        expect(result.scanned, 3);
        expect(result.backfilledNeutral, 1);
        expect(result.failed, 2);
        verify(
          mockGithubChecksUtil.createCheckRun(
            config,
            slug,
            'sha_3',
            Config.kWantLgtmCheckName,
            status: github.CheckRunStatus.completed,
            conclusion: github.CheckRunConclusion.neutral,
            detailsUrl: 'https://github.com/flutter/cocoon/pull/3',
            output: anyNamed('output'),
          ),
        ).called(1);
      },
    );

    test('bounds concurrent PR processing to maxConcurrency', () async {
      const totalPrs = 12;
      const maxConcurrency = 3;
      var active = 0;
      var peak = 0;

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
      ).thenAnswer((_) async {
        active++;
        if (active > peak) {
          peak = active;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
        active--;
        return WantLgtmCheckWriter.checkRunWithId(9000);
      });

      fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
        data: _openPrsResponse(
          nodes: [
            for (var i = 1; i <= totalPrs; i++)
              _openPrNode(number: i, headRefOid: 'sha_$i'),
          ],
        ),
      );

      final reconciler = _FakeReconciler(
        (_, _, _, _) async => const WantLgtmReconcileSkipped(reason: 'unused'),
      );
      final backfiller = WantLgtmBackfiller(
        graphQLClient: graphQLClient,
        checkWriter: checkWriter,
        reconciler: reconciler,
        firestoreService: firestoreService,
        cache: cache,
      );

      final result = await backfiller.backfillRepo(
        slug: slug,
        appId: appId,
        dryRun: false,
        maxConcurrency: maxConcurrency,
      );

      expect(result.scanned, totalPrs);
      expect(result.backfilledNeutral, totalPrs);
      expect(result.failed, 0);
      expect(peak, lessThanOrEqualTo(maxConcurrency));
      expect(peak, greaterThan(1));
    });

    test('validates limit and maxConcurrency bounds', () async {
      final reconciler = _FakeReconciler(
        (_, _, _, _) async => const WantLgtmReconcileSkipped(reason: 'unused'),
      );
      final backfiller = WantLgtmBackfiller(
        graphQLClient: graphQLClient,
        checkWriter: checkWriter,
        reconciler: reconciler,
        firestoreService: firestoreService,
        cache: cache,
      );

      await expectLater(
        () => backfiller.backfillRepo(slug: slug, appId: appId, limit: 0),
        throwsA(isA<RangeError>()),
      );
      await expectLater(
        () => backfiller.backfillRepo(slug: slug, appId: appId, limit: 1001),
        throwsA(isA<RangeError>()),
      );
      await expectLater(
        () => backfiller.backfillRepo(
          slug: slug,
          appId: appId,
          maxConcurrency: 0,
        ),
        throwsA(isA<RangeError>()),
      );
    });
  });
}

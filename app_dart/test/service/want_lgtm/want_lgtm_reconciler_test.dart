// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/want_lgtm_state.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/flags/want_lgtm_flags.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_check_writer.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_graphql.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_models.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_reconciler.dart';
import 'package:github/github.dart' as github;
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart' show DetailedApiRequestError;
import 'package:graphql/client.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  late FakeConfig config;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late FakeFirestoreService firestoreService;
  late FakeGraphQLClient fakeGraphQLClient;
  late WantLgtmGraphQLClient graphQLClient;
  late WantLgtmCheckWriter checkWriter;
  late WantLgtmReconciler reconciler;

  setUp(() {
    config = FakeConfig();
    mockGithubChecksUtil = MockGithubChecksUtil();
    firestoreService = FakeFirestoreService();
    fakeGraphQLClient = FakeGraphQLClient();
    graphQLClient = WantLgtmGraphQLClient(fakeGraphQLClient);
    checkWriter = WantLgtmCheckWriter(
      config: config,
      githubChecksUtil: mockGithubChecksUtil,
      firestoreService: firestoreService,
    );
    reconciler = WantLgtmReconciler(
      config: config,
      graphQLClient: graphQLClient,
      checkWriter: checkWriter,
      firestoreService: firestoreService,
    );

    // Default: enabled for flutter/flutter
    config.rollerAccountsValue = const <String>{
      'engine-flutter-autoroll',
      'skia-flutter-autoroll',
    };
    config.dynamicConfig = DynamicConfig(
      wantLgtm: WantLgtmFlags(
        enabled: true,
        useForAllRepos: false,
        enabledRepos: ['flutter/flutter'],
      ),
    );
  });

  Map<String, Object?> createSnapshotResponse({
    String state = 'OPEN',
    String body = 'WANT_LGTM=alice',
    String headRefOid = 'sha_head_123',
    String authorLogin = 'author1',
    List<Map<String, Object?>> reviewRequests = const [],
    List<Map<String, Object?>> reviews = const [],
    List<Map<String, Object?>> timelineItems = const [],
  }) => {
    'repository': {
      'pullRequest': {
        'state': state,
        'body': body,
        'headRefOid': headRefOid,
        'author': {'login': authorLogin},
        'reviewRequests': {
          'pageInfo': {'hasNextPage': false, 'endCursor': null},
          'nodes': reviewRequests,
        },
        'reviews': {
          'pageInfo': {'hasNextPage': false, 'endCursor': null},
          'nodes': reviews,
        },
        'timelineItems': {
          'pageInfo': {'hasNextPage': false, 'endCursor': null},
          'nodes': timelineItems,
        },
      },
    },
  };

  group('WantLgtmReconciler', () {
    final slug = RepositorySlug('flutter', 'flutter');
    const prNumber = 123;
    const headSha = 'head_sha_123';

    test('skips when rollout flag is disabled and no existing state', () async {
      config.dynamicConfig = DynamicConfig(
        wantLgtm: WantLgtmFlags(
          enabled: false,
          useForAllRepos: false,
          enabledRepos: [],
        ),
      );

      final result = await reconciler.reconcilePullRequest(slug, prNumber);
      expect(result, isA<WantLgtmReconcileSkipped>());
      expect(
        (result as WantLgtmReconcileSkipped).reason,
        'Rollout flag disabled',
      );
    });

    test('waives active check run when rollout flag is disabled', () async {
      config.dynamicConfig = DynamicConfig(
        wantLgtm: WantLgtmFlags(enabled: false),
      );
      final existingState = WantLgtmState.initialize(
        slug: slug,
        pr: prNumber,
        headSha: 'head_sha',
        checkRunId: 888,
        checkRunStatus: 'in_progress',
        checkRunTitle: 'Waiting on alice',
      );
      firestoreService.putDocument(existingState);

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

      final result = await reconciler.reconcilePullRequest(slug, prNumber);
      expect(result, isA<WantLgtmReconcileSuccess>());
      final success = result as WantLgtmReconcileSuccess;
      expect(success.verdict, isA<WantLgtmSatisfied>());
      expect(success.verdict.title, 'WANT_LGTM: waived (feature disabled)');
      expect(success.state.checkRunStatus, 'completed');
      expect(success.state.checkRunConclusion, 'neutral');
      expect(
        success.state.checkRunTitle,
        'WANT_LGTM: waived (feature disabled)',
      );
    });

    test('skips closed or merged pull requests', () async {
      fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
        return createFakeQueryResult(
          data: createSnapshotResponse(state: 'CLOSED'),
        );
      };

      final result = await reconciler.reconcilePullRequest(slug, prNumber);
      expect(result, isA<WantLgtmReconcileSkipped>());
      expect(
        (result as WantLgtmReconcileSkipped).reason,
        'PR is closed or merged',
      );
    });

    test('evaluates valid directive and writes pending verdict', () async {
      fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
        return createFakeQueryResult(
          data: createSnapshotResponse(
            body: 'WANT_LGTM=alice,bob',
            reviewRequests: [
              {
                'requestedReviewer': {'login': 'bob'},
              },
            ],
            reviews: [
              {
                'author': {'login': 'alice'},
                'state': 'APPROVED',
                'submittedAt': '2026-11-06T10:00:00Z',
              },
            ],
          ),
        );
      };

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
      ).thenAnswer((_) async => WantLgtmCheckWriter.checkRunWithId(555001));

      final result = await reconciler.reconcilePullRequest(slug, prNumber);
      expect(result, isA<WantLgtmReconcileSuccess>());
      final success = result as WantLgtmReconcileSuccess;
      expect(success.verdict, isA<WantLgtmPending>());
      expect(success.verdict.title, 'Waiting on bob');
      expect(success.state.checkRunStatus, 'in_progress');
      expect(success.state.directive, 'alice,bob');
    });

    test(
      'reconciles OR-group directive with canonical Firestore storage and transitions to satisfied',
      () async {
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          return createFakeQueryResult(
            data: createSnapshotResponse(
              body: 'WANT_LGTM=all, bob || alice, carol',
              reviewRequests: [
                {
                  'requestedReviewer': {'login': 'dave'},
                },
              ],
              reviews: [
                {
                  'author': {'login': 'carol'},
                  'state': 'APPROVED',
                  'submittedAt': '2026-11-06T10:00:00Z',
                },
                {
                  'author': {'login': 'alice'},
                  'state': 'CHANGES_REQUESTED',
                  'submittedAt': '2026-11-06T10:05:00Z',
                },
              ],
            ),
          );
        };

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
        ).thenAnswer((_) async => WantLgtmCheckWriter.checkRunWithId(555020));

        final pendingResult = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
        );
        expect(pendingResult, isA<WantLgtmReconcileSuccess>());
        final pendingSuccess = pendingResult as WantLgtmReconcileSuccess;
        expect(pendingSuccess.verdict, isA<WantLgtmPending>());
        expect(
          pendingSuccess.verdict.title,
          'Waiting on bob (alice requested changes), dave',
        );
        expect(pendingSuccess.state.checkRunStatus, 'in_progress');
        expect(pendingSuccess.state.directive, 'all,alice||bob,carol');

        // Once bob and dave approve, the OR-group and all clause are satisfied
        // even though alice's change request remains on the PR.
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          return createFakeQueryResult(
            data: createSnapshotResponse(
              body: 'WANT_LGTM=all, bob || alice, carol',
              reviews: [
                {
                  'author': {'login': 'carol'},
                  'state': 'APPROVED',
                  'submittedAt': '2026-11-06T10:00:00Z',
                },
                {
                  'author': {'login': 'alice'},
                  'state': 'CHANGES_REQUESTED',
                  'submittedAt': '2026-11-06T10:05:00Z',
                },
                {
                  'author': {'login': 'bob'},
                  'state': 'APPROVED',
                  'submittedAt': '2026-11-06T10:10:00Z',
                },
                {
                  'author': {'login': 'dave'},
                  'state': 'APPROVED',
                  'submittedAt': '2026-11-06T10:15:00Z',
                },
              ],
              timelineItems: [
                {
                  '__typename': 'ReviewRequestedEvent',
                  'createdAt': '2026-11-06T09:00:00Z',
                  'requestedReviewer': {'login': 'dave'},
                },
              ],
            ),
          );
        };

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

        final satisfiedResult = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
        );
        expect(satisfiedResult, isA<WantLgtmReconcileSuccess>());
        final satisfiedSuccess = satisfiedResult as WantLgtmReconcileSuccess;
        expect(satisfiedSuccess.verdict, isA<WantLgtmSatisfied>());
        expect(satisfiedSuccess.verdict.title, 'Approved by bob, carol, dave');
        expect(satisfiedSuccess.state.checkRunStatus, 'completed');
        expect(satisfiedSuccess.state.checkRunConclusion, 'success');
        expect(satisfiedSuccess.state.directive, 'all,alice||bob,carol');
      },
    );

    test(
      'short-circuits when PR has no directive and no Firestore state',
      () async {
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          return createFakeQueryResult(
            data: createSnapshotResponse(
              body: 'Just a normal PR with no directive',
            ),
          );
        };

        final result = await reconciler.reconcilePullRequest(slug, prNumber);
        expect(result, isA<WantLgtmReconcileSkipped>());
        expect(
          (result as WantLgtmReconcileSkipped).reason,
          contains('No WANT_LGTM directive declared'),
        );

        verifyNever(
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
        );
      },
    );

    test('waives check run to neutral when directive is removed', () async {
      final existingState = WantLgtmState.initialize(
        slug: slug,
        pr: prNumber,
        headSha: headSha,
        checkRunId: 555009,
        checkRunStatus: 'in_progress',
        checkRunTitle: 'Waiting on alice',
        directive: 'alice',
      );
      firestoreService.putDocument(existingState);

      fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
        return createFakeQueryResult(
          data: createSnapshotResponse(
            body: 'Directive was removed by author',
            headRefOid: headSha,
          ),
        );
      };

      when(
        mockGithubChecksUtil.updateCheckRun(
          any,
          any,
          any,
          output: anyNamed('output'),
          conclusion: anyNamed('conclusion'),
          status: anyNamed('status'),
          detailsUrl: anyNamed('detailsUrl'),
        ),
      ).thenAnswer((_) async {});

      final result = await reconciler.reconcilePullRequest(slug, prNumber);
      expect(result, isA<WantLgtmReconcileSuccess>());
      final success = result as WantLgtmReconcileSuccess;
      expect(success.verdict.title, 'WANT_LGTM: waived (directive removed)');
      expect(success.state.checkRunStatus, 'completed');
      expect(success.state.checkRunConclusion, 'neutral');
      expect(success.state.directive, isNull);

      verify(
        mockGithubChecksUtil.updateCheckRun(
          config,
          slug,
          argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 555009)),
          output: anyNamed('output'),
          conclusion: github.CheckRunConclusion.neutral,
          status: github.CheckRunStatus.completed,
          detailsUrl: 'https://github.com/flutter/flutter/pull/123',
        ),
      ).called(1);

      // Reconciling a second time when already completed/neutral skips GitHub PATCH.
      final secondResult = await reconciler.reconcilePullRequest(
        slug,
        prNumber,
      );
      expect(secondResult, isA<WantLgtmReconcileSuccess>());
      verifyNoMoreInteractions(mockGithubChecksUtil);
    });

    group('cross-SHA directive removal waivers', () {
      const waivedTitle = 'WANT_LGTM: waived (directive removed)';
      final waivedOutput = isA<github.CheckRunOutput>().having(
        (o) => o.title,
        'title',
        waivedTitle,
      );

      void setRequiredRepo() {
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            useForAllRepos: false,
            enabledRepos: ['flutter/flutter'],
            requiredRepos: ['flutter/flutter'],
          ),
        );
      }

      void setSnapshot({required String body, required String headRefOid}) {
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) =>
            createFakeQueryResult(
              data: createSnapshotResponse(body: body, headRefOid: headRefOid),
            );
      }

      void stubCreateCheckRun(int checkRunId, {Object? error}) {
        final call = when(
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
        );
        if (error != null) {
          call.thenThrow(error);
        } else {
          call.thenAnswer(
            (_) async => WantLgtmCheckWriter.checkRunWithId(checkRunId),
          );
        }
      }

      void stubUpdateCheckRun({Object? error}) {
        final call = when(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            output: anyNamed('output'),
            conclusion: anyNamed('conclusion'),
            status: anyNamed('status'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        );
        if (error != null) {
          call.thenThrow(error);
        } else {
          call.thenAnswer((_) async {});
        }
      }

      void seedState({
        required int checkRunId,
        required String status,
        String? conclusion,
        String? directive,
      }) {
        firestoreService.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: prNumber,
            headSha: 'sha_old_1',
            checkRunId: checkRunId,
            checkRunStatus: status,
            checkRunConclusion: conclusion,
            checkRunTitle: status == 'in_progress'
                ? 'Waiting on alice'
                : 'WANT_LGTM: waived (directive removed)',
            directive: directive,
          ),
        );
      }

      for (final triggerReason in const [
        'synchronize',
        WantLgtmReconciler.kReopenedTriggerReason,
        'edited',
      ]) {
        test(
          'creates new neutral check run on new headSha in required repo on $triggerReason when prior state was completed/neutral',
          () async {
            setRequiredRepo();
            seedState(
              checkRunId: 555101,
              status: 'completed',
              conclusion: 'neutral',
            );
            setSnapshot(
              body: 'PR without directive after new push',
              headRefOid: 'sha_new_2',
            );
            stubCreateCheckRun(555102);

            final result = await reconciler.reconcilePullRequest(
              slug,
              prNumber,
              triggerReason: triggerReason,
            );
            expect(result, isA<WantLgtmReconcileSuccess>());
            final success = result as WantLgtmReconcileSuccess;
            expect(success.state.headSha, 'sha_new_2');
            expect(success.state.checkRunId, 555102);
            expect(success.state.checkRunStatus, 'completed');
            expect(success.state.checkRunConclusion, 'neutral');
            expect(success.state.checkRunTitle, waivedTitle);
            expect(success.state.directive, isNull);

            final saved = await WantLgtmState.fromFirestoreOrNull(
              firestoreService: firestoreService,
              slug: slug,
              pr: prNumber,
            );
            expect(saved?.headSha, 'sha_new_2');

            verifyNever(
              mockGithubChecksUtil.updateCheckRun(
                any,
                any,
                any,
                output: anyNamed('output'),
                conclusion: anyNamed('conclusion'),
                status: anyNamed('status'),
                detailsUrl: anyNamed('detailsUrl'),
              ),
            );
            verify(
              mockGithubChecksUtil.createCheckRun(
                config,
                slug,
                'sha_new_2',
                Config.kWantLgtmCheckName,
                status: .completed,
                conclusion: .neutral,
                detailsUrl: 'https://github.com/flutter/flutter/pull/123',
                output: argThat(waivedOutput, named: 'output'),
              ),
            ).called(1);

            // Subsequent reconcile on sha_new_2 is idempotent.
            final secondResult = await reconciler.reconcilePullRequest(
              slug,
              prNumber,
              triggerReason: triggerReason,
            );
            expect(secondResult, isA<WantLgtmReconcileSuccess>());
            verifyNoMoreInteractions(mockGithubChecksUtil);
          },
        );
      }

      test(
        'waives old in_progress run AND creates new neutral check run on new headSha in required repo',
        () async {
          setRequiredRepo();
          seedState(
            checkRunId: 555201,
            status: 'in_progress',
            directive: 'alice',
          );
          setSnapshot(
            body: 'Directive removed and new commit pushed',
            headRefOid: 'sha_new_2',
          );
          stubUpdateCheckRun();
          stubCreateCheckRun(555202);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            triggerReason: 'synchronize',
          );
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.state.headSha, 'sha_new_2');
          expect(success.state.checkRunId, 555202);
          expect(success.state.checkRunStatus, 'completed');
          expect(success.state.checkRunConclusion, 'neutral');
          expect(success.state.directive, isNull);

          verifyInOrder([
            mockGithubChecksUtil.updateCheckRun(
              config,
              slug,
              argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 555201)),
              output: argThat(waivedOutput, named: 'output'),
              conclusion: .neutral,
              status: .completed,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            ),
            mockGithubChecksUtil.createCheckRun(
              config,
              slug,
              'sha_new_2',
              Config.kWantLgtmCheckName,
              status: .completed,
              conclusion: .neutral,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
              output: argThat(waivedOutput, named: 'output'),
            ),
          ]);
        },
      );

      test(
        'does not create new check run on new headSha in non-required repo when prior state was completed/neutral',
        () async {
          seedState(
            checkRunId: 555301,
            status: 'completed',
            conclusion: 'neutral',
          );
          setSnapshot(
            body: 'PR without directive after new push',
            headRefOid: 'sha_new_2',
          );

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            triggerReason: 'synchronize',
          );
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.state.headSha, 'sha_old_1');
          expect(success.state.checkRunId, 555301);
          verifyZeroInteractions(mockGithubChecksUtil);
        },
      );

      test(
        'waives old in_progress run without creating new run on new headSha in non-required repo',
        () async {
          seedState(
            checkRunId: 555401,
            status: 'in_progress',
            directive: 'alice',
          );
          setSnapshot(
            body: 'Directive removed and new commit pushed',
            headRefOid: 'sha_new_2',
          );
          stubUpdateCheckRun();

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            triggerReason: 'synchronize',
          );
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.state.headSha, 'sha_old_1');
          expect(success.state.checkRunId, 555401);
          expect(success.state.checkRunStatus, 'completed');
          expect(success.state.checkRunConclusion, 'neutral');
          expect(success.state.checkRunTitle, waivedTitle);
          expect(success.state.directive, isNull);

          verify(
            mockGithubChecksUtil.updateCheckRun(
              config,
              slug,
              argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 555401)),
              output: argThat(waivedOutput, named: 'output'),
              conclusion: .neutral,
              status: .completed,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            ),
          ).called(1);
          verifyNever(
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
          );
        },
      );

      test(
        'still posts neutral check run on new headSha when waiving stale in_progress run throws in required repo',
        () async {
          setRequiredRepo();
          seedState(
            checkRunId: 555501,
            status: 'in_progress',
            directive: 'alice',
          );
          setSnapshot(
            body: 'Directive removed and new commit pushed',
            headRefOid: 'sha_new_2',
          );
          stubUpdateCheckRun(error: Exception('stale check run 404'));
          stubCreateCheckRun(555502);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            triggerReason: 'synchronize',
          );
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.state.headSha, 'sha_new_2');
          expect(success.state.checkRunId, 555502);
          expect(success.state.checkRunStatus, 'completed');
          expect(success.state.checkRunConclusion, 'neutral');
          expect(success.state.checkRunTitle, waivedTitle);
          expect(success.state.directive, isNull);

          final saved = await WantLgtmState.fromFirestoreOrNull(
            firestoreService: firestoreService,
            slug: slug,
            pr: prNumber,
          );
          expect(saved?.headSha, 'sha_new_2');
          expect(saved?.checkRunId, 555502);
          expect(saved?.checkRunStatus, 'completed');
          expect(saved?.checkRunConclusion, 'neutral');
          expect(saved?.checkRunTitle, waivedTitle);
          expect(saved?.directive, isNull);

          verifyInOrder([
            mockGithubChecksUtil.updateCheckRun(
              config,
              slug,
              argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 555501)),
              output: argThat(waivedOutput, named: 'output'),
              conclusion: .neutral,
              status: .completed,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            ),
            mockGithubChecksUtil.createCheckRun(
              config,
              slug,
              'sha_new_2',
              Config.kWantLgtmCheckName,
              status: .completed,
              conclusion: .neutral,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
              output: argThat(waivedOutput, named: 'output'),
            ),
          ]);

          expect(
            log,
            bufferedLoggerOf(
              containsAll(<Matcher>[
                logThat(message: contains('waiving stale check run 555501')),
                logThat(
                  message: contains(
                    'Failed to waive stale WANT_LGTM check run 555501',
                  ),
                ),
              ]),
            ),
          );
        },
      );

      test(
        'rethrows Error when waiving stale check run throws StateError in required repo',
        () async {
          setRequiredRepo();
          seedState(
            checkRunId: 555511,
            status: 'in_progress',
            directive: 'alice',
          );
          setSnapshot(
            body: 'Directive removed and new commit pushed',
            headRefOid: 'sha_new_2',
          );
          stubUpdateCheckRun(error: StateError('unexpected bug'));

          await expectLater(
            reconciler.reconcilePullRequest(
              slug,
              prNumber,
              triggerReason: 'synchronize',
            ),
            throwsStateError,
          );

          verifyNever(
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
          );
          final saved = await WantLgtmState.fromFirestoreOrNull(
            firestoreService: firestoreService,
            slug: slug,
            pr: prNumber,
          );
          expect(saved?.headSha, 'sha_old_1');
          expect(saved?.checkRunId, 555511);
          expect(saved?.checkRunStatus, 'in_progress');
          expect(saved?.directive, 'alice');
        },
      );

      test(
        'preserves waived stale state when createCheckRun throws and skips updateCheckRun on retry',
        () async {
          setRequiredRepo();
          seedState(
            checkRunId: 555521,
            status: 'in_progress',
            directive: 'alice',
          );
          setSnapshot(
            body: 'Directive removed and new commit pushed',
            headRefOid: 'sha_new_2',
          );
          stubUpdateCheckRun();
          stubCreateCheckRun(555522, error: Exception('GitHub 500'));

          await expectLater(
            reconciler.reconcilePullRequest(
              slug,
              prNumber,
              triggerReason: 'synchronize',
            ),
            throwsA(isA<Exception>()),
          );

          final afterFailure = await WantLgtmState.fromFirestoreOrNull(
            firestoreService: firestoreService,
            slug: slug,
            pr: prNumber,
          );
          expect(afterFailure?.headSha, 'sha_old_1');
          expect(afterFailure?.checkRunId, 555521);
          expect(afterFailure?.checkRunStatus, 'completed');
          expect(afterFailure?.checkRunConclusion, 'neutral');
          expect(afterFailure?.checkRunTitle, waivedTitle);
          expect(afterFailure?.directive, isNull);

          // Retry recovers by only creating the new head SHA check run.
          stubCreateCheckRun(555522);
          final retryResult = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            triggerReason: 'synchronize',
          );
          expect(retryResult, isA<WantLgtmReconcileSuccess>());
          final saved = await WantLgtmState.fromFirestoreOrNull(
            firestoreService: firestoreService,
            slug: slug,
            pr: prNumber,
          );
          expect(saved?.headSha, 'sha_new_2');
          expect(saved?.checkRunId, 555522);

          verify(
            mockGithubChecksUtil.updateCheckRun(
              config,
              slug,
              argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 555521)),
              output: argThat(waivedOutput, named: 'output'),
              conclusion: .neutral,
              status: .completed,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            ),
          ).called(1);
          verify(
            mockGithubChecksUtil.createCheckRun(
              config,
              slug,
              'sha_new_2',
              Config.kWantLgtmCheckName,
              status: .completed,
              conclusion: .neutral,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
              output: argThat(waivedOutput, named: 'output'),
            ),
          ).called(2);
        },
      );

      test(
        'rethrows Firestore commit failure on persistent transaction errors and leaves state unchanged',
        () async {
          setRequiredRepo();
          seedState(
            checkRunId: 555531,
            status: 'in_progress',
            directive: 'alice',
          );
          setSnapshot(
            body: 'Directive removed and new commit pushed',
            headRefOid: 'sha_new_2',
          );
          stubUpdateCheckRun();
          stubCreateCheckRun(555532);
          firestoreService.failOnTransactionCommit();

          await expectLater(
            reconciler.reconcilePullRequest(
              slug,
              prNumber,
              triggerReason: 'synchronize',
            ),
            throwsA(isA<DetailedApiRequestError>()),
          );

          final saved = await WantLgtmState.fromFirestoreOrNull(
            firestoreService: firestoreService,
            slug: slug,
            pr: prNumber,
          );
          expect(saved?.headSha, 'sha_old_1');
          expect(saved?.checkRunId, 555531);
          expect(saved?.checkRunStatus, 'in_progress');
          expect(saved?.directive, 'alice');
        },
      );

      test(
        'recovers when stale waiver Firestore commit fails once and persists new headSha state',
        () async {
          setRequiredRepo();
          seedState(
            checkRunId: 555541,
            status: 'in_progress',
            directive: 'alice',
          );
          setSnapshot(
            body: 'Directive removed and new commit pushed',
            headRefOid: 'sha_new_2',
          );
          stubUpdateCheckRun();
          stubCreateCheckRun(555542);
          firestoreService.failOnTransactionCommit(clearAfter: true);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            triggerReason: 'synchronize',
          );
          expect(result, isA<WantLgtmReconcileSuccess>());

          final saved = await WantLgtmState.fromFirestoreOrNull(
            firestoreService: firestoreService,
            slug: slug,
            pr: prNumber,
          );
          expect(saved?.headSha, 'sha_new_2');
          expect(saved?.checkRunId, 555542);
          expect(saved?.checkRunStatus, 'completed');
          expect(saved?.checkRunConclusion, 'neutral');
          expect(saved?.checkRunTitle, waivedTitle);
          expect(saved?.directive, isNull);
        },
      );

      test(
        'returns skipped when GraphQL returns empty headRefOid on required repo with existing state',
        () async {
          setRequiredRepo();
          seedState(
            checkRunId: 555601,
            status: 'completed',
            conclusion: 'neutral',
          );
          setSnapshot(body: 'Directive removed', headRefOid: '');

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            triggerReason: 'synchronize',
          );
          expect(result, isA<WantLgtmReconcileSkipped>());
          expect(
            (result as WantLgtmReconcileSkipped).reason,
            'Missing head SHA for required WANT_LGTM neutral check run',
          );
          verifyZeroInteractions(mockGithubChecksUtil);
        },
      );

      test(
        'rethrows stale in_progress waiver failure in non-required repo and when headRefOid is empty in required repo',
        () async {
          seedState(
            checkRunId: 555701,
            status: 'in_progress',
            directive: 'alice',
          );
          setSnapshot(body: 'Directive removed', headRefOid: 'sha_new_2');
          stubUpdateCheckRun(error: Exception('transient GitHub error'));

          await expectLater(
            reconciler.reconcilePullRequest(
              slug,
              prNumber,
              triggerReason: 'synchronize',
            ),
            throwsA(isA<Exception>()),
          );

          setRequiredRepo();
          setSnapshot(body: 'Directive removed', headRefOid: '');

          await expectLater(
            reconciler.reconcilePullRequest(
              slug,
              prNumber,
              triggerReason: 'synchronize',
            ),
            throwsA(isA<Exception>()),
          );
        },
      );

      test(
        'waives completed/failure check run when directive is removed on same SHA via GraphQL',
        () async {
          seedState(
            checkRunId: 555801,
            status: 'completed',
            conclusion: 'failure',
          );
          setSnapshot(
            body: 'Removed invalid directive',
            headRefOid: 'sha_old_1',
          );
          stubUpdateCheckRun();

          final result = await reconciler.reconcilePullRequest(slug, prNumber);
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.state.headSha, 'sha_old_1');
          expect(success.state.checkRunId, 555801);
          expect(success.state.checkRunStatus, 'completed');
          expect(success.state.checkRunConclusion, 'neutral');
          expect(success.state.checkRunTitle, waivedTitle);

          verify(
            mockGithubChecksUtil.updateCheckRun(
              config,
              slug,
              argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 555801)),
              output: argThat(waivedOutput, named: 'output'),
              conclusion: .neutral,
              status: .completed,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            ),
          ).called(1);
        },
      );

      test(
        'waives stale completed/failure run AND creates new neutral check run on new headSha in required repo',
        () async {
          setRequiredRepo();
          seedState(
            checkRunId: 555901,
            status: 'completed',
            conclusion: 'failure',
          );
          setSnapshot(
            body: 'Removed invalid directive and pushed new commit',
            headRefOid: 'sha_new_2',
          );
          stubUpdateCheckRun();
          stubCreateCheckRun(555902);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            triggerReason: 'synchronize',
          );
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.state.headSha, 'sha_new_2');
          expect(success.state.checkRunId, 555902);
          expect(success.state.checkRunStatus, 'completed');
          expect(success.state.checkRunConclusion, 'neutral');
          expect(success.state.checkRunTitle, waivedTitle);

          verifyInOrder([
            mockGithubChecksUtil.updateCheckRun(
              config,
              slug,
              argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 555901)),
              output: argThat(waivedOutput, named: 'output'),
              conclusion: .neutral,
              status: .completed,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            ),
            mockGithubChecksUtil.createCheckRun(
              config,
              slug,
              'sha_new_2',
              Config.kWantLgtmCheckName,
              status: .completed,
              conclusion: .neutral,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
              output: argThat(waivedOutput, named: 'output'),
            ),
          ]);
        },
      );
    });

    test(
      'skips without mutating check run when PR is closed while in_progress',
      () async {
        final existingState = WantLgtmState.initialize(
          slug: slug,
          pr: prNumber,
          headSha: headSha,
          checkRunId: 555010,
          checkRunStatus: 'in_progress',
          checkRunTitle: 'Waiting on alice',
          directive: 'alice',
        );
        firestoreService.putDocument(existingState);

        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          return createFakeQueryResult(
            data: createSnapshotResponse(
              state: 'CLOSED',
              body: 'WANT_LGTM=alice',
            ),
          );
        };

        final result = await reconciler.reconcilePullRequest(slug, prNumber);
        expect(result, isA<WantLgtmReconcileSkipped>());
        final skipped = result as WantLgtmReconcileSkipped;
        expect(skipped.reason, 'PR is closed or merged');
        verifyZeroInteractions(mockGithubChecksUtil);
      },
    );

    test(
      'recreates check run when PR is reopened after pre-close neutral waiver',
      () async {
        final existingState = WantLgtmState.initialize(
          slug: slug,
          pr: prNumber,
          headSha: headSha,
          checkRunId: 555010,
          checkRunStatus: 'completed',
          checkRunConclusion: 'neutral',
          checkRunTitle: 'WANT_LGTM: waived (PR closed)',
        );
        firestoreService.putDocument(existingState);

        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          return createFakeQueryResult(
            data: createSnapshotResponse(
              state: 'OPEN',
              body: 'WANT_LGTM=alice',
              headRefOid: headSha,
            ),
          );
        };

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
        ).thenAnswer((_) async => WantLgtmCheckWriter.checkRunWithId(555099));

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          triggerReason: 'reopened',
        );
        expect(result, isA<WantLgtmReconcileSuccess>());
        final success = result as WantLgtmReconcileSuccess;
        expect(success.state.checkRunId, 555099);

        verify(
          mockGithubChecksUtil.createCheckRun(
            config,
            slug,
            headSha,
            Config.kWantLgtmCheckName,
            status: github.CheckRunStatus.inProgress,
            conclusion: argThat(isNull, named: 'conclusion'),
            detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            output: anyNamed('output'),
          ),
        ).called(1);
        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            output: anyNamed('output'),
            conclusion: anyNamed('conclusion'),
            status: anyNamed('status'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        );
      },
    );

    test(
      'reopened retry does not recreate an already in_progress check run for the same headSha',
      () async {
        final existingState = WantLgtmState.initialize(
          slug: slug,
          pr: prNumber,
          headSha: headSha,
          checkRunId: 555099,
          checkRunStatus: 'in_progress',
          checkRunTitle: 'Waiting on alice',
          directive: 'alice',
        );
        firestoreService.putDocument(existingState);

        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          return createFakeQueryResult(
            data: createSnapshotResponse(
              state: 'OPEN',
              body: 'WANT_LGTM=alice',
              headRefOid: headSha,
            ),
          );
        };

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          triggerReason: 'reopened',
        );
        expect(result, isA<WantLgtmReconcileSuccess>());
        final success = result as WantLgtmReconcileSuccess;
        expect(success.state.checkRunId, 555099);
        verifyZeroInteractions(mockGithubChecksUtil);
      },
    );

    test(
      'reconcileMergeGroup creates waived check run on merge commit',
      () async {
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
        ).thenAnswer((_) async => WantLgtmCheckWriter.checkRunWithId(555003));

        final checkRun = await reconciler.reconcileMergeGroup(
          slug: slug,
          prNumber: prNumber,
          mergeGroupSha: 'merge_group_commit_sha',
        );

        expect(checkRun.id, 555003);
        verify(
          mockGithubChecksUtil.createCheckRun(
            config,
            slug,
            'merge_group_commit_sha',
            Config.kWantLgtmCheckName,
            status: github.CheckRunStatus.completed,
            conclusion: github.CheckRunConclusion.neutral,
            detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            output: anyNamed('output'),
          ),
        ).called(1);
      },
    );
  });
}

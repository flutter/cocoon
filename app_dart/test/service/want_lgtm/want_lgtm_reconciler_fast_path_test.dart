// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_integration_test/testing.dart';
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

    config.rollerAccountsValue = const <String>{'engine-flutter-autoroll'};
    config.dynamicConfig = DynamicConfig(
      wantLgtm: WantLgtmFlags(
        enabled: true,
        useForAllRepos: false,
        enabledRepos: ['flutter/flutter'],
      ),
    );
  });

  group('WantLgtmReconciler fast-paths', () {
    final slug = github.RepositorySlug('flutter', 'flutter');
    const prNumber = 123;
    const headSha = 'head_sha_123';

    test(
      'closed PR with in_progress state skips without mutating check run',
      () async {
        final existing = WantLgtmState.initialize(
          slug: slug,
          pr: prNumber,
          headSha: headSha,
          checkRunId: 777001,
          checkRunStatus: 'in_progress',
          checkRunTitle: 'Waiting on alice',
          directive: 'alice',
        );
        firestoreService.putDocument(existing);

        final pr = github.PullRequest(
          number: prNumber,
          state: 'closed',
          head: github.PullRequestHead(sha: headSha),
        );

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          pullRequest: pr,
        );
        expect(result, isA<WantLgtmReconcileSkipped>());
        final skipped = result as WantLgtmReconcileSkipped;
        expect(skipped.reason, 'PR is closed or merged');
        verifyZeroInteractions(mockGithubChecksUtil);
      },
    );

    test('closed PR without existing state returns skipped', () async {
      final pr = github.PullRequest(number: prNumber, state: 'closed');
      final result = await reconciler.reconcilePullRequest(
        slug,
        prNumber,
        pullRequest: pr,
      );
      expect(result, isA<WantLgtmReconcileSkipped>());
      final skipped = result as WantLgtmReconcileSkipped;
      expect(skipped.reason, 'PR is closed or merged');
    });

    test(
      'invalid directive writes failure check run without GraphQL',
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
        ).thenAnswer((_) async => WantLgtmCheckWriter.checkRunWithId(777002));

        final pr = github.PullRequest(
          number: prNumber,
          state: 'open',
          body: 'WANT_LGTM=bad/user',
          user: github.User(login: 'author1'),
          head: github.PullRequestHead(sha: headSha),
        );

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          pullRequest: pr,
        );
        expect(result, isA<WantLgtmReconcileSuccess>());
        final success = result as WantLgtmReconcileSuccess;
        expect(success.verdict, isA<WantLgtmInvalid>());
        expect(success.state.checkRunConclusion, 'failure');
        expect(success.state.checkRunStatus, 'completed');

        verify(
          mockGithubChecksUtil.createCheckRun(
            config,
            slug,
            headSha,
            Config.kWantLgtmCheckName,
            status: github.CheckRunStatus.completed,
            conclusion: github.CheckRunConclusion.failure,
            detailsUrl: anyNamed('detailsUrl'),
            output: anyNamed('output'),
          ),
        ).called(1);
      },
    );

    github.PullRequest openPr({
      String body = 'Normal PR without directive',
      String? sha = headSha,
    }) => github.PullRequest(
      number: prNumber,
      state: 'open',
      body: body,
      user: github.User(login: 'author1'),
      head: sha != null ? github.PullRequestHead(sha: sha) : null,
    );

    Map<String, Object?> emptyGraphQLSnapshot({
      required String body,
      required String? headRefOid,
    }) {
      const emptyPage = <String, Object?>{
        'pageInfo': {'hasNextPage': false, 'endCursor': null},
        'nodes': <Map<String, Object?>>[],
      };
      return {
        'repository': {
          'pullRequest': {
            'state': 'OPEN',
            'body': body,
            'headRefOid': headRefOid,
            'author': {'login': 'author1'},
            'reviewRequests': emptyPage,
            'reviews': emptyPage,
            'timelineItems': emptyPage,
          },
        },
      };
    }

    void stubCreateCheckRun(int checkRunId) {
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
      ).thenAnswer((_) async => WantLgtmCheckWriter.checkRunWithId(checkRunId));
    }

    void verifyNoCreateCheckRun() {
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
    }

    test(
      'directive removed with existing state falls back to GraphQL and waives check run',
      () async {
        final existing = WantLgtmState.initialize(
          slug: slug,
          pr: prNumber,
          headSha: headSha,
          checkRunId: 777003,
          checkRunStatus: 'in_progress',
          checkRunTitle: 'Waiting on alice',
          directive: 'alice',
        );
        firestoreService.putDocument(existing);

        var graphQLQueries = 0;
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          graphQLQueries++;
          return createFakeQueryResult(
            data: emptyGraphQLSnapshot(
              body: 'Just a PR description without directive',
              headRefOid: headSha,
            ),
          );
        };

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          pullRequest: openPr(body: 'Just a PR description without directive'),
        );
        expect(graphQLQueries, 1);
        expect(result, isA<WantLgtmReconcileSuccess>());
        final success = result as WantLgtmReconcileSuccess;
        expect(success.verdict.title, 'WANT_LGTM: waived (directive removed)');
        expect(success.state.checkRunConclusion, 'neutral');

        verify(
          mockGithubChecksUtil.updateCheckRun(
            config,
            slug,
            argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 777003)),
            output: anyNamed('output'),
            conclusion: .neutral,
            status: .completed,
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).called(1);
      },
    );

    test('no directive and no existing state skips', () async {
      final pr = openPr(body: 'No directive here');

      final result = await reconciler.reconcilePullRequest(
        slug,
        prNumber,
        pullRequest: pr,
      );
      expect(result, isA<WantLgtmReconcileSkipped>());
      final skipped = result as WantLgtmReconcileSkipped;
      expect(skipped.reason, 'No WANT_LGTM directive declared');
    });

    test(
      'non-required repo with eligible trigger skips without GraphQL or GitHub calls',
      () async {
        var graphQLQueries = 0;
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          graphQLQueries++;
          return createFakeQueryResult(data: const {});
        };

        for (final sha in <String>[headSha, '']) {
          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(body: 'No directive here', sha: sha),
            triggerReason: 'opened',
          );
          expect(result, isA<WantLgtmReconcileSkipped>());
          expect(
            (result as WantLgtmReconcileSkipped).reason,
            'No WANT_LGTM directive declared',
          );
        }

        expect(graphQLQueries, 0);
        verifyNoCreateCheckRun();
      },
    );

    test(
      'non-required repo with completed/neutral state on older SHA skips GraphQL on new push',
      () async {
        final existing = WantLgtmState.initialize(
          slug: slug,
          pr: prNumber,
          headSha: 'sha_old_1',
          checkRunId: 777009,
          checkRunStatus: 'completed',
          checkRunConclusion: 'neutral',
          checkRunTitle: 'WANT_LGTM: waived (directive removed)',
        );
        firestoreService.putDocument(existing);

        var graphQLQueries = 0;
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          graphQLQueries++;
          return createFakeQueryResult(data: const {});
        };

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          pullRequest: openPr(body: 'No directive here', sha: 'sha_new_2'),
          triggerReason: 'synchronize',
        );

        expect(graphQLQueries, 0);
        expect(result, isA<WantLgtmReconcileSuccess>());
        final success = result as WantLgtmReconcileSuccess;
        expect(success.state.headSha, 'sha_old_1');
        expect(success.state.checkRunId, 777009);
        verifyZeroInteractions(mockGithubChecksUtil);
      },
    );

    test(
      'completed/failure check run on same SHA falls back to GraphQL and waives when directive removed',
      () async {
        firestoreService.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: prNumber,
            headSha: headSha,
            checkRunId: 777010,
            checkRunStatus: 'completed',
            checkRunConclusion: 'failure',
            checkRunTitle: 'WANT_LGTM: invalid syntax',
          ),
        );

        var graphQLQueries = 0;
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          graphQLQueries++;
          return createFakeQueryResult(
            data: emptyGraphQLSnapshot(
              body: 'Removed invalid directive',
              headRefOid: headSha,
            ),
          );
        };

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          pullRequest: openPr(body: 'Removed invalid directive'),
          triggerReason: 'edited',
        );

        expect(graphQLQueries, 1);
        expect(result, isA<WantLgtmReconcileSuccess>());
        final success = result as WantLgtmReconcileSuccess;
        expect(success.state.checkRunStatus, 'completed');
        expect(success.state.checkRunConclusion, 'neutral');
        verify(
          mockGithubChecksUtil.updateCheckRun(
            config,
            slug,
            argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 777010)),
            output: anyNamed('output'),
            conclusion: .neutral,
            status: .completed,
            detailsUrl: 'https://github.com/flutter/flutter/pull/123',
          ),
        ).called(1);
      },
    );

    for (final priorConclusion in const ['success', 'failure']) {
      test(
        'non-required repo: cross-SHA directive removal after completed/$priorConclusion converges in one GraphQL call',
        () async {
          firestoreService.putDocument(
            WantLgtmState.initialize(
              slug: slug,
              pr: prNumber,
              headSha: 'sha_old_1',
              checkRunId: 777011,
              checkRunStatus: 'completed',
              checkRunConclusion: priorConclusion,
              checkRunTitle: 'WANT_LGTM: prior $priorConclusion',
              directive: priorConclusion == 'success' ? 'alice' : null,
            ),
          );

          var graphQLQueries = 0;
          fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
            graphQLQueries++;
            return createFakeQueryResult(
              data: emptyGraphQLSnapshot(
                body: 'Directive removed',
                headRefOid: 'sha_new_2',
              ),
            );
          };

          for (final trigger in const ['edited', 'synchronize', 'labeled']) {
            final result = await reconciler.reconcilePullRequest(
              slug,
              prNumber,
              pullRequest: openPr(body: 'Directive removed', sha: 'sha_new_2'),
              triggerReason: trigger,
            );
            expect(result, isA<WantLgtmReconcileSuccess>());
          }

          expect(graphQLQueries, 1);
          verify(
            mockGithubChecksUtil.updateCheckRun(
              config,
              slug,
              argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 777011)),
              output: anyNamed('output'),
              conclusion: .neutral,
              status: .completed,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
            ),
          ).called(1);
          verifyNoCreateCheckRun();

          final saved = await WantLgtmState.fromFirestoreOrNull(
            firestoreService: firestoreService,
            slug: slug,
            pr: prNumber,
          );
          expect(saved, isNotNull);
          expect(saved!.headSha, 'sha_old_1');
          expect(saved.checkRunStatus, 'completed');
          expect(saved.checkRunConclusion, 'neutral');
          expect(saved.directive, isNull);
        },
      );
    }

    test(
      'open PR with valid directive falls back to GraphQL snapshot',
      () async {
        var graphQLQueries = 0;
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          graphQLQueries++;
          return createFakeQueryResult(
            data: {
              'repository': {
                'pullRequest': {
                  'state': 'OPEN',
                  'body': 'WANT_LGTM=alice',
                  'headRefOid': headSha,
                  'author': {'login': 'author1'},
                  'reviewRequests': {
                    'pageInfo': {'hasNextPage': false, 'endCursor': null},
                    'nodes': <Map<String, Object?>>[],
                  },
                  'reviews': {
                    'pageInfo': {'hasNextPage': false, 'endCursor': null},
                    'nodes': <Map<String, Object?>>[],
                  },
                  'timelineItems': {
                    'pageInfo': {'hasNextPage': false, 'endCursor': null},
                    'nodes': <Map<String, Object?>>[],
                  },
                },
              },
            },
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
        ).thenAnswer((_) async => WantLgtmCheckWriter.checkRunWithId(777004));

        final pr = github.PullRequest(
          number: prNumber,
          state: 'open',
          body: 'WANT_LGTM=alice',
          user: github.User(login: 'author1'),
          head: github.PullRequestHead(sha: headSha),
        );

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          pullRequest: pr,
        );

        expect(graphQLQueries, 1);
        expect(result, isA<WantLgtmReconcileSuccess>());
        final success = result as WantLgtmReconcileSuccess;
        expect(success.verdict, isA<WantLgtmPending>());
        expect(success.state.checkRunId, 777004);
        expect(success.state.checkRunStatus, 'in_progress');
      },
    );

    test(
      'missing head.sha with existing state falls back to GraphQL snapshot',
      () async {
        firestoreService.putDocument(
          WantLgtmState.initialize(
            slug: slug,
            pr: prNumber,
            headSha: headSha,
            checkRunId: 777005,
            checkRunStatus: 'in_progress',
            checkRunTitle: 'Waiting on alice',
            directive: 'alice',
          ),
        );

        var graphQLQueries = 0;
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          graphQLQueries++;
          return createFakeQueryResult(
            data: emptyGraphQLSnapshot(
              body: 'Directive removed',
              headRefOid: headSha,
            ),
          );
        };

        final result = await reconciler.reconcilePullRequest(
          slug,
          prNumber,
          pullRequest: openPr(body: 'Directive removed', sha: null),
          triggerReason: 'edited',
        );

        expect(graphQLQueries, 1);
        expect(result, isA<WantLgtmReconcileSuccess>());
        verify(
          mockGithubChecksUtil.updateCheckRun(
            config,
            slug,
            argThat(isA<github.CheckRun>().having((c) => c.id, 'id', 777005)),
            output: anyNamed('output'),
            conclusion: .neutral,
            status: .completed,
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).called(1);
      },
    );

    group('when WANT_LGTM is required for repo', () {
      var graphQLQueries = 0;

      setUp(() {
        graphQLQueries = 0;
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          graphQLQueries++;
          return createFakeQueryResult(data: const {});
        };
        config.dynamicConfig = DynamicConfig(
          wantLgtm: WantLgtmFlags(
            enabled: true,
            useForAllRepos: false,
            enabledRepos: ['flutter/flutter'],
            requiredRepos: ['flutter/flutter'],
          ),
        );
      });

      for (final triggerReason in const [
        'opened',
        'synchronize',
        WantLgtmReconciler.kReopenedTriggerReason,
        WantLgtmReconciler.kCheckRunRerequestedTriggerReason,
        WantLgtmReconciler.kBackfillTriggerReason,
      ]) {
        test(
          'posts stateless neutral check run on $triggerReason without GraphQL or Firestore',
          () async {
            stubCreateCheckRun(777100);

            final result = await reconciler.reconcilePullRequest(
              slug,
              prNumber,
              pullRequest: openPr(),
              triggerReason: triggerReason,
            );

            expect(graphQLQueries, 0);
            expect(result, isA<WantLgtmReconcileNeutral>());
            expect((result as WantLgtmReconcileNeutral).checkRun.id, 777100);
            expect(firestoreService.documents, isEmpty);

            verify(
              mockGithubChecksUtil.createCheckRun(
                config,
                slug,
                headSha,
                Config.kWantLgtmCheckName,
                status: .completed,
                conclusion: .neutral,
                detailsUrl: 'https://github.com/flutter/flutter/pull/123',
                output: argThat(
                  isA<github.CheckRunOutput>().having(
                    (o) => o.title,
                    'title',
                    'WANT_LGTM: satisfied (no directive)',
                  ),
                  named: 'output',
                ),
              ),
            ).called(1);
          },
        );
      }

      for (final triggerReason in const ['edited', 'review_requested', null]) {
        test(
          'skips on triggerReason=$triggerReason when existingState is null',
          () async {
            final result = await reconciler.reconcilePullRequest(
              slug,
              prNumber,
              pullRequest: openPr(),
              triggerReason: triggerReason,
            );

            expect(graphQLQueries, 0);
            expect(result, isA<WantLgtmReconcileSkipped>());
            expect(
              (result as WantLgtmReconcileSkipped).reason,
              'No WANT_LGTM directive declared',
            );
            verifyZeroInteractions(mockGithubChecksUtil);
            expect(firestoreService.documents, isEmpty);
          },
        );
      }

      test(
        'falls back to GraphQL when head.sha is missing and posts stateless neutral',
        () async {
          fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
            graphQLQueries++;
            return createFakeQueryResult(
              data: emptyGraphQLSnapshot(
                body: 'Normal PR without directive',
                headRefOid: 'resolved_graphql_sha',
              ),
            );
          };
          stubCreateCheckRun(777200);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(sha: ''),
            triggerReason: 'opened',
          );

          expect(graphQLQueries, 1);
          expect(result, isA<WantLgtmReconcileNeutral>());
          expect((result as WantLgtmReconcileNeutral).checkRun.id, 777200);
          expect(firestoreService.documents, isEmpty);

          verify(
            mockGithubChecksUtil.createCheckRun(
              config,
              slug,
              'resolved_graphql_sha',
              Config.kWantLgtmCheckName,
              status: .completed,
              conclusion: .neutral,
              detailsUrl: 'https://github.com/flutter/flutter/pull/123',
              output: anyNamed('output'),
            ),
          ).called(1);
        },
      );

      test(
        'self-only directive (WANT_LGTM=@author) posts stateless neutral check run',
        () async {
          stubCreateCheckRun(777300);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(body: 'WANT_LGTM=@author1'),
            triggerReason: 'opened',
          );

          expect(graphQLQueries, 0);
          expect(result, isA<WantLgtmReconcileNeutral>());
          expect((result as WantLgtmReconcileNeutral).checkRun.id, 777300);
          expect(firestoreService.documents, isEmpty);
        },
      );

      test(
        'valid directive still evaluates normally as in_progress (never neutral)',
        () async {
          fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
            graphQLQueries++;
            return createFakeQueryResult(
              data: emptyGraphQLSnapshot(
                body: 'WANT_LGTM=alice',
                headRefOid: headSha,
              ),
            );
          };
          stubCreateCheckRun(777400);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(body: 'WANT_LGTM=alice'),
            triggerReason: 'opened',
          );

          expect(graphQLQueries, 1);
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.verdict, isA<WantLgtmPending>());
          expect(success.state.checkRunStatus, 'in_progress');
          expect(success.state.checkRunConclusion, isNull);
        },
      );

      test(
        'invalid directive still evaluates as failure (never neutral)',
        () async {
          stubCreateCheckRun(777500);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(body: 'WANT_LGTM=bad/user'),
            triggerReason: 'opened',
          );

          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.verdict, isA<WantLgtmInvalid>());
          expect(success.state.checkRunStatus, 'completed');
          expect(success.state.checkRunConclusion, 'failure');
        },
      );

      test(
        'missing head.sha on ineligible trigger skips without GraphQL fallback',
        () async {
          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(sha: ''),
            triggerReason: 'edited',
          );

          expect(graphQLQueries, 0);
          expect(result, isA<WantLgtmReconcileSkipped>());
          expect(
            (result as WantLgtmReconcileSkipped).reason,
            'No WANT_LGTM directive declared',
          );
          verifyNoCreateCheckRun();
        },
      );

      test(
        'empty headRefOid from GraphQL on required repo skips with descriptive reason',
        () async {
          fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
            graphQLQueries++;
            return createFakeQueryResult(
              data: emptyGraphQLSnapshot(
                body: 'Normal PR without directive',
                headRefOid: null,
              ),
            );
          };

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(sha: ''),
            triggerReason: 'opened',
          );

          expect(graphQLQueries, 1);
          expect(result, isA<WantLgtmReconcileSkipped>());
          expect(
            (result as WantLgtmReconcileSkipped).reason,
            'Missing head SHA for required WANT_LGTM neutral check run',
          );
          verifyNoCreateCheckRun();
        },
      );

      test(
        'stale cross-SHA webhook falls back to GraphQL and does not rewind Firestore state',
        () async {
          firestoreService.putDocument(
            WantLgtmState.initialize(
              slug: slug,
              pr: prNumber,
              headSha: 'sha_newer_2',
              checkRunId: 777600,
              checkRunStatus: 'completed',
              checkRunConclusion: 'neutral',
              checkRunTitle: 'WANT_LGTM: waived (directive removed)',
            ),
          );

          fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
            graphQLQueries++;
            return createFakeQueryResult(
              data: emptyGraphQLSnapshot(
                body: 'Normal PR without directive',
                headRefOid: 'sha_newer_2',
              ),
            );
          };

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(sha: 'sha_stale_1'),
            triggerReason: 'edited',
          );

          expect(graphQLQueries, 1);
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.state.headSha, 'sha_newer_2');
          expect(success.state.checkRunId, 777600);
          verifyZeroInteractions(mockGithubChecksUtil);
        },
      );

      test(
        'completed/neutral state on same SHA skips GraphQL without GitHub calls',
        () async {
          firestoreService.putDocument(
            WantLgtmState.initialize(
              slug: slug,
              pr: prNumber,
              headSha: headSha,
              checkRunId: 777700,
              checkRunStatus: 'completed',
              checkRunConclusion: 'neutral',
              checkRunTitle: 'WANT_LGTM: waived (directive removed)',
            ),
          );

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(sha: headSha),
            triggerReason: 'edited',
          );

          expect(graphQLQueries, 0);
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.state.headSha, headSha);
          expect(success.state.checkRunId, 777700);
          verifyZeroInteractions(mockGithubChecksUtil);
        },
      );

      test(
        'stale no-directive payload on same SHA falls back to GraphQL and preserves live gate',
        () async {
          firestoreService.putDocument(
            WantLgtmState.initialize(
              slug: slug,
              pr: prNumber,
              headSha: headSha,
              checkRunId: 777800,
              checkRunStatus: 'in_progress',
              checkRunTitle: 'Waiting on alice',
              directive: 'alice',
            ),
          );
          fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
            graphQLQueries++;
            return createFakeQueryResult(
              data: emptyGraphQLSnapshot(
                body: 'WANT_LGTM=alice',
                headRefOid: headSha,
              ),
            );
          };

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(
              body: 'Initial body before directive was added',
              sha: headSha,
            ),
            triggerReason: 'opened',
          );

          expect(graphQLQueries, 1);
          expect(result, isA<WantLgtmReconcileSuccess>());
          final success = result as WantLgtmReconcileSuccess;
          expect(success.verdict, isA<WantLgtmPending>());
          expect(success.state.checkRunStatus, 'in_progress');
          expect(success.state.checkRunConclusion, isNull);
          expect(success.state.directive, 'alice');
          verifyZeroInteractions(mockGithubChecksUtil);
        },
      );

      for (final (description, flags, expectedSkipReason)
          in <(String, WantLgtmFlags, String?)>[
            (
              'WantLgtmFlags.defaultInstance skips as disabled',
              WantLgtmFlags.defaultInstance,
              'Rollout flag disabled',
            ),
            (
              'globally disabled flag overrides requiredRepos',
              WantLgtmFlags(
                enabled: false,
                enabledRepos: ['flutter/flutter'],
                requiredRepos: ['flutter/flutter'],
              ),
              'Rollout flag disabled',
            ),
            (
              'repo disabled in enabledRepos overrides requiredRepos',
              WantLgtmFlags(
                enabled: true,
                enabledRepos: ['flutter/cocoon'],
                requiredRepos: ['flutter/flutter'],
              ),
              'Rollout flag disabled',
            ),
            (
              'useForAllRepos without requiredRepos listing skips as no directive',
              WantLgtmFlags(
                enabled: true,
                useForAllRepos: true,
                requiredRepos: [],
              ),
              'No WANT_LGTM directive declared',
            ),
            (
              'useForAllRepos with requiredRepos listing posts stateless neutral',
              WantLgtmFlags(
                enabled: true,
                useForAllRepos: true,
                requiredRepos: ['flutter/flutter'],
              ),
              null,
            ),
          ]) {
        test('flag boundary: $description on opened', () async {
          config.dynamicConfig = DynamicConfig(wantLgtm: flags);
          stubCreateCheckRun(777900);

          final result = await reconciler.reconcilePullRequest(
            slug,
            prNumber,
            pullRequest: openPr(),
            triggerReason: 'opened',
          );

          expect(graphQLQueries, 0);
          expect(firestoreService.documents, isEmpty);
          if (expectedSkipReason != null) {
            expect(result, isA<WantLgtmReconcileSkipped>());
            expect(
              (result as WantLgtmReconcileSkipped).reason,
              expectedSkipReason,
            );
            verifyNoCreateCheckRun();
          } else {
            expect(result, isA<WantLgtmReconcileNeutral>());
            expect((result as WantLgtmReconcileNeutral).checkRun.id, 777900);
          }
        });
      }
    });
  });
}

// Copyright 2021 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/model/ci_yaml/ci_yaml.dart';
import 'package:cocoon_service/src/model/ci_yaml/target.dart';
import 'package:cocoon_service/src/model/commit_ref.dart';
import 'package:cocoon_service/src/model/common/presubmit_completed_check.dart';
import 'package:cocoon_service/src/model/firestore/ci_staging.dart';
import 'package:cocoon_service/src/model/firestore/commit.dart' as fs;
import 'package:cocoon_service/src/model/firestore/task.dart' as fs;
import 'package:cocoon_service/src/model/github/checks.dart' as cocoon_checks;
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/big_query.dart';
import 'package:cocoon_service/src/service/firestore/unified_check_run.dart';
import 'package:cocoon_service/src/service/luci_build_service/engine_artifacts.dart';
import 'package:cocoon_service/src/service/luci_build_service/pending_task.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:cocoon_service/src/service/scheduler/process_check_run_result.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart';
import 'package:googleapis/bigquery/v2.dart';
import 'package:googleapis/firestore/v1.dart' hide Status;
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../model/github/checks_test_data.dart';
import 'scheduler/ci_yaml_strings.dart';
import 'scheduler/create_check_run.dart';

void main() {
  useTestLoggerPerTest();

  late CacheService cache;
  late FakeConfig config;
  late FakeCiYamlFetcher ciYamlFetcher;
  late FakeFirestoreService firestore;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late Scheduler scheduler;
  late FakeContentAwareHashService fakeContentAwareHash;
  late FakeGetFilesChanged getFilesChanged;
  late BigQueryService bigQuery;

  final pullRequest = generatePullRequest(id: 42);

  setUp(() {
    ciYamlFetcher = FakeCiYamlFetcher();
    ciYamlFetcher.setCiYamlFrom(singleCiYaml);
  });

  group('Scheduler', () {
    setUp(() {
      final tabledataResource = MockTabledataResource();
      // ignore: discarded_futures
      when(tabledataResource.insertAll(any, any, any, any)).thenAnswer((
        _,
      ) async {
        return TableDataInsertAllResponse();
      });

      cache = CacheService.inMemory();
      getFilesChanged = FakeGetFilesChanged.inconclusive();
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
      // Generate check runs whose id is the hash code of the commit SHA
      when(
        // ignore: discarded_futures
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
      ).thenAnswer((Invocation invocation) async {
        return generateCheckRun(
          invocation.positionalArguments[2].hashCode,
          name: invocation.positionalArguments[3] as String,
        );
      });

      bigQuery = BigQueryService.forTesting(
        tabledataResource,
        MockJobsResource(),
      );

      scheduler = Scheduler(
        githubService: config.githubService ?? FakeGithubService(),
        cache: cache,
        config: config,
        githubChecksService: GithubChecksService(
          config,
          githubChecksUtil: mockGithubChecksUtil,
        ),
        ciYamlFetcher: ciYamlFetcher,
        getFilesChanged: getFilesChanged,
        luciBuildService: FakeLuciBuildService(
          config: config,
          githubChecksUtil: mockGithubChecksUtil,
          gerritService: FakeGerritService(
            branchesValue: <String>['master', 'main'],
          ),
          firestore: firestore,
        ),
        bigQuery: bigQuery,
        contentAwareHash: fakeContentAwareHash,
        firestore: firestore,
      );

      // ignore: discarded_futures
      when(mockGithubChecksUtil.createCheckRun(any, any, any, any)).thenAnswer((
        _,
      ) async {
        return CheckRun.fromJson(const <String, dynamic>{
          'id': 1,
          'started_at': '2020-05-10T02:49:31Z',
          'check_suite': <String, dynamic>{'id': 2},
        });
      });
    });

    test('fusion, getPresubmitTargets supports two ci.yamls', () async {
      ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);

      final presubmitTargets = await scheduler.getPresubmitTargets(pullRequest);

      expect([
        ...presubmitTargets.map((Target target) => target.name),
      ], containsAll(<String>['Linux A']));
      presubmitTargets
        ..clear()
        ..addAll(
          await scheduler.getPresubmitTargets(
            pullRequest,
            type: CiType.fusionEngine,
          ),
        );
      expect([
        ...presubmitTargets.map((Target target) => target.name),
      ], containsAll(<String>['Linux Z']));
    });

    group('add commits', () {
      final pubsub = FakePubSub();
      List<fs.Commit> createCommitList(
        List<String> shas, {
        String repo = 'flutter',
        String branch = 'master',
      }) {
        return List.generate(
          shas.length,
          (int index) => fs.Commit(
            author: 'Username',
            avatar: 'http://example.org/avatar.jpg',
            branch: branch,
            message: 'commit message',
            repositoryPath: 'flutter/$repo',
            sha: shas[index],
            createTimestamp: DateTime.fromMillisecondsSinceEpoch(
              int.parse(shas[index]),
            ).millisecondsSinceEpoch,
          ),
        );
      }

      test('succeeds when GitHub returns no commits', () async {
        await expectLater(scheduler.addCommits([]), completes);
      });

      test('inserts all relevant fields of the commit', () async {
        config.supportedBranchesValue = <String>['main'];
        expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));
        await scheduler.addCommits(
          createCommitList(<String>['1'], repo: 'packages', branch: 'main'),
        );

        expect(
          firestore,
          existsInStorage(fs.Commit.metadata, [
            isCommit
                .hasRepositoryPath('flutter/packages')
                .hasSha('1')
                .hasBranch('main')
                .hasCreateTimestamp(1)
                .hasAuthor('Username')
                .hasAvatar('http://example.org/avatar.jpg')
                .hasMessage('commit message'),
          ]),
        );
      });

      test('skips scheduling for unsupported repos', () async {
        config.supportedBranchesValue = <String>['master'];
        await scheduler.addCommits(
          createCommitList(<String>['1'], repo: 'not-supported'),
        );

        expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));
      });

      test('schedules cocoon based targets', () async {
        final luciBuildService = MockLuciBuildService();
        when(
          luciBuildService.schedulePostsubmitBuilds(
            commit: anyNamed('commit'),
            toBeScheduled: captureAnyNamed('toBeScheduled'),
          ),
        ).thenAnswer((_) async => []);
        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luciBuildService,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        // This test is testing `GuaranteedPolicy` get scheduled - only flutter/packages uses it.
        await scheduler.addCommits(
          createCommitList(<String>['1'], branch: 'main', repo: 'packages'),
        );
        final List<Object?> captured = verify(
          luciBuildService.schedulePostsubmitBuilds(
            commit: anyNamed('commit'),
            toBeScheduled: captureAnyNamed('toBeScheduled'),
          ),
        ).captured;
        final toBeScheduled = captured.first as List<Object?>;
        expect(toBeScheduled.length, 2);
        final tuples = toBeScheduled.cast<PendingTask>();
        final scheduledTargetNames = tuples.map((tuple) => tuple.taskName);
        expect(scheduledTargetNames, ['Linux A', 'Linux runIf']);

        // Tasks triggered by cocoon are marked as in progress
        expect(
          firestore,
          existsInStorage(fs.Task.metadata, [
            isTask.hasTaskName('Linux A').hasStatus(TaskStatus.inProgress),
            isTask.hasTaskName('Linux runIf').hasStatus(TaskStatus.inProgress),
            isTask
                .hasTaskName('Google Internal Roll')
                .hasStatus(TaskStatus.waitingForBackfill),
          ]),
        );
      });

      test('schedules cocoon based targets with content hash', () async {
        final luciBuildService = MockLuciBuildService();
        const contentHash = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
        fakeContentAwareHash.hashByCommit['1'] = contentHash;
        when(
          luciBuildService.schedulePostsubmitBuilds(
            commit: anyNamed('commit'),
            toBeScheduled: anyNamed('toBeScheduled'),
            contentHash: contentHash,
          ),
        ).thenAnswer((_) async => []);
        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luciBuildService,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        // This test is testing `GuaranteedPolicy` get scheduled - only flutter/packages uses it.
        await scheduler.addCommits(
          createCommitList(<String>['1'], branch: 'main', repo: 'packages'),
        );
        verify(
          luciBuildService.schedulePostsubmitBuilds(
            commit: anyNamed('commit'),
            toBeScheduled: anyNamed('toBeScheduled'),
            contentHash: contentHash,
          ),
        ).called(1);
      });

      test(
        'schedules cocoon based targets - multiple batch requests',
        () async {
          final mockBuildBucketClient = MockBuildBucketClient();
          final luciBuildService = FakeLuciBuildService(
            config: config,
            buildBucketClient: mockBuildBucketClient,
            gerritService: FakeGerritService(),
            githubChecksUtil: mockGithubChecksUtil,
            pubsub: pubsub,
            firestore: firestore,
          );
          when(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              any,
              output: anyNamed('output'),
            ),
          ).thenAnswer((_) async => generateCheckRun(1, name: 'Linux A'));

          when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
            return bbv2.ListBuildersResponse(
              builders: [
                bbv2.BuilderItem(
                  id: bbv2.BuilderID(
                    bucket: 'prod',
                    project: 'flutter',
                    builder: 'Linux A',
                  ),
                ),
                bbv2.BuilderItem(
                  id: bbv2.BuilderID(
                    bucket: 'prod',
                    project: 'flutter',
                    builder: 'Linux runIf',
                  ),
                ),
              ],
            );
          });
          config.batchSizeValue = 1;
          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luciBuildService,
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );

          await scheduler.addCommits(
            createCommitList(<String>['1'], repo: 'packages', branch: 'main'),
          );
          expect(pubsub.messages.length, 2);
        },
      );
    });

    group('add pull request', () {
      test('creates expected commit', () async {
        final mergedPr = generatePullRequest(repo: 'packages', branch: 'main');
        await scheduler.addPullRequest(mergedPr);

        expect(
          firestore,
          existsInStorage(fs.Commit.metadata, [
            isCommit
                .hasRepositoryPath('flutter/packages')
                .hasSha('abc')
                .hasBranch('main')
                .hasCreateTimestamp(1)
                .hasAuthor('dash')
                .hasAvatar('dashatar')
                .hasMessage('example message'),
          ]),
        );

        expect(
          firestore,
          existsInStorage(fs.Task.metadata, [
            isTask.hasStatus(TaskStatus.inProgress),
            isTask.hasStatus(TaskStatus.inProgress),
            isTask.hasStatus(TaskStatus.waitingForBackfill),
          ]),
        );
      });

      // Regression test for https://github.com/flutter/flutter/issues/167842.
      test('marks all tasks as new', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);

        final mergedPr = generatePullRequest(repo: 'flutter', branch: 'master');
        await scheduler.addPullRequest(mergedPr);

        expect(
          firestore,
          existsInStorage(fs.Commit.metadata, [
            isCommit
                .hasRepositoryPath('flutter/flutter')
                .hasSha('abc')
                .hasBranch('master')
                .hasCreateTimestamp(1)
                .hasAuthor('dash')
                .hasAvatar('dashatar')
                .hasMessage('example message'),
          ]),
        );

        expect(
          firestore,
          existsInStorage(
            fs.Task.metadata,
            allOf(
              hasLength(6),
              everyElement(isTask.hasStatus(TaskStatus.waitingForBackfill)),
            ),
          ),
        );
      });

      // Regression test for https://github.com/flutter/flutter/issues/168738.
      test('experimental branches build the engine, skip tests', () async {
        ciYamlFetcher.setCiYamlFrom(otherBranchCiYaml, engine: fusionCiYaml);

        final mergedPr = generatePullRequest(
          repo: 'flutter',
          branch: 'ios-experimental',
        );
        await scheduler.addPullRequest(mergedPr);

        expect(
          firestore,
          existsInStorage(fs.Commit.metadata, [
            isCommit
                .hasRepositoryPath('flutter/flutter')
                .hasSha('abc')
                .hasBranch('ios-experimental')
                .hasCreateTimestamp(1)
                .hasAuthor('dash')
                .hasAvatar('dashatar')
                .hasMessage('example message'),
          ]),
        );

        expect(
          firestore,
          existsInStorage(
            fs.Task.metadata,
            unorderedEquals([
              // release_build: "true"
              isTask
                  .hasTaskName('Linux engine_build')
                  .hasStatus(TaskStatus.waitingForBackfill),

              // engine tests based on engine build
              isTask
                  .hasTaskName('Linux engine_presubmit')
                  .hasStatus(TaskStatus.skipped),
              isTask
                  .hasTaskName('Linux runIf engine')
                  .hasStatus(TaskStatus.skipped),
              isTask.hasTaskName('Linux Z').hasStatus(TaskStatus.skipped),

              // framework tests based on engine build
              isTask.hasTaskName('Linux A').hasStatus(TaskStatus.skipped),
            ]),
          ),
        );
      });

      test('skips all tasks if release candidate branch', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);

        final mergedPr = generatePullRequest(
          branch: 'flutter-0.42-candidate.0',
        );
        await scheduler.addPullRequest(mergedPr);

        expect(
          firestore,
          existsInStorage(
            fs.Task.metadata,
            everyElement(isTask.hasStatus(TaskStatus.skipped)),
          ),
        );
      });

      test('schedules tasks against merged PRs', () async {
        final mergedPr = generatePullRequest(repo: 'packages', branch: 'main');
        await scheduler.addPullRequest(mergedPr);

        expect(firestore, existsInStorage(fs.Commit.metadata, hasLength(1)));

        expect(
          firestore,
          existsInStorage(fs.Task.metadata, [
            isTask.hasTaskName('Linux A'),
            isTask.hasTaskName('Linux runIf'),
            isTask.hasTaskName('Google Internal Roll'),
          ]),
        );
      });

      test('schedules tasks against merged PRs (fusion)', () async {
        // NOTE: The scheduler doesn't actually do anything except for write backfill requests.
        // When backfills are picked up, they'll go through the same flow (schedulePostsubmitBuilds).
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
        final mergedPr = generatePullRequest();
        await scheduler.addPullRequest(mergedPr);

        expect(firestore, existsInStorage(fs.Commit.metadata, hasLength(1)));

        expect(
          firestore,
          existsInStorage(fs.Task.metadata, [
            isTask.hasTaskName('Linux A'),
            isTask.hasTaskName('Linux runIf'),
            isTask.hasTaskName('Google Internal Roll'),
            isTask.hasTaskName('Linux Z'),
            isTask.hasTaskName('Linux engine_presubmit'),
            isTask.hasTaskName('Linux runIf engine'),
          ]),
        );
      });

      test(
        'creates a commit and its tasks against merged release branch PR',
        () async {
          ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
          final mergedPr = generatePullRequest(
            branch: 'flutter-3.2-candidate.5',
          );
          await scheduler.addPullRequest(mergedPr);

          expect(firestore, existsInStorage(fs.Commit.metadata, hasLength(1)));
          expect(
            firestore,
            existsInStorage(fs.Task.metadata, [
              isTask.hasTaskName('Linux A'),
              isTask.hasTaskName('Linux runIf'),
              isTask.hasTaskName('Google Internal Roll'),
              isTask.hasTaskName('Linux Z'),
              isTask.hasTaskName('Linux engine_presubmit'),
              isTask.hasTaskName('Linux runIf engine'),
            ]),
          );
        },
      );

      test(
        'release candidate branch commit creates tasks for its targets',
        () async {
          ciYamlFetcher.setCiYamlFrom(r'''
          enabled_branches:
            - main
            - flutter-\d+\.\d+-candidate\.\d+
          targets:
            - name: Linux A
              properties:
                custom: abc
          ''', engine: r'');
          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: FakeLuciBuildService(
              config: config,
              githubChecksUtil: mockGithubChecksUtil,
              gerritService: FakeGerritService(
                branchesValue: <String>['master', 'main'],
              ),
              firestore: firestore,
            ),
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );

          final mergedPr = generatePullRequest(
            repo: Config.flutterSlug.name,
            branch: 'flutter-3.10-candidate.1',
          );
          await scheduler.addPullRequest(mergedPr);

          expect(firestore, existsInStorage(fs.Commit.metadata, hasLength(1)));

          expect(
            firestore,
            existsInStorage(fs.Task.metadata, [isTask.hasTaskName('Linux A')]),
          );
        },
      );

      test('does not schedule tasks against non-merged PRs', () async {
        final notMergedPr = generatePullRequest(merged: false);
        await scheduler.addPullRequest(notMergedPr);

        expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));
        expect(firestore, existsInStorage(fs.Task.metadata, isEmpty));
      });

      test('does not schedule tasks against already added PRs', () async {
        firestore.putDocument(generateFirestoreCommit(1));

        final alreadyLandedPr = generatePullRequest(headSha: '1');
        await scheduler.addPullRequest(alreadyLandedPr);

        expect(firestore, existsInStorage(fs.Commit.metadata, hasLength(1)));

        expect(firestore, existsInStorage(fs.Task.metadata, isEmpty));
      });

      test('creates expected commit from release branch PR', () async {
        ciYamlFetcher.setCiYamlFrom(r'''
          enabled_branches:
            - main
            - flutter-\d+\.\d+-candidate\.\d+
          targets:
            - name: Linux A
              properties:
                custom: abc
          ''', engine: r'');

        final mergedPr = generatePullRequest(branch: '1.26');
        await scheduler.addPullRequest(mergedPr);

        expect(firestore, existsInStorage(fs.Commit.metadata, hasLength(1)));
      });

      test(
        'throws ServiceUnavailable when commit lock is already held',
        () async {
          final mergedPr = generatePullRequest(
            repo: 'packages',
            branch: 'main',
            headSha: 'locked-sha',
          );
          final lockHeld = Completer<void>();
          final releaseLock = Completer<void>();

          final lockFuture = cache.tryLock(
            'add_commit_locked-sha',
            () async {
              lockHeld.complete();
              await releaseLock.future;
            },
            const Duration(minutes: 5),
            0,
          );
          await lockHeld.future;

          try {
            await expectLater(
              scheduler.addPullRequest(mergedPr),
              throwsA(isA<ServiceUnavailable>()),
            );
          } finally {
            releaseLock.complete();
            await lockFuture;
          }

          expect(firestore, existsInStorage(fs.Commit.metadata, isEmpty));
          expect(firestore, existsInStorage(fs.Task.metadata, isEmpty));
        },
      );

      test(
        'addCommits skips locked commit and still adds unlocked commits',
        () async {
          final lockHeld = Completer<void>();
          final releaseLock = Completer<void>();

          final lockFuture = cache.tryLock(
            'add_commit_1',
            () async {
              lockHeld.complete();
              await releaseLock.future;
            },
            const Duration(minutes: 5),
            0,
          );
          await lockHeld.future;

          try {
            await scheduler.addCommits([
              generateFirestoreCommit(
                1,
                repo: 'packages',
                branch: 'main',
                sha: '1',
              ),
              generateFirestoreCommit(
                2,
                repo: 'packages',
                branch: 'main',
                sha: '2',
              ),
            ]);
          } finally {
            releaseLock.complete();
            await lockFuture;
          }

          expect(
            firestore,
            existsInStorage(fs.Commit.metadata, [isCommit.hasSha('2')]),
          );
        },
      );

      test(
        'skips write, build scheduling, and BigQuery when commit appears before transaction',
        () async {
          final tabledataResource = MockTabledataResource();
          final luciBuildService = MockLuciBuildService();
          final interceptingFirestore = _InterceptingFirestoreService(
            firestore,
            onBeginTransaction: () {
              // Simulate a concurrent writer creating the commit and tasks
              // after the initial existence check but before our transaction.
              firestore.putDocument(
                generateFirestoreCommit(
                  1,
                  repo: 'packages',
                  branch: 'main',
                  sha: 'race-sha',
                ),
              );
            },
          );

          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luciBuildService,
            contentAwareHash: fakeContentAwareHash,
            firestore: interceptingFirestore,
            bigQuery: BigQueryService.forTesting(
              tabledataResource,
              MockJobsResource(),
            ),
          );

          final mergedPr = generatePullRequest(
            repo: 'packages',
            branch: 'main',
            headSha: 'race-sha',
          );
          await scheduler.addPullRequest(mergedPr);

          expect(interceptingFirestore.commitCalls, 0);
          expect(interceptingFirestore.rollbackCalls, 1);
          expect(interceptingFirestore.begunTransactions, hasLength(1));
          expect(
            interceptingFirestore.getDocumentOrNullCalls.last.transaction,
            interceptingFirestore.begunTransactions.single,
          );
          verifyNever(
            luciBuildService.schedulePostsubmitBuilds(
              commit: anyNamed('commit'),
              toBeScheduled: anyNamed('toBeScheduled'),
              contentHash: anyNamed('contentHash'),
            ),
          );
          verifyNever(tabledataResource.insertAll(any, any, any, any));
        },
      );

      test(
        'gracefully skips when rollback fails for an already-existing commit',
        () async {
          final tabledataResource = MockTabledataResource();
          final luciBuildService = MockLuciBuildService();
          final interceptingFirestore = _InterceptingFirestoreService(
            firestore,
            onBeginTransaction: () {
              firestore.putDocument(
                generateFirestoreCommit(
                  1,
                  repo: 'packages',
                  branch: 'main',
                  sha: 'rollback-fail-sha',
                ),
              );
            },
            onRollback: (_) async {
              throw DetailedApiRequestError(
                HttpStatus.internalServerError,
                'Transient rollback failure',
              );
            },
          );

          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luciBuildService,
            contentAwareHash: fakeContentAwareHash,
            firestore: interceptingFirestore,
            bigQuery: BigQueryService.forTesting(
              tabledataResource,
              MockJobsResource(),
            ),
          );

          final mergedPr = generatePullRequest(
            repo: 'packages',
            branch: 'main',
            headSha: 'rollback-fail-sha',
          );
          await expectLater(scheduler.addPullRequest(mergedPr), completes);

          expect(interceptingFirestore.commitCalls, 0);
          expect(interceptingFirestore.rollbackCalls, 1);
          verifyNever(
            luciBuildService.schedulePostsubmitBuilds(
              commit: anyNamed('commit'),
              toBeScheduled: anyNamed('toBeScheduled'),
              contentHash: anyNamed('contentHash'),
            ),
          );
          verifyNever(tabledataResource.insertAll(any, any, any, any));
        },
      );

      test(
        'swallows 409 conflict on commit when commit already exists in Firestore',
        () async {
          final tabledataResource = MockTabledataResource();
          final luciBuildService = MockLuciBuildService();
          final interceptingFirestore = _InterceptingFirestoreService(
            firestore,
            onCommit: (tx, writes) async {
              // Simulate another writer committing concurrently between our
              // transactional read and commit call.
              firestore.putDocument(
                generateFirestoreCommit(
                  1,
                  repo: 'packages',
                  branch: 'main',
                  sha: 'conflict-sha',
                ),
              );
              throw DetailedApiRequestError(
                HttpStatus.conflict,
                'Document already exists: projects/flutter-dashboard/databases/cocoon/documents/tasks/conflict-sha_Linux A_1',
              );
            },
          );

          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luciBuildService,
            contentAwareHash: fakeContentAwareHash,
            firestore: interceptingFirestore,
            bigQuery: BigQueryService.forTesting(
              tabledataResource,
              MockJobsResource(),
            ),
          );

          final mergedPr = generatePullRequest(
            repo: 'packages',
            branch: 'main',
            headSha: 'conflict-sha',
          );
          await expectLater(scheduler.addPullRequest(mergedPr), completes);

          expect(interceptingFirestore.commitCalls, 1);
          // Do not roll back after a failed commit; Firestore aborts it.
          expect(interceptingFirestore.rollbackCalls, 0);
          verifyNever(
            luciBuildService.schedulePostsubmitBuilds(
              commit: anyNamed('commit'),
              toBeScheduled: anyNamed('toBeScheduled'),
              contentHash: anyNamed('contentHash'),
            ),
          );
          verifyNever(tabledataResource.insertAll(any, any, any, any));
        },
      );

      test(
        'rethrows 409 conflict on commit when commit does not exist in Firestore',
        () async {
          final interceptingFirestore = _InterceptingFirestoreService(
            firestore,
            onCommit: (tx, writes) async {
              throw DetailedApiRequestError(
                HttpStatus.conflict,
                'Too much contention on these documents. Please try again.',
              );
            },
          );

          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: FakeLuciBuildService(
              config: config,
              githubChecksUtil: mockGithubChecksUtil,
              gerritService: FakeGerritService(),
              firestore: firestore,
            ),
            contentAwareHash: fakeContentAwareHash,
            firestore: interceptingFirestore,
            bigQuery: bigQuery,
          );

          final mergedPr = generatePullRequest(
            repo: 'packages',
            branch: 'main',
            headSha: 'aborted-sha',
          );
          await expectLater(
            scheduler.addPullRequest(mergedPr),
            throwsA(
              isA<DetailedApiRequestError>().having(
                (e) => e.status,
                'status',
                HttpStatus.conflict,
              ),
            ),
          );
          expect(interceptingFirestore.rollbackCalls, 0);
        },
      );

      test('skips queryRecentTasks for OmitPolicy targets', () async {
        final interceptingFirestore = _InterceptingFirestoreService(firestore);

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: FakeLuciBuildService(
            config: config,
            githubChecksUtil: mockGithubChecksUtil,
            gerritService: FakeGerritService(),
            firestore: firestore,
          ),
          contentAwareHash: fakeContentAwareHash,
          firestore: interceptingFirestore,
          bigQuery: bigQuery,
        );

        final mergedPr = generatePullRequest(repo: 'packages', branch: 'main');
        await scheduler.addPullRequest(mergedPr);

        // singleCiYaml defines 'Google Internal Roll' with scheduler: luci
        // (OmitPolicy), which should not query Firestore for recent tasks.
        expect(
          interceptingFirestore.queriedTaskNames,
          unorderedEquals(['Linux A', 'Linux runIf']),
        );
      });

      test(
        'concurrent addPullRequest and addCommits for same SHA only schedules once',
        () async {
          final luciBuildService = MockLuciBuildService();
          when(
            luciBuildService.schedulePostsubmitBuilds(
              commit: anyNamed('commit'),
              toBeScheduled: anyNamed('toBeScheduled'),
              contentHash: anyNamed('contentHash'),
            ),
          ).thenAnswer((_) async => []);

          final startedFirstQuery = Completer<void>();
          final releaseFirstQuery = Completer<void>();
          var firstQueryIntercepted = false;

          final interceptingFirestore = _InterceptingFirestoreService(
            firestore,
            onQueryTasks: () async {
              if (!firstQueryIntercepted) {
                firstQueryIntercepted = true;
                startedFirstQuery.complete();
                await releaseFirstQuery.future;
              }
            },
          );

          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luciBuildService,
            contentAwareHash: fakeContentAwareHash,
            firestore: interceptingFirestore,
            bigQuery: bigQuery,
          );

          final mergedPr = generatePullRequest(
            repo: 'packages',
            branch: 'main',
            headSha: 'shared-sha',
          );
          final vacuumCommit = generateFirestoreCommit(
            1,
            repo: 'packages',
            branch: 'main',
            sha: 'shared-sha',
          );

          // Start addPullRequest and pause it mid-flight (after initial check
          // and lock acquisition, before committing to Firestore).
          final prFuture = scheduler.addPullRequest(mergedPr);
          await startedFirstQuery.future;

          // Concurrently invoke addCommits (simulating VacuumGithubCommits).
          // It should skip cleanly without throwing 409 or scheduling builds.
          await scheduler.addCommits([vacuumCommit]);

          releaseFirstQuery.complete();
          await prFuture;

          expect(
            firestore,
            existsInStorage(fs.Commit.metadata, [
              isCommit.hasSha('shared-sha'),
            ]),
          );
          verify(
            luciBuildService.schedulePostsubmitBuilds(
              commit: anyNamed('commit'),
              toBeScheduled: anyNamed('toBeScheduled'),
              contentHash: anyNamed('contentHash'),
            ),
          ).called(1);
        },
      );
    });

    group('process check run', () {
      test('rerequested ci.yaml check retriggers presubmit', () async {
        final mockGithubService = MockGithubService();
        when(
          mockGithubService.getCheckRunsFiltered(
            slug: anyNamed('slug'),
            ref: anyNamed('ref'),
            checkName: anyNamed('checkName'),
            status: anyNamed('status'),
            filter: anyNamed('filter'),
          ),
        ).thenAnswer((_) async => []);
        final mockGithubClient = MockGitHub();
        config = FakeConfig(
          githubService: mockGithubService,
          dynamicConfig: DynamicConfig(),
        );
        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: FakeLuciBuildService(
            config: config,
            githubChecksUtil: mockGithubChecksUtil,
            firestore: firestore,
          ),
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );
        when(mockGithubService.github).thenReturn(mockGithubClient);
        when(
          mockGithubService.searchIssuesAndPRs(
            any,
            any,
            sort: anyNamed('sort'),
            pages: anyNamed('pages'),
          ),
        ).thenAnswer((_) async => [generateIssue(3)]);
        when(
          mockGithubChecksUtil.listCheckSuitesForRef(
            any,
            any,
            ref: anyNamed('ref'),
          ),
        ).thenAnswer(
          (_) async => [
            // From check_run.check_suite.id in [checkRunString].
            generateCheckSuite(668083231),
          ],
        );
        when(mockGithubService.getPullRequest(any, any)).thenAnswer(
          (_) async => generatePullRequest(repo: 'packages', branch: 'main'),
        );
        getFilesChanged.cannedFiles = ['abc/def'];
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
            status: anyNamed('status'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).thenAnswer((_) async {
          return CheckRun.fromJson(const <String, dynamic>{
            'id': 1,
            'started_at': '2020-05-10T02:49:31Z',
            'name': Config.kCiYamlCheckName,
            'check_suite': <String, dynamic>{'id': 2},
          });
        });
        final checkRunEventJson =
            jsonDecode(checkRunString(repository: 'flutter'))
                as Map<String, dynamic>;
        checkRunEventJson['check_run']['name'] = Config.kCiYamlCheckName;
        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
          checkRunEventJson,
        );
        expect(
          await scheduler.processCheckRun(checkRunEvent),
          const ProcessCheckRunResult.success(),
        );
        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            Config.kCiYamlCheckName,
            output: anyNamed('output'),
          ),
        );
        // Verifies Dashboard Checks was created
        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            Config.kDashboardCheckName,
            output: anyNamed('output'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).called(1);
      });

      test(
        'check runs are not canceled and not created new if build exists for current sha',
        () async {
          final mockGithubService = MockGithubService();
          when(
            mockGithubService.getCheckRunsFiltered(
              slug: anyNamed('slug'),
              ref: anyNamed('ref'),
              checkName: anyNamed('checkName'),
              status: anyNamed('status'),
              filter: anyNamed('filter'),
            ),
          ).thenAnswer((_) async => []);
          final mockGithubClient = MockGitHub();
          config = FakeConfig(githubService: mockGithubService);
          final fakeBb = FakeBuildBucketClient();
          final fakeLuci = FakeLuciBuildService(
            config: config,
            githubChecksUtil: mockGithubChecksUtil,
            firestore: firestore,
            buildBucketClient: fakeBb,
          );
          fakeBb.batchResponse = (request, _) async {
            return bbv2.BatchResponse(
              responses: [
                bbv2.BatchResponse_Response(
                  searchBuilds: bbv2.SearchBuildsResponse(
                    builds: [bbv2.Build(id: Int64(1))],
                  ),
                ),
              ],
            );
          };
          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: fakeLuci,
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );
          when(mockGithubService.github).thenReturn(mockGithubClient);
          when(
            mockGithubService.searchIssuesAndPRs(
              any,
              any,
              sort: anyNamed('sort'),
              pages: anyNamed('pages'),
            ),
          ).thenAnswer((_) async => [generateIssue(3)]);
          when(
            mockGithubChecksUtil.listCheckSuitesForRef(
              any,
              any,
              ref: anyNamed('ref'),
            ),
          ).thenAnswer(
            (_) async => [
              // From check_run.check_suite.id in [checkRunString].
              generateCheckSuite(668083231),
            ],
          );
          when(mockGithubService.getPullRequest(any, any)).thenAnswer(
            (_) async => generatePullRequest(repo: 'packages', branch: 'main'),
          );
          getFilesChanged.cannedFiles = ['abc/def'];
          final checkRunEventJson =
              jsonDecode(checkRunString(repository: 'flutter'))
                  as Map<String, dynamic>;
          checkRunEventJson['check_run']['name'] = Config.kCiYamlCheckName;
          final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
            checkRunEventJson,
          );
          expect(
            await scheduler.processCheckRun(checkRunEvent),
            const ProcessCheckRunResult.success(),
          );
          verifyNever(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              any,
              output: anyNamed('output'),
            ),
          );
        },
      );

      test(
        'rerequested fusion (engine) ci.yaml check retriggers presubmit',
        () async {
          final mockGithubService = MockGithubService();
          final mockGithubClient = MockGitHub();
          config = FakeConfig(githubService: mockGithubService);

          final pullRequest = generatePullRequest(
            headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
          );

          // Enable fusion (modern flutter/flutter merged)
          ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
          config.maxFilesChangedForSkippingEnginePhaseValue = 0;
          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: FakeLuciBuildService(
              config: config,
              githubChecksUtil: mockGithubChecksUtil,
              firestore: firestore,
            ),
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );

          await PrCheckRuns.initializeDocument(
            firestoreService: firestore,
            pullRequest: pullRequest,
            checks: [generateCheckRun(1, name: 'Linux engine_presubmit')],
          );

          when(mockGithubService.github).thenReturn(mockGithubClient);
          when(
            mockGithubService.searchIssuesAndPRs(
              any,
              any,
              sort: anyNamed('sort'),
              pages: anyNamed('pages'),
            ),
          ).thenAnswer((_) async => [generateIssue(3)]);
          when(
            mockGithubChecksUtil.listCheckSuitesForRef(
              any,
              any,
              ref: anyNamed('ref'),
            ),
          ).thenAnswer(
            (_) async => [
              // From check_run.check_suite.id in [checkRunString].
              generateCheckSuite(668083231),
            ],
          );
          when(
            mockGithubService.getPullRequest(any, any),
          ).thenAnswer((_) async => pullRequest);
          getFilesChanged.cannedFiles = ['abc/def'];
          when(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              any,
              output: anyNamed('output'),
            ),
          ).thenAnswer((_) async {
            return CheckRun.fromJson(const <String, dynamic>{
              'id': 1,
              'started_at': '2020-05-10T02:49:31Z',
              'name': 'Linux engine_presubmit',
              'check_suite': <String, dynamic>{'id': 2},
            });
          });
          final checkRunEventJson =
              jsonDecode(checkRunString(repository: 'flutter'))
                  as Map<String, dynamic>;
          checkRunEventJson['check_run']['name'] = 'Linux engine_presubmit';
          final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
            checkRunEventJson,
          );
          expect(
            await scheduler.processCheckRun(checkRunEvent),
            const ProcessCheckRunResult.success(),
          );
          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              'Linux engine_presubmit',
              output: anyNamed('output'),
            ),
          );
        },
      );

      test('rerequested merge queue guard check is ignored', () async {
        final mockGithubService = MockGithubService();
        final mockGithubClient = MockGitHub();
        config = FakeConfig(githubService: mockGithubService);
        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: FakeLuciBuildService(
            config: config,
            githubChecksUtil: mockGithubChecksUtil,
            firestore: firestore,
          ),
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );
        when(mockGithubService.github).thenReturn(mockGithubClient);
        when(
          mockGithubService.searchIssuesAndPRs(
            any,
            any,
            sort: anyNamed('sort'),
            pages: anyNamed('pages'),
          ),
        ).thenAnswer((_) async => [generateIssue(3)]);
        when(
          mockGithubChecksUtil.listCheckSuitesForRef(
            any,
            any,
            ref: anyNamed('ref'),
          ),
        ).thenAnswer(
          (_) async => [
            // From check_run.check_suite.id in [checkRunString].
            generateCheckSuite(668083231),
          ],
        );
        when(
          mockGithubService.getPullRequest(any, any),
        ).thenAnswer((_) async => generatePullRequest());
        getFilesChanged.cannedFiles = ['abc/def'];
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
          ),
        ).thenAnswer((_) async {
          return CheckRun.fromJson(const <String, dynamic>{
            'id': 1,
            'started_at': '2020-05-10T02:49:31Z',
            'name': Config.kCiYamlCheckName,
            'check_suite': <String, dynamic>{'id': 2},
          });
        });
        final checkRunEventJson =
            jsonDecode(checkRunString()) as Map<String, dynamic>;
        checkRunEventJson['check_run']['name'] = Config.kMergeQueueLockName;
        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
          checkRunEventJson,
        );
        expect(
          await scheduler.processCheckRun(checkRunEvent),
          const ProcessCheckRunResult.success(),
        );
        verifyNever(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            Config.kMergeQueueLockName,
            output: anyNamed('output'),
          ),
        );
        // Verifies no checks were created
        verifyNever(mockGithubChecksUtil.createCheckRun(any, any, any, any));
      });

      test('rerequested dashboard check is ignored', () async {
        final mockGithubService = MockGithubService();
        final mockGithubClient = MockGitHub();
        config = FakeConfig(githubService: mockGithubService);
        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: FakeLuciBuildService(
            config: config,
            githubChecksUtil: mockGithubChecksUtil,
            firestore: firestore,
          ),
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );
        when(mockGithubService.github).thenReturn(mockGithubClient);
        final checkRunEventJson =
            jsonDecode(checkRunString()) as Map<String, dynamic>;
        checkRunEventJson['check_run']['name'] = Config.kDashboardCheckName;
        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
          checkRunEventJson,
        );
        expect(
          await scheduler.processCheckRun(checkRunEvent),
          const ProcessCheckRunResult.success(),
        );
        // Verifies no checks were created
        verifyNever(mockGithubChecksUtil.createCheckRun(any, any, any, any));
      });

      test('rerequested presubmit check resets check run is ignored', () async {
        final checkRunEventJson =
            jsonDecode(checkRunString()) as Map<String, dynamic>;
        checkRunEventJson['check_run']['name'] = Config.kPresubmitCheckName;
        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
          checkRunEventJson,
        );
        expect(
          await scheduler.processCheckRun(checkRunEvent),
          const ProcessCheckRunResult.success(),
        );
        verifyNever(mockGithubChecksUtil.createCheckRun(any, any, any, any));
      });

      test('rerequested presubmit job triggers presubmit build', () async {
        // Note that we're not inserting any commits into the db, because
        // only postsubmit commits are stored in the Firestore.
        final pullRequest = generatePullRequest(
          headSha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
        );

        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);

        final luci = MockLuciBuildService();
        when(
          luci.scheduleTryBuilds(
            targets: anyNamed('targets'),
            pullRequest: anyNamed('pullRequest'),
            engineArtifacts: anyNamed('engineArtifacts'),
            dashboardChecks: anyNamed('dashboardChecks'),
            mergeQueueGuard: anyNamed('mergeQueueGuard'),
            stage: anyNamed('stage'),
          ),
        ).thenAnswer((inv) async {
          return [];
        });

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          luciBuildService: luci,
          ciYamlFetcher: ciYamlFetcher,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          pullRequest: pullRequest,
          checks: [generateCheckRun(1, name: 'Linux A')],
        );

        final checkrun = jsonDecode(checkRunString()) as Map<String, dynamic>;
        checkrun['name'] = checkrun['check_run']['name'] = 'Linux A';
        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(checkrun);

        expect(
          await scheduler.processCheckRun(checkRunEvent),
          const ProcessCheckRunResult.success(),
        );

        expect(
          firestore,
          existsInStorage(PrCheckRuns.metadata, [
            isPrCheckRun
                .hasCheckRuns({'Linux A': '1'})
                .hasPullRequest(
                  isA<PullRequest>().having(
                    (p) => p.number,
                    'number',
                    pullRequest.number,
                  ),
                ),
          ]),
        );
      });

      test('rerequested postsubmit check triggers postsubmit build', () async {
        // Set up Firestore with postsubmit entities matching [checkRunString].
        config = FakeConfig(
          postsubmitSupportedReposValue: {RepositorySlug('flutter', 'cocoon')},
        );

        final commit = generateFirestoreCommit(
          1,
          sha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
          branch: 'independent_agent',
          owner: 'flutter',
          repo: 'cocoon',
        );

        firestore.putDocument(
          generateFirestoreCommit(
            1,
            sha: '66d6bd9a3f79a36fe4f5178ccefbc781488a596c',
            branch: 'independent_agent',
            owner: 'flutter',
            repo: 'cocoon',
          ),
        );
        firestore.putDocument(
          generateFirestoreCommit(
            1,
            sha: '66d6bd9a3f79a36fe4f5178ccefbc781488a592c',
            branch: 'master',
            owner: 'flutter',
            repo: 'cocoon',
          ),
        );
        firestore.putDocument(
          generateFirestoreTask(1, name: 'test1', commitSha: commit.sha),
        );

        // Set up ci.yaml with task name and branch name from [checkRunString].
        ciYamlFetcher.setCiYamlFrom(r'''
enabled_branches:
  - independent_agent
  - master
targets:
  - name: test1
''');

        // Set up mock buildbucket to return an existing build to reschedule.
        final mockBuildbucket = MockBuildBucketClient();
        when(mockBuildbucket.batch(any)).thenAnswer((i) async {
          return FakeBuildBucketClient().batch(
            i.positionalArguments[0] as bbv2.BatchRequest,
          );
        });
        final pubsub = FakePubSub();
        final luciBuildService = FakeLuciBuildService(
          config: config,
          githubChecksUtil: mockGithubChecksUtil,
          buildBucketClient: mockBuildbucket,
          gerritService: FakeGerritService(
            branchesValue: <String>['master', 'main'],
          ),
          pubsub: pubsub,
          firestore: firestore,
        );
        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luciBuildService,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );
        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
          jsonDecode(checkRunString()) as Map<String, dynamic>,
        );
        expect(
          await scheduler.processCheckRun(checkRunEvent),
          const ProcessCheckRunResult.success(),
        );
        verify(
          mockGithubChecksUtil.createCheckRun(any, any, any, any),
        ).called(1);
        expect(pubsub.messages.length, 1);

        // Ensure this is an attempt to schedule a postsubmit build by
        // verifying that bucket == 'prod'.
        final batchRequest = bbv2.BatchRequest()
          ..mergeFromProto3Json(pubsub.messages.single);
        expect(
          batchRequest.requests.single.scheduleBuild.builder.bucket,
          equals('prod'),
        );
      });

      test('rerequested does not fail on empty pull request list', () async {
        when(
          mockGithubChecksUtil.createCheckRun(any, any, any, any),
        ).thenAnswer((_) async {
          return CheckRun.fromJson(const <String, dynamic>{
            'id': 1,
            'started_at': '2020-05-10T02:49:31Z',
            'check_suite': <String, dynamic>{'id': 2},
          });
        });

        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
          jsonDecode(checkRunWithEmptyPullRequests) as Map<String, dynamic>,
        );

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          luciBuildService: FakeLuciBuildService(
            config: config,
            firestore: firestore,
          ),
          ciYamlFetcher: ciYamlFetcher,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );
        expect(
          await scheduler.processCheckRun(checkRunEvent),
          isA<UserErrorResult>().having(
            (e) => e.message,
            'message',
            contains('Asked to reschedule presubmits for unknown sha/PR'),
          ),
        );
        verifyNever(mockGithubChecksUtil.createCheckRun(any, any, any, any));
      });

      test('rerequested action reschedules failed checks for engine', () async {
        final mockGithubChecksService = MockGithubChecksService();
        when(
          mockGithubChecksService.githubChecksUtil,
        ).thenReturn(mockGithubChecksUtil);

        final pullRequest = generatePullRequest(id: 789, number: 1);
        when(
          mockGithubChecksService.findMatchingPullRequest(any, any, any),
        ).thenAnswer((_) async => pullRequest);

        final slug = RepositorySlug('flutter', 'flutter');

        final guard = PresubmitGuard(
          checkRun: createGithubCheckRun(id: 1),
          headSha: 'sha',
          slug: slug,
          prNum: 1,
          stage: CiStage.fusionEngineBuild,
          creationTime: 1000,
          author: 'dash',
          jobs: {'Linux A': TaskStatus.failed},
        );

        final check = PresubmitJob(
          slug: slug,
          jobName: 'Linux A',
          checkRunId: 1,
          creationTime: 1000,
          status: TaskStatus.failed,
          attemptNumber: 1,
        );

        await firestore.writeViaTransaction(
          documentsToWrites([
            Document(name: guard.name, fields: guard.fields),
            Document(name: check.name, fields: check.fields),
          ], exists: false),
        );

        final mockLuciBuildService = MockLuciBuildService();
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
        // Setup getFilesChanged to return files that trigger 'Linux A'.
        // logic for triggering Linux A depends on ci.yaml and files.
        // singleCiYaml in scheduler/ci_yaml_strings.dart defines:
        // targets:
        //   - name: Linux A
        // So it should work if we have files.
        getFilesChanged.cannedFiles = ['pubspec.yaml'];
        config.maxFilesChangedForSkippingEnginePhaseValue = 12;

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: mockGithubChecksService,
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: mockLuciBuildService,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        // CheckRunEvent with requested_action
        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson({
          'action': 'requested_action',
          'requested_action': {'identifier': 're_run_failed'},
          'check_run': {
            'id': 1,
            'name': 'check_run',
            'head_sha': 'sha',
            'check_suite': {'id': 2, 'pull_requests': <dynamic>[]},
            'pull_requests': <dynamic>[],
          },
          'repository': {
            'id': 12345,
            'name': 'flutter',
            'full_name': 'flutter/flutter',
            'owner': {
              'login': 'flutter',
              'id': 67890,
              'avatar_url': 'http://avatar',
              'url': 'http://url',
              'html_url': 'http://html_url',
            },
          },
          'installation': {'id': 123},
        });

        // Stub reScheduleTryBuilds on the generated Mockito mock.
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

        expect(
          await scheduler.processCheckRun(checkRunEvent),
          const ProcessCheckRunResult.success(),
        );

        verify(
          mockLuciBuildService.reScheduleTryBuilds(
            targets: argThat(
              predicate<Map<Target, int>>((map) {
                return map.keys.any((t) => t.name == 'Linux A');
              }),
              named: 'targets',
            ),
            pullRequest: pullRequest,
            engineArtifacts: anyNamed('engineArtifacts'),
            dashboardChecks: anyNamed('dashboardChecks'),
            mergeQueueGuard: anyNamed('mergeQueueGuard'),
            stage: CiStage.fusionEngineBuild,
          ),
        ).called(1);

        final updatedGuardDoc = await firestore.getDocument(guard.name!);
        final updatedGuard = PresubmitGuard.fromDocument(updatedGuardDoc);
        expect(updatedGuard.jobs['Linux A'], TaskStatus.waitingForBackfill);
      });

      test('rerequested action reschedules failed checks for fusion', () async {
        final mockGithubChecksService = MockGithubChecksService();
        when(
          mockGithubChecksService.githubChecksUtil,
        ).thenReturn(mockGithubChecksUtil);

        final pullRequest = generatePullRequest(id: 789, number: 1);
        when(
          mockGithubChecksService.findMatchingPullRequest(any, any, any),
        ).thenAnswer((_) async => pullRequest);

        final slug = RepositorySlug('flutter', 'flutter');

        final engineGuard = PresubmitGuard(
          checkRun: createGithubCheckRun(id: 1),
          headSha: 'sha',
          slug: slug,
          prNum: 1,
          stage: CiStage.fusionEngineBuild,
          creationTime: 1000,
          author: 'dash',
        );

        final fusionGuard = PresubmitGuard(
          checkRun: createGithubCheckRun(id: 1),
          headSha: 'sha',
          slug: slug,
          prNum: 1,
          stage: CiStage.fusionTests,
          creationTime: 2000,
          author: 'dash',
          jobs: {'Linux A': TaskStatus.failed},
        );

        final check = PresubmitJob(
          slug: slug,
          jobName: 'Linux A',
          checkRunId: 1,
          creationTime: 2000,
          status: TaskStatus.failed,
          attemptNumber: 1,
        );

        await firestore.writeViaTransaction(
          documentsToWrites([
            Document(name: engineGuard.name, fields: engineGuard.fields),
            Document(name: fusionGuard.name, fields: fusionGuard.fields),
            Document(name: check.name, fields: check.fields),
          ], exists: false),
        );

        final mockLuciBuildService = MockLuciBuildService();
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
        // Setup getFilesChanged to return files that trigger 'Linux A'.
        // logic for triggering Linux A depends on ci.yaml and files.
        // singleCiYaml in scheduler/ci_yaml_strings.dart defines:
        // targets:
        //   - name: Linux A
        // So it should work if we have files.
        getFilesChanged.cannedFiles = ['pubspec.yaml'];
        config.maxFilesChangedForSkippingEnginePhaseValue = 12;

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: mockGithubChecksService,
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: mockLuciBuildService,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        // CheckRunEvent with requested_action
        final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson({
          'action': 'requested_action',
          'requested_action': {'identifier': 're_run_failed'},
          'check_run': {
            'id': 1,
            'name': 'check_run',
            'head_sha': 'sha',
            'check_suite': {'id': 2, 'pull_requests': <dynamic>[]},
            'pull_requests': <dynamic>[],
          },
          'repository': {
            'id': 12345,
            'name': 'flutter',
            'full_name': 'flutter/flutter',
            'owner': {
              'login': 'flutter',
              'id': 67890,
              'avatar_url': 'http://avatar',
              'url': 'http://url',
              'html_url': 'http://html_url',
            },
          },
          'installation': {'id': 123},
        });

        // Stub reScheduleTryBuilds on the generated Mockito mock.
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

        expect(
          await scheduler.processCheckRun(checkRunEvent),
          const ProcessCheckRunResult.success(),
        );

        verify(
          mockLuciBuildService.reScheduleTryBuilds(
            targets: argThat(
              predicate<Map<Target, int>>((map) {
                return map.keys.any((t) => t.name == 'Linux A');
              }),
              named: 'targets',
            ),
            pullRequest: pullRequest,
            engineArtifacts: anyNamed('engineArtifacts'),
            dashboardChecks: anyNamed('dashboardChecks'),
            mergeQueueGuard: anyNamed('mergeQueueGuard'),
            stage: CiStage.fusionTests,
          ),
        ).called(1);

        final updatedGuardDoc = await firestore.getDocument(fusionGuard.name!);
        final updatedGuard = PresubmitGuard.fromDocument(updatedGuardDoc);
        expect(updatedGuard.jobs['Linux A'], TaskStatus.waitingForBackfill);
      });

      test(
        're_run_failed forwards mergeQueueGuard and null dashboardChecks for Merge Queue Guard-primary guard',
        () async {
          final mockGithubChecksService = MockGithubChecksService();
          when(
            mockGithubChecksService.githubChecksUtil,
          ).thenReturn(mockGithubChecksUtil);

          final pullRequest = generatePullRequest(id: 789, number: 1);
          when(
            mockGithubChecksService.findMatchingPullRequest(any, any, any),
          ).thenAnswer((_) async => pullRequest);

          final slug = RepositorySlug('flutter', 'flutter');
          final mergeQueueGuard = generateCheckRun(
            1,
            name: Config.kMergeQueueLockName,
          );
          final guard = PresubmitGuard(
            checkRun: mergeQueueGuard,
            headSha: 'sha',
            slug: slug,
            prNum: 1,
            stage: CiStage.fusionEngineBuild,
            creationTime: 1000,
            author: 'dash',
            jobs: {'Linux A': TaskStatus.failed},
          );
          final job = PresubmitJob(
            slug: slug,
            jobName: 'Linux A',
            checkRunId: 1,
            creationTime: 1000,
            status: TaskStatus.failed,
            attemptNumber: 1,
          );

          await firestore.writeViaTransaction(
            documentsToWrites([
              Document(name: guard.name, fields: guard.fields),
              Document(name: job.name, fields: job.fields),
            ], exists: false),
          );

          final mockLuciBuildService = MockLuciBuildService();
          ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
          getFilesChanged.cannedFiles = ['pubspec.yaml'];
          config.maxFilesChangedForSkippingEnginePhaseValue = 12;

          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: mockGithubChecksService,
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: mockLuciBuildService,
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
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

          final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson({
            'action': 'requested_action',
            'requested_action': {'identifier': 're_run_failed'},
            'check_run': {
              'id': 1,
              'name': Config.kMergeQueueLockName,
              'head_sha': 'sha',
              'check_suite': {'id': 2, 'pull_requests': <dynamic>[]},
              'pull_requests': <dynamic>[],
            },
            'repository': {
              'id': 12345,
              'name': 'flutter',
              'full_name': 'flutter/flutter',
              'owner': {
                'login': 'flutter',
                'id': 67890,
                'avatar_url': 'http://avatar',
                'url': 'http://url',
                'html_url': 'http://html_url',
              },
            },
            'installation': {'id': 123},
          });

          expect(
            await scheduler.processCheckRun(checkRunEvent),
            const ProcessCheckRunResult.success(),
          );

          verify(
            mockLuciBuildService.reScheduleTryBuilds(
              targets: anyNamed('targets'),
              pullRequest: pullRequest,
              engineArtifacts: anyNamed('engineArtifacts'),
              dashboardChecks: null,
              mergeQueueGuard: argThat(
                isA<CheckRun>()
                    .having((c) => c.id, 'id', mergeQueueGuard.id)
                    .having((c) => c.name, 'name', Config.kMergeQueueLockName),
                named: 'mergeQueueGuard',
              ),
              stage: CiStage.fusionEngineBuild,
            ),
          ).called(1);
        },
      );

      group('completed action', () {
        test('works for non fusion cases', () async {
          final text = checkRunEventFor(repo: 'packages');
          expect(
            await scheduler.processCheckRun(
              cocoon_checks.CheckRunEvent.fromJson(
                json.decode(text) as Map<String, Object?>,
              ),
            ),
            const ProcessCheckRunResult.success(),
          );
        });

        group('in fusion', () {
          test(
            'writes failure comment if moving to next phase fails',
            () async {
              final githubService = config.githubService = MockGithubService();
              final githubClient = MockGitHub();
              final luci = MockLuciBuildService();
              final gitHubChecksService = MockGithubChecksService();

              when(githubService.github).thenReturn(githubClient);
              when(
                gitHubChecksService.githubChecksUtil,
              ).thenReturn(mockGithubChecksUtil);

              scheduler = Scheduler(
                githubService: config.githubService ?? FakeGithubService(),
                cache: cache,
                config: config,
                getFilesChanged: getFilesChanged,
                githubChecksService: gitHubChecksService,
                ciYamlFetcher: ciYamlFetcher,
                luciBuildService: luci,
                contentAwareHash: fakeContentAwareHash,
                firestore: firestore,
                bigQuery: bigQuery,
              );

              when(
                gitHubChecksService.findMatchingPullRequest(any, any, any),
              ).thenAnswer((inv) async {
                return pullRequest;
              });

              final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
                jsonDecode(checkRunString()) as Map<String, dynamic>,
              );

              final mockGithubService = MockGithubService();
              config.githubService = mockGithubService;

              when(
                mockGithubService.createComment(
                  any,
                  issueNumber: anyNamed('issueNumber'),
                  body: anyNamed('body'),
                ),
              ).thenAnswer((_) async => null);

              await scheduler.proceedToCiTestingStage(
                checkRun: checkRunEvent.checkRun!,
                slug: RepositorySlug('flutter', 'flutter'),
                sha: 'abc1234',
                mergeQueueGuard: checkRunFor(name: Config.kMergeQueueLockName),
                logCrumb: 'test',
              );

              verify(
                mockGithubService.createComment(
                  RepositorySlug('flutter', 'flutter'),
                  issueNumber: argThat(
                    equals(pullRequest.number),
                    named: 'issueNumber',
                  ),
                  body: argThat(
                    contains('CI had a failure that stopped further tests'),
                    named: 'body',
                  ),
                ),
              );
            },
          );

          // Regression test for https://github.com/flutter/flutter/issues/164031.
          test('uses the built-from-source engine artifacts', () async {
            ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);

            final githubService = config.githubService = MockGithubService();
            final githubClient = MockGitHub();
            final luci = MockLuciBuildService();
            final gitHubChecksService = MockGithubChecksService();

            when(githubService.github).thenReturn(githubClient);
            when(
              gitHubChecksService.githubChecksUtil,
            ).thenReturn(mockGithubChecksUtil);

            scheduler = Scheduler(
              githubService: config.githubService ?? FakeGithubService(),
              cache: cache,
              config: config,
              getFilesChanged: getFilesChanged,
              githubChecksService: gitHubChecksService,
              ciYamlFetcher: ciYamlFetcher,
              luciBuildService: luci,
              contentAwareHash: fakeContentAwareHash,
              firestore: firestore,
              bigQuery: bigQuery,
            );

            when(
              gitHubChecksService.findMatchingPullRequest(any, any, any),
            ).thenAnswer((inv) async {
              return pullRequest;
            });

            final checkRuns = <CheckRun>[];
            when(
              mockGithubChecksUtil.createCheckRun(
                any,
                any,
                any,
                any,
                output: anyNamed('output'),
                conclusion: anyNamed('conclusion'),
              ),
            ).thenAnswer((inv) async {
              final slug = inv.positionalArguments[1] as RepositorySlug;
              final sha = inv.positionalArguments[2] as String;
              final name = inv.positionalArguments[3] as String?;
              checkRuns.add(
                createGithubCheckRun(
                  id: 1,
                  owner: slug.owner,
                  repo: slug.name,
                  sha: sha,
                  name: name,
                ),
              );
              return checkRuns.last;
            });

            EngineArtifacts? engineArtifacts;
            when(
              luci.scheduleTryBuilds(
                targets: anyNamed('targets'),
                pullRequest: anyNamed('pullRequest'),
                engineArtifacts: anyNamed('engineArtifacts'),
                dashboardChecks: anyNamed('dashboardChecks'),
                mergeQueueGuard: anyNamed('mergeQueueGuard'),
                stage: anyNamed('stage'),
              ),
            ).thenAnswer((Invocation i) async {
              engineArtifacts =
                  i.namedArguments[#engineArtifacts] as EngineArtifacts?;
              return [];
            });

            final checkRunEvent = cocoon_checks.CheckRunEvent.fromJson(
              jsonDecode(checkRunString()) as Map<String, dynamic>,
            );

            await scheduler.proceedToCiTestingStage(
              checkRun: checkRunEvent.checkRun!,
              slug: RepositorySlug('flutter', 'flutter'),
              sha: 'abc1234',
              mergeQueueGuard: checkRunFor(name: Config.kMergeQueueLockName),
              logCrumb: 'test',
            );

            // Ensure that we used the HEAD SHA as FLUTTER_PREBUILT_ENGINE_VERSION,
            // since the engine was built from source.
            //
            // See https://github.com/flutter/flutter/issues/164031.
            expect(
              engineArtifacts,
              EngineArtifacts.builtFromSource(
                commitSha: pullRequest.head!.sha!,
              ),
              reason:
                  'Should be set to HEAD (i.e. the current SHA), since the engine was built from source.',
            );
          });

          test(
            'proceedToCiTestingStage uses resolved check run name on lookup failure and fails fast on malformed JSON',
            () async {
              final mockGithubService = MockGithubService();
              config.githubService = mockGithubService;
              final gitHubChecksService = MockGithubChecksService();
              when(
                gitHubChecksService.githubChecksUtil,
              ).thenReturn(mockGithubChecksUtil);
              when(
                mockGithubService.createComment(
                  any,
                  issueNumber: anyNamed('issueNumber'),
                  body: anyNamed('body'),
                ),
              ).thenAnswer((_) async => null);

              scheduler = Scheduler(
                githubService: mockGithubService,
                cache: cache,
                config: config,
                getFilesChanged: getFilesChanged,
                githubChecksService: gitHubChecksService,
                ciYamlFetcher: ciYamlFetcher,
                luciBuildService: MockLuciBuildService(),
                contentAwareHash: fakeContentAwareHash,
                firestore: firestore,
                bigQuery: bigQuery,
              );

              final mergeQueueGuard = generateCheckRun(
                1234,
                name: Config.kMergeQueueLockName,
              );
              const checkRun = cocoon_checks.CheckRun(
                id: 1234,
                name: Config.kDashboardCheckName,
                headSha: 'abc123',
                checkSuite: CheckSuite(
                  id: 2,
                  headBranch: 'main',
                  headSha: 'abc123',
                  conclusion: CheckRunConclusion.empty,
                  pullRequests: [],
                ),
              );

              when(
                gitHubChecksService.findMatchingPullRequest(any, any, any),
              ).thenAnswer((_) async => null);

              await expectLater(
                scheduler.proceedToCiTestingStage(
                  checkRun: checkRun,
                  slug: Config.flutterSlug,
                  sha: 'abc123',
                  mergeQueueGuard: json.encode(mergeQueueGuard.toJson()),
                  logCrumb: 'test',
                ),
                throwsA(
                  equals(
                    'No PR found matching this check_run(1234, ${Config.kMergeQueueLockName})',
                  ),
                ),
              );

              when(
                gitHubChecksService.findMatchingPullRequest(any, any, any),
              ).thenAnswer((_) async => pullRequest);

              await expectLater(
                scheduler.proceedToCiTestingStage(
                  checkRun: checkRun,
                  slug: Config.flutterSlug,
                  sha: 'abc123',
                  mergeQueueGuard: 'not-valid-json',
                  logCrumb: 'test',
                ),
                throwsA(isA<FormatException>()),
              );

              verifyNever(
                mockGithubService.createComment(
                  any,
                  issueNumber: anyNamed('issueNumber'),
                  body: anyNamed('body'),
                ),
              );
            },
          );

          // end of group
        });
      });
    });

    group('presubmit', () {
      test('gets only enabled .ci.yaml builds', () async {
        ciYamlFetcher.setCiYamlFrom(r'''
enabled_branches:
  - master
targets:
  - name: Linux A
    presubmit: true
    scheduler: luci
  - name: Linux B
    scheduler: luci
    enabled_branches:
      - stable
    presubmit: true
  - name: Linux C
    scheduler: luci
    enabled_branches:
      - master
    presubmit: true
  - name: Linux D
    scheduler: luci
    bringup: true
    presubmit: true
  - name: Google-internal roll
    scheduler: google_internal
    enabled_branches:
      - master
    presubmit: true
          ''');
        final presubmitTargets = await scheduler.getPresubmitTargets(
          pullRequest,
        );
        expect(
          presubmitTargets.map((Target target) => target.name).toList(),
          containsAll(<String>['Linux A', 'Linux C']),
        );
      });

      test('checks for release branches', () async {
        const branch = 'flutter-1.24-candidate.1';
        ciYamlFetcher.setCiYamlFrom(r'''
enabled_branches:
  - master
targets:
  - name: Linux A
    presubmit: true
    scheduler: luci
          ''');
        expect(
          scheduler.getPresubmitTargets(generatePullRequest(branch: branch)),
          throwsA(
            predicate(
              (Exception e) => e.toString().contains('$branch is not enabled'),
            ),
          ),
        );
      });

      test('checks for release branch regex', () async {
        const branch = 'flutter-1.24-candidate.1';
        ciYamlFetcher.setCiYamlFrom('''
enabled_branches:
  - main
  - master
  - flutter-\\d+.\\d+-candidate.\\d+
targets:
  - name: Linux A
    scheduler: luci
          ''');
        final targets = await scheduler.getPresubmitTargets(
          generatePullRequest(branch: branch),
        );
        expect(targets.single.name, 'Linux A');
      });

      test('triggers expected presubmit build checks', () async {
        getFilesChanged.cannedFiles = ['README.md'];
        await scheduler.triggerPresubmitTargets(
          pullRequest: generatePullRequest(branch: 'main', repo: 'packages'),
        );
        expect(
          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              captureAny,
              output: captureAnyNamed('output'),
              status: anyNamed('status'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).captured,
          <Object?>[
            Config.kMergeQueueLockName,
            const CheckRunOutput(
              title: Config.kMergeQueueLockName,
              summary: GithubChecksService.kMergeQueueLockDescription,
            ),
            Config.kDashboardCheckName,
            const CheckRunOutput(
              title: Config.kDashboardCheckName,
              summary: GithubChecksService.kDashboardChecksDescription,
            ),
            Config.kPresubmitCheckName,
            const CheckRunOutput(
              title: Config.kPresubmitCheckName,
              summary: GithubChecksService.kPresubmitCheckDescription,
            ),
            Config.kCiYamlCheckName,
            const CheckRunOutput(
              title: Config.kCiYamlCheckName,
              summary:
                  'If this check is stuck pending, push an empty commit to retrigger the checks',
            ),
          ],
        );
      });

      test(
        'creates presubmit_guard document for flutter/packages when unified check run flow is enabled',
        () async {
          getFilesChanged.cannedFiles = ['README.md'];
          config.dynamicConfig = DynamicConfig();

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
          ).thenAnswer((Invocation invocation) async {
            return generateCheckRun(
              invocation.positionalArguments[2].hashCode,
              name: invocation.positionalArguments[3] as String,
            );
          });

          final pr = generatePullRequest(branch: 'main', repo: 'packages');
          await scheduler.triggerPresubmitTargets(pullRequest: pr);

          // Make sure that for flutter/packages, presubmit_guard document
          // is created in the Firestore with stage CiStage.genericTests.
          final guards = await firestore.query(PresubmitGuard.collectionId, {});
          expect(guards, isNotEmpty);
          final guard = PresubmitGuard.fromDocument(guards.first);
          expect(guard.slug, pr.base!.repo!.slug());
          expect(guard.prNum, pr.number);
          expect(guard.stage, CiStage.genericTests);
          expect(guard.commitSha, pr.head!.sha);
          expect(guard.jobs['Linux A'], TaskStatus.waitingForBackfill);

          // Verify that the "Dashboard Checks" check run is not immediately succeeded.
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
              status: CheckRunStatus.completed,
              conclusion: CheckRunConclusion.success,
              output: anyNamed('output'),
              actions: anyNamed('actions'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          );
        },
      );

      test(
        'creates Merge Queue Guard and Presubmit without Dashboard Checks when omitDashboardChecks is enabled',
        () async {
          getFilesChanged.cannedFiles = ['README.md'];
          config.dynamicConfig = DynamicConfig(
            omitDashboardChecks: OmitDashboardChecks(useForAll: true),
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
          ).thenAnswer((Invocation invocation) async {
            return generateCheckRun(
              invocation.positionalArguments[2].hashCode,
              name: invocation.positionalArguments[3] as String,
            );
          });

          final pr = generatePullRequest(branch: 'main', repo: 'packages');
          await scheduler.triggerPresubmitTargets(pullRequest: pr);

          final guards = await firestore.query(PresubmitGuard.collectionId, {});
          expect(guards, isNotEmpty);
          final guard = PresubmitGuard.fromDocument(guards.first);
          expect(guard.checkRun.name, Config.kMergeQueueLockName);
          expect(guard.hasLegacyCheckRunGuard, isFalse);
          expect(guard.checkRunGuard, isNull);
          expect(guard.jobs['Linux A'], TaskStatus.waitingForBackfill);

          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kPresubmitCheckName,
              output: const CheckRunOutput(
                title: Config.kPresubmitCheckName,
                summary: GithubChecksService.kPresubmitCheckDescription,
              ),
              status: CheckRunStatus.inProgress,
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).called(1);
          verifyNever(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kDashboardCheckName,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              status: anyNamed('status'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          );
        },
      );

      test(
        'switching omitDashboardChecks.useForAll from true to false restores Dashboard Checks for new PRs without breaking in-flight guards',
        () async {
          getFilesChanged.cannedFiles = ['README.md'];
          config.dynamicConfig = DynamicConfig(
            omitDashboardChecks: OmitDashboardChecks(useForAll: true),
          );

          var nextCheckRunId = 100;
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
          ).thenAnswer((Invocation invocation) async {
            return generateCheckRun(
              ++nextCheckRunId,
              name: invocation.positionalArguments[3] as String,
            );
          });

          // 1. Trigger a PR while omitDashboardChecks.useForAll is true.
          final prBeforeRollback = generatePullRequest(
            id: 101,
            number: 101,
            branch: 'main',
            repo: 'packages',
            headSha: 'sha_before',
            authorLogin: 'otheruser',
          );
          await scheduler.triggerPresubmitTargets(
            pullRequest: prBeforeRollback,
          );

          final guardsBefore =
              await UnifiedCheckRun.getPresubmitGuardsForCommitSha(
                firestoreService: firestore,
                slug: Config.packagesSlug,
                commitSha: 'sha_before',
              );
          expect(guardsBefore, hasLength(1));
          expect(guardsBefore.single.isMergeQueueGuardPrimary, isTrue);
          expect(guardsBefore.single.checkRunGuard, isNull);

          // 2. Flip omitDashboardChecks.useForAll back to false.
          config.dynamicConfig = DynamicConfig(
            omitDashboardChecks: OmitDashboardChecks(useForAll: false),
          );

          // 3. Verify a new PR triggered after rollback creates Dashboard Checks again.
          final prAfterRollback = generatePullRequest(
            id: 102,
            number: 102,
            branch: 'main',
            repo: 'packages',
            headSha: 'sha_after',
            authorLogin: 'otheruser',
          );
          await scheduler.triggerPresubmitTargets(pullRequest: prAfterRollback);

          final guardsAfter =
              await UnifiedCheckRun.getPresubmitGuardsForCommitSha(
                firestoreService: firestore,
                slug: Config.packagesSlug,
                commitSha: 'sha_after',
              );
          expect(guardsAfter, hasLength(1));
          expect(guardsAfter.single.isMergeQueueGuardPrimary, isFalse);
          expect(guardsAfter.single.checkRun.name, Config.kDashboardCheckName);
          expect(
            guardsAfter.single.checkRunGuard?.name,
            Config.kMergeQueueLockName,
          );

          // 4. Verify the in-flight guard from before rollback still resolves as
          // Merge Queue Guard-only when queried after rollback.
          final inFlightGuard =
              await UnifiedCheckRun.getLatestPresubmitGuardForCheckRun(
                firestoreService: firestore,
                checkRunId: guardsBefore.single.checkRunId,
              );
          expect(inFlightGuard, isNotNull);
          expect(inFlightGuard!.isMergeQueueGuardPrimary, isTrue);
          expect(inFlightGuard.checkRunGuard, isNull);

          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              Config.packagesSlug,
              'sha_after',
              Config.kDashboardCheckName,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              status: anyNamed('status'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).called(1);
          verifyNever(
            mockGithubChecksUtil.createCheckRun(
              any,
              Config.packagesSlug,
              'sha_before',
              Config.kDashboardCheckName,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              status: anyNamed('status'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          );
        },
      );

      test(
        'unlocks merge group for cocoon when unified check run flow is enabled',
        () async {
          getFilesChanged.cannedFiles = ['README.md'];
          config.dynamicConfig = DynamicConfig();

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
          ).thenAnswer((Invocation invocation) async {
            return generateCheckRun(
              invocation.positionalArguments[2].hashCode,
              name: invocation.positionalArguments[3] as String,
            );
          });

          final pr = generatePullRequest(branch: 'main', repo: 'cocoon');
          await scheduler.triggerPresubmitTargets(pullRequest: pr);

          // Verify that the "Dashboard Checks" check run is immediately succeeded.
          verify(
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
              status: CheckRunStatus.completed,
              conclusion: CheckRunConclusion.success,
              output: anyNamed('output'),
              actions: anyNamed('actions'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).called(1);

          // Verify that the "Presubmit" check run is also immediately succeeded.
          verify(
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
              status: CheckRunStatus.completed,
              conclusion: CheckRunConclusion.success,
              output: anyNamed('output'),
              actions: anyNamed('actions'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).called(1);
        },
      );

      test(
        'unlocks Merge Queue Guard and Presubmit for cocoon when omitDashboardChecks is enabled',
        () async {
          getFilesChanged.cannedFiles = ['README.md'];
          config.dynamicConfig = DynamicConfig(
            omitDashboardChecks: OmitDashboardChecks(useForAll: true),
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
          ).thenAnswer((Invocation invocation) async {
            return generateCheckRun(
              invocation.positionalArguments[2].hashCode,
              name: invocation.positionalArguments[3] as String,
            );
          });

          final pr = generatePullRequest(branch: 'main', repo: 'cocoon');
          await scheduler.triggerPresubmitTargets(pullRequest: pr);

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
              conclusion: CheckRunConclusion.success,
              output: anyNamed('output'),
              actions: anyNamed('actions'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).called(1);
          verify(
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
              status: CheckRunStatus.completed,
              conclusion: CheckRunConclusion.success,
              output: anyNamed('output'),
              actions: anyNamed('actions'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).called(1);
          verifyNever(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kDashboardCheckName,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              status: anyNamed('status'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          );
        },
      );

      test(
        'creates Merge Queue Guard and Presubmit without Dashboard Checks when not in merge queue and omitDashboardChecks is true',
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
          ).thenAnswer((Invocation invocation) async {
            return generateCheckRun(
              invocation.positionalArguments[2].hashCode,
              name: invocation.positionalArguments[3] as String,
            );
          });

          final lockResult = await scheduler.lockMergeGroupChecks(
            Config.flutterSlug,
            'sha123',
            detailsUrl: 'https://example.com/presubmit',
            isMergeQueue: false,
            omitDashboardChecks: true,
          );

          expect(lockResult.mergeQueueGuard.name, Config.kMergeQueueLockName);
          expect(lockResult.dashboardChecks, isNull);
          expect(lockResult.presubmit?.name, Config.kPresubmitCheckName);

          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kMergeQueueLockName,
              output: anyNamed('output'),
              detailsUrl: 'https://example.com/presubmit',
            ),
          ).called(1);
          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kPresubmitCheckName,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              status: CheckRunStatus.inProgress,
              detailsUrl: 'https://example.com/presubmit',
            ),
          ).called(1);
          verifyNever(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kDashboardCheckName,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              status: anyNamed('status'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          );
        },
      );

      test(
        'creates Merge Queue Guard, Dashboard Checks, and Presubmit when not in merge queue and omitDashboardChecks is false',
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
          ).thenAnswer((Invocation invocation) async {
            return generateCheckRun(
              invocation.positionalArguments[2].hashCode,
              name: invocation.positionalArguments[3] as String,
            );
          });

          final lockResult = await scheduler.lockMergeGroupChecks(
            Config.flutterSlug,
            'sha123',
            detailsUrl: 'https://example.com/presubmit',
            isMergeQueue: false,
            omitDashboardChecks: false,
          );

          expect(lockResult.mergeQueueGuard.name, Config.kMergeQueueLockName);
          expect(lockResult.dashboardChecks?.name, Config.kDashboardCheckName);
          expect(lockResult.presubmit?.name, Config.kPresubmitCheckName);

          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kMergeQueueLockName,
              output: anyNamed('output'),
              detailsUrl: null,
            ),
          ).called(1);
          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kDashboardCheckName,
              output: const CheckRunOutput(
                title: Config.kDashboardCheckName,
                summary: GithubChecksService.kDashboardChecksDescription,
              ),
              detailsUrl: 'https://example.com/presubmit',
            ),
          ).called(1);
          verify(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              Config.kPresubmitCheckName,
              output: const CheckRunOutput(
                title: Config.kPresubmitCheckName,
                summary: GithubChecksService.kPresubmitCheckDescription,
              ),
              status: CheckRunStatus.inProgress,
              detailsUrl: 'https://example.com/presubmit',
            ),
          ).called(1);
        },
      );

      test(
        'includes presubmit targets enabled only on release candidate branches',
        () async {
          ciYamlFetcher.setCiYamlFrom(r'''
enabled_branches:
  - master
  - main
  - flutter-\d+\.\d+-candidate\.\d+
targets:
  - name: Linux A
    properties:
      custom: abc
  - name: Linux B
    enabled_branches:
      - flutter-\d+\.\d+-candidate\.\d+
    scheduler: luci
  - name: Linux C
    enabled_branches:
      - main
      - flutter-\d+\.\d+-candidate\.\d+
    scheduler: luci
''');
          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: FakeLuciBuildService(
              config: config,
              githubChecksUtil: mockGithubChecksUtil,
              gerritService: FakeGerritService(
                branchesValue: <String>['master', 'main'],
              ),
              firestore: firestore,
            ),
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );
          final pr = generatePullRequest(
            repo: Config.flutterSlug.name,
            branch: 'flutter-3.10-candidate.1',
          );
          final targets = await scheduler.getPresubmitTargets(pr);
          expect(
            targets.map((Target target) => target.name).toList(),
            containsAll(<String>['Linux A', 'Linux B']),
          );
        },
      );

      test(
        'triggers all presubmit build checks when diff cannot be found',
        () async {
          final mockGithubService = MockGithubService();
          when(
            mockGithubService.getCheckRunsFiltered(
              slug: anyNamed('slug'),
              ref: anyNamed('ref'),
              checkName: anyNamed('checkName'),
              status: anyNamed('status'),
              filter: anyNamed('filter'),
            ),
          ).thenAnswer((_) async => []);
          getFilesChanged.cannedFiles = null;
          final fakeConfig = FakeConfig(
            githubService: mockGithubService,
            githubClient: MockGitHub(),
            dynamicConfig: DynamicConfig(),
          );
          scheduler = Scheduler(
            githubService: fakeConfig.githubService ?? FakeGithubService(),
            cache: cache,
            config: fakeConfig,
            githubChecksService: GithubChecksService(
              fakeConfig,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: FakeLuciBuildService(
              config: fakeConfig,
              githubChecksUtil: mockGithubChecksUtil,
              gerritService: FakeGerritService(
                branchesValue: <String>['master'],
              ),
              firestore: firestore,
            ),
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );
          await scheduler.triggerPresubmitTargets(
            pullRequest: generatePullRequest(branch: 'main', repo: 'packages'),
          );
          expect(
            verify(
              mockGithubChecksUtil.createCheckRun(
                any,
                any,
                any,
                captureAny,
                output: captureAnyNamed('output'),
                status: anyNamed('status'),
                detailsUrl: anyNamed('detailsUrl'),
              ),
            ).captured,
            <Object?>[
              Config.kMergeQueueLockName,
              const CheckRunOutput(
                title: Config.kMergeQueueLockName,
                summary: GithubChecksService.kMergeQueueLockDescription,
              ),
              Config.kDashboardCheckName,
              const CheckRunOutput(
                title: Config.kDashboardCheckName,
                summary: GithubChecksService.kDashboardChecksDescription,
              ),
              Config.kPresubmitCheckName,
              const CheckRunOutput(
                title: Config.kPresubmitCheckName,
                summary: GithubChecksService.kPresubmitCheckDescription,
              ),
              Config.kCiYamlCheckName,
              const CheckRunOutput(
                title: Config.kCiYamlCheckName,
                summary:
                    'If this check is stuck pending, push an empty commit to retrigger the checks',
              ),
            ],
          );
          final guards = await firestore.query(PresubmitGuard.collectionId, {});
          expect(guards, isNotEmpty);
          final guard = PresubmitGuard.fromDocument(guards.first);
          expect(guard.jobs.keys, containsAll(['Linux A', 'Linux runIf']));
        },
      );

      test(
        'triggers all presubmit targets on release branch pull request',
        () async {
          // README.md does not match the runIf of 'Linux runIf'.
          getFilesChanged.cannedFiles = ['README.md'];
          final releasePullRequest = generatePullRequest(
            branch: 'flutter-1.24-candidate.1',
          );
          final targets = await scheduler.getPresubmitTargets(
            releasePullRequest,
          );
          expect(targets.map((Target target) => target.name).toList(), [
            'Linux A',
            'Linux runIf',
          ]);

          await scheduler.triggerPresubmitTargets(
            pullRequest: releasePullRequest,
          );
          expect(
            verify(
              mockGithubChecksUtil.createCheckRun(
                any,
                any,
                any,
                captureAny,
                output: captureAnyNamed('output'),
                status: anyNamed('status'),
                detailsUrl: anyNamed('detailsUrl'),
              ),
            ).captured,
            <Object?>[
              Config.kMergeQueueLockName,
              const CheckRunOutput(
                title: Config.kMergeQueueLockName,
                summary: GithubChecksService.kMergeQueueLockDescription,
              ),
              Config.kDashboardCheckName,
              const CheckRunOutput(
                title: Config.kDashboardCheckName,
                summary: GithubChecksService.kDashboardChecksDescription,
              ),
              Config.kPresubmitCheckName,
              const CheckRunOutput(
                title: Config.kPresubmitCheckName,
                summary: GithubChecksService.kPresubmitCheckDescription,
              ),
              Config.kCiYamlCheckName,
              const CheckRunOutput(
                title: Config.kCiYamlCheckName,
                summary:
                    'If this check is stuck pending, push an empty commit to retrigger the checks',
              ),
            ],
          );
        },
      );

      test('ci.yaml validation passes with default config', () async {
        when(mockGithubChecksUtil.getCheckRun(any, any, any)).thenAnswer(
          (Invocation invocation) async =>
              createGithubCheckRun(id: 0, repo: 'packages'),
        );
        await scheduler.triggerPresubmitTargets(
          pullRequest: generatePullRequest(repo: 'packages', branch: 'main'),
        );
        expect(
          verify(
            mockGithubChecksUtil.updateCheckRun(
              any,
              any,
              any,
              status: captureAnyNamed('status'),
              conclusion: captureAnyNamed('conclusion'),
              output: anyNamed('output'),
            ),
          ).captured,
          <Object?>[CheckRunStatus.completed, CheckRunConclusion.success],
        );
      });

      test('ci.yaml validation failure', () async {
        ciYamlFetcher.failCiYamlValidation = true;

        final capturedUpdates =
            <(String, CheckRunStatus, CheckRunConclusion)>[];

        when(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
          ),
        ).thenAnswer((inv) async {
          final checkRun = inv.positionalArguments[2] as CheckRun;
          capturedUpdates.add((
            checkRun.name!,
            inv.namedArguments[#status],
            inv.namedArguments[#conclusion],
          ));
        });

        await scheduler.triggerPresubmitTargets(pullRequest: pullRequest);

        expect(capturedUpdates, <(String, CheckRunStatus, CheckRunConclusion)>[
          (
            'ci.yaml validation',
            CheckRunStatus.completed,
            CheckRunConclusion.failure,
          ),
        ]);
      });

      test('ci.yaml validation fails on not enabled branch', () async {
        final pullRequest = generatePullRequest(branch: 'not-valid');
        await scheduler.triggerPresubmitTargets(pullRequest: pullRequest);
        expect(
          verify(
            mockGithubChecksUtil.updateCheckRun(
              any,
              any,
              any,
              status: captureAnyNamed('status'),
              conclusion: captureAnyNamed('conclusion'),
              output: anyNamed('output'),
            ),
          ).captured,
          <Object?>[CheckRunStatus.completed, CheckRunConclusion.failure],
        );
      });

      test('triggers only specified targets', () async {
        final presubmitTargets = <Target>[generateTarget(1), generateTarget(2)];
        final presubmitTriggerTargets = scheduler.filterTargets(
          presubmitTargets,
          <String>['Linux 1'],
        );
        expect(presubmitTriggerTargets.length, 1);
      });

      test(
        'triggers all presubmit targets when trigger list is null',
        () async {
          final presubmitTargets = <Target>[
            generateTarget(1),
            generateTarget(2),
          ];
          final presubmitTriggerTargets = scheduler.filterTargets(
            presubmitTargets,
            null,
          );
          expect(presubmitTriggerTargets.length, 2);
        },
      );

      test(
        'triggers all presubmit targets when trigger list is empty',
        () async {
          final presubmitTargets = <Target>[
            generateTarget(1),
            generateTarget(2),
          ];
          final presubmitTriggerTargets = scheduler.filterTargets(
            presubmitTargets,
            <String>[],
          );
          expect(presubmitTriggerTargets.length, 2);
        },
      );

      test(
        'triggers only targets that are contained in the trigger list',
        () async {
          final presubmitTargets = <Target>[
            generateTarget(1),
            generateTarget(2),
          ];
          final presubmitTriggerTargets = scheduler.filterTargets(
            presubmitTargets,
            <String>['Linux 1', 'Linux 3'],
          );
          expect(presubmitTriggerTargets.length, 1);
          expect(presubmitTriggerTargets[0].name, 'Linux 1');
        },
      );

      test('in fusion gathers creates engine builds', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionCiYaml);
        final luci = MockLuciBuildService();
        when(
          luci.scheduleTryBuilds(
            targets: anyNamed('targets'),
            pullRequest: anyNamed('pullRequest'),
            engineArtifacts: anyNamed('engineArtifacts'),
            dashboardChecks: anyNamed('dashboardChecks'),
            mergeQueueGuard: anyNamed('mergeQueueGuard'),
            stage: anyNamed('stage'),
          ),
        ).thenAnswer((inv) async {
          return [];
        });
        when(
          luci.getTryBuildsBySha(
            sha: anyNamed('sha'),
            builderName: anyNamed('builderName'),
          ),
        ).thenAnswer((_) async => []);
        final mockGithubService = MockGithubService();
        when(
          mockGithubService.getCheckRunsFiltered(
            slug: anyNamed('slug'),
            ref: anyNamed('ref'),
            checkName: anyNamed('checkName'),
            status: anyNamed('status'),
            filter: anyNamed('filter'),
          ),
        ).thenAnswer((_) async => []);
        final checkRuns = <CheckRun>[];
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
            status: anyNamed('status'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).thenAnswer((inv) async {
          final slug = inv.positionalArguments[1] as RepositorySlug;
          final sha = inv.positionalArguments[2] as String;
          final name = inv.positionalArguments[3] as String?;
          checkRuns.add(
            createGithubCheckRun(
              id: 1,
              owner: slug.owner,
              repo: slug.name,
              sha: sha,
              name: name,
            ),
          );
          return checkRuns.last;
        });

        getFilesChanged.cannedFiles = ['abc/def', 'engine/src/flutter/FILE'];

        final fakeConfig = FakeConfig(
          githubService: mockGithubService,
          githubClient: MockGitHub(),
          maxFilesChangedForSkippingEnginePhaseValue: 0,
          dynamicConfig: DynamicConfig(),
        );
        scheduler = Scheduler(
          githubService: fakeConfig.githubService ?? FakeGithubService(),
          cache: cache,
          config: fakeConfig,
          githubChecksService: GithubChecksService(
            fakeConfig,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luci,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );
        await scheduler.triggerPresubmitTargets(pullRequest: pullRequest);
        final results = verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            captureAny,
            output: captureAnyNamed('output'),
            status: anyNamed('status'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).captured;
        stdout.writeAll(results);

        final result = verify(
          luci.scheduleTryBuilds(
            targets: captureAnyNamed('targets'),
            pullRequest: anyNamed('pullRequest'),
            engineArtifacts: anyNamed('engineArtifacts'),
            dashboardChecks: anyNamed('dashboardChecks'),
            mergeQueueGuard: anyNamed('mergeQueueGuard'),
            stage: anyNamed('stage'),
          ),
        );
        expect(result.callCount, 1);
        final captured = result.captured;
        expect(captured[0], hasLength(1));
        // see the blend of fusionCiYaml and singleCiYaml
        expect(captured[0][0].name, 'Linux engine_build');

        expect(checkRuns, hasLength(4));
        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            Config.flutterSlug,
            checkRuns[3],
            status: argThat(equals(CheckRunStatus.completed), named: 'status'),
            conclusion: argThat(
              equals(CheckRunConclusion.success),
              named: 'conclusion',
            ),
            output: anyNamed('output'),
          ),
        ).called(1);

        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            Config.flutterSlug,
            checkRuns[0],
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
          ),
        );
        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            Config.flutterSlug,
            checkRuns[1],
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
          ),
        );
        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            Config.flutterSlug,
            checkRuns[2],
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
          ),
        );
      });
    });

    group('merge groups', () {
      test('only creates Merge Queue Guard for merge groups', () async {
        when(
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
          return generateCheckRun(
            invocation.positionalArguments[2].hashCode,
            name: invocation.positionalArguments[3] as String,
          );
        });

        final lockResult = await scheduler.lockMergeGroupChecks(
          Config.flutterSlug,
          'sha123',
          isMergeQueue: true,
          omitDashboardChecks: true,
        );

        expect(lockResult.mergeQueueGuard.name, Config.kMergeQueueLockName);
        expect(lockResult.dashboardChecks, isNull);
        expect(lockResult.presubmit, isNull);

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            Config.kMergeQueueLockName,
            output: anyNamed('output'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: null,
          ),
        ).called(1);

        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
            actions: anyNamed('actions'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        );
      });

      test(
        'close Dashboard Checks immediately for merge groups when omitDashboardChecks is false',
        () async {
          when(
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
            return generateCheckRun(
              invocation.positionalArguments[2].hashCode,
              name: invocation.positionalArguments[3] as String,
            );
          });

          final lockResult = await scheduler.lockMergeGroupChecks(
            Config.flutterSlug,
            'sha123',
            isMergeQueue: true,
            omitDashboardChecks: false,
          );

          expect(lockResult.dashboardChecks?.name, Config.kDashboardCheckName);
          expect(lockResult.mergeQueueGuard.name, Config.kMergeQueueLockName);
          expect(lockResult.presubmit, isNull);

          verify(
            mockGithubChecksUtil.updateCheckRun(
              any,
              any,
              any,
              status: CheckRunStatus.completed,
              conclusion: CheckRunConclusion.success,
              output: anyNamed('output'),
              actions: anyNamed('actions'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).called(1);
        },
      );

      test('schedule some work on prod', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
        final luci = MockLuciBuildService();
        when(
          luci.getAvailableBuilderSet(
            project: anyNamed('project'),
            bucket: anyNamed('bucket'),
          ),
        ).thenAnswer((inv) async {
          return {'Mac engine_build', 'Linux engine_build'};
        });
        when(
          luci.scheduleTryBuilds(
            targets: anyNamed('targets'),
            pullRequest: anyNamed('pullRequest'),
            engineArtifacts: anyNamed('engineArtifacts'),
            dashboardChecks: anyNamed('dashboardChecks'),
            mergeQueueGuard: anyNamed('mergeQueueGuard'),
            stage: anyNamed('stage'),
          ),
        ).thenAnswer((inv) async {
          return [];
        });
        final mockGithubService = MockGithubService();
        final checkRuns = <CheckRun>[];
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
          ),
        ).thenAnswer((inv) async {
          final slug = inv.positionalArguments[1] as RepositorySlug;
          final sha = inv.positionalArguments[2] as String;
          final name = inv.positionalArguments[3] as String?;
          checkRuns.add(
            createGithubCheckRun(
              id: 1,
              owner: slug.owner,
              repo: slug.name,
              sha: sha,
              name: name,
            ),
          );
          return checkRuns.last;
        });
        getFilesChanged.cannedFiles = ['abc/def'];

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: FakeConfig(
            // tabledataResource: tabledataResource,
            githubService: mockGithubService,
            githubClient: MockGitHub(),
            dynamicConfig: DynamicConfig.fromJson({
              'contentAwareHashing': {'waitOnContentHash': false},
            }),
          ),
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luci,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
          json.decode(
                generateMergeGroupEventString(
                  repository: 'flutter/flutter',
                  action: 'checks_requested',
                  message: 'Implement an amazing feature',
                ),
              )
              as Map<String, Object?>,
        );

        await scheduler.handleMergeGroupEvent(mergeGroupEvent: mergeGroupEvent);

        expect(fakeContentAwareHash.triggered, [
          'refs/heads/gh-readonly-queue/main/pr-15-c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
        ]);

        expect(
          firestore,
          existsInStorage(CiStaging.metadata, [
            isCiStaging
                .hasSha('c9affbbb12aa40cb3afbe94b9ea6b119a256bebf')
                .hasCheckRuns({
                  'Linux engine_build': TaskConclusion.scheduled,
                  'Mac engine_build': TaskConclusion.scheduled,
                }),
          ]),
        );
        expect(await firestore.query(PresubmitGuard.collectionId, {}), isEmpty);
        expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);

        verify(
          luci.getAvailableBuilderSet(
            project: argThat(equals('flutter'), named: 'project'),
            bucket: argThat(equals('prod'), named: 'bucket'),
          ),
        ).called(1);

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            captureAny,
            output: captureAnyNamed('output'),
          ),
        ).called(2);
        final result = verify(
          luci.scheduleMergeGroupBuilds(
            targets: captureAnyNamed('targets'),
            commit: anyNamed('commit'),
          ),
        );
        expect(result.callCount, 1);
        expect(
          result.captured.cast<List<Target>>()[0].map((target) => target.name),
          ['Linux engine_build', 'Mac engine_build'],
        );

        expect(checkRuns, hasLength(2));
        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            Config.flutterSlug,
            checkRuns[0],
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
          ),
        );
      });

      test('does not schedule work if waitOnContentHash', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
        final luci = MockLuciBuildService();
        when(
          luci.getAvailableBuilderSet(
            project: anyNamed('project'),
            bucket: anyNamed('bucket'),
          ),
        ).thenAnswer((inv) async {
          return {'Mac engine_build', 'Linux engine_build'};
        });
        when(
          luci.scheduleTryBuilds(
            targets: anyNamed('targets'),
            pullRequest: anyNamed('pullRequest'),
            engineArtifacts: anyNamed('engineArtifacts'),
            dashboardChecks: anyNamed('dashboardChecks'),
            mergeQueueGuard: anyNamed('mergeQueueGuard'),
            stage: anyNamed('stage'),
          ),
        ).thenAnswer((inv) async {
          return [];
        });
        final mockGithubService = MockGithubService();
        final checkRuns = <CheckRun>[];
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
          ),
        ).thenAnswer((inv) async {
          final slug = inv.positionalArguments[1] as RepositorySlug;
          final sha = inv.positionalArguments[2] as String;
          final name = inv.positionalArguments[3] as String?;
          checkRuns.add(
            createGithubCheckRun(
              id: 1,
              owner: slug.owner,
              repo: slug.name,
              sha: sha,
              name: name,
            ),
          );
          return checkRuns.last;
        });
        getFilesChanged.cannedFiles = ['abc/def'];

        final config = FakeConfig(
          // tabledataResource: tabledataResource,
          githubService: mockGithubService,
          githubClient: MockGitHub(),
          dynamicConfig: DynamicConfig.fromJson({
            'contentAwareHashing': {'waitOnContentHash': true},
          }),
        );

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luci,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
          json.decode(
                generateMergeGroupEventString(
                  repository: 'flutter/flutter',
                  action: 'checks_requested',
                  message: 'Implement an amazing feature',
                ),
              )
              as Map<String, Object?>,
        );

        await scheduler.handleMergeGroupEvent(mergeGroupEvent: mergeGroupEvent);

        expect(fakeContentAwareHash.triggered, [
          'refs/heads/gh-readonly-queue/main/pr-15-c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
        ]);

        expect(
          firestore,
          isNot(
            existsInStorage(CiStaging.metadata, [
              isCiStaging
                  .hasSha('c9affbbb12aa40cb3afbe94b9ea6b119a256bebf')
                  .hasCheckRuns({
                    'Linux engine_build': TaskConclusion.scheduled,
                    'Mac engine_build': TaskConclusion.scheduled,
                  }),
            ]),
          ),
        );
        expect(await firestore.query(PresubmitGuard.collectionId, {}), isEmpty);
        expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);

        verifyNever(
          luci.getAvailableBuilderSet(
            project: argThat(equals('flutter'), named: 'project'),
            bucket: argThat(equals('prod'), named: 'bucket'),
          ),
        );

        verifyNever(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            captureAny,
            output: captureAnyNamed('output'),
          ),
        );
        verifyNever(
          luci.scheduleMergeGroupBuilds(
            targets: captureAnyNamed('targets'),
            commit: anyNamed('commit'),
          ),
        );

        expect(checkRuns, isEmpty);
      });

      test('handles missing builders', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
        final luci = MockLuciBuildService();
        when(
          luci.getAvailableBuilderSet(
            project: anyNamed('project'),
            bucket: anyNamed('bucket'),
          ),
        ).thenAnswer((inv) async {
          return {'Mac engine_build'};
        });
        when(
          luci.scheduleTryBuilds(
            targets: anyNamed('targets'),
            pullRequest: anyNamed('pullRequest'),
            engineArtifacts: anyNamed('engineArtifacts'),
            dashboardChecks: anyNamed('dashboardChecks'),
            mergeQueueGuard: anyNamed('mergeQueueGuard'),
            stage: anyNamed('stage'),
          ),
        ).thenAnswer((inv) async {
          return [];
        });
        final mockGithubService = MockGithubService();
        final checkRuns = <CheckRun>[];
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
          ),
        ).thenAnswer((inv) async {
          final slug = inv.positionalArguments[1] as RepositorySlug;
          final sha = inv.positionalArguments[2] as String;
          final name = inv.positionalArguments[3] as String?;
          checkRuns.add(
            createGithubCheckRun(
              id: 1,
              owner: slug.owner,
              repo: slug.name,
              sha: sha,
              name: name,
            ),
          );
          return checkRuns.last;
        });
        getFilesChanged.cannedFiles = ['abc/def'];

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: FakeConfig(
            // tabledataResource: tabledataResource,
            githubService: mockGithubService,
            githubClient: MockGitHub(),
            dynamicConfig: DynamicConfig.fromJson({
              'contentAwareHashing': {'waitOnContentHash': false},
            }),
          ),
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luci,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
          json.decode(
                generateMergeGroupEventString(
                  repository: 'flutter/flutter',
                  action: 'checks_requested',
                  message: 'Implement an amazing feature',
                ),
              )
              as Map<String, Object?>,
        );

        await scheduler.handleMergeGroupEvent(mergeGroupEvent: mergeGroupEvent);

        expect(
          firestore,
          existsInStorage(CiStaging.metadata, [
            isCiStaging
                .hasSha('c9affbbb12aa40cb3afbe94b9ea6b119a256bebf')
                .hasCheckRuns(contains('Mac engine_build')),
          ]),
        );
        expect(await firestore.query(PresubmitGuard.collectionId, {}), isEmpty);
        expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            captureAny,
            output: captureAnyNamed('output'),
          ),
        ).called(2);
        final result = verify(
          luci.scheduleMergeGroupBuilds(
            targets: captureAnyNamed('targets'),
            commit: anyNamed('commit'),
          ),
        );
        expect(result.callCount, 1);
        expect(
          result.captured.cast<List<Target>>()[0].map((target) => target.name),
          ['Mac engine_build'],
        );

        expect(checkRuns, hasLength(2));
        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            Config.flutterSlug,
            checkRuns[0],
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
          ),
        );
      });

      test('fails the merge queue guard if fails to schedule checks', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
        final luci = MockLuciBuildService();
        when(
          luci.getAvailableBuilderSet(
            project: anyNamed('project'),
            bucket: anyNamed('bucket'),
          ),
        ).thenAnswer((inv) async {
          return {'Mac engine_build', 'Linux engine_build'};
        });
        when(
          luci.scheduleMergeGroupBuilds(
            targets: anyNamed('targets'),
            commit: anyNamed('commit'),
          ),
        ).thenThrow('Emulating failure');

        final mockGithubService = MockGithubService();
        final checkRuns = <CheckRun>[];
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
          ),
        ).thenAnswer((inv) async {
          final slug = inv.positionalArguments[1] as RepositorySlug;
          final sha = inv.positionalArguments[2] as String;
          final name = inv.positionalArguments[3] as String?;
          checkRuns.add(
            createGithubCheckRun(
              id: 1,
              owner: slug.owner,
              repo: slug.name,
              sha: sha,
              name: name,
            ),
          );
          return checkRuns.last;
        });
        getFilesChanged.cannedFiles = ['abc/def'];

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: FakeConfig(
            // tabledataResource: tabledataResource,
            githubService: mockGithubService,
            githubClient: MockGitHub(),
            dynamicConfig: DynamicConfig.fromJson({
              'contentAwareHashing': {'waitOnContentHash': false},
            }),
          ),
          githubChecksService: GithubChecksService(
            config,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luci,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
          json.decode(
                generateMergeGroupEventString(
                  repository: 'flutter/flutter',
                  action: 'checks_requested',
                  message: 'Implement an amazing feature',
                ),
              )
              as Map<String, Object?>,
        );

        await scheduler.handleMergeGroupEvent(mergeGroupEvent: mergeGroupEvent);

        expect(
          firestore,
          existsInStorage(CiStaging.metadata, [
            isCiStaging
                .hasSha('c9affbbb12aa40cb3afbe94b9ea6b119a256bebf')
                .hasCheckRuns(
                  allOf(
                    contains('Linux engine_build'),
                    contains('Mac engine_build'),
                  ),
                ),
          ]),
        );
        expect(await firestore.query(PresubmitGuard.collectionId, {}), isEmpty);
        expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);

        verify(
          luci.getAvailableBuilderSet(
            project: argThat(equals('flutter'), named: 'project'),
            bucket: argThat(equals('prod'), named: 'bucket'),
          ),
        ).called(1);

        verify(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            captureAny,
            output: captureAnyNamed('output'),
          ),
        ).called(2);
        final result = verify(
          luci.scheduleMergeGroupBuilds(
            targets: captureAnyNamed('targets'),
            commit: anyNamed('commit'),
          ),
        );
        expect(result.callCount, 1);
        expect(
          result.captured.cast<List<Target>>()[0].map((target) => target.name),
          ['Linux engine_build', 'Mac engine_build'],
        );

        expect(checkRuns, hasLength(2));

        // Expect the merge queue guard to be completed with failure.
        final mergeQueueGuard = checkRuns.firstWhere(
          (element) => element.name == Config.kMergeQueueLockName,
        );
        expect(
          verify(
            await mockGithubChecksUtil.updateCheckRun(
              any,
              Config.flutterSlug,
              mergeQueueGuard,
              status: captureAnyNamed('status'),
              conclusion: captureAnyNamed('conclusion'),
              output: anyNamed('output'),
            ),
          ).captured,
          [CheckRunStatus.completed, CheckRunConclusion.failure],
        );
      });

      test('creates separate check runs in GitHub for each build target', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
        final pubsub = FakePubSub();
        final buildBucketClient = FakeBuildBucketClient(
          listBuildersResponse: Future.value(
            bbv2.ListBuildersResponse(
              builders: [
                bbv2.BuilderItem(
                  id: bbv2.BuilderID(
                    bucket: 'prod',
                    project: 'flutter',
                    builder: 'Linux engine_build',
                  ),
                ),
                bbv2.BuilderItem(
                  id: bbv2.BuilderID(
                    bucket: 'prod',
                    project: 'flutter',
                    builder: 'Mac engine_build',
                  ),
                ),
              ],
            ),
          ),
        );

        final checkRuns = <CheckRun>[];
        when(
          mockGithubChecksUtil.createCheckRun(
            any,
            any,
            any,
            any,
            output: anyNamed('output'),
            conclusion: anyNamed('conclusion'),
            detailsUrl: anyNamed('detailsUrl'),
          ),
        ).thenAnswer((inv) async {
          final slug = inv.positionalArguments[1] as RepositorySlug;
          final sha = inv.positionalArguments[2] as String;
          final name = inv.positionalArguments[3] as String?;
          checkRuns.add(
            createGithubCheckRun(
              id: checkRuns.length + 1,
              owner: slug.owner,
              repo: slug.name,
              sha: sha,
              name: name,
            ),
          );
          return checkRuns.last;
        });

        final testConfig = FakeConfig(
          githubService: MockGithubService(),
          githubClient: MockGitHub(),
          postsubmitSupportedReposValue: {Config.flutterSlug},
          dynamicConfig: DynamicConfig.fromJson({
            'contentAwareHashing': {'waitOnContentHash': false},
          }),
        );
        final luci = FakeLuciBuildService(
          config: testConfig,
          firestore: firestore,
          buildBucketClient: buildBucketClient,
          githubChecksUtil: mockGithubChecksUtil,
          pubsub: pubsub,
        );

        scheduler = Scheduler(
          githubService: testConfig.githubService ?? FakeGithubService(),
          cache: cache,
          config: testConfig,
          githubChecksService: GithubChecksService(
            testConfig,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luci,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
          json.decode(
                generateMergeGroupEventString(
                  repository: 'flutter/flutter',
                  action: 'checks_requested',
                  message: 'Implement an amazing feature',
                ),
              )
              as Map<String, Object?>,
        );

        await scheduler.handleMergeGroupEvent(mergeGroupEvent: mergeGroupEvent);

        // Separate check runs are created in GitHub for each build target
        // in addition to Merge Queue Guard and Dashboard Checks (legacy flow).
        expect(checkRuns.map((c) => c.name), [
          Config.kMergeQueueLockName,
          Config.kDashboardCheckName,
          'Linux engine_build',
          'Mac engine_build',
        ]);

        // Dashboard Checks is immediately completed for merge groups, while Merge Queue Guard stays open.
        final dashboardChecks = checkRuns.firstWhere(
          (c) => c.name == Config.kDashboardCheckName,
        );
        final mergeQueueGuard = checkRuns.firstWhere(
          (c) => c.name == Config.kMergeQueueLockName,
        );
        verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            Config.flutterSlug,
            dashboardChecks,
            status: CheckRunStatus.completed,
            conclusion: CheckRunConclusion.success,
          ),
        ).called(1);
        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            Config.flutterSlug,
            mergeQueueGuard,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
          ),
        );

        // Verify scheduled BuildBucket requests carry individual checkRunId and null guardCheckRunId.
        expect(pubsub.messages, hasLength(1));
        final batchRequest = bbv2.BatchRequest()
          ..mergeFromProto3Json(pubsub.messages.single);
        expect(batchRequest.requests, hasLength(2));
        for (final req in batchRequest.requests) {
          final userData = PresubmitUserData.fromBytes(
            req.scheduleBuild.notify.userData,
          );
          expect(userData.checkRunId, isNotNull);
          expect(userData.guardCheckRunId, isNull);
        }
      });

      test(
        'creates separate check runs without Dashboard Checks when omitDashboardChecks is enabled',
        () async {
          ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
          final pubsub = FakePubSub();
          final buildBucketClient = FakeBuildBucketClient(
            listBuildersResponse: Future.value(
              bbv2.ListBuildersResponse(
                builders: [
                  bbv2.BuilderItem(
                    id: bbv2.BuilderID(
                      bucket: 'prod',
                      project: 'flutter',
                      builder: 'Linux engine_build',
                    ),
                  ),
                  bbv2.BuilderItem(
                    id: bbv2.BuilderID(
                      bucket: 'prod',
                      project: 'flutter',
                      builder: 'Mac engine_build',
                    ),
                  ),
                ],
              ),
            ),
          );

          final checkRuns = <CheckRun>[];
          when(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              any,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).thenAnswer((inv) async {
            final slug = inv.positionalArguments[1] as RepositorySlug;
            final sha = inv.positionalArguments[2] as String;
            final name = inv.positionalArguments[3] as String?;
            checkRuns.add(
              createGithubCheckRun(
                id: checkRuns.length + 1,
                owner: slug.owner,
                repo: slug.name,
                sha: sha,
                name: name,
              ),
            );
            return checkRuns.last;
          });

          final testConfig = FakeConfig(
            githubService: MockGithubService(),
            githubClient: MockGitHub(),
            postsubmitSupportedReposValue: {Config.flutterSlug},
            dynamicConfig: DynamicConfig(
              omitDashboardChecks: OmitDashboardChecks(useForAll: true),
            ),
          );
          final luci = FakeLuciBuildService(
            config: testConfig,
            firestore: firestore,
            buildBucketClient: buildBucketClient,
            githubChecksUtil: mockGithubChecksUtil,
            pubsub: pubsub,
          );

          scheduler = Scheduler(
            githubService: testConfig.githubService ?? FakeGithubService(),
            cache: cache,
            config: testConfig,
            githubChecksService: GithubChecksService(
              testConfig,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luci,
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );

          final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
            json.decode(
                  generateMergeGroupEventString(
                    repository: 'flutter/flutter',
                    action: 'checks_requested',
                    message: 'Implement an amazing feature',
                  ),
                )
                as Map<String, Object?>,
          );

          await scheduler.handleMergeGroupEvent(
            mergeGroupEvent: mergeGroupEvent,
          );

          expect(checkRuns.map((c) => c.name), [
            Config.kMergeQueueLockName,
            'Linux engine_build',
            'Mac engine_build',
          ]);
          verifyNever(
            mockGithubChecksUtil.updateCheckRun(
              any,
              Config.flutterSlug,
              any,
              status: anyNamed('status'),
              conclusion: anyNamed('conclusion'),
              output: anyNamed('output'),
              actions: anyNamed('actions'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          );
        },
      );

      test('stores state in ciStaging', () async {
        ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
        final pubsub = FakePubSub();
        final buildBucketClient = FakeBuildBucketClient(
          listBuildersResponse: Future.value(
            bbv2.ListBuildersResponse(
              builders: [
                bbv2.BuilderItem(
                  id: bbv2.BuilderID(
                    bucket: 'prod',
                    project: 'flutter',
                    builder: 'Linux engine_build',
                  ),
                ),
                bbv2.BuilderItem(
                  id: bbv2.BuilderID(
                    bucket: 'prod',
                    project: 'flutter',
                    builder: 'Mac engine_build',
                  ),
                ),
              ],
            ),
          ),
        );

        final testConfig = FakeConfig(
          githubService: MockGithubService(),
          githubClient: MockGitHub(),
          postsubmitSupportedReposValue: {Config.flutterSlug},
          dynamicConfig: DynamicConfig.fromJson({
            'contentAwareHashing': {'waitOnContentHash': false},
          }),
        );
        final luci = FakeLuciBuildService(
          config: testConfig,
          firestore: firestore,
          buildBucketClient: buildBucketClient,
          githubChecksUtil: mockGithubChecksUtil,
          pubsub: pubsub,
        );

        scheduler = Scheduler(
          githubService: testConfig.githubService ?? FakeGithubService(),
          cache: cache,
          config: testConfig,
          githubChecksService: GithubChecksService(
            testConfig,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: luci,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
          json.decode(
                generateMergeGroupEventString(
                  repository: 'flutter/flutter',
                  action: 'checks_requested',
                  message: 'Implement an amazing feature',
                ),
              )
              as Map<String, Object?>,
        );

        await scheduler.handleMergeGroupEvent(mergeGroupEvent: mergeGroupEvent);

        // Records are stored in ciStaging document, NOT in presubmit_guards or presubmit_jobs.
        expect(
          firestore,
          existsInStorage(CiStaging.metadata, [
            isCiStaging
                .hasSha('c9affbbb12aa40cb3afbe94b9ea6b119a256bebf')
                .hasStage(CiStage.fusionEngineBuild)
                .hasCheckRuns({
                  'Linux engine_build': TaskConclusion.scheduled,
                  'Mac engine_build': TaskConclusion.scheduled,
                }),
          ]),
        );
        expect(await firestore.query(PresubmitGuard.collectionId, {}), isEmpty);
        expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);
      });

      test(
        'completes merge queue guard when all engine builds succeed in ciStaging without using presubmit_guards or presubmit_jobs',
        () async {
          ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
          final pubsub = FakePubSub();
          final buildBucketClient = FakeBuildBucketClient(
            listBuildersResponse: Future.value(
              bbv2.ListBuildersResponse(
                builders: [
                  bbv2.BuilderItem(
                    id: bbv2.BuilderID(
                      bucket: 'prod',
                      project: 'flutter',
                      builder: 'Linux engine_build',
                    ),
                  ),
                  bbv2.BuilderItem(
                    id: bbv2.BuilderID(
                      bucket: 'prod',
                      project: 'flutter',
                      builder: 'Mac engine_build',
                    ),
                  ),
                ],
              ),
            ),
          );

          final checkRuns = <CheckRun>[];
          when(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              any,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).thenAnswer((inv) async {
            final slug = inv.positionalArguments[1] as RepositorySlug;
            final sha = inv.positionalArguments[2] as String;
            final name = inv.positionalArguments[3] as String?;
            checkRuns.add(
              createGithubCheckRun(
                id: checkRuns.length + 1,
                owner: slug.owner,
                repo: slug.name,
                sha: sha,
                name: name,
              ),
            );
            return checkRuns.last;
          });

          final testConfig = FakeConfig(
            githubService: MockGithubService(),
            githubClient: MockGitHub(),
            postsubmitSupportedReposValue: {Config.flutterSlug},
            dynamicConfig: DynamicConfig.fromJson({
              'contentAwareHashing': {'waitOnContentHash': false},
            }),
          );
          final luci = FakeLuciBuildService(
            config: testConfig,
            firestore: firestore,
            buildBucketClient: buildBucketClient,
            githubChecksUtil: mockGithubChecksUtil,
            pubsub: pubsub,
          );

          final githubChecksService = GithubChecksService(
            testConfig,
            githubChecksUtil: mockGithubChecksUtil,
          );
          scheduler = Scheduler(
            githubService: testConfig.githubService ?? FakeGithubService(),
            cache: cache,
            config: testConfig,
            githubChecksService: githubChecksService,
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luci,
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );
          final completionService = PresubmitBuildCompletionService(
            config: testConfig,
            firestore: firestore,
            githubChecksService: githubChecksService,
            contentAwareHash: fakeContentAwareHash,
            scheduler: scheduler,
          );

          const sha = 'c9affbbb12aa40cb3afbe94b9ea6b119a256bebf';
          const branch =
              'gh-readonly-queue/main/pr-15-c9affbbb12aa40cb3afbe94b9ea6b119a256bebf';

          final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
            json.decode(
                  generateMergeGroupEventString(
                    repository: 'flutter/flutter',
                    action: 'checks_requested',
                    message: 'Implement an amazing feature',
                  ),
                )
                as Map<String, Object?>,
          );

          await scheduler.handleMergeGroupEvent(
            mergeGroupEvent: mergeGroupEvent,
          );

          final mergeQueueGuard = checkRuns.firstWhere(
            (c) => c.name == Config.kMergeQueueLockName,
          );
          final linuxCheckRun = checkRuns.firstWhere(
            (c) => c.name == 'Linux engine_build',
          );
          final macCheckRun = checkRuns.firstWhere(
            (c) => c.name == 'Mac engine_build',
          );

          // 1. First engine build completes: ciStaging has 1 remaining, Merge Queue Guard stays open.
          final linuxCompleted = PresubmitCompletedJob.fromBuild(
            generateBbv2Build(
              Int64(101),
              name: 'Linux engine_build',
              status: bbv2.Status.SUCCESS,
              tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
            ),
            PresubmitUserData(
              commit: CommitRef(
                slug: Config.flutterSlug,
                sha: sha,
                branch: branch,
              ),
              checkRunId: linuxCheckRun.id,
              checkSuiteId: linuxCheckRun.checkSuiteId,
            ),
          );

          expect(
            await completionService.processBuildCompleted(linuxCompleted),
            isFalse,
          );
          verifyNever(
            mockGithubChecksUtil.updateCheckRun(
              any,
              Config.flutterSlug,
              mergeQueueGuard,
              status: anyNamed('status'),
              conclusion: anyNamed('conclusion'),
              output: anyNamed('output'),
            ),
          );

          // 2. Second engine build completes: ciStaging reaches 0 remaining and Merge Queue Guard is unlocked.
          final macCompleted = PresubmitCompletedJob.fromBuild(
            generateBbv2Build(
              Int64(102),
              name: 'Mac engine_build',
              status: bbv2.Status.SUCCESS,
              tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
            ),
            PresubmitUserData(
              commit: CommitRef(
                slug: Config.flutterSlug,
                sha: sha,
                branch: branch,
              ),
              checkRunId: macCheckRun.id,
              checkSuiteId: macCheckRun.checkSuiteId,
            ),
          );

          expect(
            await completionService.processBuildCompleted(macCompleted),
            isTrue,
          );
          verify(
            mockGithubChecksUtil.updateCheckRun(
              any,
              Config.flutterSlug,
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
              isCiStaging
                  .hasSha(sha)
                  .hasStage(CiStage.fusionEngineBuild)
                  .hasRemaining(0)
                  .hasFailed(0)
                  .hasCheckRuns({
                    'Linux engine_build': TaskConclusion.success,
                    'Mac engine_build': TaskConclusion.success,
                  }),
            ]),
          );
          expect(
            await firestore.query(PresubmitGuard.collectionId, {}),
            isEmpty,
          );
          expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);
        },
      );

      test(
        'fails merge queue guard when an engine build fails in ciStaging without using presubmit_guards or presubmit_jobs',
        () async {
          ciYamlFetcher.setCiYamlFrom(singleCiYaml, engine: fusionDualCiYaml);
          final pubsub = FakePubSub();
          final buildBucketClient = FakeBuildBucketClient(
            listBuildersResponse: Future.value(
              bbv2.ListBuildersResponse(
                builders: [
                  bbv2.BuilderItem(
                    id: bbv2.BuilderID(
                      bucket: 'prod',
                      project: 'flutter',
                      builder: 'Linux engine_build',
                    ),
                  ),
                  bbv2.BuilderItem(
                    id: bbv2.BuilderID(
                      bucket: 'prod',
                      project: 'flutter',
                      builder: 'Mac engine_build',
                    ),
                  ),
                ],
              ),
            ),
          );

          final checkRuns = <CheckRun>[];
          when(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              any,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).thenAnswer((inv) async {
            final slug = inv.positionalArguments[1] as RepositorySlug;
            final sha = inv.positionalArguments[2] as String;
            final name = inv.positionalArguments[3] as String?;
            checkRuns.add(
              createGithubCheckRun(
                id: checkRuns.length + 1,
                owner: slug.owner,
                repo: slug.name,
                sha: sha,
                name: name,
              ),
            );
            return checkRuns.last;
          });

          final testConfig = FakeConfig(
            githubService: MockGithubService(),
            githubClient: MockGitHub(),
            postsubmitSupportedReposValue: {Config.flutterSlug},
            dynamicConfig: DynamicConfig.fromJson({
              'contentAwareHashing': {'waitOnContentHash': false},
            }),
          );
          final luci = FakeLuciBuildService(
            config: testConfig,
            firestore: firestore,
            buildBucketClient: buildBucketClient,
            githubChecksUtil: mockGithubChecksUtil,
            pubsub: pubsub,
          );

          final githubChecksService = GithubChecksService(
            testConfig,
            githubChecksUtil: mockGithubChecksUtil,
          );
          scheduler = Scheduler(
            githubService: testConfig.githubService ?? FakeGithubService(),
            cache: cache,
            config: testConfig,
            githubChecksService: githubChecksService,
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luci,
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );
          final completionService = PresubmitBuildCompletionService(
            config: testConfig,
            firestore: firestore,
            githubChecksService: githubChecksService,
            contentAwareHash: fakeContentAwareHash,
            scheduler: scheduler,
          );

          const sha = 'c9affbbb12aa40cb3afbe94b9ea6b119a256bebf';
          const branch =
              'gh-readonly-queue/main/pr-15-c9affbbb12aa40cb3afbe94b9ea6b119a256bebf';

          final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
            json.decode(
                  generateMergeGroupEventString(
                    repository: 'flutter/flutter',
                    action: 'checks_requested',
                    message: 'Implement an amazing feature',
                  ),
                )
                as Map<String, Object?>,
          );

          await scheduler.handleMergeGroupEvent(
            mergeGroupEvent: mergeGroupEvent,
          );

          final linuxCheckRun = checkRuns.firstWhere(
            (c) => c.name == 'Linux engine_build',
          );
          final macCheckRun = checkRuns.firstWhere(
            (c) => c.name == 'Mac engine_build',
          );

          // 1. Linux engine_build fails
          final linuxFailed = PresubmitCompletedJob.fromBuild(
            generateBbv2Build(
              Int64(101),
              name: 'Linux engine_build',
              status: bbv2.Status.FAILURE,
              tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
            ),
            PresubmitUserData(
              commit: CommitRef(
                slug: Config.flutterSlug,
                sha: sha,
                branch: branch,
              ),
              checkRunId: linuxCheckRun.id,
              checkSuiteId: linuxCheckRun.checkSuiteId,
            ),
          );
          expect(
            await completionService.processBuildCompleted(linuxFailed),
            isTrue,
          );

          verify(
            mockGithubChecksUtil.updateCheckRun(
              any,
              Config.flutterSlug,
              argThat(
                isA<CheckRun>().having(
                  (c) => c.name,
                  'name',
                  Config.kMergeQueueLockName,
                ),
              ),
              status: CheckRunStatus.completed,
              conclusion: CheckRunConclusion.failure,
              output: anyNamed('output'),
            ),
          ).called(1);

          // 2. Mac engine_build succeeds -> stage finishes with 1 failed check
          final macSucceeded = PresubmitCompletedJob.fromBuild(
            generateBbv2Build(
              Int64(102),
              name: 'Mac engine_build',
              status: bbv2.Status.SUCCESS,
              tags: [bbv2.StringPair(key: 'current_attempt', value: '1')],
            ),
            PresubmitUserData(
              commit: CommitRef(
                slug: Config.flutterSlug,
                sha: sha,
                branch: branch,
              ),
              checkRunId: macCheckRun.id,
              checkSuiteId: macCheckRun.checkSuiteId,
            ),
          );
          expect(
            await completionService.processBuildCompleted(macSucceeded),
            isTrue,
          );

          verify(
            mockGithubChecksUtil.updateCheckRun(
              any,
              Config.flutterSlug,
              argThat(
                isA<CheckRun>().having(
                  (c) => c.name,
                  'name',
                  Config.kMergeQueueLockName,
                ),
              ),
              status: CheckRunStatus.completed,
              conclusion: CheckRunConclusion.failure,
              output: anyNamed('output'),
            ),
          ).called(1);

          expect(
            firestore,
            existsInStorage(CiStaging.metadata, [
              isCiStaging
                  .hasSha(sha)
                  .hasStage(CiStage.fusionEngineBuild)
                  .hasRemaining(0)
                  .hasFailed(1)
                  .hasCheckRuns({
                    'Linux engine_build': TaskConclusion.failure,
                    'Mac engine_build': TaskConclusion.success,
                  }),
            ]),
          );
          expect(
            await firestore.query(PresubmitGuard.collectionId, {}),
            isEmpty,
          );
          expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);
        },
      );

      test(
        'unlocks merge queue guard immediately for non-fusion repos without creating ciStaging or presubmit_guards/presubmit_jobs',
        () async {
          final luci = MockLuciBuildService();
          final checkRuns = <CheckRun>[];
          when(
            mockGithubChecksUtil.createCheckRun(
              any,
              any,
              any,
              any,
              output: anyNamed('output'),
              conclusion: anyNamed('conclusion'),
              detailsUrl: anyNamed('detailsUrl'),
            ),
          ).thenAnswer((inv) async {
            final slug = inv.positionalArguments[1] as RepositorySlug;
            final sha = inv.positionalArguments[2] as String;
            final name = inv.positionalArguments[3] as String?;
            checkRuns.add(
              createGithubCheckRun(
                id: checkRuns.length + 1,
                owner: slug.owner,
                repo: slug.name,
                sha: sha,
                name: name,
              ),
            );
            return checkRuns.last;
          });

          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: FakeConfig(
              githubService: MockGithubService(),
              githubClient: MockGitHub(),
              dynamicConfig: DynamicConfig.fromJson({
                'contentAwareHashing': {'waitOnContentHash': false},
              }),
            ),
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luci,
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );

          final mergeGroupEvent = cocoon_checks.MergeGroupEvent.fromJson(
            json.decode(
                  generateMergeGroupEventString(
                    repository: 'flutter/packages',
                    action: 'checks_requested',
                    message: 'Implement an amazing feature',
                  ),
                )
                as Map<String, Object?>,
          );

          await scheduler.handleMergeGroupEvent(
            mergeGroupEvent: mergeGroupEvent,
          );

          expect(checkRuns.map((c) => c.name), [
            Config.kMergeQueueLockName,
            Config.kDashboardCheckName,
          ]);
          final mergeQueueGuard = checkRuns.firstWhere(
            (c) => c.name == Config.kMergeQueueLockName,
          );
          verify(
            mockGithubChecksUtil.updateCheckRun(
              any,
              Config.packagesSlug,
              mergeQueueGuard,
              status: CheckRunStatus.completed,
              conclusion: CheckRunConclusion.success,
              output: anyNamed('output'),
            ),
          ).called(1);
          verifyNever(
            luci.scheduleMergeGroupBuilds(
              targets: anyNamed('targets'),
              commit: anyNamed('commit'),
            ),
          );
          expect(firestore, existsInStorage(CiStaging.metadata, isEmpty));
          expect(
            await firestore.query(PresubmitGuard.collectionId, {}),
            isEmpty,
          );
          expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);
        },
      );

      test(
        'cancels builds when merge group is destroyed without creating ciStaging or presubmit_guards/presubmit_jobs',
        () async {
          final luci = MockLuciBuildService();
          scheduler = Scheduler(
            githubService: config.githubService ?? FakeGithubService(),
            cache: cache,
            config: config,
            githubChecksService: GithubChecksService(
              config,
              githubChecksUtil: mockGithubChecksUtil,
            ),
            getFilesChanged: getFilesChanged,
            ciYamlFetcher: ciYamlFetcher,
            luciBuildService: luci,
            contentAwareHash: fakeContentAwareHash,
            firestore: firestore,
            bigQuery: bigQuery,
          );

          await scheduler.cancelDestroyedMergeGroupTargets(
            headSha: 'c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
          );

          verify(
            luci.cancelBuildsBySha(
              sha: 'c9affbbb12aa40cb3afbe94b9ea6b119a256bebf',
              reason: anyNamed('reason'),
            ),
          ).called(1);
          expect(firestore, existsInStorage(CiStaging.metadata, isEmpty));
          expect(
            await firestore.query(PresubmitGuard.collectionId, {}),
            isEmpty,
          );
          expect(await firestore.query(PresubmitJob.collectionId, {}), isEmpty);
        },
      );
    });

    group('framework-only PR optimization', () {
      late MockGithubService mockGithubService;
      late _CapturingFakeLuciBuildService fakeLuciBuildService;

      setUp(() {
        mockGithubService = MockGithubService();
        when(
          mockGithubService.getCheckRunsFiltered(
            slug: anyNamed('slug'),
            ref: anyNamed('ref'),
            checkName: anyNamed('checkName'),
            status: anyNamed('status'),
            filter: anyNamed('filter'),
          ),
        ).thenAnswer((_) async => []);
        fakeLuciBuildService = _CapturingFakeLuciBuildService();
        ciYamlFetcher.setCiYamlFrom(
          singleCiYamlWithLinuxAnalyze,
          engine: fusionCiYaml,
        );

        final fakeConfig = FakeConfig(
          githubService: mockGithubService,
          githubClient: MockGitHub(),
          maxFilesChangedForSkippingEnginePhaseValue: 29,
          dynamicConfig: DynamicConfig(),
        );
        scheduler = Scheduler(
          githubService: fakeConfig.githubService ?? FakeGithubService(),
          cache: cache,
          config: fakeConfig,
          githubChecksService: GithubChecksService(
            fakeConfig,
            githubChecksUtil: mockGithubChecksUtil,
          ),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          luciBuildService: fakeLuciBuildService,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );
      });

      test('still runs engine builds (DEPS)', () async {
        getFilesChanged.cannedFiles = [
          'DEPS',
          'packages/flutter/lib/material.dart',
        ];
        final pullRequest = generatePullRequest(authorLogin: 'joe-flutter');

        await scheduler.triggerPresubmitTargets(pullRequest: pullRequest);
        expect(fakeLuciBuildService.scheduledTryBuilds.map((t) => t.name), [
          'Linux engine_build',
        ], reason: 'Should still run engine phase');
      });

      test('still runs engine builds (engine/**)', () async {
        getFilesChanged.cannedFiles = [
          'engine/src/flutter/BUILD.gn',
          'packages/flutter/lib/material.dart',
        ];
        final pullRequest = generatePullRequest(authorLogin: 'joe-flutter');

        await scheduler.triggerPresubmitTargets(pullRequest: pullRequest);
        expect(fakeLuciBuildService.scheduledTryBuilds.map((t) => t.name), [
          'Linux engine_build',
        ], reason: 'Should still run engine phase');
      });

      test(
        'still runs engine builds (>X files in changedFilesCount)',
        () async {
          getFilesChanged.cannedFiles = [
            // Not read by the optimizer, which bails out on changedFilesCount.
          ];

          final pullRequest = generatePullRequest(
            authorLogin: 'joe-flutter',
            // Well above the limit of 29 that setUp gives the scheduler.
            changedFilesCount: 1000,
          );

          await scheduler.triggerPresubmitTargets(pullRequest: pullRequest);
          expect(fakeLuciBuildService.scheduledTryBuilds.map((t) => t.name), [
            'Linux engine_build',
          ], reason: 'Should still run engine phase');
        },
      );

      test('skips engine builds', () async {
        getFilesChanged.cannedFiles = ['packages/flutter/lib/material.dart'];
        final pullRequest = generatePullRequest();

        await scheduler.triggerPresubmitTargets(pullRequest: pullRequest);
        expect(
          fakeLuciBuildService.engineArtifacts,
          EngineArtifacts.usingExistingEngine(
            commitSha: pullRequest.base!.sha!,
          ),
          reason: 'Should use the base ref for the engine artifacts',
        );
        expect(fakeLuciBuildService.scheduledTryBuilds.map((t) => t.name), [
          'Linux A',
          'Linux analyze',
        ], reason: 'Should skip Linux engine_build');

        final guards = await firestore.query(PresubmitGuard.collectionId, {});
        final engineGuard = guards
            .map(PresubmitGuard.fromDocument)
            .firstWhere((g) => g.stage == CiStage.fusionEngineBuild);
        expect(engineGuard.jobs, isEmpty);
        final testsGuard = guards
            .map(PresubmitGuard.fromDocument)
            .firstWhere((g) => g.stage == CiStage.fusionTests);
        expect(testsGuard.jobs, {
          'Linux A': TaskStatus.waitingForBackfill,
          'Linux analyze': TaskStatus.waitingForBackfill,
        });
      });

      // Regression test for https://github.com/flutter/flutter/issues/167124.
      test('skips all tests except "Linux analyze"', () async {
        getFilesChanged.cannedFiles = ['CHANGELOG.md'];
        final pullRequest = generatePullRequest();

        await scheduler.triggerPresubmitTargets(pullRequest: pullRequest);
        expect(
          fakeLuciBuildService.engineArtifacts,
          EngineArtifacts.usingExistingEngine(
            commitSha: pullRequest.base!.sha!,
          ),
          reason: 'Should use the base ref for the engine artifacts',
        );
        expect(fakeLuciBuildService.scheduledTryBuilds.map((t) => t.name), [
          'Linux analyze',
        ], reason: 'Only scheduled a special-cased build');
      });
    });

    group('findPullRequest', () {
      test('findPullRequestCached finds in Firestore', () async {
        final pr = generatePullRequest(id: 1234, number: 5678, headSha: 'abc');
        await PrCheckRuns.initializeDocument(
          firestoreService: firestore,
          pullRequest: pr,
          checks: [generateCheckRun(1, name: 'Linux A')],
        );

        final result = await scheduler.findPullRequestCached(
          1,
          'Linux A',
          Config.flutterSlug,
          'abc',
          1,
        );
        expect(result!.id, 1234);
      });

      test('findPullRequestCached finds in GitHub as fallback', () async {
        final pr = generatePullRequest(id: 1234, number: 5678, headSha: 'abc');
        final mockGithubChecksService = MockGithubChecksService();
        when(
          mockGithubChecksService.findMatchingPullRequest(any, any, any),
        ).thenAnswer((_) async => pr);

        scheduler = Scheduler(
          githubService: config.githubService ?? FakeGithubService(),
          cache: cache,
          config: config,
          githubChecksService: mockGithubChecksService,
          luciBuildService: MockLuciBuildService(),
          getFilesChanged: getFilesChanged,
          ciYamlFetcher: ciYamlFetcher,
          contentAwareHash: fakeContentAwareHash,
          firestore: firestore,
          bigQuery: bigQuery,
        );

        final result = await scheduler.findPullRequestCached(
          1,
          'Linux A',
          Config.flutterSlug,
          'abc',
          1,
        );
        expect(result!.id, 1234);
      });
    });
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
    scheduledTryBuilds = targets;
    this.engineArtifacts = engineArtifacts;
    this.pullRequest = pullRequest;
    this.dashboardChecks = dashboardChecks;
    this.mergeQueueGuard = mergeQueueGuard;
    this.stage = stage;
    return targets;
  }

  @override
  Future<void> cancelBuilds({
    required PullRequest pullRequest,
    required String reason,
  }) async {}

  @override
  Future<Iterable<bbv2.Build>> getTryBuildsBySha({
    required String sha,
    String? builderName,
  }) async => [];
}

final class _InterceptingFirestoreService extends Fake
    with FirestoreQueries
    implements FirestoreService {
  _InterceptingFirestoreService(
    this._delegate, {
    this.onBeginTransaction,
    this.onCommit,
    this.onRollback,
    this.onQueryTasks,
  });

  final FakeFirestoreService _delegate;
  final void Function()? onBeginTransaction;
  final Future<CommitResponse> Function(Transaction, List<Write>)? onCommit;
  final Future<void> Function(Transaction)? onRollback;
  final Future<void> Function()? onQueryTasks;

  final List<String> queriedTaskNames = <String>[];
  final List<Transaction> begunTransactions = <Transaction>[];
  final List<({String name, Transaction? transaction})> getDocumentOrNullCalls =
      <({String name, Transaction? transaction})>[];
  int commitCalls = 0;
  int rollbackCalls = 0;

  @override
  Future<Document?> getDocumentOrNull(String name, {Transaction? transaction}) {
    getDocumentOrNullCalls.add((name: name, transaction: transaction));
    return _delegate.getDocumentOrNull(name, transaction: transaction);
  }

  @override
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    Transaction? transaction,
  }) async {
    if (collectionId == fs.kTaskCollectionId) {
      if (filterMap['${fs.Task.fieldName} ='] case final String taskName) {
        queriedTaskNames.add(taskName);
      }
      if (onQueryTasks != null) {
        await onQueryTasks!();
      }
    }
    return _delegate.query(
      collectionId,
      filterMap,
      limit: limit,
      orderMap: orderMap,
      compositeFilterOp: compositeFilterOp,
      transaction: transaction,
    );
  }

  @override
  Future<Transaction> beginTransaction() async {
    onBeginTransaction?.call();
    final transaction = await _delegate.beginTransaction();
    begunTransactions.add(transaction);
    return transaction;
  }

  @override
  Future<CommitResponse> commit(
    Transaction transaction,
    List<Write> writes,
  ) async {
    commitCalls++;
    if (onCommit != null) {
      return onCommit!(transaction, writes);
    }
    return _delegate.commit(transaction, writes);
  }

  @override
  Future<void> rollback(Transaction transaction) async {
    rollbackCalls++;
    if (onRollback != null) {
      return onRollback!(transaction);
    }
    return _delegate.rollback(transaction);
  }
}

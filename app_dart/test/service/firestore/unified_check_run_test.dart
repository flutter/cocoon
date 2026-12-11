// Copyright 2025 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/common/presubmit_completed_check.dart';
import 'package:cocoon_service/src/model/common/presubmit_guard_conclusion.dart';
import 'package:cocoon_service/src/model/common/presubmit_job_state.dart';
import 'package:cocoon_service/src/model/firestore/base.dart';
import 'package:cocoon_service/src/model/firestore/presubmit_guard.dart';
import 'package:cocoon_service/src/model/firestore/presubmit_job.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/firestore/unified_check_run.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  late FakeConfig config;
  late FakeFirestoreService firestoreService;

  setUp(() {
    config = FakeConfig();
    firestoreService = FakeFirestoreService();
  });

  group('UnifiedCheckRun', () {
    final slug = RepositorySlug('flutter', 'flutter');
    final checkRun = CheckRun.fromJson({
      'id': 123,
      'name': 'check_run',
      'head_sha': 'context_sha',
      'started_at': DateTime.now().toIso8601String(),
      'check_suite': {'id': 456},
    });
    final pullRequest = generatePullRequest(
      id: 789,
      authorLogin: 'dash',
      number: 1,
    );
    const sha = 'sha';

    group('initializeCiStagingDocument', () {
      test('creates PresubmitGuard and jobs for a pull request', () async {
        config.dynamicConfig = DynamicConfig();

        await UnifiedCheckRun.initializeCiStagingDocument(
          firestoreService: firestoreService,
          slug: slug,
          sha: sha,
          stage: CiStage.fusionEngineBuild,
          tasks: ['linux', 'mac'],
          config: config,
          pullRequest: pullRequest,
          dashboardChecks: checkRun,
        );

        final guardId = PresubmitGuard.documentIdFor(
          slug: slug,
          prNum: 1,
          checkRunId: 123,
          stage: CiStage.fusionEngineBuild,
        );
        final guardDoc = await firestoreService.getDocument(
          'projects/flutter-dashboard/databases/cocoon/documents/presubmit_guards/${guardId.documentId}',
        );
        expect(guardDoc.name, endsWith(guardId.documentId));

        final checkId = PresubmitJob.documentIdFor(
          slug: slug,
          checkRunId: 123,
          jobName: 'linux',
          attemptNumber: 1,
        );
        final checkDoc = await firestoreService.getDocument(
          'projects/flutter-dashboard/databases/cocoon/documents/presubmit_jobs/${checkId.documentId}',
        );
        expect(checkDoc.name, endsWith(checkId.documentId));
      });

      test(
        'creates PresubmitGuard using mergeQueueGuard when dashboardChecks is null',
        () async {
          config.dynamicConfig = DynamicConfig();
          final mergeQueueGuard = CheckRun.fromJson({
            'id': 234,
            'name': 'Merge Queue Guard',
            'head_sha': sha,
            'started_at': DateTime.now().toIso8601String(),
            'check_suite': {'id': 456},
          });

          await UnifiedCheckRun.initializeCiStagingDocument(
            firestoreService: firestoreService,
            slug: slug,
            sha: sha,
            stage: CiStage.fusionEngineBuild,
            tasks: ['linux', 'mac'],
            config: config,
            pullRequest: pullRequest,
            mergeQueueGuard: mergeQueueGuard,
          );

          final guardId = PresubmitGuard.documentIdFor(
            slug: slug,
            prNum: 1,
            checkRunId: mergeQueueGuard.id!,
            stage: CiStage.fusionEngineBuild,
          );
          final guardDoc = await firestoreService.getDocument(
            'projects/flutter-dashboard/databases/cocoon/documents/presubmit_guards/${guardId.documentId}',
          );
          final guard = PresubmitGuard.fromDocument(guardDoc);
          expect(guard.hasLegacyCheckRunGuard, isFalse);
          expect(guard.checkRun.id, mergeQueueGuard.id);
          expect(guard.checkRunGuard, isNull);

          final checkId = PresubmitJob.documentIdFor(
            slug: slug,
            checkRunId: mergeQueueGuard.id!,
            jobName: 'linux',
            attemptNumber: 1,
          );
          final checkDoc = await firestoreService.getDocument(
            'projects/flutter-dashboard/databases/cocoon/documents/presubmit_jobs/${checkId.documentId}',
          );
          expect(checkDoc.name, endsWith(checkId.documentId));
        },
      );

      test(
        'preserves legacy check_run_guard when dashboardChecks is provided',
        () async {
          config.dynamicConfig = DynamicConfig();
          final dashboardCheckRun = CheckRun.fromJson({
            'id': 321,
            'name': 'Dashboard Checks',
            'head_sha': sha,
            'started_at': DateTime.now().toIso8601String(),
            'check_suite': {'id': 456},
          });

          await UnifiedCheckRun.initializeCiStagingDocument(
            firestoreService: firestoreService,
            slug: slug,
            sha: sha,
            stage: CiStage.fusionTests,
            tasks: ['linux'],
            config: config,
            pullRequest: pullRequest,
            dashboardChecks: dashboardCheckRun,
            mergeQueueGuard: checkRun,
          );

          final guardId = PresubmitGuard.documentIdFor(
            slug: slug,
            prNum: 1,
            checkRunId: dashboardCheckRun.id!,
            stage: CiStage.fusionTests,
          );
          final guardDoc = await firestoreService.getDocument(
            'projects/flutter-dashboard/databases/cocoon/documents/presubmit_guards/${guardId.documentId}',
          );
          final guard = PresubmitGuard.fromDocument(guardDoc);
          expect(guard.hasLegacyCheckRunGuard, isTrue);
          expect(guard.checkRun.id, dashboardCheckRun.id);
          expect(guard.checkRunGuard?.id, checkRun.id);

          final checkId = PresubmitJob.documentIdFor(
            slug: slug,
            checkRunId: dashboardCheckRun.id!,
            jobName: 'linux',
            attemptNumber: 1,
          );
          final checkDoc = await firestoreService.getDocument(
            'projects/flutter-dashboard/databases/cocoon/documents/presubmit_jobs/${checkId.documentId}',
          );
          expect(checkDoc.name, endsWith(checkId.documentId));
        },
      );
    });

    group('markConclusion', () {
      late PresubmitGuardId guardId;

      setUp(() async {
        guardId = PresubmitGuardId(
          slug: slug,
          prNum: 1,
          checkRunId: 123,
          stage: CiStage.fusionEngineBuild,
        );

        // Initialize documents
        final guard = PresubmitGuard(
          checkRun: checkRun,
          headSha: sha,
          slug: slug,
          prNum: 1,
          stage: CiStage.fusionEngineBuild,
          creationTime: 1000,
          author: 'dash',
          jobs: {
            for (final task in ['linux', 'mac'])
              task: TaskStatus.waitingForBackfill,
          },
        );

        final check1 = PresubmitJob.init(
          slug: slug,
          jobName: 'linux',
          checkRunId: guardId.checkRunId,
          creationTime: 1000,
        );
        final check2 = PresubmitJob.init(
          slug: slug,
          jobName: 'mac',
          checkRunId: guardId.checkRunId,
          creationTime: 1000,
        );

        await firestoreService.writeViaTransaction(
          documentsToWrites([
            Document(name: guard.name, fields: guard.fields),
            Document(name: check1.name, fields: check1.fields),
            Document(name: check2.name, fields: check2.fields),
          ], exists: false),
        );
      });

      test('updates check status and remaining count on success', () async {
        final state = const PresubmitJobState(
          jobName: 'linux',
          status: TaskStatus.succeeded,
          attemptNumber: 1,
          startTime: 2000,
          endTime: 3000,
          buildNumber: 456,
          buildId: Int64.MAX_VALUE,
        );

        final result = await UnifiedCheckRun.markConclusion(
          firestoreService: firestoreService,
          guardId: guardId,
          state: state,
        );

        expect(result.result, PresubmitGuardConclusionResult.ok);
        expect(result.remaining, 1);
        expect(result.failed, 0);

        final checkDoc = await PresubmitJob.fromFirestore(
          firestoreService,
          PresubmitJobId(
            slug: slug,
            checkRunId: 123,
            jobName: 'linux',
            attemptNumber: 1,
          ),
        );
        expect(checkDoc.status, TaskStatus.succeeded);
        expect(checkDoc.endTime, 3000);
        expect(checkDoc.buildNumber, 456);
        expect(checkDoc.buildId, Int64.MAX_VALUE);
      });

      test(
        'update all check status to succeeded lead to complete guard',
        () async {
          final result1 = await UnifiedCheckRun.markConclusion(
            firestoreService: firestoreService,
            guardId: guardId,
            state: const PresubmitJobState(
              jobName: 'linux',
              status: TaskStatus.succeeded,
              attemptNumber: 1,
              startTime: 2000,
              endTime: 3000,
            ),
          );

          expect(result1.remaining, 1);
          expect(result1.failed, 0);
          expect(result1.isOk, true);
          expect(result1.isSucceeded, false);
          expect(result1.isPending, true);

          final result2 = await UnifiedCheckRun.markConclusion(
            firestoreService: firestoreService,
            guardId: guardId,
            state: const PresubmitJobState(
              jobName: 'mac',
              status: TaskStatus.succeeded,
              attemptNumber: 1,
              startTime: 2000,
              endTime: 3000,
            ),
          );

          expect(result2.remaining, 0);
          expect(result2.failed, 0);
          expect(result2.isOk, true);
          expect(result2.isSucceeded, true);
          expect(result2.isPending, false);

          final checkDoc = await PresubmitJob.fromFirestore(
            firestoreService,
            PresubmitJobId(
              slug: slug,
              checkRunId: 123,
              jobName: 'linux',
              attemptNumber: 1,
            ),
          );
          expect(checkDoc.status, TaskStatus.succeeded);
          expect(checkDoc.endTime, 3000);
        },
      );

      test('updates check status and failed count on failure', () async {
        final state = const PresubmitJobState(
          jobName: 'linux',
          status: TaskStatus.failed,
          attemptNumber: 1,
          startTime: 2000,
          endTime: 3000,
        );

        final result = await UnifiedCheckRun.markConclusion(
          firestoreService: firestoreService,
          guardId: guardId,
          state: state,
        );

        expect(result.result, PresubmitGuardConclusionResult.ok);
        expect(result.remaining, 1);
        expect(result.failed, 1);
        expect(result.failedCountChanged, isTrue);
        expect(result.failedJobNames, ['linux']);

        // Subsequent non-failing update does not change failed count.
        final result2 = await UnifiedCheckRun.markConclusion(
          firestoreService: firestoreService,
          guardId: guardId,
          state: const PresubmitJobState(
            jobName: 'mac',
            status: TaskStatus.succeeded,
            attemptNumber: 1,
            startTime: 2000,
            endTime: 3000,
          ),
        );

        expect(result2.result, PresubmitGuardConclusionResult.ok);
        expect(result2.remaining, 0);
        expect(result2.failed, 1);
        expect(result2.failedCountChanged, isFalse);
        expect(result2.failedJobNames, ['linux']);
      });

      test('handles missing check gracefully', () async {
        final state = const PresubmitJobState(
          jobName: 'windows', // Missing
          status: TaskStatus.succeeded,
          attemptNumber: 1,
        );

        final result = await UnifiedCheckRun.markConclusion(
          firestoreService: firestoreService,
          guardId: guardId,
          state: state,
        );

        expect(result.result, PresubmitGuardConclusionResult.missing);
      });
      test('updates check status and build number on inProgress', () async {
        final state = const PresubmitJobState(
          jobName: 'linux',
          status: TaskStatus.inProgress,
          attemptNumber: 1,
          startTime: 2000,
          buildNumber: 456,
          buildId: Int64.MAX_VALUE,
        );

        final result = await UnifiedCheckRun.markConclusion(
          firestoreService: firestoreService,
          guardId: guardId,
          state: state,
        );

        expect(result.result, PresubmitGuardConclusionResult.ok);

        final checkDoc = await PresubmitJob.fromFirestore(
          firestoreService,
          PresubmitJobId(
            slug: slug,
            checkRunId: 123,
            jobName: 'linux',
            attemptNumber: 1,
          ),
        );
        expect(checkDoc.status, TaskStatus.inProgress);
        expect(checkDoc.startTime, 2000);
        expect(checkDoc.buildNumber, 456);
        expect(checkDoc.buildId, Int64.MAX_VALUE);
      });

      test(
        'returns both dashboardChecks and mergeQueueGuard for legacy guards with check_run_guard',
        () async {
          final legacyDashboardCheckRun = CheckRun.fromJson({
            'id': 900,
            'name': 'Dashboard Checks',
            'head_sha': sha,
            'started_at': DateTime.now().toIso8601String(),
            'check_suite': {'id': 456},
          });
          final legacyMergeQueueGuard = CheckRun.fromJson({
            'id': 901,
            'name': 'Merge Queue Guard',
            'head_sha': sha,
            'started_at': DateTime.now().toIso8601String(),
            'check_suite': {'id': 456},
          });
          final legacyGuardId = PresubmitGuardId(
            slug: slug,
            prNum: 2,
            checkRunId: legacyDashboardCheckRun.id!,
            stage: CiStage.genericTests,
          );
          final legacyGuard = PresubmitGuard(
            checkRun: legacyDashboardCheckRun,
            checkRunGuard: legacyMergeQueueGuard,
            headSha: sha,
            slug: slug,
            prNum: 2,
            stage: CiStage.genericTests,
            creationTime: 1000,
            author: 'dash',
            jobs: {'linux': TaskStatus.waitingForBackfill},
          );
          final legacyDashboardJson = json.encode(
            legacyDashboardCheckRun.toJson(),
          );
          final legacyGuardJson = json.encode(legacyMergeQueueGuard.toJson());
          final legacyJob = PresubmitJob.init(
            slug: slug,
            jobName: 'linux',
            checkRunId: legacyGuardId.checkRunId,
            creationTime: 1000,
          );
          firestoreService.putDocument(legacyGuard);
          firestoreService.putDocument(legacyJob);

          // Missing job returns both legacy Dashboard Checks and Merge Queue Guard.
          final missingResult = await UnifiedCheckRun.markConclusion(
            firestoreService: firestoreService,
            guardId: legacyGuardId,
            state: const PresubmitJobState(
              jobName: 'missing',
              status: TaskStatus.succeeded,
              attemptNumber: 1,
            ),
          );
          expect(missingResult.result, PresubmitGuardConclusionResult.missing);
          expect(missingResult.dashboardChecks, legacyDashboardJson);
          expect(missingResult.mergeQueueGuard, legacyGuardJson);

          // Successful transition returns both legacy Dashboard Checks and Merge Queue Guard.
          final okResult = await UnifiedCheckRun.markConclusion(
            firestoreService: firestoreService,
            guardId: legacyGuardId,
            state: const PresubmitJobState(
              jobName: 'linux',
              status: TaskStatus.succeeded,
              attemptNumber: 1,
              startTime: 2000,
              endTime: 3000,
            ),
          );
          expect(okResult.result, PresubmitGuardConclusionResult.ok);
          expect(okResult.dashboardChecks, legacyDashboardJson);
          expect(okResult.mergeQueueGuard, legacyGuardJson);
        },
      );

      test(
        'returns dashboardChecks and null mergeQueueGuard for legacy Dashboard Checks-only guard',
        () async {
          final legacyDashboardCheckRun = CheckRun.fromJson({
            'id': 910,
            'name': 'Dashboard Checks',
            'head_sha': sha,
            'started_at': DateTime.now().toIso8601String(),
            'check_suite': {'id': 456},
          });
          final legacyGuardId = PresubmitGuardId(
            slug: slug,
            prNum: 3,
            checkRunId: legacyDashboardCheckRun.id!,
            stage: CiStage.genericTests,
          );
          final legacyGuard = PresubmitGuard(
            checkRun: legacyDashboardCheckRun,
            headSha: sha,
            slug: slug,
            prNum: 3,
            stage: CiStage.genericTests,
            creationTime: 1000,
            author: 'dash',
            jobs: {'linux': TaskStatus.waitingForBackfill},
          );
          final legacyDashboardJson = json.encode(
            legacyDashboardCheckRun.toJson(),
          );
          final legacyJob = PresubmitJob.init(
            slug: slug,
            jobName: 'linux',
            checkRunId: legacyGuardId.checkRunId,
            creationTime: 1000,
          );
          firestoreService.putDocument(legacyGuard);
          firestoreService.putDocument(legacyJob);

          final missingResult = await UnifiedCheckRun.markConclusion(
            firestoreService: firestoreService,
            guardId: legacyGuardId,
            state: const PresubmitJobState(
              jobName: 'missing',
              status: TaskStatus.succeeded,
              attemptNumber: 1,
            ),
          );
          expect(missingResult.result, PresubmitGuardConclusionResult.missing);
          expect(missingResult.dashboardChecks, legacyDashboardJson);
          expect(missingResult.mergeQueueGuard, isNull);

          final okResult = await UnifiedCheckRun.markConclusion(
            firestoreService: firestoreService,
            guardId: legacyGuardId,
            state: const PresubmitJobState(
              jobName: 'linux',
              status: TaskStatus.succeeded,
              attemptNumber: 1,
              startTime: 2000,
              endTime: 3000,
            ),
          );
          expect(okResult.result, PresubmitGuardConclusionResult.ok);
          expect(okResult.dashboardChecks, legacyDashboardJson);
          expect(okResult.mergeQueueGuard, isNull);
        },
      );
    });
    group('reInitializeFailedJobs', () {
      late PresubmitGuardId fusionGuardId;

      setUp(() async {
        fusionGuardId = PresubmitGuardId(
          slug: slug,
          prNum: 1,
          checkRunId: 123,
          stage: CiStage.fusionTests,
        );

        // Initialize documents
        final guard = PresubmitGuard(
          checkRun: checkRun,
          headSha: sha,
          slug: slug,
          prNum: 1,
          stage: CiStage.fusionTests,
          creationTime: 1000,
          author: 'dash',
          jobs: {'linux': TaskStatus.failed, 'mac': TaskStatus.succeeded},
        );

        final check1 = PresubmitJob(
          slug: slug,
          jobName: 'linux',
          checkRunId: fusionGuardId.checkRunId,
          creationTime: 1000,
          status: TaskStatus.failed,
          attemptNumber: 1,
        );

        final check2 = PresubmitJob(
          slug: slug,
          jobName: 'mac',
          checkRunId: fusionGuardId.checkRunId,
          creationTime: 1000,
          status: TaskStatus.succeeded,
          attemptNumber: 1,
        );

        await firestoreService.writeViaTransaction(
          documentsToWrites([
            Document(name: guard.name, fields: guard.fields),
            Document(name: check1.name, fields: check1.fields),
            Document(name: check2.name, fields: check2.fields),
          ], exists: false),
        );
      });

      test('updates fusion failed checks and remaining count', () async {
        final result = await UnifiedCheckRun.reInitializeFailedJobs(
          firestoreService: firestoreService,
          slug: slug,
          prNum: pullRequest.number!,
          guardCheckRunId: 123,
        );
        expect(result, isNotNull);
        expect(result!.jobRetries, containsPair('linux', 2));
        expect(result.jobRetries.keys, isNot(contains('mac')));
        expect(result.stage, CiStage.fusionTests);

        final guardDoc = await firestoreService.getDocument(
          'projects/flutter-dashboard/databases/cocoon/documents/presubmit_guards/${fusionGuardId.documentId}',
        );
        final guard = PresubmitGuard.fromDocument(guardDoc);

        expect(guard.jobs['linux'], TaskStatus.waitingForBackfill);
        expect(guard.jobs['mac'], TaskStatus.succeeded);

        // Verify new check document created with incremented attempt number
        final checkDoc = await PresubmitJob.fromFirestore(
          firestoreService,
          PresubmitJobId(
            slug: slug,
            checkRunId: 123,
            jobName: 'linux',
            attemptNumber: 2,
          ),
        );
        expect(checkDoc.status, TaskStatus.waitingForBackfill);
        expect(checkDoc.attemptNumber, 2);
      });

      test('properly handle if engine and fusion guards are present', () async {
        final engineGuardId = PresubmitGuardId(
          slug: slug,
          prNum: 1,
          checkRunId: 123,
          stage: CiStage.fusionEngineBuild,
        );

        // Initialize documents
        final guard = PresubmitGuard(
          checkRun: checkRun,
          headSha: sha,
          slug: slug,
          prNum: 1,
          stage: CiStage.fusionEngineBuild,
          creationTime: 1000,
          author: 'dash',
          jobs: {'win': TaskStatus.succeeded, 'ios': TaskStatus.succeeded},
        );

        final check1 = PresubmitJob(
          slug: slug,
          jobName: 'win',
          checkRunId: engineGuardId.checkRunId,
          creationTime: 1000,
          status: TaskStatus.succeeded,
          attemptNumber: 1,
        );

        final check2 = PresubmitJob(
          slug: slug,
          jobName: 'ios',
          checkRunId: engineGuardId.checkRunId,
          creationTime: 1000,
          status: TaskStatus.succeeded,
          attemptNumber: 1,
        );

        await firestoreService.writeViaTransaction(
          documentsToWrites([
            Document(name: guard.name, fields: guard.fields),
            Document(name: check1.name, fields: check1.fields),
            Document(name: check2.name, fields: check2.fields),
          ], exists: false),
        );

        final result = await UnifiedCheckRun.reInitializeFailedJobs(
          firestoreService: firestoreService,
          slug: slug,
          prNum: pullRequest.number!,
          guardCheckRunId: 123,
        );
        expect(result, isNotNull);
        expect(result!.jobRetries, containsPair('linux', 2));
        expect(result.jobRetries.keys, isNot(contains('mac')));
        expect(result.stage, CiStage.fusionTests);

        final guardDoc = await firestoreService.getDocument(
          'projects/flutter-dashboard/databases/cocoon/documents/presubmit_guards/${fusionGuardId.documentId}',
        );
        final restartedGuard = PresubmitGuard.fromDocument(guardDoc);

        expect(restartedGuard.jobs['linux'], TaskStatus.waitingForBackfill);
        expect(restartedGuard.jobs['mac'], TaskStatus.succeeded);

        // Verify new check document created with incremented attempt number
        final checkDoc = await PresubmitJob.fromFirestore(
          firestoreService,
          PresubmitJobId(
            slug: slug,
            checkRunId: 123,
            jobName: 'linux',
            attemptNumber: 2,
          ),
        );
        expect(checkDoc.status, TaskStatus.waitingForBackfill);
        expect(checkDoc.attemptNumber, 2);
      });

      test('returns null when no failed checks', () async {
        // Update setup to have no failed checks
        final guardDoc = await firestoreService.getDocument(
          'projects/flutter-dashboard/databases/cocoon/documents/presubmit_guards/${fusionGuardId.documentId}',
        );
        final guard = PresubmitGuard.fromDocument(guardDoc);
        final builds = guard.jobs;
        builds['linux'] = TaskStatus.succeeded;
        guard.jobs = builds;
        await firestoreService.writeViaTransaction(
          documentsToWrites([guard], exists: true),
        );

        final result = await UnifiedCheckRun.reInitializeFailedJobs(
          firestoreService: firestoreService,
          slug: slug,
          prNum: pullRequest.number!,
          guardCheckRunId: 123,
        );
        expect(result, isNull);
      });
    });

    test('getLatestPresubmitGuardForCheckRun returns latest guard', () async {
      final sha = 'sha';
      final slug = RepositorySlug('flutter', 'flutter');
      final checkRun = CheckRun.fromJson(const {
        'id': 123,
        'name': 'check_run',
        'started_at': '2020-05-12T00:00:00.000Z',
        'check_suite': {'id': 456},
      });

      final guard1 = PresubmitGuard(
        checkRun: checkRun,
        headSha: sha,
        slug: slug,
        prNum: 1,
        stage: CiStage.fusionEngineBuild,
        creationTime: 1000,
        author: 'dash',
        jobs: {'linux': TaskStatus.succeeded},
      );

      final guard2 = PresubmitGuard(
        checkRun: checkRun,
        headSha: sha,
        slug: slug,
        prNum: 1,
        stage: CiStage.fusionTests,
        creationTime: 2000,
        author: 'dash',
        jobs: {'mac': TaskStatus.succeeded},
      );

      await firestoreService.writeViaTransaction(
        documentsToWrites([
          Document(name: guard2.name, fields: guard2.fields),
          Document(name: guard1.name, fields: guard1.fields),
        ], exists: false),
      );

      final guard = await UnifiedCheckRun.getLatestPresubmitGuardForCheckRun(
        firestoreService: firestoreService,
        checkRunId: 123,
      );

      expect(guard, isNotNull);
      expect(guard!.stage, CiStage.fusionTests);
      expect(guard.checkRunId, 123);
    });

    test('getLatestPresubmitGuardForPrNum returns latest guard', () async {
      final guard1 = generatePresubmitGuard(
        checkRun: generateCheckRun(1),
        headSha: 'abc',
        prNum: 5678,
        creationTime: 1000,
      );
      final guard2 = generatePresubmitGuard(
        checkRun: generateCheckRun(2),
        headSha: 'abc',
        prNum: 5678,
        creationTime: 2000,
      );

      firestoreService.putDocument(guard1);
      firestoreService.putDocument(guard2);

      final result = await UnifiedCheckRun.getLatestPresubmitGuardForPrNum(
        firestoreService: firestoreService,
        slug: slug,
        prNum: 5678,
      );
      expect(result!.checkRunId, 2);
    });

    test('getPresubmitJobDetails returns all attempts sorted', () async {
      final check1 = PresubmitJob(
        slug: slug,
        checkRunId: 1234,
        jobName: 'linux_test',
        status: TaskStatus.succeeded,
        attemptNumber: 1,
        creationTime: 100,
        startTime: 110,
        endTime: 120,
        summary: 'attempt 1',
      );
      final check2 = PresubmitJob(
        slug: slug,
        checkRunId: 1234,
        jobName: 'linux_test',
        status: TaskStatus.failed,
        attemptNumber: 2,
        creationTime: 200,
        startTime: 210,
        endTime: 220,
        summary: 'attempt 2',
      );
      await firestoreService.writeViaTransaction(
        documentsToWrites([check1, check2], exists: false),
      );

      final attempts = await UnifiedCheckRun.getPresubmitJobDetails(
        firestoreService: firestoreService,
        checkRunId: 1234,
        jobName: 'linux_test',
      );

      expect(attempts.length, 2);
      expect(attempts[0].attemptNumber, 2);
      expect(attempts[0].summary, 'attempt 2');
      expect(attempts[1].attemptNumber, 1);
      expect(attempts[1].summary, 'attempt 1');
    });

    test(
      'getLatestFailedJobs returns the jobs whose latest attempt failed',
      () async {
        PresubmitJob job(
          String jobName,
          int attemptNumber,
          TaskStatus status, {
          int checkRunId = 1234,
        }) {
          return PresubmitJob(
            slug: slug,
            checkRunId: checkRunId,
            jobName: jobName,
            status: status,
            attemptNumber: attemptNumber,
            creationTime: attemptNumber * 100,
          );
        }

        await firestoreService.writeViaTransaction(
          documentsToWrites([
            // Failed on its only attempt.
            job('linux_test', 1, TaskStatus.failed),
            // Failed twice: only the latest attempt is returned.
            job('mac_test', 1, TaskStatus.failed),
            job('mac_test', 2, TaskStatus.infraFailure),
            // Failed, then succeeded: not returned.
            job('windows_test', 1, TaskStatus.failed),
            job('windows_test', 2, TaskStatus.succeeded),
            // Failed jobs of another check run: not returned.
            job('linux_test', 1, TaskStatus.failed, checkRunId: 5678),
            job('web_test', 1, TaskStatus.failed, checkRunId: 5678),
          ], exists: false),
        );

        final failed = await UnifiedCheckRun.getLatestFailedJobs(
          firestoreService: firestoreService,
          checkRunId: 1234,
        );

        expect(
          {
            for (final job in failed)
              job.jobName: (job.checkRunId, job.attemptNumber, job.status),
          },
          {
            'linux_test': (1234, 1, TaskStatus.failed),
            'mac_test': (1234, 2, TaskStatus.infraFailure),
          },
        );
        expect(failed, hasLength(2));
      },
    );

    test(
      'reInitializeInProgressJob creates newJob and updates currentJob',
      () async {
        final slug = RepositorySlug('flutter', 'flutter');
        final currentJob = PresubmitJob.init(
          slug: slug,
          jobName: 'linux',
          checkRunId: 123,
          creationTime: 1000,
          attemptNumber: 1,
        );

        await firestoreService.writeViaTransaction(
          documentsToWrites([currentJob], exists: false),
        );

        final completedJob = PresubmitCompletedJob(
          name: 'linux',
          sha: 'abc',
          slug: slug,
          status: TaskStatus.failed,
          isMergeGroup: false,
          checkRunId: 123,
          checkSuiteId: 234,
          headBranch: 'master',
          prNum: 567,
          attempt: 1,
          endTime: 2000,
          summary: 'summary',
        );

        final nextAttempt = await UnifiedCheckRun.reInitializeInProgressJob(
          firestoreService: firestoreService,
          completedJob: completedJob,
          utcNow: () => DateTime.fromMillisecondsSinceEpoch(3000),
        );

        expect(nextAttempt, 2);

        final updatedCurrentJob = await PresubmitJob.fromFirestore(
          firestoreService,
          PresubmitJobId(
            slug: slug,
            checkRunId: 123,
            jobName: 'linux',
            attemptNumber: 1,
          ),
        );

        expect(updatedCurrentJob.status, TaskStatus.failed);
        expect(updatedCurrentJob.endTime, 2000);
        expect(updatedCurrentJob.summary, 'summary');

        final newJob = await PresubmitJob.fromFirestore(
          firestoreService,
          PresubmitJobId(
            slug: slug,
            checkRunId: 123,
            jobName: 'linux',
            attemptNumber: 2,
          ),
        );

        expect(newJob.creationTime, 3000);
        expect(newJob.status, TaskStatus.waitingForBackfill);
        expect(newJob.attemptNumber, 2);
      },
    );

    test(
      'normalizes empty check_run_guard string to null in PresubmitGuard and markConclusion',
      () async {
        final slug = RepositorySlug('flutter', 'flutter');
        final dashboardCheckRun = generateCheckRun(
          1234,
          name: 'Dashboard Checks',
        );
        final guard = PresubmitGuard(
          checkRun: dashboardCheckRun,
          headSha: 'abc123',
          slug: slug,
          prNum: 42,
          stage: CiStage.fusionTests,
          creationTime: 1000,
          author: 'dash',
          jobs: {'linux_test': TaskStatus.inProgress},
        );
        guard.fields[PresubmitGuard.fieldCheckRunGuard] = Value(
          stringValue: '',
        );

        expect(guard.checkRunGuardJson, isNull);
        expect(guard.checkRunGuard, isNull);
        expect(guard.hasLegacyCheckRunGuard, isFalse);
        expect(guard.isMergeQueueGuardPrimary, isFalse);

        final job = PresubmitJob.init(
          slug: slug,
          jobName: 'linux_test',
          checkRunId: 1234,
          creationTime: 1000,
          attemptNumber: 1,
        );
        await firestoreService.writeViaTransaction(
          documentsToWrites([guard, job], exists: false),
        );

        final conclusion = await UnifiedCheckRun.markConclusion(
          firestoreService: firestoreService,
          guardId: PresubmitGuardId(
            slug: slug,
            prNum: 42,
            checkRunId: 1234,
            stage: CiStage.fusionTests,
          ),
          state: const PresubmitJobState(
            jobName: 'linux_test',
            status: TaskStatus.succeeded,
            attemptNumber: 1,
            endTime: 2000,
          ),
        );

        expect(conclusion.result, PresubmitGuardConclusionResult.ok);
        expect(conclusion.dashboardChecks, isNotNull);
        expect(conclusion.mergeQueueGuard, isNull);
      },
    );

    test(
      'markConclusion returns null dashboardChecks and mergeQueueGuard JSON on missing job for Merge Queue Guard-primary guard',
      () async {
        final mergeQueueGuard = generateCheckRun(
          920,
          name: Config.kMergeQueueLockName,
        );
        firestoreService.putDocument(
          PresubmitGuard(
            checkRun: mergeQueueGuard,
            headSha: 'abc123',
            slug: Config.flutterSlug,
            prNum: 7,
            stage: CiStage.genericTests,
            creationTime: 1000,
            author: 'dash',
            jobs: {'linux': TaskStatus.waitingForBackfill},
          ),
        );

        final result = await UnifiedCheckRun.markConclusion(
          firestoreService: firestoreService,
          guardId: PresubmitGuardId(
            slug: Config.flutterSlug,
            prNum: 7,
            checkRunId: mergeQueueGuard.id!,
            stage: CiStage.genericTests,
          ),
          state: const PresubmitJobState(
            jobName: 'missing',
            status: TaskStatus.succeeded,
            attemptNumber: 1,
          ),
        );

        expect(result.result, PresubmitGuardConclusionResult.missing);
        expect(result.dashboardChecks, isNull);
        expect(result.mergeQueueGuard, json.encode(mergeQueueGuard.toJson()));
      },
    );
  });
}

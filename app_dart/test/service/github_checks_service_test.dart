// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:buildbucket/buildbucket_pb.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/commit_ref.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/github_checks_service.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:fixnum/fixnum.dart';
import 'package:github/github.dart' as github;
import 'package:github/github.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  late MockGithubChecksUtil mockGithubChecksUtil;
  late MockLuciBuildService mockLuciBuildService;
  late GithubChecksService githubChecksService;
  late github.CheckRun checkRun;
  late RepositorySlug slug;

  setUp(() {
    final mockGithubService = MockGithubService();
    mockLuciBuildService = MockLuciBuildService();
    mockGithubChecksUtil = MockGithubChecksUtil();
    final config = FakeConfig(
      githubService: mockGithubService,
      rollerAccountsValue: {'engine-flutter-autoroll'},
    );
    githubChecksService = GithubChecksService(
      config,
      githubChecksUtil: mockGithubChecksUtil,
    );
    slug = RepositorySlug('flutter', 'cocoon');
    checkRun = github.CheckRun.fromJson(
      jsonDecode(
            '{"name": "Linux Coverage", "id": 123, "external_id": "678", "status": "completed", "started_at": "2020-05-10T02:49:31Z", "head_sha": "the_sha", "check_suite": {"id": 456}}',
          )
          as Map<String, dynamic>,
    );
    final checkRuns = <String, github.CheckRun>{'Cocoon': checkRun};
    // ignore: discarded_futures
    when(mockGithubChecksUtil.allCheckRuns(any, any, any)).thenAnswer((
      _,
    ) async {
      return checkRuns;
    });
  });

  group('updateCheckStatus', () {
    test('Should update the check run with the given checkRunId', () async {
      when(
        mockGithubChecksUtil.getCheckRun(any, any, any),
      ).thenAnswer((_) async => checkRun);
      when(
        mockLuciBuildService.getBuildById(
          _fakeBuild.id,
          buildMask: anyNamed('buildMask'),
        ),
      ).thenAnswer(
        (_) async => Build(
          id: _fakeBuild.id,
          builder: _fakeBuild.builder,
          summaryMarkdown: 'test summary',
        ),
      );
      await githubChecksService.updateCheckStatus(
        build: _fakeBuild,
        checkRunId: 123,
        luciBuildService: mockLuciBuildService,
        slug: slug,
      );
      final checkRunCaptured =
          await verify(
                mockGithubChecksUtil.updateCheckRun(
                  any,
                  any,
                  captureAny,
                  status: anyNamed('status'),
                  conclusion: anyNamed('conclusion'),
                  detailsUrl: anyNamed('detailsUrl'),
                  output: anyNamed('output'),
                ),
              ).captured.first
              as github.CheckRun;
      expect(checkRunCaptured.id, checkRun.id);
      expect(checkRunCaptured.name, checkRun.name);
    });
    test('Should mark a failed check run as queued when rescheduled', () async {
      when(
        mockGithubChecksUtil.getCheckRun(any, any, any),
      ).thenAnswer((_) async => checkRun);
      when(
        mockLuciBuildService.reschedulePresubmitBuild(
          builderName: 'Linux Coverage',
          build: _fakeBuild,
          userData: PresubmitUserData(
            checkRunId: checkRun.id!,
            checkSuiteId: checkRun.checkSuiteId!,
            commit: CommitRef(
              sha: 'abc123',
              branch: 'master',
              slug: RepositorySlug('flutter', 'coccoon'),
            ),
          ),
          nextAttempt: 1,
        ),
      ).thenAnswer(
        (_) async => Build(id: _fakeBuild.id, builder: _fakeBuild.builder),
      );
      expect(checkRun.status, github.CheckRunStatus.completed);
      await githubChecksService.updateCheckStatus(
        build: _fakeBuild,
        checkRunId: 1,
        luciBuildService: mockLuciBuildService,
        slug: slug,
        rescheduled: true,
      );
      final captured = verify(
        mockGithubChecksUtil.updateCheckRun(
          any,
          any,
          captureAny,
          status: captureAnyNamed('status'),
          conclusion: captureAnyNamed('conclusion'),
          detailsUrl: anyNamed('detailsUrl'),
          output: anyNamed('output'),
        ),
      ).captured;
      expect(captured.length, 3);
      expect(captured[1], github.CheckRunStatus.queued);
      expect(captured[2], isNull);
    });
    test('Should complete a failed check run when not rescheduled', () async {
      when(
        mockGithubChecksUtil.getCheckRun(any, any, any),
      ).thenAnswer((_) async => checkRun);
      when(
        mockLuciBuildService.reschedulePresubmitBuild(
          builderName: 'Linux Coverage',
          build: _fakeBuild,
          userData: PresubmitUserData(
            checkRunId: checkRun.id!,
            checkSuiteId: checkRun.checkSuiteId!,
            commit: CommitRef(
              sha: 'abc123',
              branch: 'master',
              slug: RepositorySlug('flutter', 'coccoon'),
            ),
          ),
          nextAttempt: 1,
        ),
      ).thenAnswer(
        (_) async => Build(id: _fakeBuild.id, builder: _fakeBuild.builder),
      );
      when(
        mockLuciBuildService.getBuildById(
          _fakeBuild.id,
          buildMask: anyNamed('buildMask'),
        ),
      ).thenAnswer(
        (_) async => Build(
          id: _fakeBuild.id,
          builder: _fakeBuild.builder,
          summaryMarkdown: 'test summary',
        ),
      );
      await githubChecksService.updateCheckStatus(
        build: _fakeBuild,
        checkRunId: 1,
        luciBuildService: mockLuciBuildService,
        slug: slug,
      );
      final captured = verify(
        mockGithubChecksUtil.updateCheckRun(
          any,
          any,
          any,
          status: captureAnyNamed('status'),
          conclusion: captureAnyNamed('conclusion'),
          detailsUrl: anyNamed('detailsUrl'),
          output: captureAnyNamed('output'),
        ),
      ).captured;
      expect(captured.length, 3);
      expect(captured[0], github.CheckRunStatus.completed);
      expect(captured[1], github.CheckRunConclusion.failure);
    });
  });

  group('getSummary', () {
    test('nonempty summaryMarkdown', () async {
      const summaryMarkdown = 'test';
      const expectedSummary = '$kCheckRunHeader$summaryMarkdown';
      expect(githubChecksService.getSummary(summaryMarkdown), expectedSummary);
    });

    test('empty summaryMarkdown', () async {
      const expectedSummary = '${kCheckRunHeader}Empty summaryMarkdown';
      expect(githubChecksService.getSummary(null), expectedSummary);
    });

    test('really large summaryMarkdown', () async {
      var summaryMarkdown = '';
      for (var i = 0; i < 20000; i++) {
        summaryMarkdown += 'test ';
      }
      expect(
        githubChecksService.getSummary(summaryMarkdown),
        startsWith('$kCheckRunHeader[TRUNCATED...]'),
      );
      expect(
        githubChecksService.getSummary(summaryMarkdown).length,
        lessThan(65535),
      );
    });
  });

  group('guard check run helpers', () {
    test('checkRunFromString handles null conclusion string', () {
      final data = GithubChecksService.checkRunFromString(
        '{"name":"Merge Queue Guard","id":33947747856,"external_id":"","status":"queued","head_sha":"","check_suite":{"id":31681571627},"details_url":"https://flutter-dashboard.appspot.com","started_at":"2024-12-05T01:05:24.000Z","conclusion":"null"}',
      );
      expect(data.name, Config.kMergeQueueLockName);
      expect(data.id, 33947747856);
      expect(data.conclusion, github.CheckRunConclusion.empty);
    });

    test('unlockCheckRun completes check run with success', () async {
      await githubChecksService.unlockCheckRun(slug, 'the_sha', checkRun);

      verify(
        mockGithubChecksUtil.updateCheckRun(
          any,
          slug,
          checkRun,
          status: github.CheckRunStatus.completed,
          conclusion: github.CheckRunConclusion.success,
        ),
      ).called(1);
    });

    test('failGuardForMergeGroup fails guard with output', () async {
      await githubChecksService.failGuardForMergeGroup(
        slug: slug,
        lock: checkRun,
        headSha: 'the_sha',
        summary: 'summary text',
        details: 'details text',
        detailsUrl: 'https://example.com',
      );

      final output =
          verify(
                mockGithubChecksUtil.updateCheckRun(
                  any,
                  slug,
                  checkRun,
                  status: github.CheckRunStatus.completed,
                  conclusion: github.CheckRunConclusion.failure,
                  output: captureAnyNamed('output'),
                  detailsUrl: 'https://example.com',
                ),
              ).captured.single
              as github.CheckRunOutput;
      expect(output.title, Config.kMergeQueueLockName);
      expect(output.summary, 'summary text');
      expect(output.text, 'details text');
    });

    test(
      'requireActionForGuard marks guard actionRequired with rerun action',
      () async {
        await githubChecksService.requireActionForGuard(
          slug: slug,
          lock: checkRun,
          headSha: 'the_sha',
          summary: 'summary text',
          details: 'details text',
          title: Config.kMergeQueueLockName,
          detailsUrl: 'https://example.com',
        );

        final captured = verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            slug,
            checkRun,
            status: github.CheckRunStatus.completed,
            conclusion: github.CheckRunConclusion.actionRequired,
            output: captureAnyNamed('output'),
            detailsUrl: 'https://example.com',
            actions: captureAnyNamed('actions'),
          ),
        ).captured;
        final output = captured[0] as github.CheckRunOutput;
        final actions = captured[1] as List<github.CheckRunAction>;
        expect(output.title, Config.kMergeQueueLockName);
        expect(output.summary, 'summary text');
        expect(output.text, 'details text');
        expect(actions.single.identifier, 're_run_failed');
      },
    );

    test(
      'requireActionForPresubmit updates Presubmit check run when present',
      () async {
        final presubmitCheckRun = generateCheckRun(
          999,
          name: Config.kPresubmitCheckName,
          checkSuite: 456,
        );
        when(mockGithubChecksUtil.allCheckRuns(any, slug, 456)).thenAnswer(
          (_) async => {Config.kPresubmitCheckName: presubmitCheckRun},
        );

        await githubChecksService.requireActionForPresubmit(
          slug: slug,
          checkSuiteId: 456,
          headSha: 'the_sha',
          summary: 'summary text',
          details: 'details text',
          detailsUrl: 'https://example.com',
        );

        final captured = verify(
          mockGithubChecksUtil.updateCheckRun(
            any,
            slug,
            presubmitCheckRun,
            status: github.CheckRunStatus.completed,
            conclusion: github.CheckRunConclusion.actionRequired,
            output: captureAnyNamed('output'),
            detailsUrl: 'https://example.com',
            actions: captureAnyNamed('actions'),
          ),
        ).captured;
        final output = captured[0] as github.CheckRunOutput;
        final actions = captured[1] as List<github.CheckRunAction>;
        expect(output.title, Config.kPresubmitCheckName);
        expect(output.summary, 'summary text');
        expect(output.text, 'details text');
        expect(actions.single.identifier, 're_run_failed');
      },
    );

    test(
      'requireActionForPresubmit skips update when Presubmit check is missing',
      () async {
        when(
          mockGithubChecksUtil.allCheckRuns(any, slug, 456),
        ).thenAnswer((_) async => {});

        await githubChecksService.requireActionForPresubmit(
          slug: slug,
          checkSuiteId: 456,
          headSha: 'the_sha',
          summary: 'summary text',
          details: 'details text',
        );

        verifyNever(
          mockGithubChecksUtil.updateCheckRun(
            any,
            any,
            any,
            status: anyNamed('status'),
            conclusion: anyNamed('conclusion'),
            output: anyNamed('output'),
            detailsUrl: anyNamed('detailsUrl'),
            actions: anyNamed('actions'),
          ),
        );
      },
    );
  });
}

final Build _fakeBuild = Build(
  id: Int64(8905920700440101120),
  builder: BuilderID(
    project: 'flutter',
    bucket: 'luci.flutter.prod',
    builder: 'Linux Coverage',
  ),
  number: 1698,
  createdBy: 'user:someuser@flutter.dev',
  viewUrl: 'https://ci.chromium.org/b/8905920700440101120',
  createTime: Timestamp(seconds: Int64(1565049186), nanos: 247524),
  updateTime: Timestamp(seconds: Int64(1565049194), nanos: 391321),
  status: Status.FAILURE,
  input: Build_Input(experimental: true),
  tags: [
    StringPair(
      key: 'build_address',
      value: 'luci.flutter.prod/Linux Coverage/1698',
    ),
    StringPair(key: 'builder', value: 'Linux Coverage'),
    StringPair(key: 'buildset', value: 'pr/git/37647'),
  ],
);

// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_common/guard_status.dart';
import 'package:cocoon_common/rpc_model.dart';
import 'package:cocoon_common/task_status.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter/material.dart';
import 'package:flutter_app_icons/flutter_app_icons_platform_interface.dart';
import 'package:flutter_dashboard/service/cocoon.dart';
import 'package:flutter_dashboard/state/build.dart';
import 'package:flutter_dashboard/state/presubmit.dart';
import 'package:flutter_dashboard/views/presubmit_view.dart';
import 'package:flutter_dashboard/widgets/sha_selector.dart';
import 'package:flutter_dashboard/widgets/state_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:intl/intl.dart';
import 'package:mockito/mockito.dart';
import 'package:provider/provider.dart';

import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../utils/fake_flutter_app_icons.dart';
import '../utils/fake_url_launcher.dart';
import '../utils/golden.dart';
import '../utils/mocks.dart';
import '../utils/task_icons.dart';

void main() {
  late MockCocoonService mockCocoonService;
  late MockFirebaseAuthService mockAuthService;
  late MockFirebaseAnalyticsService mockAnalyticsService;
  late BuildState buildState;
  late PresubmitState presubmitState;

  setUp(() {
    Intl.defaultLocale = 'en_US';
    mockCocoonService = MockCocoonService();
    mockAuthService = MockFirebaseAuthService();
    mockAnalyticsService = MockFirebaseAnalyticsService();

    FlutterAppIconsPlatform.instance = FakeFlutterAppIcons();

    when(mockAuthService.user).thenReturn(null);
    when(mockAuthService.isAuthenticated).thenReturn(false);
    when(mockAuthService.idToken).thenAnswer((_) async => 'fakeToken');

    when(
      mockCocoonService.fetchFlutterBranches(),
    ).thenAnswer((_) async => const CocoonResponse.data([]));
    when(
      mockCocoonService.fetchRepos(),
    ).thenAnswer((_) async => const CocoonResponse.data([]));
    when(
      mockCocoonService.fetchCommitStatuses(
        branch: anyNamed('branch'),
        repo: anyNamed('repo'),
      ),
    ).thenAnswer((_) async => const CocoonResponse.data([]));
    when(
      mockCocoonService.fetchTreeBuildStatus(
        branch: anyNamed('branch'),
        repo: anyNamed('repo'),
      ),
    ).thenAnswer(
      (_) async => CocoonResponse.data(
        BuildStatusResponse(buildStatus: BuildStatus.success, failingTasks: []),
      ),
    );
    when(
      mockCocoonService.fetchSuppressedTests(repo: anyNamed('repo')),
    ).thenAnswer((_) async => const CocoonResponse.data([]));

    when(
      mockCocoonService.fetchPresubmitGuardSummaries(
        repo: anyNamed('repo'),
        pr: anyNamed('pr'),
      ),
    ).thenAnswer(
      (_) async => const CocoonResponse.data([
        PresubmitGuardSummary(
          headSha: 'decaf_3_real_sha',
          creationTime: 123456789,
          guardStatus: GuardStatus.succeeded,
        ),
        PresubmitGuardSummary(
          headSha: 'face5_2_mock_sha',
          creationTime: 123456789,
          guardStatus: GuardStatus.failed,
        ),
        PresubmitGuardSummary(
          headSha: 'cafe5_1_mock_sha',
          creationTime: 123456789,
          guardStatus: GuardStatus.inProgress,
        ),
      ]),
    );

    when(
      mockCocoonService.fetchPresubmitGuard(
        repo: anyNamed('repo'),
        sha: anyNamed('sha'),
      ),
    ).thenAnswer(
      (_) async => const CocoonResponse.error('Not found', statusCode: 404),
    );

    when(
      mockCocoonService.rerunFailedJob(
        idToken: anyNamed('idToken'),
        repo: anyNamed('repo'),
        pr: anyNamed('pr'),
        jobName: anyNamed('jobName'),
      ),
    ).thenAnswer((_) async => const CocoonResponse<void>.data(null));

    when(
      mockCocoonService.rerunAllFailedJobs(
        idToken: anyNamed('idToken'),
        repo: anyNamed('repo'),
        pr: anyNamed('pr'),
      ),
    ).thenAnswer((_) async => const CocoonResponse<void>.data(null));

    when(
      mockCocoonService.fetchPresubmitJobDetails(
        checkRunId: anyNamed('checkRunId'),
        jobName: anyNamed('jobName'),
      ),
    ).thenAnswer((_) async => const CocoonResponse.data([]));

    buildState = BuildState(
      cocoonService: mockCocoonService,
      authService: mockAuthService,
    );

    presubmitState = PresubmitState(
      cocoonService: mockCocoonService,
      authService: mockAuthService,
      analyticsService: mockAnalyticsService,
    );
  });

  Widget createPreSubmitView(
    Map<String, String> queryParameters, {
    ThemeData? theme,
    Size? screenSize,
  }) {
    final oldOnError = FlutterError.onError;
    FlutterError.onError = (FlutterErrorDetails details) {
      if (details.exceptionAsString().contains('overflowed') ||
          details.exception.toString().contains('overflowed') ||
          details.exceptionAsString().contains('deactivated widget') ||
          details.exception.toString().contains('deactivated widget')) {
        return;
      }
      oldOnError?.call(details);
    };
    presubmitState.syncUpdate(queryParameters);
    return Material(
      child: StateProvider(
        buildState: buildState,
        presubmitState: presubmitState,
        signInService: mockAuthService,
        child: MaterialApp(
          theme: theme ?? ThemeData(useMaterial3: false),
          builder: screenSize == null
              ? null
              : (context, child) => MediaQuery(
                  data: MediaQueryData(size: screenSize),
                  child: child!,
                ),
          home: PreSubmitView(
            queryParameters: queryParameters,
            syncNavigation: false,
            isMobile: screenSize != null && screenSize.width < 600,
          ),
        ),
      ),
    );
  }

  testWidgets(
    'PreSubmitView displays correct title and status with repo and sha',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.succeeded,
        checkRunId: 456,
        stages: [],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(repo: 'flutter', sha: 'abc'),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({'repo': 'flutter', 'sha': 'abc'}),
        );
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('by dash').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      expect(find.textContaining('PR #123 by dash (abc)'), findsOneWidget);
      expect(find.textContaining('Succeeded'), findsOneWidget);
    },
  );

  testWidgets('PreSubmitView displays mocked data and switches tabs', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(2000, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const mockSha = 'decaf_3_real_sha';
    const guardResponse = PresubmitGuardResponse(
      prNum: 123,
      author: 'dash',
      guardStatus: GuardStatus.failed,
      checkRunId: 456,
      stages: [
        PresubmitGuardStage(
          name: 'Engine',
          createdAt: 0,
          jobs: {'Mac mac_host_engine 1': TaskStatus.failed},
        ),
      ],
    );

    when(
      mockCocoonService.fetchPresubmitGuard(
        repo: anyNamed('repo'),
        sha: mockSha,
      ),
    ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

    when(
      mockCocoonService.fetchPresubmitJobDetails(
        checkRunId: anyNamed('checkRunId'),
        jobName: argThat(contains('mac_host_engine'), named: 'jobName'),
      ),
    ).thenAnswer(
      (_) async => CocoonResponse.data([
        PresubmitJobResponse(
          attemptNumber: 1,
          jobName: 'Mac mac_host_engine 1',
          creationTime: 0,
          status: TaskStatus.succeeded,
          summary: 'All tests passed (452/452)',
        ),
        PresubmitJobResponse(
          attemptNumber: 2,
          jobName: 'Mac mac_host_engine 1',
          creationTime: 0,
          status: TaskStatus.failed,
          summary: 'Test failed: Unit Tests',
        ),
      ]),
    );

    await tester.runAsync(() async {
      await tester.pumpWidget(
        createPreSubmitView({'repo': 'flutter', 'pr': '123'}),
      );
      for (var i = 0; i < 50; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (find.textContaining('by dash').evaluate().isNotEmpty) break;
      }
    });
    await tester.pumpAndSettle();

    expect(find.textContaining('PR #123'), findsOneWidget);

    await tester.tap(find.textContaining('mac_host_engine').first);
    await tester.runAsync(() async {
      for (var i = 0; i < 50; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (find.textContaining('All tests passed').evaluate().isNotEmpty) {
          break;
        }
      }
    });
    await tester.pumpAndSettle();

    expect(find.textContaining('All tests passed'), findsOneWidget);
    expect(find.textContaining('Status: Succeeded'), findsOneWidget);

    await tester.tap(find.text('#2'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Test failed: Unit Tests'), findsOneWidget);
    expect(find.textContaining('Status: Failed'), findsOneWidget);
  });

  testWidgets(
    'PreSubmitView displays default job details when summary is empty',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const mockSha = 'decaf_3_real_sha';
      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'Mac mac_host_engine 1': TaskStatus.failed},
          ),
        ],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: anyNamed('repo'),
          sha: mockSha,
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      when(
        mockCocoonService.fetchPresubmitJobDetails(
          checkRunId: anyNamed('checkRunId'),
          jobName: argThat(contains('mac_host_engine'), named: 'jobName'),
        ),
      ).thenAnswer(
        (_) async => CocoonResponse.data([
          PresubmitJobResponse(
            attemptNumber: 1,
            jobName: 'Mac mac_host_engine 1',
            creationTime: 0,
            status: TaskStatus.failed,
            summary: '', // Empty summary
          ),
        ]),
      );

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({'repo': 'flutter', 'pr': '123'}),
        );
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('by dash').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      expect(find.textContaining('PR #123'), findsOneWidget);

      await tester.tap(find.textContaining('mac_host_engine').first);
      await tester.runAsync(() async {
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find
              .textContaining('Mac mac_host_engine 1 failed.')
              .evaluate()
              .isNotEmpty) {
            break;
          }
        }
      });
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Mac mac_host_engine 1 failed.'),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          'Click "View more details on LUCI UI" button below for more details.',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'PreSubmitView Execution Details ScrollView is wrapped in SelectionArea',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const mockSha = 'decaf_3_real_sha';
      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'Mac mac_host_engine 1': TaskStatus.failed},
          ),
        ],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: anyNamed('repo'),
          sha: mockSha,
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      when(
        mockCocoonService.fetchPresubmitJobDetails(
          checkRunId: anyNamed('checkRunId'),
          jobName: argThat(contains('mac_host_engine'), named: 'jobName'),
        ),
      ).thenAnswer(
        (_) async => CocoonResponse.data([
          PresubmitJobResponse(
            attemptNumber: 1,
            jobName: 'Mac mac_host_engine 1',
            creationTime: 0,
            status: TaskStatus.failed,
            summary: 'Execution details summary',
          ),
        ]),
      );

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({'repo': 'flutter', 'pr': '123'}),
        );
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('by dash').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('mac_host_engine').first);
      await tester.runAsync(() async {
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find
              .textContaining('Execution details summary')
              .evaluate()
              .isNotEmpty) {
            break;
          }
        }
      });
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is SelectionArea &&
              widget.child is SingleChildScrollView &&
              (widget.child as SingleChildScrollView).child is GptMarkdown,
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('PreSubmitView displays Log Analysis tab when present', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(2000, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const mockSha = 'decaf_3_real_sha';
    const guardResponse = PresubmitGuardResponse(
      prNum: 123,
      author: 'dash',
      guardStatus: GuardStatus.failed,
      checkRunId: 456,
      stages: [
        PresubmitGuardStage(
          name: 'Engine',
          createdAt: 0,
          jobs: {'Mac mac_host_engine 1': TaskStatus.failed},
        ),
      ],
    );

    when(
      mockCocoonService.fetchPresubmitGuard(
        repo: anyNamed('repo'),
        sha: mockSha,
      ),
    ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

    when(
      mockCocoonService.fetchPresubmitJobDetails(
        checkRunId: anyNamed('checkRunId'),
        jobName: argThat(contains('mac_host_engine'), named: 'jobName'),
      ),
    ).thenAnswer(
      (_) async => CocoonResponse.data([
        PresubmitJobResponse(
          attemptNumber: 1,
          jobName: 'Mac mac_host_engine 1',
          creationTime: 0,
          status: TaskStatus.failed,
          summary: 'Test failed: Unit Tests',
          logAnalysis: 'Found 2 flakiness candidates',
        ),
      ]),
    );

    await tester.runAsync(() async {
      await tester.pumpWidget(
        createPreSubmitView({'repo': 'flutter', 'pr': '123'}),
      );
      for (var i = 0; i < 50; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (find.textContaining('by dash').evaluate().isNotEmpty) break;
      }
    });
    await tester.pumpAndSettle();

    expect(find.textContaining('PR #123'), findsOneWidget);

    await tester.tap(find.textContaining('mac_host_engine').first);
    await tester.runAsync(() async {
      for (var i = 0; i < 50; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (find
            .textContaining('Found 2 flakiness candidates')
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
    });
    await tester.pumpAndSettle();

    // Verify Log Analysis content is shown by default
    expect(find.textContaining('Found 2 flakiness candidates'), findsOneWidget);
    expect(find.text('Log Analysis'), findsOneWidget);
    expect(find.text('Execution Details'), findsOneWidget);

    // Switch to Execution Details tab
    await tester.tap(find.text('Execution Details'));
    await tester.pumpAndSettle();

    // Verify Execution Details content is shown
    expect(find.textContaining('Test failed: Unit Tests'), findsOneWidget);
  });

  testWidgets(
    'PreSubmitView displays Analyze Logs button when conditions are met',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(mockAuthService.isAuthenticated).thenReturn(true);

      const mockSha = 'decaf_3_real_sha';
      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        enableGeminiLogAnalysis: true,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'Mac mac_host_engine 1': TaskStatus.failed},
          ),
        ],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: anyNamed('repo'),
          sha: mockSha,
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      when(
        mockCocoonService.fetchPresubmitJobDetails(
          checkRunId: anyNamed('checkRunId'),
          jobName: argThat(contains('mac_host_engine'), named: 'jobName'),
        ),
      ).thenAnswer(
        (_) async => CocoonResponse.data([
          PresubmitJobResponse(
            attemptNumber: 1,
            jobName: 'Mac mac_host_engine 1',
            creationTime: 0,
            status: TaskStatus.failed,
            summary: 'Test failed: Unit Tests',
            buildId: '789',
            // logAnalysis is null by default
          ),
        ]),
      );

      final analyzeCompleter = Completer<CocoonResponse<void>>();
      when(
        mockCocoonService.analyzeLogs(
          idToken: anyNamed('idToken'),
          repo: anyNamed('repo'),
          pr: anyNamed('pr'),
          buildId: Int64(789),
        ),
      ).thenAnswer((_) => analyzeCompleter.future);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({'repo': 'flutter', 'pr': '123'}),
        );
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('by dash').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('mac_host_engine').first);
      await tester.pumpAndSettle();

      final analyzeButton = find.widgetWithText(
        ElevatedButton,
        'Analyze Logs with Gemini',
      );
      expect(analyzeButton, findsOneWidget);

      // Click button
      await tester.tap(analyzeButton);
      await tester.pump(); // Trigger rebuild to show loading

      // Verify button is disabled
      expect(tester.widget<ElevatedButton>(analyzeButton).onPressed, isNull);

      // Complete API call successfully
      analyzeCompleter.complete(const CocoonResponse.data(null));
      await tester.pumpAndSettle();

      // Verify fetchJobDetails was called
      verify(
        mockCocoonService.fetchPresubmitJobDetails(
          checkRunId: 456,
          jobName: 'Mac mac_host_engine 1',
        ),
      ).called(greaterThan(1));
    },
  );

  testWidgets(
    'PreSubmitView automatically selects latest SHA and updates sidebar when opened with PR only',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const latestSha = 'decaf_3_real_sha';
      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'Mac mac_host_engine 1': TaskStatus.failed},
          ),
        ],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: anyNamed('repo'),
          sha: latestSha,
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({'repo': 'flutter', 'pr': '123'}),
        );
        // Wait for summaries, then latest SHA selection, then guard status fetch
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          final state = Provider.of<PresubmitState>(
            tester.element(find.byType(PreSubmitView)),
            listen: false,
          );
          if (state.guardResponse != null) break;
        }
      });
      await tester.pumpAndSettle();

      final state = Provider.of<PresubmitState>(
        tester.element(find.byType(PreSubmitView)),
        listen: false,
      );
      expect(state.sha, latestSha);
      expect(find.textContaining('by dash'), findsOneWidget);
      expect(find.textContaining('mac_host_engine'), findsOneWidget);
    },
  );

  testWidgets('PreSubmitView SHA dropdown switches mock SHAs', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(2000, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.runAsync(() async {
      await tester.pumpWidget(
        createPreSubmitView({'repo': 'flutter', 'pr': '123'}),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (find.byType(ShaSelector).evaluate().isNotEmpty) break;
      }
    });
    await tester.pumpAndSettle();

    expect(find.byType(ShaSelector), findsOneWidget);

    await tester.tap(find.byType(ShaSelector));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is DropdownMenuItem<String> &&
            widget.value == 'face5_2_mock_sha',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(ShaSelector), findsOneWidget);
    expect(find.textContaining('face5_2'), findsOneWidget);
    expect(find.text('Re-run failed'), findsNothing);
    expect(find.text('Re-run'), findsNothing);
  });

  testWidgets('PreSubmitView functional sha route fetches check details', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(2000, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const guardResponse = PresubmitGuardResponse(
      prNum: 123,
      checkRunId: 456,
      author: 'dash',
      stages: [
        PresubmitGuardStage(
          name: 'Engine',
          createdAt: 0,
          jobs: {'Mac mac_host_engine': TaskStatus.succeeded},
        ),
      ],
      guardStatus: GuardStatus.succeeded,
    );

    when(
      mockCocoonService.fetchPresubmitGuard(repo: 'flutter', sha: 'abc'),
    ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

    when(
      mockCocoonService.fetchPresubmitJobDetails(
        checkRunId: 456,
        jobName: 'Mac mac_host_engine',
      ),
    ).thenAnswer(
      (_) async => CocoonResponse.data([
        PresubmitJobResponse(
          attemptNumber: 1,
          jobName: 'Mac mac_host_engine',
          creationTime: 0,
          status: TaskStatus.succeeded,
          summary: 'Live log content',
        ),
      ]),
    );

    await tester.runAsync(() async {
      await tester.pumpWidget(
        createPreSubmitView({'repo': 'flutter', 'sha': 'abc'}),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (find.textContaining('by dash').evaluate().isNotEmpty) break;
      }
    });
    await tester.pumpAndSettle();

    await tester.tap(find.textContaining('mac_host_engine').first);
    await tester.runAsync(() async {
      for (var i = 0; i < 20; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (find.textContaining('Live log content').evaluate().isNotEmpty) {
          break;
        }
      }
    });
    await tester.pumpAndSettle();

    expect(find.textContaining('Live log content'), findsOneWidget);
  });

  testWidgets('PreSubmitView meets accessibility guidelines', (
    WidgetTester tester,
  ) async {
    final handle = tester.ensureSemantics();
    tester.view.physicalSize = const Size(2000, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(createPreSubmitView({'repo': 'flutter'}));
    await tester.pumpAndSettle();

    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    handle.dispose();
  });

  group('PreSubmitView Header Text', () {
    testWidgets('displays loading text when navigated via PR', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        createPreSubmitView({'repo': 'flutter', 'pr': '123'}),
      );
      expect(find.textContaining('PR #123'), findsOneWidget);
    });

    testWidgets(
      'displays empty header text when neither PR nor SHA is provided',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(2000, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(createPreSubmitView({'repo': 'flutter'}));
        expect(find.text(''), findsOneWidget);
      },
    );

    testWidgets('displays loading text when navigated via SHA', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        createPreSubmitView({'repo': 'flutter', 'sha': 'abcdef123456'}),
      );
      expect(find.text('(abcdef1)'), findsOneWidget);
    });

    testWidgets('displays full header text when loaded', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.succeeded,
        checkRunId: 456,
        stages: [],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: 'flutter',
          sha: 'abcdef123456',
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({'repo': 'flutter', 'sha': 'abcdef123456'}),
        );
        for (var i = 0; i < 20; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('by dash').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      expect(find.textContaining('PR #123 by dash (abcdef1)'), findsOneWidget);
    });
  });

  group('Re-run functionality', () {
    testWidgets('Re-run buttons are disabled when unauthenticated', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'linux_bot': TaskStatus.failed},
          ),
        ],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: 'flutter',
          sha: 'decaf_3_real_sha',
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({
            'repo': 'flutter',
            'pr': '123',
            'sha': 'decaf_3_real_sha',
          }),
        );
        for (var i = 0; i < 20; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('linux_bot').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      final rerunAllButton = find.widgetWithText(TextButton, 'Re-run failed');
      final rerunButton = find.widgetWithText(TextButton, 'Re-run');

      expect(rerunAllButton, findsOneWidget);
      expect(rerunButton, findsOneWidget);

      // Verify buttons are disabled (onPressed is null)
      expect(tester.widget<TextButton>(rerunAllButton).onPressed, isNull);
      expect(tester.widget<TextButton>(rerunButton).onPressed, isNull);
    });

    testWidgets('Re-run buttons are enabled when authenticated', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(mockAuthService.isAuthenticated).thenReturn(true);

      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'linux_bot': TaskStatus.failed},
          ),
        ],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: 'flutter',
          sha: 'decaf_3_real_sha',
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({
            'repo': 'flutter',
            'pr': '123',
            'sha': 'decaf_3_real_sha',
          }),
        );
        for (var i = 0; i < 20; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('linux_bot').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      final rerunAllButton = find.widgetWithText(TextButton, 'Re-run failed');
      final rerunButton = find.widgetWithText(TextButton, 'Re-run');

      expect(tester.widget<TextButton>(rerunAllButton).onPressed, isNotNull);
      expect(tester.widget<TextButton>(rerunButton).onPressed, isNotNull);
    });

    testWidgets('Re-run buttons are disabled while re-running', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(mockAuthService.isAuthenticated).thenReturn(true);

      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'linux_bot': TaskStatus.failed},
          ),
        ],
      );

      final rerunCompleter = Completer<CocoonResponse<void>>();
      when(
        mockCocoonService.rerunAllFailedJobs(
          idToken: anyNamed('idToken'),
          repo: anyNamed('repo'),
          pr: anyNamed('pr'),
        ),
      ).thenAnswer((_) => rerunCompleter.future);

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: 'flutter',
          sha: 'decaf_3_real_sha',
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({
            'repo': 'flutter',
            'pr': '123',
            'sha': 'decaf_3_real_sha',
          }),
        );
        for (var i = 0; i < 20; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('linux_bot').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      final rerunAllButton = find.widgetWithText(TextButton, 'Re-run failed');
      final rerunButton = find.widgetWithText(TextButton, 'Re-run');

      // Start re-running
      final rerunFuture = presubmitState.rerunAllFailedJobs();
      await tester.pump();
      expect(tester.widget<TextButton>(rerunAllButton).onPressed, isNull);
      expect(tester.widget<TextButton>(rerunButton).onPressed, isNull);

      // Finish re-running
      rerunCompleter.complete(const CocoonResponse<void>.data(null));
      await rerunFuture;
      await tester.pump(
        const Duration(seconds: 2),
      ); // Pump time for the refresh timer

      expect(tester.widget<TextButton>(rerunAllButton).onPressed, isNotNull);
      expect(tester.widget<TextButton>(rerunButton).onPressed, isNotNull);
    });

    testWidgets('error dialog message is wrapped in SelectionArea', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(mockAuthService.isAuthenticated).thenReturn(true);

      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'linux_bot': TaskStatus.failed},
          ),
        ],
      );

      when(
        mockCocoonService.rerunAllFailedJobs(
          idToken: anyNamed('idToken'),
          repo: anyNamed('repo'),
          pr: anyNamed('pr'),
        ),
      ).thenAnswer(
        (_) async => const CocoonResponse<void>.error(
          'Sample error message',
          statusCode: 500,
        ),
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: 'flutter',
          sha: 'decaf_3_real_sha',
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({
            'repo': 'flutter',
            'pr': '123',
            'sha': 'decaf_3_real_sha',
          }),
        );
        for (var i = 0; i < 20; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('linux_bot').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(TextButton, 'Re-run failed'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is SelectionArea &&
              widget.child is Text &&
              (widget.child as Text).data == 'Sample error message',
        ),
        findsOneWidget,
      );
    });
  });

  group('PreSubmitView Sorting', () {
    testWidgets('checks are sorted by status priority and then name', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(2000, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.failed,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {
              'succeeded_z': TaskStatus.succeeded,
              'failed_b': TaskStatus.failed,
              'infra_c': TaskStatus.infraFailure,
              'in_progress_d': TaskStatus.inProgress,
              'new_e': TaskStatus.waitingForBackfill,
              'cancelled_f': TaskStatus.cancelled,
              'skipped_g': TaskStatus.skipped,
              'failed_a': TaskStatus.failed,
              'succeeded_u': TaskStatus.succeeded,
            },
          ),
        ],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: 'flutter',
          sha: 'decaf_3_real_sha',
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      await tester.runAsync(() async {
        await tester.pumpWidget(
          createPreSubmitView({
            'repo': 'flutter',
            'pr': '123',
            'sha': 'decaf_3_real_sha',
          }),
        );
        for (var i = 0; i < 20; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('succeeded_z').evaluate().isNotEmpty) break;
        }
      });
      await tester.pump(); // Render the results

      // The expected order should be:
      // 1. failed_a (Failed)
      // 2. failed_b (Failed)
      // 3. infra_c (Infra Failure)
      // 4. in_progress_d (In Progress)
      // 5. new_e (New)
      // 6. cancelled_f (Cancelled)
      // 7. skipped_g (Skipped)
      // 8. succeeded_u (Succeeded)
      // 9. succeeded_z (Succeeded)

      final names = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byType(PreSubmitView),
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Text &&
                    (widget.style?.fontSize == 14 ||
                        widget.style?.fontSize == 11),
              ),
            ),
          )
          .map((t) => t.data!)
          .where((name) => name != 'ENGINE')
          .take(9)
          .toList();

      expect(names, [
        'failed_a',
        'failed_b',
        'infra_c',
        'in_progress_d',
        'new_e',
        'cancelled_f',
        'skipped_g',
        'succeeded_u',
        'succeeded_z',
      ]);
    });
  });

  group('PreSubmitView Goldens', () {
    testWidgets(
      'PreSubmitView matches golden with jobs in mixed statuses, light mode',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1080, 2280);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await precacheTaskIcons(tester);

        const guardResponse = PresubmitGuardResponse(
          prNum: 123,
          author: 'dash',
          guardStatus: GuardStatus.failed,
          checkRunId: 456,
          stages: [
            PresubmitGuardStage(
              name: 'Engine',
              createdAt: 0,
              jobs: {
                'linux_analyze': TaskStatus.succeeded,
                'linux_bot': TaskStatus.failed,
                'mac_bot': TaskStatus.inProgress,
                'win_bot': TaskStatus.waitingForBackfill,
              },
            ),
          ],
        );

        when(
          mockCocoonService.fetchPresubmitGuard(
            repo: 'flutter',
            sha: 'decaf_3_real_sha',
          ),
        ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

        await tester.runAsync(() async {
          await tester.pumpWidget(
            createPreSubmitView({
              'repo': 'flutter',
              'pr': '123',
              'sha': 'decaf_3_real_sha',
            }),
          );
          for (var i = 0; i < 20; i++) {
            await tester.pump();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            if (find.textContaining('linux_analyze').evaluate().isNotEmpty) {
              break;
            }
          }
        });
        await tester.pump();

        await expectGoldenMatches(
          find.byType(PreSubmitView),
          'presubmit_view.default.png',
        );
      },
    );

    testWidgets(
      'PreSubmitView matches golden with jobs in mixed statuses, dark mode',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1080, 2280);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await precacheTaskIcons(tester);

        const guardResponse = PresubmitGuardResponse(
          prNum: 123,
          author: 'dash',
          guardStatus: GuardStatus.failed,
          checkRunId: 456,
          stages: [
            PresubmitGuardStage(
              name: 'Engine',
              createdAt: 0,
              jobs: {
                'linux_analyze': TaskStatus.succeeded,
                'linux_bot': TaskStatus.failed,
                'mac_bot': TaskStatus.inProgress,
                'win_bot': TaskStatus.waitingForBackfill,
              },
            ),
          ],
        );

        when(
          mockCocoonService.fetchPresubmitGuard(
            repo: 'flutter',
            sha: 'decaf_3_real_sha',
          ),
        ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

        await tester.runAsync(() async {
          await tester.pumpWidget(
            createPreSubmitView({
              'repo': 'flutter',
              'pr': '123',
              'sha': 'decaf_3_real_sha',
            }, theme: ThemeData.dark(useMaterial3: false)),
          );
          for (var i = 0; i < 20; i++) {
            await tester.pump();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            if (find.textContaining('linux_analyze').evaluate().isNotEmpty) {
              break;
            }
          }
        });
        await tester.pump();

        await expectGoldenMatches(
          find.byType(PreSubmitView),
          'presubmit_view.default.dark.png',
        );
      },
    );
  });

  group('PreSubmitView Mobile Version', () {
    testWidgets('implements mobile layout correctly', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      presubmitState.setMobile(true);

      const guardResponse = PresubmitGuardResponse(
        prNum: 123,
        author: 'dash',
        guardStatus: GuardStatus.succeeded,
        checkRunId: 456,
        stages: [
          PresubmitGuardStage(
            name: 'Engine',
            createdAt: 0,
            jobs: {'Mac mac_host_engine 1': TaskStatus.succeeded},
          ),
        ],
      );

      when(
        mockCocoonService.fetchPresubmitGuard(
          repo: 'flutter',
          sha: 'decaf_3_real_sha',
        ),
      ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

      when(
        mockCocoonService.fetchPresubmitJobDetails(
          checkRunId: anyNamed('checkRunId'),
          jobName: anyNamed('jobName'),
        ),
      ).thenAnswer(
        (_) async => CocoonResponse.data([
          PresubmitJobResponse(
            attemptNumber: 1,
            jobName: 'Mac mac_host_engine 1',
            creationTime: 0,
            status: TaskStatus.succeeded,
            summary: 'All tests passed',
          ),
        ]),
      );

      await tester.pumpWidget(
        createPreSubmitView({
          'repo': 'flutter',
          'pr': '123',
        }, screenSize: const Size(400, 800)),
      );
      await tester.runAsync(() async {
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.text('ENGINE').evaluate().isNotEmpty) break;
        }
      });
      await tester.pump();

      // 1. Jobs are not selected by default & 2. Main view is a JobsSidebar
      expect(presubmitState.selectedJob, isNull);
      expect(find.text('ENGINE'), findsOneWidget);
      expect(find.text('Mac mac_host_engine 1'), findsOneWidget);
      expect(
        find.text('Select a job to view execution details.'),
        findsNothing,
      );

      // 6. For title only use PR # and guardResponse.prNum
      expect(find.text('123'), findsOneWidget);

      // 5. On header in ShaSelector show short sha and status icon
      final shaSelector = find.byType(ShaSelector);
      expect(shaSelector, findsOneWidget);
      expect(
        find.descendant(of: shaSelector, matching: find.text('decaf_3')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: shaSelector, matching: find.byType(Icon)),
        findsWidgets,
      );

      // 3. If user select a job only show job details
      await tester.tap(find.text('Mac mac_host_engine 1'));
      await tester.runAsync(() async {
        for (var i = 0; i < 50; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (find.textContaining('Succeeded').evaluate().isNotEmpty) break;
        }
      });
      await tester.pump();

      expect(presubmitState.selectedJob, 'Mac mac_host_engine 1');
      expect(find.text('ENGINE'), findsNothing);
      expect(find.textContaining('Succeeded'), findsOneWidget);

      // 4. On job details show back button that leads back to JobsSidebar
      final backButton = find.byIcon(Icons.arrow_back);
      expect(backButton, findsOneWidget);

      await tester.tap(backButton);
      await tester.pump();

      expect(presubmitState.selectedJob, isNull);
      expect(find.text('ENGINE'), findsOneWidget);
      expect(find.text('Filter jobs'), findsOneWidget);
      expect(find.text('Re-run failed'), findsOneWidget);
    });
  });

  group('PreSubmitView Job Details', () {
    testWidgets(
      'PreSubmitView displays job dates at top of job details content area for different attempts',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(2000, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        const mockSha = 'decaf_3_real_sha';
        const guardResponse = PresubmitGuardResponse(
          prNum: 123,
          author: 'dash',
          guardStatus: GuardStatus.succeeded,
          checkRunId: 456,
          stages: [
            PresubmitGuardStage(
              name: 'Engine',
              createdAt: 0,
              jobs: {'Mac mac_host_engine 1': TaskStatus.succeeded},
            ),
          ],
        );

        when(
          mockCocoonService.fetchPresubmitGuard(
            repo: anyNamed('repo'),
            sha: mockSha,
          ),
        ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

        when(
          mockCocoonService.fetchPresubmitJobDetails(
            checkRunId: anyNamed('checkRunId'),
            jobName: argThat(contains('mac_host_engine'), named: 'jobName'),
          ),
        ).thenAnswer(
          (_) async => CocoonResponse.data([
            PresubmitJobResponse(
              attemptNumber: 1,
              jobName: 'Mac mac_host_engine 1',
              creationTime: DateTime(2026, 8, 5, 10, 0).millisecondsSinceEpoch,
              startTime: DateTime(2026, 8, 5, 10, 5, 0).millisecondsSinceEpoch,
              endTime: DateTime(2026, 8, 5, 11, 20, 34).millisecondsSinceEpoch,
              status: TaskStatus.succeeded,
              summary: 'Attempt 1 passed',
            ),
            PresubmitJobResponse(
              attemptNumber: 2,
              jobName: 'Mac mac_host_engine 1',
              creationTime: DateTime(2026, 8, 5, 10, 0).millisecondsSinceEpoch,
              startTime: DateTime(2026, 8, 5, 10, 20).millisecondsSinceEpoch,
              status: TaskStatus.inProgress,
              summary: 'Attempt 2 in progress',
            ),
            PresubmitJobResponse(
              attemptNumber: 3,
              jobName: 'Mac mac_host_engine 1',
              creationTime: DateTime(2026, 8, 5, 10, 30).millisecondsSinceEpoch,
              status: TaskStatus.waitingForBackfill,
              summary: 'Attempt 3 queued',
            ),
            PresubmitJobResponse(
              attemptNumber: 4,
              jobName: 'Mac mac_host_engine 1',
              creationTime: DateTime(2026, 8, 5, 10, 0).millisecondsSinceEpoch,
              startTime: DateTime(2026, 8, 5, 10, 5, 0).millisecondsSinceEpoch,
              endTime: DateTime(2026, 8, 5, 10, 5, 34).millisecondsSinceEpoch,
              status: TaskStatus.succeeded,
              summary: 'Attempt 4 passed',
            ),
            PresubmitJobResponse(
              attemptNumber: 5,
              jobName: 'Mac mac_host_engine 1',
              creationTime: DateTime(2026, 8, 5, 10, 0).millisecondsSinceEpoch,
              startTime: DateTime(2026, 8, 5, 10, 5, 0).millisecondsSinceEpoch,
              endTime: DateTime(2026, 8, 5, 11, 5, 0).millisecondsSinceEpoch,
              status: TaskStatus.succeeded,
              summary: 'Attempt 5 passed',
            ),
            PresubmitJobResponse(
              attemptNumber: 6,
              jobName: 'Mac mac_host_engine 1',
              creationTime: DateTime(2026, 8, 5, 10, 0).millisecondsSinceEpoch,
              startTime: DateTime(
                2026,
                8,
                5,
                10,
                5,
                0,
                0,
              ).millisecondsSinceEpoch,
              endTime: DateTime(
                2026,
                8,
                5,
                10,
                5,
                0,
                123,
              ).millisecondsSinceEpoch,
              status: TaskStatus.succeeded,
              summary: 'Attempt 6 passed',
            ),
            PresubmitJobResponse(
              attemptNumber: 7,
              jobName: 'Mac mac_host_engine 1',
              creationTime: DateTime(2026, 8, 5, 10, 0).millisecondsSinceEpoch,
              startTime: DateTime(
                2026,
                8,
                5,
                10,
                5,
                0,
                0,
              ).millisecondsSinceEpoch,
              endTime: DateTime(2026, 8, 5, 10, 5, 0, 0).millisecondsSinceEpoch,
              status: TaskStatus.succeeded,
              summary: 'Attempt 7 passed',
            ),
          ]),
        );

        await tester.runAsync(() async {
          await tester.pumpWidget(
            createPreSubmitView({'repo': 'flutter', 'sha': mockSha}),
          );
          for (var i = 0; i < 50; i++) {
            await tester.pump();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            if (find
                .textContaining('Execution Details')
                .evaluate()
                .isNotEmpty) {
              break;
            }
          }
        });
        await tester.pumpAndSettle();

        await tester.tap(find.textContaining('mac_host_engine').first);
        await tester.pumpAndSettle();

        expect(find.text('Execution Details'), findsOneWidget);

        // Attempt 1: Both Start and End
        expect(
          find.textContaining(
            'Duration: 1h 15m 34s    Start: 8/5/2026 10:05:00    End: 8/5/2026 11:20:34',
          ),
          findsOneWidget,
        );

        // Switch to Attempt 2: Only Start
        await tester.tap(find.text('#2'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Start: 8/5/2026 10:20:00'), findsOneWidget);
        expect(find.textContaining('End:'), findsNothing);

        // Switch to Attempt 3: Only Creation
        await tester.tap(find.text('#3'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Created: 8/5/2026 10:30:00'),
          findsOneWidget,
        );
        expect(find.textContaining('Start:'), findsNothing);

        // Switch to Attempt 4: Only seconds duration
        await tester.tap(find.text('#4'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(
            'Duration: 34s    Start: 8/5/2026 10:05:00    End: 8/5/2026 10:05:34',
          ),
          findsOneWidget,
        );

        // Switch to Attempt 5: Only hours duration
        await tester.tap(find.text('#5'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(
            'Duration: 1h    Start: 8/5/2026 10:05:00    End: 8/5/2026 11:05:00',
          ),
          findsOneWidget,
        );

        // Switch to Attempt 6: Milliseconds duration
        await tester.tap(find.text('#6'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(
            'Duration: 123ms    Start: 8/5/2026 10:05:00    End: 8/5/2026 10:05:00',
          ),
          findsOneWidget,
        );

        // Switch to Attempt 7: Planck time duration
        await tester.tap(find.text('#7'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(
            'Duration: Planck time    Start: 8/5/2026 10:05:00    End: 8/5/2026 10:05:00',
          ),
          findsOneWidget,
        );
      },
    );

    group('formatDuration', () {
      test('formats hours, minutes, and seconds correctly', () {
        expect(
          formatDuration(const Duration(hours: 1, minutes: 12, seconds: 34)),
          'Duration: 1h 12m 34s',
        );
        expect(
          formatDuration(const Duration(hours: 2, seconds: 5)),
          'Duration: 2h 5s',
        );
        expect(
          formatDuration(const Duration(minutes: 45, seconds: 12)),
          'Duration: 45m 12s',
        );
        expect(formatDuration(const Duration(minutes: 30)), 'Duration: 30m');
        expect(formatDuration(const Duration(seconds: 15)), 'Duration: 15s');
      });

      test('falls back to milliseconds when h/m/s are zero', () {
        expect(
          formatDuration(const Duration(milliseconds: 123)),
          'Duration: 123ms',
        );
        expect(
          formatDuration(const Duration(hours: 0, milliseconds: 456)),
          'Duration: 456ms',
        );
      });

      test('falls back to microseconds when ms is zero', () {
        expect(
          formatDuration(const Duration(microseconds: 789)),
          'Duration: 789µs',
        );
      });

      test('returns Planck time when all are zero', () {
        expect(formatDuration(Duration.zero), 'Duration: Planck time');
      });
    });
  });

  group('Firebase Analytics', () {
    testWidgets(
      'logs page open, filter dialog, re-run, re-run failed, LUCI UI, and Gemini log analysis',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(2000, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final urlLauncher = FakeUrlLauncher();
        UrlLauncherPlatform.instance = urlLauncher;

        when(mockAuthService.isAuthenticated).thenReturn(true);

        const mockSha = 'decaf_3_real_sha';
        const guardResponse = PresubmitGuardResponse(
          prNum: 123,
          author: 'dash',
          guardStatus: GuardStatus.failed,
          checkRunId: 456,
          enableGeminiLogAnalysis: true,
          stages: [
            PresubmitGuardStage(
              name: 'Engine',
              createdAt: 0,
              jobs: {'Mac mac_host_engine 1': TaskStatus.failed},
            ),
          ],
        );

        when(
          mockCocoonService.fetchPresubmitGuard(
            repo: anyNamed('repo'),
            sha: mockSha,
          ),
        ).thenAnswer((_) async => const CocoonResponse.data(guardResponse));

        when(
          mockCocoonService.fetchPresubmitJobDetails(
            checkRunId: anyNamed('checkRunId'),
            jobName: argThat(contains('mac_host_engine'), named: 'jobName'),
          ),
        ).thenAnswer(
          (_) async => CocoonResponse.data([
            PresubmitJobResponse(
              attemptNumber: 1,
              jobName: 'Mac mac_host_engine 1',
              creationTime: 0,
              status: TaskStatus.failed,
              summary: 'Test failed: Unit Tests',
              buildNumber: 42,
              buildId: '789',
            ),
          ]),
        );

        when(
          mockCocoonService.analyzeLogs(
            idToken: anyNamed('idToken'),
            repo: anyNamed('repo'),
            pr: anyNamed('pr'),
            buildId: Int64(789),
          ),
        ).thenAnswer((_) async => const CocoonResponse.data(null));

        await tester.runAsync(() async {
          await tester.pumpWidget(
            createPreSubmitView({
              'repo': 'flutter',
              'pr': '123',
              'sha': mockSha,
            }),
          );
          for (var i = 0; i < 50; i++) {
            await tester.pump();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            if (find.textContaining('by dash').evaluate().isNotEmpty) break;
          }
        });
        await tester.pumpAndSettle();

        // 1. Page open metric
        verify(
          mockAnalyticsService.logPresubmitPageOpen(
            repo: 'flutter',
            pr: '123',
            sha: mockSha,
          ),
        ).called(1);

        // 2. Filter dialog metric
        await tester.tap(find.text('Filter jobs'));
        await tester.pumpAndSettle();
        verify(
          mockAnalyticsService.logFilterDialogOpened(
            repo: 'flutter',
            pr: '123',
            sha: mockSha,
          ),
        ).called(1);
        await tester.tap(find.textContaining('Show 1 jobs'));
        await tester.pumpAndSettle();

        // 3. Re-run job metric
        await tester.tap(find.widgetWithText(TextButton, 'Re-run'));
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        verify(
          mockAnalyticsService.logRerunJob(
            repo: 'flutter',
            pr: '123',
            jobName: 'Mac mac_host_engine 1',
          ),
        ).called(1);

        // 4. Re-run failed metric
        await tester.tap(find.widgetWithText(TextButton, 'Re-run failed'));
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        verify(
          mockAnalyticsService.logRerunAllFailedJobs(
            repo: 'flutter',
            pr: '123',
          ),
        ).called(1);

        // Select job to view details buttons
        await tester.tap(find.textContaining('mac_host_engine').first);
        await tester.pumpAndSettle();

        // 5. View more details on LUCI UI metric
        await tester.tap(
          find.widgetWithText(ElevatedButton, 'View more details on LUCI UI'),
        );
        await tester.pumpAndSettle();
        verify(
          mockAnalyticsService.logViewLuciUi(
            repo: 'flutter',
            pr: '123',
            jobName: 'Mac mac_host_engine 1',
            buildNumber: 42,
          ),
        ).called(1);

        // 6. Analyze Logs with Gemini metric
        await tester.tap(
          find.widgetWithText(ElevatedButton, 'Analyze Logs with Gemini'),
        );
        await tester.pumpAndSettle();
        verify(
          mockAnalyticsService.logAnalyzeLogsWithGemini(
            repo: 'flutter',
            pr: '123',
            jobName: 'Mac mac_host_engine 1',
            buildId: '789',
          ),
        ).called(1);
      },
    );
  });
}

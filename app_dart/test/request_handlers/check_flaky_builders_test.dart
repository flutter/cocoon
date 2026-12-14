// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/ci_yaml.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/model/proto/internal/scheduler.pb.dart'
    as pb;
import 'package:cocoon_service/src/request_handlers/flaky_handler_utils.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/big_query.dart';
import 'package:cocoon_service/src/service/github_service.dart';
import 'package:github/github.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../src/request_handling/api_request_handler_tester.dart';
import 'check_flaky_builders_test_data.dart';

void main() {
  useTestLoggerPerTest();

  group('Deflake', () {
    late CheckFlakyBuilders handler;
    late ApiRequestHandlerTester tester;
    late FakeHttpRequest request;
    late FakeConfig config;
    late FakeClientContext clientContext;
    late FakeDashboardAuthentication auth;
    late MockBigQueryService mockBigQueryService;
    late MockGitHub mockGitHubClient;
    late MockRepositoriesService mockRepositoriesService;
    late MockIssuesService mockIssuesService;

    late FakeFirestoreService firestore;
    late CacheService cache;
    final fakeNow = DateTime.timestamp();
    late TestSuppression suppression;

    setUp(() {
      request = FakeHttpRequest();

      clientContext = FakeClientContext();
      auth = FakeDashboardAuthentication(clientContext: clientContext);
      mockBigQueryService = MockBigQueryService();
      mockGitHubClient = MockGitHub();
      mockRepositoriesService = MockRepositoriesService();
      mockIssuesService = MockIssuesService();

      firestore = FakeFirestoreService();
      cache = CacheService.inMemory();
      suppression = TestSuppression(
        firestore: firestore,
        cache: cache,
        now: () => fakeNow,
      );

      // when gets the content of .ci.yaml
      when(
        // ignore: discarded_futures
        mockRepositoriesService.getContents(
          captureAny,
          kCiYamlPath,
          ref: anyNamed('ref'),
        ),
      ).thenAnswer((Invocation invocation) {
        return Future<RepositoryContents>.value(
          RepositoryContents(
            file: GitHubFile(content: gitHubEncode(ciYamlContent)),
          ),
        );
      });
      when(mockGitHubClient.repositories).thenReturn(mockRepositoriesService);
      when(mockGitHubClient.issues).thenReturn(mockIssuesService);
      config = FakeConfig(githubService: GithubService(mockGitHubClient));
      tester = ApiRequestHandlerTester(request: request);

      handler = CheckFlakyBuilders(
        config: config,
        authenticationProvider: auth,
        bigQuery: mockBigQueryService,
        testSuppression: suppression,
      );
    });

    test(
      'Unsuppress and comment on issue if the test is no longer flaky with a closed issue',
      () async {
        // When queries flaky data from BigQuery.
        when(
          mockBigQueryService.listRecentBuildRecordsForBuilder(
            kBigQueryProjectId,
            builder: captureAnyNamed('builder'),
            limit: captureAnyNamed('limit'),
          ),
        ).thenAnswer((Invocation invocation) {
          return Future<List<BuilderRecord>>.value(
            semanticsIntegrationTestRecordsAllPassed,
          );
        });

        // When get issue
        when(mockIssuesService.get(captureAny, captureAny)).thenAnswer((_) {
          return Future<Issue>.value(
            Issue(
              number: existingIssueNumber,
              state: 'CLOSED',
              htmlUrl: existingIssueURL,
            ),
          );
        });
        // Mock issue edit for closing
        when(
          mockIssuesService.edit(captureAny, captureAny, captureAny),
        ).thenAnswer((_) => Future<Issue>.value(Issue()));
        // Mock comment creation
        when(
          mockIssuesService.createComment(captureAny, captureAny, captureAny),
        ).thenAnswer((_) => Future<IssueComment>.value(IssueComment()));

        // Seed Firestore with a suppressed test
        final suppressedTest =
            SuppressedTest(
                name: 'Mac_android android_semantics_integration_test',
                repository: 'flutter/flutter',
                issueLink: existingIssueURL,
                isSuppressed: true,
                createTimestamp: fakeNow,
              )
              ..name = firestore.resolveDocumentName(
                SuppressedTest.kCollectionId,
                'doc1',
              );
        firestore.putDocument(suppressedTest);

        config.minimumPassingTestsToDeflake =
            semanticsIntegrationTestRecordsAllPassed.length;
        final result =
            await utf8.decoder
                    .bind((await tester.get(handler)).body as Stream<List<int>>)
                    .transform(json.decoder)
                    .single
                as Map<String, dynamic>;

        // Verify BigQuery is called correctly.
        var captured = verify(
          mockBigQueryService.listRecentBuildRecordsForBuilder(
            captureAny,
            builder: captureAnyNamed('builder'),
            limit: captureAnyNamed('limit'),
          ),
        ).captured;
        expect(captured.length, 3);
        expect(captured[0].toString(), kBigQueryProjectId);
        expect(
          captured[1] as String?,
          expectedSemanticsIntegrationTestBuilderName,
        );
        expect(captured[2] as int?, config.minimumPassingTestsToDeflake);

        // Verify it gets the correct issue.
        captured = verify(
          mockIssuesService.get(captureAny, captureAny),
        ).captured;
        expect(captured.length, 2);
        expect(captured[0], Config.flutterSlug);
        expect(captured[1] as int?, existingIssueNumber);

        // Verify comment is created
        captured = verify(
          mockIssuesService.createComment(captureAny, captureAny, captureAny),
        ).captured;
        expect(captured[1] as int?, existingIssueNumber);
        expect(captured[2] as String, contains('passing for'));

        // Verify issue is closed
        captured = verify(
          mockIssuesService.edit(captureAny, captureAny, captureAny),
        ).captured;
        expect(captured[1] as int?, existingIssueNumber);
        final issueRequest = captured[2] as IssueRequest;
        expect(issueRequest.state, 'closed');

        // Verify test is UNSUPPRESSED in firestore
        expect(
          firestore,
          existsInStorage(SuppressedTest.metadata, [
            isSuppressedTest
                .hasTestName('Mac_android android_semantics_integration_test')
                .hasIsSuppressed(isFalse),
          ]),
        );

        expect(result['Status'], 'success');
      },
    );

    test('Do not unsuppress if the builder is in the ignored list', () async {
      // If the list is empty; we can't properly test.
      if (CheckFlakyBuilders.ignoredBuilders.isEmpty) {
        return;
      }
      final ignoredBuilder = CheckFlakyBuilders.ignoredBuilders.first;

      // when gets the content of .ci.yaml
      when(
        mockRepositoriesService.getContents(
          captureAny,
          kCiYamlPath,
          ref: anyNamed('ref'),
        ),
      ).thenAnswer((Invocation invocation) {
        return Future<RepositoryContents>.value(
          RepositoryContents(
            file: GitHubFile(
              content: gitHubEncode(ciYamlContentFlakyInIgnoreList),
            ),
          ),
        );
      });

      // Seed Firestore with a suppressed test that is ignored
      final suppressedTest =
          SuppressedTest(
              name: ignoredBuilder,
              repository: 'flutter/flutter',
              issueLink: 'https://github.com/flutter/flutter/issues/1',
              isSuppressed: true,
              createTimestamp: fakeNow,
            )
            ..name = firestore.resolveDocumentName(
              SuppressedTest.kCollectionId,
              'ignored_doc',
            );
      firestore.putDocument(suppressedTest);

      config.minimumPassingTestsToDeflake =
          semanticsIntegrationTestRecordsAllPassed.length;
      final result =
          await utf8.decoder
                  .bind((await tester.get(handler)).body as Stream<List<int>>)
                  .transform(json.decoder)
                  .single
              as Map<String, dynamic>;

      // Verify firestore remains suppressed
      expect(
        firestore,
        existsInStorage(SuppressedTest.metadata, [
          isSuppressedTest.hasTestName(ignoredBuilder).hasIsSuppressed(isTrue),
        ]),
      );

      expect(result['Status'], 'success');
    });

    test('Do not un-suppress if the issue is still open', () async {
      // When queries flaky data from BigQuery.
      when(
        mockBigQueryService.listRecentBuildRecordsForBuilder(
          kBigQueryProjectId,
          builder: captureAnyNamed('builder'),
          limit: captureAnyNamed('limit'),
        ),
      ).thenAnswer((Invocation invocation) {
        return Future<List<BuilderRecord>>.value(
          semanticsIntegrationTestRecordsAllPassed,
        );
      });

      // Seed Firestore with a suppressed test
      final suppressedTest =
          SuppressedTest(
              name: 'Mac_android android_semantics_integration_test',
              repository: 'flutter/flutter',
              issueLink: existingIssueURL,
              isSuppressed: true,
              createTimestamp: fakeNow,
            )
            ..name = firestore.resolveDocumentName(
              SuppressedTest.kCollectionId,
              'doc1',
            );
      firestore.putDocument(suppressedTest);

      // When get issue
      when(mockIssuesService.get(captureAny, captureAny)).thenAnswer((_) {
        return Future<Issue>.value(
          Issue(
            number: existingIssueNumber,
            state: 'OPEN',
            htmlUrl: existingIssueURL,
          ),
        );
      });
      config.minimumPassingTestsToDeflake =
          semanticsIntegrationTestRecordsAllPassed.length;
      final result =
          await utf8.decoder
                  .bind((await tester.get(handler)).body as Stream<List<int>>)
                  .transform(json.decoder)
                  .single
              as Map<String, dynamic>;

      // Verify it gets the correct issue.
      final captured = verify(
        mockIssuesService.get(captureAny, captureAny),
      ).captured;
      expect(captured.length, 2);
      expect(captured[0], Config.flutterSlug);
      expect(captured[1] as int?, existingIssueNumber);

      // Verify comment is not created: that's the job of UpdateExistingFlakyIssue
      // right now.
      verifyNever(
        mockIssuesService.createComment(captureAny, captureAny, captureAny),
      );

      // Verify firestore remains suppressed
      expect(
        firestore,
        existsInStorage(SuppressedTest.metadata, [
          isSuppressedTest
              .hasTestName('Mac_android android_semantics_integration_test')
              .hasIsSuppressed(isTrue),
        ]),
      );

      expect(result['Status'], 'success');
    });

    test('Do not unsuppress if the records have failed runs', () async {
      // When queries flaky data from BigQuery.
      when(
        mockBigQueryService.listRecentBuildRecordsForBuilder(
          kBigQueryProjectId,
          builder: captureAnyNamed('builder'),
          limit: captureAnyNamed('limit'),
        ),
      ).thenAnswer((Invocation invocation) {
        return Future<List<BuilderRecord>>.value(
          semanticsIntegrationTestRecordsFailed,
        );
      });

      // Seed Firestore with a suppressed test
      final suppressedTest =
          SuppressedTest(
              name: 'Mac_android android_semantics_integration_test',
              repository: 'flutter/flutter',
              issueLink: existingIssueURL,
              isSuppressed: true,
              createTimestamp: fakeNow,
            )
            ..name = firestore.resolveDocumentName(
              SuppressedTest.kCollectionId,
              'doc1',
            );
      firestore.putDocument(suppressedTest);

      // When get issue
      when(mockIssuesService.get(captureAny, captureAny)).thenAnswer((_) {
        return Future<Issue>.value(
          Issue(
            number: existingIssueNumber,
            state: 'CLOSED',
            htmlUrl: existingIssueURL,
            closedAt: fakeNow.subtract(const Duration(days: 50)),
          ),
        );
      });

      config.minimumPassingTestsToDeflake =
          semanticsIntegrationTestRecordsFailed.length;
      final result =
          await utf8.decoder
                  .bind((await tester.get(handler)).body as Stream<List<int>>)
                  .transform(json.decoder)
                  .single
              as Map<String, dynamic>;

      // Verify firestore remains suppressed
      expect(
        firestore,
        existsInStorage(SuppressedTest.metadata, [
          isSuppressedTest
              .hasTestName('Mac_android android_semantics_integration_test')
              .hasIsSuppressed(isTrue),
        ]),
      );

      expect(result['Status'], 'success');
    });

    test('Do not unsuppress if the records have flaky runs', () async {
      // When queries flaky data from BigQuery.
      when(
        mockBigQueryService.listRecentBuildRecordsForBuilder(
          kBigQueryProjectId,
          builder: captureAnyNamed('builder'),
          limit: captureAnyNamed('limit'),
        ),
      ).thenAnswer((Invocation invocation) {
        return Future<List<BuilderRecord>>.value(
          semanticsIntegrationTestRecordsFlaky,
        );
      });

      // Seed Firestore with a suppressed test
      final suppressedTest =
          SuppressedTest(
              name: 'Mac_android android_semantics_integration_test',
              repository: 'flutter/flutter',
              issueLink: existingIssueURL,
              isSuppressed: true,
              createTimestamp: fakeNow,
            )
            ..name = firestore.resolveDocumentName(
              SuppressedTest.kCollectionId,
              'doc1',
            );
      firestore.putDocument(suppressedTest);

      // When get issue
      when(mockIssuesService.get(captureAny, captureAny)).thenAnswer((_) {
        return Future<Issue>.value(
          Issue(
            number: existingIssueNumber,
            state: 'CLOSED',
            htmlUrl: existingIssueURL,
            closedAt: fakeNow.subtract(const Duration(days: 50)),
          ),
        );
      });

      config.minimumPassingTestsToDeflake =
          semanticsIntegrationTestRecordsFlaky.length;
      final result =
          await utf8.decoder
                  .bind((await tester.get(handler)).body as Stream<List<int>>)
                  .transform(json.decoder)
                  .single
              as Map<String, dynamic>;

      // Verify firestore remains suppressed
      expect(
        firestore,
        existsInStorage(SuppressedTest.metadata, [
          isSuppressedTest
              .hasTestName('Mac_android android_semantics_integration_test')
              .hasIsSuppressed(isTrue),
        ]),
      );

      expect(result['Status'], 'success');
    });

    test('Do not unsuppress if not enough records', () async {
      // When queries flaky data from BigQuery.
      when(
        mockBigQueryService.listRecentBuildRecordsForBuilder(
          kBigQueryProjectId,
          builder: captureAnyNamed('builder'),
          limit: captureAnyNamed('limit'),
        ),
      ).thenAnswer((Invocation invocation) {
        return Future<List<BuilderRecord>>.value(
          semanticsIntegrationTestRecordsAllPassed,
        );
      });

      // Seed Firestore with a suppressed test
      final suppressedTest =
          SuppressedTest(
              name: 'Mac_android android_semantics_integration_test',
              repository: 'flutter/flutter',
              issueLink: existingIssueURL,
              isSuppressed: true,
              createTimestamp: fakeNow,
            )
            ..name = firestore.resolveDocumentName(
              SuppressedTest.kCollectionId,
              'doc1',
            );
      firestore.putDocument(suppressedTest);

      // When get issue
      when(mockIssuesService.get(captureAny, captureAny)).thenAnswer((_) {
        return Future<Issue>.value(
          Issue(
            number: existingIssueNumber,
            state: 'CLOSED',
            htmlUrl: existingIssueURL,
            closedAt: fakeNow.subtract(const Duration(days: 50)),
          ),
        );
      });

      config.minimumPassingTestsToDeflake =
          semanticsIntegrationTestRecordsAllPassed.length + 1;
      final result =
          await utf8.decoder
                  .bind((await tester.get(handler)).body as Stream<List<int>>)
                  .transform(json.decoder)
                  .single
              as Map<String, dynamic>;

      // Verify firestore remains suppressed
      expect(
        firestore,
        existsInStorage(SuppressedTest.metadata, [
          isSuppressedTest
              .hasTestName('Mac_android android_semantics_integration_test')
              .hasIsSuppressed(isTrue),
        ]),
      );

      expect(result['Status'], 'success');
    });

    test('getIgnoreFlakiness handles non-existing builder name', () async {
      final ci = loadYaml(ciYamlContent) as YamlMap?;
      final unCheckedSchedulerConfig = pb.SchedulerConfig()
        ..mergeFromProto3Json(ci);
      final ciYaml = CiYamlSet(
        slug: Config.flutterSlug,
        branch: Config.defaultBranch(Config.flutterSlug),
        yamls: {CiType.any: unCheckedSchedulerConfig},
      );
      CheckFlakyBuilders.getIgnoreFlakiness('Non_existing', ciYaml);
    });

    test(
      'Unsuppresses flutter/packages test and comments on flutter/flutter issue when repo=flutter/packages',
      () async {
        const packagesCiYaml = '''
enabled_branches:
  - main

targets:
  - name: Linux custom_package_tests stable
    scheduler: luci
''';
        final packagesRequest = FakeHttpRequest(
          queryParametersValue: <String, dynamic>{kRepoKey: 'flutter/packages'},
        );
        tester = ApiRequestHandlerTester(request: packagesRequest);

        when(
          mockRepositoriesService.getContents(
            Config.packagesSlug,
            kCiYamlPath,
            ref: 'main',
          ),
        ).thenAnswer((_) async {
          return RepositoryContents(
            file: GitHubFile(content: gitHubEncode(packagesCiYaml)),
          );
        });

        when(
          mockBigQueryService.listRecentBuildRecordsForBuilder(
            kBigQueryProjectId,
            builder: 'Linux custom_package_tests stable',
            limit: semanticsIntegrationTestRecordsAllPassed.length,
            repo: 'packages',
            branch: 'main',
          ),
        ).thenAnswer((_) async => semanticsIntegrationTestRecordsAllPassed);

        when(
          mockIssuesService.get(Config.flutterSlug, existingIssueNumber),
        ).thenAnswer((_) async {
          return Issue(
            number: existingIssueNumber,
            state: 'CLOSED',
            htmlUrl: existingIssueURL,
          );
        });
        when(
          mockIssuesService.edit(captureAny, captureAny, captureAny),
        ).thenAnswer((_) async => Issue());
        when(
          mockIssuesService.createComment(captureAny, captureAny, captureAny),
        ).thenAnswer((_) async => IssueComment());

        final suppressedPackagesTest =
            SuppressedTest(
                name: 'Linux custom_package_tests stable',
                repository: 'flutter/packages',
                issueLink: existingIssueURL,
                isSuppressed: true,
                createTimestamp: fakeNow,
              )
              ..name = firestore.resolveDocumentName(
                SuppressedTest.kCollectionId,
                'pkg_doc',
              );
        firestore.putDocument(suppressedPackagesTest);

        config.minimumPassingTestsToDeflake =
            semanticsIntegrationTestRecordsAllPassed.length;
        final result =
            await utf8.decoder
                    .bind((await tester.get(handler)).body as Stream<List<int>>)
                    .transform(json.decoder)
                    .single
                as Map<String, dynamic>;

        expect(result['Status'], 'success');

        // Verify issue comment & close happened on Config.flutterSlug.
        final commentCaptured = verify(
          mockIssuesService.createComment(captureAny, captureAny, captureAny),
        ).captured;
        expect(commentCaptured[0], Config.flutterSlug);
        expect(commentCaptured[1], existingIssueNumber);

        final closeCaptured = verify(
          mockIssuesService.edit(captureAny, captureAny, captureAny),
        ).captured;
        expect(closeCaptured[0], Config.flutterSlug);
        expect(closeCaptured[1], existingIssueNumber);

        // Verify test is unsuppressed in Firestore under flutter/packages.
        expect(
          firestore,
          existsInStorage(SuppressedTest.metadata, [
            isSuppressedTest
                .hasTestName('Linux custom_package_tests stable')
                .hasRepository('flutter/packages')
                .hasIsSuppressed(isFalse),
          ]),
        );
      },
    );

    test(
      'Throws InternalServerError when .ci.yaml is empty or invalid',
      () async {
        when(
          mockRepositoriesService.getContents(
            Config.flutterSlug,
            kCiYamlPath,
            ref: 'master',
          ),
        ).thenAnswer(
          (_) async => RepositoryContents(
            file: GitHubFile(content: gitHubEncode('not a map')),
          ),
        );

        await expectLater(
          tester.get(handler),
          throwsA(isA<InternalServerError>()),
        );
      },
    );
  });
}

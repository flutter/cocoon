// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/request_handlers/backfill_want_lgtm.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/flags/want_lgtm_flags.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_backfiller.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_check_writer.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_graphql.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_reconciler.dart';
import 'package:github/github.dart' as github;
import 'package:github/github.dart';
import 'package:graphql/client.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../src/request_handling/api_request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late FakeConfig config;
  late ApiRequestHandlerTester tester;
  late FakeFirestoreService firestore;
  late CacheService cache;
  late FakeGraphQLClient fakeGraphQLClient;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late BackfillWantLgtm handler;

  Future<Map<String, Object?>> decodeBody(
    Stream<List<int>> responseBody,
  ) async {
    final raw = await utf8.decodeStream(responseBody);
    return jsonDecode(raw) as Map<String, Object?>;
  }

  Map<String, Object?> openPrsResponse({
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

  Map<String, Object?> openPrNode({
    required int number,
    String headRefOid = 'sha_abc',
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

  setUp(() {
    firestore = FakeFirestoreService();
    cache = CacheService.inMemory();
    fakeGraphQLClient = FakeGraphQLClient();
    mockGithubChecksUtil = MockGithubChecksUtil();
    config = FakeConfig(
      githubAppIdValue: '64368',
      githubGraphQLClient: fakeGraphQLClient,
      rollerAccountsValue: const {'engine-flutter-autoroll'},
      dynamicConfig: DynamicConfig(
        wantLgtm: WantLgtmFlags(
          enabled: true,
          useForAllRepos: false,
          enabledRepos: ['flutter/cocoon', 'flutter/flutter'],
          requiredRepos: ['flutter/cocoon'],
        ),
      ),
    );
    tester = ApiRequestHandlerTester();
    handler = BackfillWantLgtm(
      config: config,
      authenticationProvider: FakeDashboardAuthentication(),
      cache: cache,
      firestore: firestore,
      githubChecksUtil: mockGithubChecksUtil,
    );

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
    ).thenAnswer((_) async => WantLgtmCheckWriter.checkRunWithId(9001));
  });

  group('BackfillWantLgtm validation', () {
    test('rejects missing repo with HTTP 400', () async {
      await expectLater(
        () => tester.get(handler),
        throwsA(isA<BadRequestException>()),
      );
    });

    for (final invalidRepo in [
      '',
      'flutter',
      '/cocoon',
      'flutter/',
      'flutter/cocoon/extra',
      'flutter/co coon',
    ]) {
      test('rejects malformed repo "$invalidRepo" with HTTP 400', () async {
        tester.request.uri = tester.request.uri.replace(
          queryParameters: {'repo': invalidRepo},
        );
        await expectLater(
          () => tester.get(handler),
          throwsA(isA<BadRequestException>()),
        );
      });
    }

    test('rejects repo not in requiredRepos with HTTP 400', () async {
      tester.request.uri = tester.request.uri.replace(
        queryParameters: {'repo': 'flutter/flutter'},
      );
      await expectLater(
        () => tester.get(handler),
        throwsA(isA<BadRequestException>()),
      );
    });

    test('rejects invalid dry_run value with HTTP 400', () async {
      tester.request.uri = tester.request.uri.replace(
        queryParameters: {'repo': 'flutter/cocoon', 'dry_run': 'maybe'},
      );
      await expectLater(
        () => tester.get(handler),
        throwsA(isA<BadRequestException>()),
      );
    });

    for (final invalidLimit in ['abc', '0', '-5', '1001']) {
      test('rejects invalid limit "$invalidLimit" with HTTP 400', () async {
        tester.request.uri = tester.request.uri.replace(
          queryParameters: {'repo': 'flutter/cocoon', 'limit': invalidLimit},
        );
        await expectLater(
          () => tester.get(handler),
          throwsA(isA<BadRequestException>()),
        );
      });
    }

    for (final invalidAppId in ['not-an-int', '0', '-10']) {
      test(
        'throws InternalServerError (500) for invalid githubAppId "$invalidAppId"',
        () async {
          config.githubAppIdValue = invalidAppId;
          tester.request.uri = tester.request.uri.replace(
            queryParameters: {'repo': 'flutter/cocoon'},
          );
          await expectLater(
            () => tester.get(handler),
            throwsA(isA<InternalServerError>()),
          );
        },
      );
    }
  });

  group('BackfillWantLgtm execution', () {
    test('defaults dry_run to true when omitted and does not mutate', () async {
      fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
        data: openPrsResponse(
          nodes: [
            openPrNode(number: 1, headRefOid: 'sha_1'),
            openPrNode(number: 2, headRefOid: 'sha_2', hasCheckRun: true),
          ],
        ),
      );

      tester.request.uri = tester.request.uri.replace(
        queryParameters: {'repo': 'flutter/cocoon'},
      );

      final response = await tester.get(handler);
      expect(response.statusCode, 200);
      expect(await decodeBody(response.body), {
        'repo': 'flutter/cocoon',
        'dry_run': true,
        'scanned': 2,
        'skipped_existing': 1,
        'backfilled_neutral': 1,
        'backfilled_directive': 0,
        'failed': 0,
        'has_next_page': false,
        'next_cursor': null,
      });
      verifyZeroInteractions(mockGithubChecksUtil);
    });

    test(
      'executes mutations when dry_run=false and forwards cursor and limit',
      () async {
        QueryOptions? capturedOptions;
        fakeGraphQLClient.queryResultForOptions = (QueryOptions options) {
          capturedOptions = options;
          return createFakeQueryResult(
            data: openPrsResponse(
              hasNextPage: true,
              endCursor: 'cursor_2',
              nodes: [
                openPrNode(number: 10, headRefOid: 'sha_10'),
                openPrNode(number: 11, headRefOid: 'sha_11', hasCheckRun: true),
              ],
            ),
          );
        };

        tester.request.uri = tester.request.uri.replace(
          queryParameters: {
            'repo': 'flutter/cocoon',
            'dry_run': 'FALSE',
            'limit': '2',
            'cursor': 'cursor_1',
          },
        );

        final response = await tester.get(handler);
        expect(response.statusCode, 200);
        expect(capturedOptions?.variables, {
          'owner': 'flutter',
          'name': 'cocoon',
          'appId': 64368,
          'pageSize': 2,
          'cursor': 'cursor_1',
        });
        expect(await decodeBody(response.body), {
          'repo': 'flutter/cocoon',
          'dry_run': false,
          'scanned': 2,
          'skipped_existing': 1,
          'backfilled_neutral': 1,
          'backfilled_directive': 0,
          'failed': 0,
          'has_next_page': true,
          'next_cursor': 'cursor_2',
        });
        verify(
          mockGithubChecksUtil.createCheckRun(
            config,
            RepositorySlug('flutter', 'cocoon'),
            'sha_10',
            Config.kWantLgtmCheckName,
            status: github.CheckRunStatus.completed,
            conclusion: github.CheckRunConclusion.neutral,
            detailsUrl: 'https://github.com/flutter/cocoon/pull/10',
            output: anyNamed('output'),
          ),
        ).called(1);
      },
    );

    test('supports injected visibleForTesting backfiller seam', () async {
      fakeGraphQLClient.queryResultForOptions = (_) => createFakeQueryResult(
        data: openPrsResponse(nodes: [openPrNode(number: 5)]),
      );
      final graphQLClient = WantLgtmGraphQLClient(fakeGraphQLClient);
      final checkWriter = WantLgtmCheckWriter(
        config: config,
        githubChecksUtil: mockGithubChecksUtil,
        firestoreService: firestore,
      );
      final customBackfiller = WantLgtmBackfiller(
        graphQLClient: graphQLClient,
        checkWriter: checkWriter,
        reconciler: WantLgtmReconciler(
          config: config,
          graphQLClient: graphQLClient,
          checkWriter: checkWriter,
          firestoreService: firestore,
        ),
        firestoreService: firestore,
        cache: cache,
      );
      final customHandler = BackfillWantLgtm(
        config: config,
        authenticationProvider: FakeDashboardAuthentication(),
        cache: cache,
        firestore: firestore,
        backfiller: customBackfiller,
      );

      tester.request.uri = tester.request.uri.replace(
        queryParameters: {'repo': 'flutter/cocoon', 'dry_run': 'true'},
      );

      final response = await tester.get(customHandler);
      expect(response.statusCode, 200);
      expect(await decodeBody(response.body), {
        'repo': 'flutter/cocoon',
        'dry_run': true,
        'scanned': 1,
        'skipped_existing': 0,
        'backfilled_neutral': 1,
        'backfilled_directive': 0,
        'failed': 0,
        'has_next_page': false,
        'next_cursor': null,
      });
    });
  });
}

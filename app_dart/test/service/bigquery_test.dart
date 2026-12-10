// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/big_query.dart';
import 'package:googleapis/bigquery/v2.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

const String semanticsIntegrationTestResponse = '''
{
  "jobComplete" : true,
  "rows": [
    { "f": [
        { "v": "Mac_android android_semantics_integration_test"},
        { "v": "1" },
        { "v": "2" },
        { "v": "101, 102, 103" },
        { "v": "201, 202, 203" },
        { "v": "abc" },
        { "v": "103" },
        { "v": "0.5"},
        {"v": "2023-06-20"},
        {"v": "2023-06-29"}
      ]
    }
  ]
}
''';

const String noRecordsResponse = '''
{
  "jobComplete" : true
}
''';

const String jobNotCompleteResponse = '''
{
  "jobComplete" : false
}
''';

const String expectedProjectId = 'project-id';

void main() {
  useTestLoggerPerTest();

  late BigQueryService service;
  late MockJobsResource jobsResource;

  setUp(() {
    jobsResource = MockJobsResource();
    service = BigQueryService.forTesting(MockTabledataResource(), jobsResource);
  });

  test('can handle unsuccessful job query', () async {
    // When queries flaky data from BigQuery.
    when(jobsResource.query(captureAny, expectedProjectId)).thenAnswer((
      Invocation invocation,
    ) {
      return Future<QueryResponse>.value(
        QueryResponse.fromJson(
          jsonDecode(jobNotCompleteResponse) as Map<dynamic, dynamic>,
        ),
      );
    });
    var hasError = false;
    try {
      await service.listBuilderStatistic(expectedProjectId);
    } catch (e) {
      expect(e.toString(), 'job does not complete');
      hasError = true;
    }
    expect(hasError, isTrue);
  });

  test('can handle job query', () async {
    // When queries flaky data from BigQuery.
    when(jobsResource.query(captureAny, expectedProjectId)).thenAnswer((
      Invocation invocation,
    ) {
      return Future<QueryResponse>.value(
        QueryResponse.fromJson(
          jsonDecode(semanticsIntegrationTestResponse) as Map<dynamic, dynamic>,
        ),
      );
    });
    final statisticList = await service.listBuilderStatistic(expectedProjectId);
    expect(statisticList.length, 1);
    expect(
      statisticList[0].name,
      'Mac_android android_semantics_integration_test',
    );
    expect(statisticList[0].flakyRate, 0.5);
    expect(statisticList[0].succeededBuilds!.length, 3);
    expect(statisticList[0].succeededBuilds![0], '203');
    expect(statisticList[0].succeededBuilds![1], '202');
    expect(statisticList[0].succeededBuilds![2], '201');
    expect(statisticList[0].flakyBuilds!.length, 3);
    expect(statisticList[0].flakyBuilds![0], '103');
    expect(statisticList[0].flakyBuilds![1], '102');
    expect(statisticList[0].flakyBuilds![2], '101');
    expect(statisticList[0].recentCommit, 'abc');
    expect(statisticList[0].flakyBuildOfRecentCommit, '103');
    expect(statisticList[0].fromDate, '2023-06-20');
    expect(statisticList[0].toDate, '2023-06-29');
  });

  test('return empty statistic list when bigquery returns no rows', () async {
    when(jobsResource.query(captureAny, expectedProjectId)).thenAnswer((
      Invocation invocation,
    ) {
      return Future<QueryResponse>.value(
        QueryResponse.fromJson(
          jsonDecode(noRecordsResponse) as Map<dynamic, dynamic>,
        ),
      );
    });
    final statisticList = await service.listBuilderStatistic(expectedProjectId);
    expect(statisticList, isEmpty);
  });

  test(
    'listBuilderStatistic passes repo and branch parameters and allows stable shards',
    () async {
      when(jobsResource.query(captureAny, expectedProjectId)).thenAnswer((
        Invocation invocation,
      ) {
        return Future<QueryResponse>.value(
          QueryResponse.fromJson(
            jsonDecode(noRecordsResponse) as Map<dynamic, dynamic>,
          ),
        );
      });
      await service.listBuilderStatistic(
        expectedProjectId,
        repo: 'packages',
        branch: 'main',
      );
      final captured =
          verify(
                jobsResource.query(captureAny, expectedProjectId),
              ).captured.single
              as QueryRequest;
      expect(captured.query, getBuilderStatisticQuery);
      expect(captured.query, isNot(contains('%Stable%')));
      expect(captured.query, isNot(contains('% stable %')));
      final params = {
        for (final p in captured.queryParameters!)
          p.name!: p.parameterValue!.value,
      };
      expect(params['REPO'], 'packages');
      expect(params['BRANCH'], 'main');
      expect(params['LIMIT'], '100');
    },
  );

  test('return empty build list when bigquery returns no rows', () async {
    when(jobsResource.query(captureAny, expectedProjectId)).thenAnswer((
      Invocation invocation,
    ) {
      return Future<QueryResponse>.value(
        QueryResponse.fromJson(
          jsonDecode(noRecordsResponse) as Map<dynamic, dynamic>,
        ),
      );
    });
    final records = await service.listRecentBuildRecordsForBuilder(
      expectedProjectId,
      builder: 'test',
      limit: 10,
    );
    expect(records.length, 0);
    final captured =
        verify(
              jobsResource.query(captureAny, expectedProjectId),
            ).captured.single
            as QueryRequest;
    expect(captured.query, getRecordsQuery);
    expect(captured.query, contains('luci_prod_build_status'));
  });

  test(
    'listRecentBuildRecordsForBuilder supports staging bucket and repo/branch',
    () async {
      when(jobsResource.query(captureAny, expectedProjectId)).thenAnswer((
        Invocation invocation,
      ) {
        return Future<QueryResponse>.value(
          QueryResponse.fromJson(
            jsonDecode(noRecordsResponse) as Map<dynamic, dynamic>,
          ),
        );
      });
      await service.listRecentBuildRecordsForBuilder(
        expectedProjectId,
        builder: 'Linux custom_package_tests stable',
        limit: 50,
        bucket: 'staging',
        repo: 'packages',
        branch: 'main',
      );
      final captured =
          verify(
                jobsResource.query(captureAny, expectedProjectId),
              ).captured.single
              as QueryRequest;
      expect(captured.query, getStagingRecordsQuery);
      expect(captured.query, contains('luci_staging_build_status'));
      final params = {
        for (final p in captured.queryParameters!)
          p.name!: p.parameterValue!.value,
      };
      expect(params['BUILDER_NAME'], 'Linux custom_package_tests stable');
      expect(params['LIMIT'], '50');
      expect(params['REPO'], 'packages');
      expect(params['BRANCH'], 'main');
    },
  );
}

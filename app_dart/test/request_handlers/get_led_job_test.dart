// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/request_handlers/get_led_job.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/build_bucket_client.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:test/test.dart';

import '../src/request_handling/request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late FakeConfig config;
  late FakeFirestoreService firestore;
  late FakeCiYamlFetcher ciYamlFetcher;
  late FakeBuildBucketClient buildBucketClient;
  late FakeLuciBuildService luciBuildService;
  late FakeContentAwareHashService contentAwareHashService;
  late RequestHandlerTester tester;
  late GetLedJob handler;

  setUp(() {
    config = FakeConfig();
    firestore = FakeFirestoreService();
    ciYamlFetcher = FakeCiYamlFetcher();
    buildBucketClient = FakeBuildBucketClient();
    luciBuildService = FakeLuciBuildService(
      config: config,
      firestore: firestore,
      buildBucketClient: buildBucketClient,
    );
    contentAwareHashService = FakeContentAwareHashService(config: config);
    tester = RequestHandlerTester();
    handler = GetLedJob(
      config: config,
      firestore: firestore,
      ciYamlFetcher: ciYamlFetcher,
      luciBuildService: luciBuildService,
      contentAwareHashService: contentAwareHashService,
    );
  });

  Future<Map<String, Object?>> decodeHandlerBody() async {
    final response = await tester.get(handler);
    return await utf8.decoder
            .bind(response.body as Stream<List<int>>)
            .transform(json.decoder)
            .single
        as Map<String, Object?>;
  }

  test('returns 400 when builder parameter is missing or empty', () async {
    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'bucket': 'prod'},
    );
    await expectLater(tester.get(handler), throwsA(isA<BadRequestException>()));

    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': '', 'bucket': 'prod'},
    );
    await expectLater(tester.get(handler), throwsA(isA<BadRequestException>()));
  });

  test('returns 400 when bucket parameter is missing or invalid', () async {
    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux A'},
    );
    await expectLater(tester.get(handler), throwsA(isA<BadRequestException>()));

    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux A', 'bucket': 'invalid'},
    );
    await expectLater(tester.get(handler), throwsA(isA<BadRequestException>()));
  });

  test('returns 400 for dart-internal builder', () async {
    tester.request.uri = tester.request.uri.replace(
      queryParameters: {
        'builder': 'Linux flutter_release_builder',
        'bucket': 'prod',
      },
    );
    await expectLater(tester.get(handler), throwsA(isA<BadRequestException>()));
  });

  test('returns 400 for unsupported repo', () async {
    tester.request.uri = tester.request.uri.replace(
      queryParameters: {
        'builder': 'Linux A',
        'bucket': 'prod',
        'repo': 'unknown-repo',
      },
    );
    await expectLater(tester.get(handler), throwsA(isA<BadRequestException>()));
  });

  test('returns 400 for empty branch', () async {
    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux A', 'bucket': 'prod', 'branch': ''},
    );
    await expectLater(tester.get(handler), throwsA(isA<BadRequestException>()));
  });

  test('returns 404 when no commits exist on branch', () async {
    tester.request.uri = tester.request.uri.replace(
      queryParameters: {
        'builder': 'Linux A',
        'bucket': 'prod',
        'branch': 'nonexistent',
      },
    );
    await expectLater(tester.get(handler), throwsA(isA<NotFoundException>()));
  });

  test('returns 404 when target is not found in .ci.yaml', () async {
    firestore.putDocument(
      generateFirestoreCommit(
        1,
        sha: 'sha1',
        repo: 'flutter',
        branch: 'master',
      ),
    );
    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux DoesNotExist', 'bucket': 'prod'},
    );
    await expectLater(tester.get(handler), throwsA(isA<NotFoundException>()));
  });

  test('returns led job definition for prod with content_hash', () async {
    firestore.putDocument(
      generateFirestoreCommit(
        1,
        sha: 'sha1',
        repo: 'flutter',
        branch: 'master',
      ),
    );
    contentAwareHashService.hashByCommit['sha1'] = 'content-hash-1';
    ciYamlFetcher.setCiYamlFrom('''
enabled_branches:
  - master
targets:
  - name: Linux framework_tests
    recipe: flutter/flutter
    properties:
      shard: framework_tests
''');

    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux framework_tests', 'bucket': 'prod'},
    );

    final body = await decodeHandlerBody();
    final bb = body['buildbucket'] as Map<String, Object?>;
    expect(bb['name'], 'get-builder flutter:prod:Linux framework_tests');
    expect(bb['real_build'], isTrue);

    final build =
        (bb['bbagent_args'] as Map<String, Object?>)['build']
            as Map<String, Object?>;
    final input = build['input'] as Map<String, Object?>;
    final properties = input['properties'] as Map<String, Object?>;
    expect(properties['recipe'], 'flutter/flutter');
    expect(properties['shard'], 'framework_tests');
    expect(properties['git_repo'], 'flutter');
    expect(properties['git_branch'], 'master');
    expect(properties['content_hash'], 'content-hash-1');
    expect(input['gitilesCommit'], {
      'host': 'flutter.googlesource.com',
      'project': 'mirrors/flutter',
      'ref': 'refs/heads/master',
      'id': 'sha1',
    });
  });

  test('finds fusion engine targets and supports try and staging', () async {
    firestore.putDocument(
      generateFirestoreCommit(
        1,
        sha: 'sha2',
        repo: 'flutter',
        branch: 'master',
      ),
    );
    contentAwareHashService.hashByCommit['sha2'] = 'content-hash-2';
    ciYamlFetcher.setCiYamlFrom(
      '''
enabled_branches:
  - master
targets:
  - name: Linux A
    recipe: flutter/flutter
''',
      engine: '''
enabled_branches:
  - master
targets:
  - name: Linux engine_build
    recipe: engine_v2/engine_v2
    properties:
      config_name: linux_host_engine
''',
    );

    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux engine_build', 'bucket': 'try'},
    );
    final tryBody = await decodeHandlerBody();
    final tryBuild =
        ((tryBody['buildbucket'] as Map<String, Object?>)['bbagent_args']
                as Map<String, Object?>)['build']
            as Map<String, Object?>;
    final tryProps =
        (tryBuild['input'] as Map<String, Object?>)['properties']
            as Map<String, Object?>;
    expect(tryProps['config_name'], 'linux_host_engine');
    expect(tryProps['git_url'], 'https://github.com/flutter/flutter');
    expect(tryProps['git_ref'], 'refs/heads/master');
    expect(tryProps, isNot(contains('content_hash')));

    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux engine_build', 'bucket': 'staging'},
    );
    final stagingBody = await decodeHandlerBody();
    final stagingBb = stagingBody['buildbucket'] as Map<String, Object?>;
    expect(stagingBb['name'], 'get-builder flutter:staging:Linux engine_build');
    final stagingBuild =
        (stagingBb['bbagent_args'] as Map<String, Object?>)['build']
            as Map<String, Object?>;
    final stagingProps =
        (stagingBuild['input'] as Map<String, Object?>)['properties']
            as Map<String, Object?>;
    expect(stagingProps['content_hash'], 'content-hash-2');
  });

  test('uses default branch for non-flutter repo', () async {
    firestore.putDocument(
      generateFirestoreCommit(
        1,
        sha: 'pkgsha',
        repo: 'packages',
        branch: Config.defaultBranch(Config.packagesSlug),
      ),
    );
    ciYamlFetcher.setCiYamlFrom('''
enabled_branches:
  - main
targets:
  - name: Linux analyze
    recipe: packages/packages
''');

    tester.request.uri = tester.request.uri.replace(
      queryParameters: {
        'repo': 'packages',
        'builder': 'Linux analyze',
        'bucket': 'try',
      },
    );

    final body = await decodeHandlerBody();
    final build =
        ((body['buildbucket'] as Map<String, Object?>)['bbagent_args']
                as Map<String, Object?>)['build']
            as Map<String, Object?>;
    final properties =
        (build['input'] as Map<String, Object?>)['properties']
            as Map<String, Object?>;
    expect(properties['git_url'], 'https://github.com/flutter/packages');
    expect(properties['git_ref'], 'refs/heads/main');
    expect(properties['git_branch'], 'main');
  });

  test('returns 404 when Buildbucket returns 404', () async {
    firestore.putDocument(
      generateFirestoreCommit(
        1,
        sha: 'sha1',
        repo: 'flutter',
        branch: 'master',
      ),
    );
    buildBucketClient.synthesizeBuildResponse = (_) async {
      throw const BuildBucketException(
        HttpStatus.notFound,
        'builder not found',
      );
    };

    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux A', 'bucket': 'try'},
    );

    await expectLater(
      tester.get(handler),
      throwsA(
        isA<NotFoundException>().having(
          (e) => e.message,
          'message',
          contains('Builder "Linux A" not found in bucket "try"'),
        ),
      ),
    );
  });

  test('returns sanitized 500 on unexpected Buildbucket error', () async {
    firestore.putDocument(
      generateFirestoreCommit(
        1,
        sha: 'sha1',
        repo: 'flutter',
        branch: 'master',
      ),
    );
    buildBucketClient.synthesizeBuildResponse = (_) async {
      throw const BuildBucketException(
        HttpStatus.internalServerError,
        'sensitive upstream details',
      );
    };

    tester.request.uri = tester.request.uri.replace(
      queryParameters: {'builder': 'Linux A', 'bucket': 'prod'},
    );

    await expectLater(
      tester.get(handler),
      throwsA(
        isA<InternalServerError>().having(
          (e) => e.message,
          'message',
          allOf(
            equals('Failed to synthesize led job from Buildbucket'),
            isNot(contains('sensitive upstream details')),
          ),
        ),
      ),
    );
  });
}

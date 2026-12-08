// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/protos.dart' as pb;
import 'package:cocoon_service/src/service/build_bucket_client.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/luci_build_service.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  late LuciBuildService luci;
  late MockBuildBucketClient mockBuildBucketClient;
  late FakeGerritService gerrit;

  setUp(() {
    mockBuildBucketClient = MockBuildBucketClient();
    when(
      mockBuildBucketClient.buildBucketBuildUri,
    ).thenReturn(BuildBucketClient.kDefaultBuildBucketBuildUri);
    gerrit = FakeGerritService();

    luci = LuciBuildService(
      cache: CacheService.inMemory(),
      config: FakeConfig(),
      gerritService: gerrit,
      buildBucketClient: mockBuildBucketClient,
      githubChecksUtil: MockGithubChecksUtil(),
      pubsub: FakePubSub(),
      firestore: FakeFirestoreService(),
    );
  });

  bbv2.Build createSynthesizedBuild({
    required String bucket,
    required String builder,
    String? shadowedBucket,
    String hostname = '',
    int priority = 30,
    bool useBackend = false,
    bool includeAgentPayload = false,
  }) {
    final json = <String, Object?>{
      'builder': {'project': 'flutter', 'bucket': bucket, 'builder': builder},
      'exe': {
        'cipdPackage':
            'flutter/recipe_bundles/flutter.googlesource.com/recipes',
        'cipdVersion': 'refs/heads/main',
        'cmd': ['luciexe'],
      },
      'input': {
        'properties': {
          'builder_only_prop': 'keep-me',
          'recipe': 'old/recipe',
          if (shadowedBucket != null)
            r'$recipe_engine/led': {'shadowed_bucket': shadowedBucket},
        },
        'experiments': ['luci.recipes.use_python3'],
      },
      'tags': [
        {'key': 'builder', 'value': builder},
      ],
      'infra': {
        'buildbucket': {
          if (hostname.isNotEmpty) 'hostname': hostname,
          if (includeAgentPayload)
            'agent': {
              'purposes': {
                'bbagent_utility_packages': 'PURPOSE_BBAGENT_UTILITY',
                'kitchen-checkout': 'PURPOSE_EXE_PAYLOAD',
              },
              'input': {
                'data': {
                  'kitchen-checkout': {
                    'cipd': {
                      'specs': [
                        {
                          'package':
                              'flutter/recipe_bundles/flutter.googlesource.com/recipes',
                          'version': 'refs/heads/main',
                        },
                      ],
                    },
                  },
                },
              },
            },
        },
        if (!useBackend)
          'swarming': {
            'hostname': 'chromium-swarm.appspot.com',
            'priority': priority,
            'taskDimensions': [
              {'key': 'pool', 'value': 'luci.flutter.$bucket'},
              {'key': 'os', 'value': 'Ubuntu-20.04'},
              {'key': 'cpu', 'value': 'x86-64'},
            ],
          }
        else
          'backend': {
            'hostname': 'chromium-swarm.appspot.com',
            'config': {'priority': priority},
            'taskDimensions': [
              {'key': 'pool', 'value': 'luci.flutter.$bucket'},
              {'key': 'os', 'value': 'Ubuntu-20.04'},
            ],
          },
      },
    };
    return bbv2.Build()..mergeFromProto3Json(json);
  }

  test('synthesizes prod led job with full postsubmit properties', () async {
    when(mockBuildBucketClient.synthesizeBuild(any)).thenAnswer((_) async {
      return createSynthesizedBuild(
        bucket: 'prod.shadow',
        shadowedBucket: 'prod',
        builder: 'Linux 1',
      );
    });

    final commit = generateFirestoreCommit(
      1,
      sha: 'abc123',
      branch: 'master',
      repo: 'flutter',
    ).toRef();
    final target = generateTarget(
      1,
      schedulerConfig: pb.SchedulerConfig(enabledBranches: ['master']),
      properties: {
        'recipe': 'devicelab/devicelab',
        'task_name': 'my_task',
        'os': 'Ubuntu-22.04',
        'dependencies': '[{"dependency": "chrome_and_driver", "version": "1"}]',
      },
      platformProperties: {'platform_prop': 'yes'},
      platformDimensions: {'cpu': 'arm64'},
    );

    final job = await luci.synthesizeLedJob(
      commit: commit,
      target: target,
      bucket: 'prod',
      contentHash: 'hash456',
    );

    final captured =
        verify(
              mockBuildBucketClient.synthesizeBuild(captureAny),
            ).captured.single
            as bbv2.SynthesizeBuildRequest;
    expect(captured.builder.project, 'flutter');
    expect(captured.builder.bucket, 'prod');
    expect(captured.builder.builder, 'Linux 1');

    final bb = job['buildbucket'] as Map<String, Object?>;
    expect(bb['name'], 'get-builder flutter:prod:Linux 1');
    expect(bb['final_build_proto_path'], 'build.proto.json');
    expect(bb['real_build'], isTrue);

    final bbagentArgs = bb['bbagent_args'] as Map<String, Object?>;
    final build = bbagentArgs['build'] as Map<String, Object?>;
    expect(build['builder'], {
      'project': 'flutter',
      'bucket': 'prod.shadow',
      'builder': 'Linux 1',
    });

    final input = build['input'] as Map<String, Object?>;
    expect(input['experimental'], isTrue);
    expect(input['experiments'], [
      'luci.non_production',
      'luci.recipes.use_python3',
    ]);
    expect(input['gitilesCommit'], {
      'host': 'flutter.googlesource.com',
      'project': 'mirrors/flutter',
      'ref': 'refs/heads/master',
      'id': 'abc123',
    });

    final properties = input['properties'] as Map<String, Object?>;
    expect(properties['builder_only_prop'], 'keep-me');
    expect(properties[r'$recipe_engine/led'], {'shadowed_bucket': 'prod'});
    expect(properties['recipe'], 'devicelab/devicelab');
    expect(properties['task_name'], 'my_task');
    expect(properties['platform_prop'], 'yes');
    expect(properties['bringup'], isFalse);
    expect(properties['dependencies'], [
      {'dependency': 'chrome_and_driver', 'version': '1'},
    ]);
    expect(properties['git_branch'], 'master');
    expect(properties['git_repo'], 'flutter');
    expect(properties['exe_cipd_version'], 'refs/heads/main');
    expect(properties['content_hash'], 'hash456');
    expect(properties, isNot(contains('git_url')));
    expect(properties, isNot(contains('git_ref')));

    final infra = build['infra'] as Map<String, Object?>;
    final bbInfra = infra['buildbucket'] as Map<String, Object?>;
    expect(bbInfra['hostname'], 'cr-buildbucket.appspot.com');
    expect(bbInfra['experimentReasons'], {
      'luci.non_production': 'EXPERIMENT_REASON_REQUESTED',
    });

    final swarming = infra['swarming'] as Map<String, Object?>;
    expect(swarming['priority'], 40);
    expect(swarming['taskDimensions'], [
      {'key': 'pool', 'value': 'luci.flutter.prod.shadow'},
      {'key': 'cpu', 'value': 'arm64'},
      {'key': 'os', 'value': 'Ubuntu-22.04'},
    ]);

    expect(build['tags'], [
      {'key': 'builder', 'value': 'Linux 1'},
      {'key': 'led-job-name', 'value': 'get-builder flutter:prod:Linux 1'},
      {'key': 'user_agent', 'value': 'led'},
    ]);
  });

  test('synthesizes staging led job with postsubmit properties', () async {
    when(mockBuildBucketClient.synthesizeBuild(any)).thenAnswer((_) async {
      return createSynthesizedBuild(
        bucket: 'staging.shadow',
        shadowedBucket: 'staging',
        builder: 'Linux 1',
      );
    });

    final commit = generateFirestoreCommit(
      1,
      sha: 'deadbeef',
      branch: 'master',
      repo: 'flutter',
    ).toRef();
    final target = generateTarget(1);

    final job = await luci.synthesizeLedJob(
      commit: commit,
      target: target,
      bucket: 'staging',
    );

    final captured =
        verify(
              mockBuildBucketClient.synthesizeBuild(captureAny),
            ).captured.single
            as bbv2.SynthesizeBuildRequest;
    expect(captured.builder.bucket, 'staging');

    final bb = job['buildbucket'] as Map<String, Object?>;
    expect(bb['name'], 'get-builder flutter:staging:Linux 1');
    final build =
        (bb['bbagent_args'] as Map<String, Object?>)['build']
            as Map<String, Object?>;
    final input = build['input'] as Map<String, Object?>;
    expect(input['gitilesCommit'], {
      'host': 'flutter.googlesource.com',
      'project': 'mirrors/flutter',
      'ref': 'refs/heads/master',
      'id': 'deadbeef',
    });
    final properties = input['properties'] as Map<String, Object?>;
    expect(properties, isNot(contains('content_hash')));
  });

  test('synthesizes try led job with presubmit properties', () async {
    when(mockBuildBucketClient.synthesizeBuild(any)).thenAnswer((_) async {
      return createSynthesizedBuild(
        bucket: 'try.shadow',
        shadowedBucket: 'try',
        builder: 'Linux 1',
      );
    });

    final commit = generateFirestoreCommit(
      1,
      sha: 'abc123',
      branch: 'master',
      repo: 'flutter',
    ).toRef();
    final target = generateTarget(1, properties: {'git_branch': 'custom'});

    final job = await luci.synthesizeLedJob(
      commit: commit,
      target: target,
      bucket: 'try',
      contentHash: 'ignored',
    );

    final captured =
        verify(
              mockBuildBucketClient.synthesizeBuild(captureAny),
            ).captured.single
            as bbv2.SynthesizeBuildRequest;
    expect(captured.builder.bucket, 'try');

    final bb = job['buildbucket'] as Map<String, Object?>;
    expect(bb['name'], 'get-builder flutter:try:Linux 1');
    final build =
        (bb['bbagent_args'] as Map<String, Object?>)['build']
            as Map<String, Object?>;
    final input = build['input'] as Map<String, Object?>;
    expect(input, isNot(contains('gitilesCommit')));

    final properties = input['properties'] as Map<String, Object?>;
    expect(properties['git_url'], 'https://github.com/flutter/flutter');
    expect(properties['git_ref'], 'refs/heads/master');
    expect(properties['git_repo'], 'flutter');
    expect(properties['git_branch'], 'custom');
    expect(properties['flutter_realm'], '');
    expect(properties['exe_cipd_version'], 'refs/heads/main');
    expect(properties, isNot(contains('content_hash')));
    expect(properties, isNot(contains('flutter_prebuilt_engine_version')));
  });

  test('omits flutter_realm on try for non-fusion repositories', () async {
    when(mockBuildBucketClient.synthesizeBuild(any)).thenAnswer((_) async {
      return createSynthesizedBuild(bucket: 'try', builder: 'Linux 1');
    });

    final commit = generateFirestoreCommit(
      1,
      sha: 'abc123',
      branch: 'main',
      repo: 'packages',
    ).toRef();
    final target = generateTarget(1, slug: Config.packagesSlug);

    final job = await luci.synthesizeLedJob(
      commit: commit,
      target: target,
      bucket: 'try',
    );

    final bb = job['buildbucket'] as Map<String, Object?>;
    final build =
        (bb['bbagent_args'] as Map<String, Object?>)['build']
            as Map<String, Object?>;
    final properties =
        (build['input'] as Map<String, Object?>)['properties']
            as Map<String, Object?>;
    expect(properties['git_url'], 'https://github.com/flutter/packages');
    expect(properties['git_ref'], 'refs/heads/main');
    expect(properties['git_repo'], 'packages');
    expect(properties['git_branch'], 'main');
    expect(properties, isNot(contains('flutter_realm')));
  });

  test(
    'updates recipe CIPD version and agent payload on release branch',
    () async {
      const branch = 'flutter-3.27-candidate.0';
      gerrit.branchesValue = ['refs/heads/$branch'];
      when(mockBuildBucketClient.synthesizeBuild(any)).thenAnswer((_) async {
        return createSynthesizedBuild(
          bucket: 'prod',
          builder: 'Linux 1',
          includeAgentPayload: true,
        );
      });

      final commit = generateFirestoreCommit(
        1,
        sha: 'rcsha',
        branch: branch,
        repo: 'flutter',
      ).toRef();
      final target = generateTarget(1);

      final job = await luci.synthesizeLedJob(
        commit: commit,
        target: target,
        bucket: 'prod',
      );

      final build =
          ((job['buildbucket'] as Map<String, Object?>)['bbagent_args']
                  as Map<String, Object?>)['build']
              as Map<String, Object?>;
      expect(
        (build['exe'] as Map<String, Object?>)['cipdVersion'],
        'refs/heads/$branch',
      );
      final properties =
          (build['input'] as Map<String, Object?>)['properties']
              as Map<String, Object?>;
      expect(properties['exe_cipd_version'], 'refs/heads/$branch');
      expect(properties['flutter_realm'], '');
      expect(properties, isNot(contains('flutter_prebuilt_engine_version')));

      final agentData =
          ((((build['infra'] as Map<String, Object?>)['buildbucket']
                          as Map<String, Object?>)['agent']
                      as Map<String, Object?>)['input']
                  as Map<String, Object?>)['data']
              as Map<Object?, Object?>;
      final checkout = agentData['kitchen-checkout'] as Map<String, Object?>;
      final specs =
          (checkout['cipd'] as Map<String, Object?>)['specs'] as List<Object?>;
      expect(specs.single, {
        'package': 'flutter/recipe_bundles/flutter.googlesource.com/recipes',
        'version': 'refs/heads/$branch',
      });
    },
  );

  test(
    'sets flutter_prebuilt_engine_version on non-default non-RC branch',
    () async {
      when(mockBuildBucketClient.synthesizeBuild(any)).thenAnswer((_) async {
        return createSynthesizedBuild(bucket: 'prod', builder: 'Linux 1');
      });

      final commit = generateFirestoreCommit(
        1,
        sha: 'expsha',
        branch: 'experimental-branch',
        repo: 'flutter',
      ).toRef();

      final job = await luci.synthesizeLedJob(
        commit: commit,
        target: generateTarget(1),
        bucket: 'prod',
      );

      final build =
          ((job['buildbucket'] as Map<String, Object?>)['bbagent_args']
                  as Map<String, Object?>)['build']
              as Map<String, Object?>;
      final properties =
          (build['input'] as Map<String, Object?>)['properties']
              as Map<String, Object?>;
      expect(properties['flutter_prebuilt_engine_version'], 'expsha');
      expect(properties['flutter_realm'], '');
    },
  );

  test('handles TaskBackend infra and clamps priority to [20, 255]', () async {
    when(mockBuildBucketClient.synthesizeBuild(any)).thenAnswer((_) async {
      return createSynthesizedBuild(
        bucket: 'prod',
        builder: 'Linux 1',
        priority: 250,
        useBackend: true,
      );
    });

    final commit = generateFirestoreCommit(
      1,
      sha: 'abc123',
      branch: 'master',
      repo: 'flutter',
    ).toRef();
    final target = generateTarget(1, properties: {'os': 'Ubuntu-24.04'});

    final job = await luci.synthesizeLedJob(
      commit: commit,
      target: target,
      bucket: 'prod',
    );

    final build =
        ((job['buildbucket'] as Map<String, Object?>)['bbagent_args']
                as Map<String, Object?>)['build']
            as Map<String, Object?>;
    final backend =
        (build['infra'] as Map<String, Object?>)['backend']
            as Map<String, Object?>;
    expect((backend['config'] as Map<String, Object?>)['priority'], 255.0);
    expect(backend['taskDimensions'], [
      {'key': 'pool', 'value': 'luci.flutter.prod'},
      {'key': 'os', 'value': 'Ubuntu-24.04'},
    ]);
  });

  test(
    'clamps low priority to 20 and removes empty-value dimensions',
    () async {
      when(mockBuildBucketClient.synthesizeBuild(any)).thenAnswer((_) async {
        return createSynthesizedBuild(
          bucket: 'prod',
          builder: 'Linux 1',
          priority: 0,
        );
      });

      final commit = generateFirestoreCommit(
        1,
        sha: 'abc123',
        branch: 'master',
        repo: 'flutter',
      ).toRef();
      final target = generateTarget(1, dimensions: {'cpu': ''});

      final job = await luci.synthesizeLedJob(
        commit: commit,
        target: target,
        bucket: 'prod',
      );

      final build =
          ((job['buildbucket'] as Map<String, Object?>)['bbagent_args']
                  as Map<String, Object?>)['build']
              as Map<String, Object?>;
      final swarming =
          (build['infra'] as Map<String, Object?>)['swarming']
              as Map<String, Object?>;
      expect(swarming['priority'], 20);
      expect(swarming['taskDimensions'], [
        {'key': 'pool', 'value': 'luci.flutter.prod'},
        {'key': 'os', 'value': 'Ubuntu-20.04'},
      ]);
    },
  );

  test('throws ArgumentError for unsupported bucket', () async {
    final commit = generateFirestoreCommit(1).toRef();
    await expectLater(
      luci.synthesizeLedJob(
        commit: commit,
        target: generateTarget(1),
        bucket: 'unknown',
      ),
      throwsA(isA<ArgumentError>()),
    );
  });
}

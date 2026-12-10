// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:buildbucket/buildbucket_pb.dart' as bbv2;
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/task.dart' as fs;
import 'package:cocoon_service/src/model/github/checks.dart';
import 'package:cocoon_service/src/service/build_bucket_client.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/luci_build_service.dart';
import 'package:cocoon_service/src/service/luci_build_service/pending_task.dart';
import 'package:cocoon_service/src/service/luci_build_service/user_data.dart';
import 'package:fixnum/fixnum.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

/// Tests [LuciBuildService] public API related to scheduling prod-bot builds.
///
/// Specifically:
/// - [LuciBuildService.schedulePostsubmitBuilds]
/// - [LuciBuildService.reschedulePostsubmitBuildUsingCheckRunEvent]
void main() {
  useTestLoggerPerTest();

  // System under test:
  late LuciBuildService luci;

  // Dependencies (mocked/faked if necessary):
  late MockBuildBucketClient mockBuildBucketClient;
  late MockGithubChecksUtil mockGithubChecksUtil;
  late FakeFirestoreService firestore;
  late FakePubSub pubSub;
  late FakeGerritService gerrit;

  setUp(() {
    mockBuildBucketClient = MockBuildBucketClient();
    mockGithubChecksUtil = MockGithubChecksUtil();
    firestore = FakeFirestoreService();
    pubSub = FakePubSub();
    gerrit = FakeGerritService();

    luci = LuciBuildService(
      cache: CacheService.inMemory(),
      config: FakeConfig(),
      gerritService: gerrit,
      buildBucketClient: mockBuildBucketClient,
      githubChecksUtil: mockGithubChecksUtil,
      pubsub: pubSub,
      firestore: firestore,
    );
  });

  test('schedules a post-submit build outside of flutter/flutter', () async {
    when(
      mockGithubChecksUtil.createCheckRun(
        any,
        Config.packagesSlug,
        any,
        'Linux 1',
      ),
    ).thenAnswer((_) async => generateCheckRun(1));

    final commit = generateFirestoreCommit(1, branch: 'main', repo: 'packages');

    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      return bbv2.ListBuildersResponse(
        builders: [
          bbv2.BuilderItem(
            id: bbv2.BuilderID(
              bucket: 'prod',
              project: 'flutter',
              builder: 'Linux 1',
            ),
          ),
        ],
      );
    });

    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [
          PendingTask(
            target: generateTarget(
              1,
              properties: {
                'recipe': 'devicelab/devicelab',
                'os': 'debian-10.12',
              },
              slug: Config.packagesSlug,
            ),
            taskName: generateFirestoreTask(1, commitSha: commit.sha).taskName,
            priority: LuciBuildService.kDefaultPriority,
            currentAttempt: 1,
          ),
        ],
      ),
      completion(isEmpty),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      scheduleBuild.builder,
      isA<bbv2.BuilderID>()
          .having((b) => b.bucket, 'bucket', 'prod')
          .having((b) => b.builder, 'builder', 'Linux 1'),
    );

    expect(
      scheduleBuild.notify.pubsubTopic,
      'projects/flutter-dashboard/topics/build-bucket-postsubmit',
    );

    expect(
      PostsubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PostsubmitUserData(taskId: fs.TaskId.parse('1_task1_1'), checkRunId: 1),
    );

    expect(scheduleBuild.properties.fields, {
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: false),
      'git_branch': bbv2.Value(stringValue: 'main'),
      'git_repo': bbv2.Value(stringValue: 'packages'),
      'exe_cipd_version': bbv2.Value(stringValue: 'refs/heads/main'),
      'os': bbv2.Value(stringValue: 'debian-10.12'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),
    });

    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'debian-10.12'),
    ]);
  });

  test('does not create a postsubmit checkrun when bringup: true', () async {
    final commit = generateFirestoreCommit(1, branch: 'main', repo: 'packages');

    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      return bbv2.ListBuildersResponse(
        builders: [
          bbv2.BuilderItem(
            id: bbv2.BuilderID(
              bucket: 'prod',
              project: 'flutter',
              builder: 'Linux 1',
            ),
          ),
        ],
      );
    });

    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [
          PendingTask(
            target: generateTarget(
              1,
              properties: {
                'recipe': 'devicelab/devicelab',
                'os': 'debian-10.12',
              },
              slug: Config.packagesSlug,
              bringup: true,
            ),
            taskName: generateFirestoreTask(1, commitSha: commit.sha).taskName,
            priority: LuciBuildService.kDefaultPriority,
            currentAttempt: 1,
          ),
        ],
      ),
      completion(isEmpty),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      scheduleBuild.builder,
      isA<bbv2.BuilderID>()
          .having((b) => b.bucket, 'bucket', 'prod')
          .having((b) => b.builder, 'builder', 'Linux 1'),
    );

    expect(
      scheduleBuild.notify.pubsubTopic,
      'projects/flutter-dashboard/topics/build-bucket-postsubmit',
    );

    expect(
      PostsubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PostsubmitUserData(
        taskId: fs.TaskId.parse('1_task1_1'),
        checkRunId: null /* Bringup */,
      ),
    );

    expect(scheduleBuild.properties.fields, {
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: true),
      'git_branch': bbv2.Value(stringValue: 'main'),
      'git_repo': bbv2.Value(stringValue: 'packages'),
      'exe_cipd_version': bbv2.Value(stringValue: 'refs/heads/main'),
      'os': bbv2.Value(stringValue: 'debian-10.12'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),
    });

    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'debian-10.12'),
    ]);

    verifyNever(
      mockGithubChecksUtil.createCheckRun(
        any,
        Config.packagesSlug,
        any,
        'Linux 1',
      ),
    );
  });

  test('schedules a post-submit build inside of flutter/flutter', () async {
    final commit = generateFirestoreCommit(
      1,
      branch: 'master',
      repo: 'flutter',
    );

    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      return bbv2.ListBuildersResponse(
        builders: [
          bbv2.BuilderItem(
            id: bbv2.BuilderID(
              bucket: 'prod',
              project: 'flutter',
              builder: 'Linux 1',
            ),
          ),
        ],
      );
    });

    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [
          PendingTask(
            target: generateTarget(
              1,
              properties: {
                'recipe': 'devicelab/devicelab',
                'os': 'debian-10.12',
              },
              slug: Config.flutterSlug,
            ),
            taskName: generateFirestoreTask(1, commitSha: commit.sha).taskName,
            priority: LuciBuildService.kDefaultPriority,
            currentAttempt: 1,
          ),
        ],
      ),
      completion(isEmpty),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      scheduleBuild.builder,
      isA<bbv2.BuilderID>()
          .having((b) => b.bucket, 'bucket', 'prod')
          .having((b) => b.builder, 'builder', 'Linux 1'),
    );

    expect(
      scheduleBuild.notify.pubsubTopic,
      'projects/flutter-dashboard/topics/build-bucket-postsubmit',
    );

    expect(
      PostsubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PostsubmitUserData(
        taskId: fs.TaskId.parse('1_task1_1'),
        checkRunId: null /* Uses batch backfiller */,
      ),
    );

    expect(scheduleBuild.properties.fields, {
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: false),
      'git_branch': bbv2.Value(stringValue: 'master'),
      'git_repo': bbv2.Value(stringValue: 'flutter'),
      'exe_cipd_version': bbv2.Value(stringValue: 'refs/heads/main'),
      'os': bbv2.Value(stringValue: 'debian-10.12'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),
    });

    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'debian-10.12'),
    ]);

    verifyNever(
      mockGithubChecksUtil.createCheckRun(
        any,
        Config.flutterSlug,
        any,
        'Linux 1',
      ),
    );
  });

  test('schedules a post-submit build that is a > attempt #1', () async {
    final commit = generateFirestoreCommit(
      1,
      branch: 'master',
      repo: 'flutter',
    );

    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      return bbv2.ListBuildersResponse(
        builders: [
          bbv2.BuilderItem(
            id: bbv2.BuilderID(
              bucket: 'prod',
              project: 'flutter',
              builder: 'Linux 1',
            ),
          ),
        ],
      );
    });

    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [
          PendingTask(
            target: generateTarget(
              1,
              properties: {
                'recipe': 'devicelab/devicelab',
                'os': 'debian-10.12',
              },
              slug: Config.flutterSlug,
            ),
            taskName: generateFirestoreTask(1, commitSha: commit.sha).taskName,
            priority: LuciBuildService.kDefaultPriority,
            currentAttempt: 2,
          ),
        ],
      ),
      completion(isEmpty),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      scheduleBuild.builder,
      isA<bbv2.BuilderID>()
          .having((b) => b.bucket, 'bucket', 'prod')
          .having((b) => b.builder, 'builder', 'Linux 1'),
    );

    expect(
      scheduleBuild.notify.pubsubTopic,
      'projects/flutter-dashboard/topics/build-bucket-postsubmit',
    );

    expect(
      PostsubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PostsubmitUserData(
        taskId: fs.TaskId.parse('1_task1_2'),
        checkRunId: null /* Uses batch backfiller */,
      ),
    );

    expect(scheduleBuild.properties.fields, {
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: false),
      'git_branch': bbv2.Value(stringValue: 'master'),
      'git_repo': bbv2.Value(stringValue: 'flutter'),
      'exe_cipd_version': bbv2.Value(stringValue: 'refs/heads/main'),
      'os': bbv2.Value(stringValue: 'debian-10.12'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),
    });

    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'debian-10.12'),
    ]);

    verifyNever(
      mockGithubChecksUtil.createCheckRun(
        any,
        Config.flutterSlug,
        any,
        'Linux 1',
      ),
    );
  });

  // Regression test for https://github.com/flutter/flutter/issues/170568.
  test('schedules a post-submit release candidate build', () async {
    final commit = generateFirestoreCommit(
      1,
      branch: 'flutter-0.42-candidate.0',
      repo: 'flutter',
    );

    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      return bbv2.ListBuildersResponse(
        builders: [
          bbv2.BuilderItem(
            id: bbv2.BuilderID(
              bucket: 'prod',
              project: 'flutter',
              builder: 'Linux 1',
            ),
          ),
        ],
      );
    });

    gerrit.branchesValue = ['refs/heads/flutter-0.42-candidate.0'];

    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [
          PendingTask(
            target: generateTarget(
              1,
              properties: {
                'recipe': 'devicelab/devicelab',
                'os': 'debian-10.12',
              },
              slug: Config.flutterSlug,
            ),
            taskName: generateFirestoreTask(1, commitSha: commit.sha).taskName,
            priority: LuciBuildService.kDefaultPriority,
            currentAttempt: 1,
          ),
        ],
      ),
      completion(isEmpty),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      scheduleBuild.builder,
      isA<bbv2.BuilderID>()
          .having((b) => b.bucket, 'bucket', 'prod')
          .having((b) => b.builder, 'builder', 'Linux 1'),
    );

    expect(
      scheduleBuild.notify.pubsubTopic,
      'projects/flutter-dashboard/topics/build-bucket-postsubmit',
    );

    expect(
      PostsubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PostsubmitUserData(
        taskId: fs.TaskId.parse('1_task1_1'),
        checkRunId: null /* Uses batch backfiller */,
      ),
    );

    expect(scheduleBuild.properties.fields, {
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: false),
      'git_branch': bbv2.Value(stringValue: 'flutter-0.42-candidate.0'),
      'git_repo': bbv2.Value(stringValue: 'flutter'),
      'exe_cipd_version': bbv2.Value(
        stringValue: 'refs/heads/flutter-0.42-candidate.0',
      ),
      'os': bbv2.Value(stringValue: 'debian-10.12'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),
      // Intentionally omitted: flutter_prebuilt_engine_version
      'flutter_realm': bbv2.Value(stringValue: ''),
    });

    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'debian-10.12'),
    ]);

    verifyNever(
      mockGithubChecksUtil.createCheckRun(
        any,
        Config.flutterSlug,
        any,
        'Linux 1',
      ),
    );
  });

  // Regression test for https://github.com/flutter/flutter/issues/168738.
  test('schedules a post-submit experimental branch build', () async {
    final commit = generateFirestoreCommit(
      1,
      // Notably not a release-candidate branch and not "master".
      branch: 'ios-experimental',
      repo: 'flutter',
    );

    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      return bbv2.ListBuildersResponse(
        builders: [
          bbv2.BuilderItem(
            id: bbv2.BuilderID(
              bucket: 'prod',
              project: 'flutter',
              builder: 'Linux 1',
            ),
          ),
        ],
      );
    });

    // Notably we don't require a recipe branch, and fallback to main.
    gerrit.branchesValue = [];

    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [
          PendingTask(
            target: generateTarget(
              1,
              properties: {
                'recipe': 'devicelab/devicelab',
                'os': 'debian-10.12',
              },
              slug: Config.flutterSlug,
            ),
            taskName: generateFirestoreTask(1, commitSha: commit.sha).taskName,
            priority: LuciBuildService.kDefaultPriority,
            currentAttempt: 1,
          ),
        ],
      ),
      completion(isEmpty),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      scheduleBuild.builder,
      isA<bbv2.BuilderID>()
          .having((b) => b.bucket, 'bucket', 'prod')
          .having((b) => b.builder, 'builder', 'Linux 1'),
    );

    expect(
      scheduleBuild.notify.pubsubTopic,
      'projects/flutter-dashboard/topics/build-bucket-postsubmit',
    );

    expect(
      PostsubmitUserData.fromBytes(scheduleBuild.notify.userData),
      PostsubmitUserData(
        taskId: fs.TaskId.parse('1_task1_1'),
        checkRunId: null /* Uses batch backfiller */,
      ),
    );

    expect(scheduleBuild.properties.fields, {
      'dependencies': bbv2.Value(listValue: bbv2.ListValue()),
      'bringup': bbv2.Value(boolValue: false),
      'git_branch': bbv2.Value(stringValue: 'ios-experimental'),
      'git_repo': bbv2.Value(stringValue: 'flutter'),
      'exe_cipd_version': bbv2.Value(stringValue: 'refs/heads/main'),
      'os': bbv2.Value(stringValue: 'debian-10.12'),
      'recipe': bbv2.Value(stringValue: 'devicelab/devicelab'),

      // Unlike release candidate branches, experimental branches set
      // flutter_prebuilt_engine_version to the commit SHA.
      'flutter_prebuilt_engine_version': bbv2.Value(stringValue: '1'),
      'flutter_realm': bbv2.Value(stringValue: ''),
    });

    expect(scheduleBuild.dimensions, [
      isA<bbv2.RequestedDimension>()
          .having((d) => d.key, 'key', 'os')
          .having((d) => d.value, 'value', 'debian-10.12'),
    ]);

    verifyNever(
      mockGithubChecksUtil.createCheckRun(
        any,
        Config.flutterSlug,
        any,
        'Linux 1',
      ),
    );
  });

  test('schedules a post-submit build with content hash', () async {
    final commit = generateFirestoreCommit(
      1,
      branch: 'master',
      repo: 'flutter',
    );

    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      return bbv2.ListBuildersResponse(
        builders: [
          bbv2.BuilderItem(
            id: bbv2.BuilderID(
              bucket: 'prod',
              project: 'flutter',
              builder: 'Linux 1',
            ),
          ),
        ],
      );
    });

    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [
          PendingTask(
            target: generateTarget(
              1,
              properties: {
                'recipe': 'devicelab/devicelab',
                'os': 'debian-10.12',
              },
              slug: Config.flutterSlug,
            ),
            taskName: generateFirestoreTask(1, commitSha: commit.sha).taskName,
            priority: LuciBuildService.kDefaultPriority,
            currentAttempt: 1,
          ),
        ],
        contentHash: 'abc',
      ),
      completion(isEmpty),
    );

    final bbv2.ScheduleBuildRequest scheduleBuild;
    {
      final batchRequest = bbv2.BatchRequest().createEmptyInstance();
      batchRequest.mergeFromProto3Json(pubSub.messages.single);

      expect(batchRequest.requests, hasLength(1));
      scheduleBuild = batchRequest.requests.single.scheduleBuild;
    }

    expect(
      scheduleBuild.properties.fields,
      containsPair('content_hash', bbv2.Value(stringValue: 'abc')),
    );
  });

  test('does not run a non-existent builder', () async {
    final commit = generateFirestoreCommit(1, branch: 'main', repo: 'flutter');

    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      return bbv2.ListBuildersResponse(
        builders: [
          bbv2.BuilderItem(
            id: bbv2.BuilderID(
              bucket: 'prod',
              project: 'flutter',
              builder: 'Linux 2',
            ),
          ),
        ],
      );
    });

    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [
          PendingTask(
            target: generateTarget(
              1,
              properties: {
                'recipe': 'devicelab/devicelab',
                'os': 'debian-10.12',
              },
              slug: Config.flutterSlug,
            ),
            taskName: generateFirestoreTask(1, commitSha: commit.sha).taskName,
            priority: LuciBuildService.kDefaultPriority,
            currentAttempt: 1,
          ),
        ],
      ),
      completion(isEmpty),
    );

    final batchRequest = bbv2.BatchRequest().createEmptyInstance();
    batchRequest.mergeFromProto3Json(pubSub.messages.single);
    expect(batchRequest.requests, isEmpty);

    verifyNever(
      mockGithubChecksUtil.createCheckRun(
        any,
        Config.flutterSlug,
        any,
        'Linux 1',
      ),
    );
  });

  test('return the original list when hitting buildbucket exception', () async {
    final commit = generateFirestoreCommit(0, repo: 'packages');
    when(mockBuildBucketClient.listBuilders(any)).thenAnswer((_) async {
      throw const BuildBucketException(1, 'error');
    });

    final toBeScheduled = PendingTask(
      target: generateTarget(
        1,
        properties: <String, String>{'os': 'debian-10.12'},
        slug: Config.packagesSlug,
      ),
      taskName: generateFirestoreTask(1).taskName,
      priority: LuciBuildService.kDefaultPriority,
      currentAttempt: 1,
    );
    await expectLater(
      luci.schedulePostsubmitBuilds(
        commit: commit.toRef(),
        toBeScheduled: [toBeScheduled],
      ),
      completion([toBeScheduled]),
    );
  });

  group('reschedulePostsubmitBuildUsingCheckRunEvent', () {
    late CheckRunEvent checkRunEvent;

    setUp(() {
      when(
        mockGithubChecksUtil.createCheckRun(any, any, any, any),
      ).thenAnswer((_) async => generateCheckRun(1, name: 'Linux 1'));

      final pushMessage = generateCheckRunEvent(
        action: 'created',
        numberOfPullRequests: 1,
      );
      final jsonMap = json.decode(pushMessage.data!) as Map<String, Object?>;
      checkRunEvent = CheckRunEvent.fromJson(
        json.decode(jsonMap['2'] as String) as Map<String, Object?>,
      );
    });

    test('reschedules', () async {
      final fsCommit = generateFirestoreCommit(0);

      final fsTask = generateFirestoreTask(0, commitSha: fsCommit.sha);
      firestore.putDocument(fsTask);

      await luci.reschedulePostsubmitBuildUsingCheckRunEvent(
        checkRunEvent,
        commit: fsCommit.toRef(),
        target: generateTarget(0),
        task: fsTask,
      );

      expect(
        firestore,
        existsInStorage(fs.Task.metadata, [
          isTask.hasCurrentAttempt(1),
          isTask.hasCurrentAttempt(2),
        ]),
      );

      expect(pubSub.messages, hasLength(1));
    });

    test(
      'builds the request from the commit, not from an earlier build',
      () async {
        // The newest build of the builder belongs to another commit. It must
        // not be looked up, so none of its tags or properties can be copied.
        when(mockBuildBucketClient.batch(any)).thenAnswer((_) async {
          return bbv2.BatchResponse(
            responses: [
              bbv2.BatchResponse_Response(
                searchBuilds: bbv2.SearchBuildsResponse(
                  builds: [
                    generateBbv2Build(
                      Int64(999),
                      name: checkRunEvent.checkRun!.name!,
                      input: bbv2.Build_Input(
                        properties: bbv2.Struct(
                          fields: {
                            'content_hash': bbv2.Value(
                              stringValue: 'other-hash',
                            ),
                          },
                        ),
                      ),
                      tags: [
                        bbv2.StringPair(
                          key: 'buildset',
                          value: 'commit/git/other',
                        ),
                        bbv2.StringPair(
                          key: 'user_agent',
                          value: 'flutter-cocoon',
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );
        });

        final fsCommit = generateFirestoreCommit(0, sha: 'rerun');

        final fsTask = generateFirestoreTask(0, commitSha: fsCommit.sha);
        firestore.putDocument(fsTask);

        await luci.reschedulePostsubmitBuildUsingCheckRunEvent(
          checkRunEvent,
          commit: fsCommit.toRef(),
          target: generateTarget(0),
          task: fsTask,
        );

        verifyNever(mockBuildBucketClient.batch(any));

        final bbv2.ScheduleBuildRequest scheduleBuild;
        {
          final batchRequest = bbv2.BatchRequest().createEmptyInstance();
          batchRequest.mergeFromProto3Json(pubSub.messages.single);

          expect(batchRequest.requests, hasLength(1));
          scheduleBuild = batchRequest.requests.single.scheduleBuild;
        }

        expect(scheduleBuild.gitilesCommit.id, 'rerun');
        expect(scheduleBuild.priority, LuciBuildService.kRerunPriority);
        expect(
          scheduleBuild.tags,
          allOf(
            contains(bbv2.StringPair(key: 'current_attempt', value: '2')),
            contains(
              bbv2.StringPair(
                key: 'trigger_type',
                value: 'check_run_manual_retry',
              ),
            ),
          ),
        );
        expect(
          scheduleBuild.tags.where((tag) => tag.key == 'buildset'),
          isEmpty,
        );
        expect(
          scheduleBuild.properties.fields.keys,
          allOf(
            containsAll(Config.defaultProperties.keys),
            isNot(contains('content_hash')),
          ),
        );
      },
    );
  });
}

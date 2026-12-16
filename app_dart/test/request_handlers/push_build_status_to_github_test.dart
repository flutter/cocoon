// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:cocoon_common/labels.dart';
import 'package:cocoon_common_test/cocoon_common_test.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server/logging.dart';
import 'package:cocoon_server_test/mocks.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/github_build_status.dart';
import 'package:cocoon_service/src/request_handlers/push_build_status_to_github.dart';
import 'package:cocoon_service/src/request_handling/response.dart';
import 'package:cocoon_service/src/service/big_query.dart';
import 'package:cocoon_service/src/service/build_status_service.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart' as g;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../src/request_handling/api_request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late FakeBuildStatusService buildStatusService;
  late FakeFirestoreService firestore;
  late FakeClientContext clientContext;
  late FakeConfig config;
  late ApiRequestHandlerTester tester;
  late FakeAuthenticatedContext authContext;
  late FakeTabledataResource tabledataResourceApi;
  late PushBuildStatusToGithub handler;
  late MockGitHub github;
  late MockPullRequestsService pullRequestsService;
  late MockIssuesService issuesService;
  late MockRepositoriesService repositoriesService;
  late FakeGithubService githubService;

  const success = GithubBuildStatus.statusSuccess;
  const failure = GithubBuildStatus.statusFailure;
  const unknown = GithubBuildStatus.statusUnknown;

  /// Every status sent to GitHub, as `<head sha>: <state>`, in order.
  late List<String> posts;

  /// The description of every status sent to GitHub, in the order of [posts].
  late List<String?> descriptions;

  /// How GitHub answers a status of `state` posted to the commit `sha`.
  late Future<RepositoryStatus> Function(String sha, String state) answerPost;

  /// GitHub answers a status that it accepts with the status it created.
  Future<RepositoryStatus> accept(String _, String state) async {
    return RepositoryStatus(state: state);
  }

  PullRequest pullRequest(int number, {bool emergency = false}) {
    return generatePullRequest(
      id: number,
      number: number,
      headSha: 'sha$number',
      labels: [if (emergency) IssueLabel(name: kEmergencyLabel)],
    );
  }

  /// Makes [pullRequests] what GitHub lists as the open pull requests.
  void open(List<PullRequest> pullRequests) {
    when(
      pullRequestsService.list(any, base: anyNamed('base')),
    ).thenAnswer((_) => Stream.fromIterable(pullRequests));
  }

  /// Makes [pullRequests] the open pull requests on a fake of the GitHub API,
  /// which is talked to with a real GitHub client instead of a mocked one.
  ///
  /// That has the client deal with the responses: it does not throw for an
  /// error response to a status. Like GitHub, the fake only takes a status in
  /// a state that it knows. It also rejects the statuses for the commits in
  /// [rejected].
  void openOnFakeGitHub(
    List<PullRequest> pullRequests, {
    Set<String> rejected = const {},
  }) {
    const headers = {'content-type': 'application/json'};
    const states = {'error', 'failure', 'pending', 'success'};
    config.githubClient = GitHub(
      client: MockClient((request) async {
        final path = request.url.path;
        if (request.method == 'GET' && path.endsWith('/pulls')) {
          final prs = [
            for (final pr in pullRequests)
              {
                'number': pr.number,
                'head': {'sha': pr.head!.sha},
                'base': {'ref': pr.base!.ref},
                'labels': [
                  for (final label in pr.labels ?? const <IssueLabel>[])
                    {'name': label.name},
                ],
              },
          ];
          return http.Response(jsonEncode(prs), 200, headers: headers);
        }
        if (request.method == 'POST' && path.contains('/statuses/')) {
          final sha = path.split('/').last;
          final status = jsonDecode(request.body) as Map<String, Object?>;
          posts.add('$sha: ${status['state']}');
          descriptions.add(status['description'] as String?);
          if (!states.contains(status['state'])) {
            return http.Response(
              jsonEncode({'message': 'Validation Failed'}),
              422,
              headers: headers,
            );
          }
          if (rejected.contains(sha)) {
            return http.Response(
              jsonEncode({
                'message': 'You have exceeded a secondary rate limit.',
              }),
              403,
              headers: headers,
            );
          }
          return http.Response(jsonEncode(status), 201, headers: headers);
        }
        return http.Response('', 404);
      }),
    );
  }

  /// Stores [status] as the last status posted to each of [pullRequests].
  void record(List<PullRequest> pullRequests, String status) {
    for (final pr in pullRequests) {
      firestore.putDocument(
        generateFirestoreGithubBuildStatus(
          pr.number!,
          head: pr.head!.sha!,
          status: status,
        ),
      );
    }
  }

  /// What Firestore has as the last status posted to each pull request.
  Map<int, String> recorded() {
    return {
      for (final document in firestore.documents)
        if (document.name!.contains('/$kGithubBuildStatusCollectionId/'))
          GithubBuildStatus.fromDocument(document).prNumber:
              GithubBuildStatus.fromDocument(document).status,
    };
  }

  void treeIsGreen() {
    buildStatusService.cumulativeStatus = BuildStatus.success();
  }

  void treeIsRed() {
    buildStatusService.cumulativeStatus = BuildStatus.failure(const [
      'Linux A',
    ]);
  }

  PushBuildStatusToGithub handlerFor(FirestoreService firestore) {
    return PushBuildStatusToGithub(
      config: config,
      authenticationProvider: FakeDashboardAuthentication(
        clientContext: clientContext,
      ),
      buildStatusService: buildStatusService,
      firestore: firestore,
      bigQuery: BigQueryService.forTesting(
        tabledataResourceApi,
        MockJobsResource(),
      ),
    );
  }

  setUp(() async {
    firestore = FakeFirestoreService();
    clientContext = FakeClientContext();
    authContext = FakeAuthenticatedContext(clientContext: clientContext);
    clientContext.isDevelopmentEnvironment = false;
    buildStatusService = FakeBuildStatusService();
    githubService = FakeGithubService();
    tabledataResourceApi = FakeTabledataResource();
    github = MockGitHub();
    pullRequestsService = MockPullRequestsService();
    issuesService = MockIssuesService();
    repositoriesService = MockRepositoriesService();
    config = FakeConfig(githubService: githubService, githubClient: github);
    tester = ApiRequestHandlerTester(context: authContext);
    handler = handlerFor(firestore);

    when(github.pullRequests).thenReturn(pullRequestsService);
    when(github.issues).thenReturn(issuesService);
    when(github.repositories).thenReturn(repositoriesService);
    posts = [];
    descriptions = [];
    answerPost = accept;
    when(repositoriesService.createStatus(any, any, any)).thenAnswer((
      invocation,
    ) {
      final sha = invocation.positionalArguments[1] as String;
      final status = invocation.positionalArguments[2] as CreateStatus;
      posts.add('$sha: ${status.state}');
      descriptions.add(status.description);
      return answerPost(sha, status.state!);
    });
  });

  test('development environment does nothing', () async {
    clientContext.isDevelopmentEnvironment = true;
    config.githubClient = ThrowingGitHub();
    final body = await tester.get(handler);
    expect(body, same(Response.emptyOk));
  });

  group('does not update anything', () {
    test('if there are no PRs', () async {
      when(
        pullRequestsService.list(any, base: anyNamed('base')),
      ).thenAnswer((_) => const Stream<PullRequest>.empty());
      buildStatusService.cumulativeStatus = BuildStatus.success();
      final body = await tester.get(handler);
      final tableDataList = await tabledataResourceApi.list(
        'test',
        'test',
        'test',
      );
      expect(body, same(Response.emptyOk));

      // Test for BigQuery insert
      expect(tableDataList.totalRows, '1');
    });

    test('if pull request is not for the default branch', () async {
      when(pullRequestsService.list(any, base: anyNamed('base'))).thenAnswer(
        (_) => Stream<PullRequest>.value(
          generatePullRequest(id: 1, branch: 'flutter-2.15-candidate.3'),
        ),
      );
      buildStatusService.cumulativeStatus = BuildStatus.success();
      await tester.get(handler);
      verifyNever(repositoriesService.createStatus(any, any, any));
    });

    test('if status has not changed since last update', () async {
      final pr = generatePullRequest(id: 1, headSha: 'sha1');
      when(
        pullRequestsService.list(any, base: anyNamed('base')),
      ).thenAnswer((_) => Stream<PullRequest>.value(pr));
      buildStatusService.cumulativeStatus = BuildStatus.success();

      firestore.putDocument(
        generateFirestoreGithubBuildStatus(
          1,
          pr: pr.number!,
          head: pr.head!.sha!,
        ),
      );

      final body = await tester.get(handler);
      expect(body, same(Response.emptyOk));

      expect(
        firestore,
        existsInStorage(GithubBuildStatus.metadata, [
          isGithubBuildStatus.hasUpdates(0),
        ]),
      );
    });

    test('if there is no pr found for a targeted branch', () async {
      final pr = generatePullRequest(
        id: 1,
        headSha: 'sha1',
        branch: 'test_branch',
      );
      when(
        pullRequestsService.list(any, base: anyNamed('base')),
      ).thenAnswer((_) => Stream<PullRequest>.value(pr));
      buildStatusService.cumulativeStatus = BuildStatus.success();

      firestore.putDocument(
        generateFirestoreGithubBuildStatus(
          1,
          pr: pr.number!,
          head: pr.head!.sha!,
          status: GithubBuildStatus.statusFailure,
        ),
      );

      final body = await tester.get(handler);
      expect(body, same(Response.emptyOk));

      expect(
        firestore,
        existsInStorage(GithubBuildStatus.metadata, [
          isGithubBuildStatus
              .hasUpdates(0)
              .hasStatus(GithubBuildStatus.statusFailure),
        ]),
      );
    });
  });

  test(
    'updates github and Firestore if status has changed since last update',
    () async {
      final pr = generatePullRequest(id: 1, headSha: 'sha1');
      when(
        pullRequestsService.list(any, base: anyNamed('base')),
      ).thenAnswer((_) => Stream<PullRequest>.value(pr));
      buildStatusService.cumulativeStatus = BuildStatus.success();
      firestore.putDocument(
        generateFirestoreGithubBuildStatus(
          1,
          pr: pr.number!,
          head: pr.head!.sha!,
          status: GithubBuildStatus.statusFailure,
        ),
      );

      final body = await tester.get(handler);

      expect(body, same(Response.emptyOk));

      expect(
        firestore,
        existsInStorage(GithubBuildStatus.metadata, [
          isGithubBuildStatus
              .hasUpdates(1)
              .hasStatus(GithubBuildStatus.statusSuccess),
        ]),
      );
    },
  );

  test(
    'updates github and Firestore if the PR has the emergency label',
    () async {
      final pr = generatePullRequest(
        id: 1,
        headSha: 'sha1',
        labels: [IssueLabel(name: kEmergencyLabel)],
      );
      when(
        pullRequestsService.list(any, base: anyNamed('base')),
      ).thenAnswer((_) => Stream<PullRequest>.value(pr));
      buildStatusService.cumulativeStatus = BuildStatus.failure(const [
        'all bad',
      ]);
      firestore.putDocument(
        generateFirestoreGithubBuildStatus(
          1,
          pr: pr.number!,
          head: pr.head!.sha!,
          status: GithubBuildStatus.statusFailure,
        ),
      );

      final body = await tester.get(handler);
      expect(body, same(Response.emptyOk));

      expect(
        firestore,
        existsInStorage(GithubBuildStatus.metadata, [
          isGithubBuildStatus
              .hasUpdates(1)
              .hasStatus(GithubBuildStatus.statusSuccess),
        ]),
      );

      // The pull request can be landed although the tree is red.
      expect(posts, ['sha1: success']);
      expect(descriptions, [config.flutterTreeStatusEmergency]);
    },
  );

  test('posts the emergency description when the tree is green too', () async {
    final pr = pullRequest(1, emergency: true);
    open([pr]);

    treeIsGreen();
    await tester.get(handler);

    expect(posts, ['sha1: success']);
    expect(descriptions, [config.flutterTreeStatusEmergency]);
    expect(recorded(), {1: success});
  });

  test('posts a failure again when the emergency label is removed', () async {
    final pr = pullRequest(1);
    open([pr]);
    record([pr], success);

    treeIsRed();
    await tester.get(handler);

    expect(posts, ['sha1: failure']);
    expect(descriptions, [config.flutterTreeStatusRed]);
    expect(recorded(), {1: failure});
  });

  test('posts again to a PR that has a neutral status on record', () async {
    // A record used to say neutral for a pull request with the emergency label
    // while the tree was red. GitHub does not have that state for a status.
    final pr = pullRequest(1, emergency: true);
    open([pr]);
    record([pr], 'neutral');

    treeIsRed();
    await tester.get(handler);

    expect(posts, ['sha1: success']);
    expect(recorded(), {1: success});
  });

  test('records a pull request it has not posted to before', () async {
    open([pullRequest(1)]);
    treeIsGreen();
    await tester.get(handler);

    expect(posts, ['sha1: success']);
    expect(
      firestore,
      existsInStorage(GithubBuildStatus.metadata, [
        isGithubBuildStatus
            .hasPrNumber(1)
            .hasHead('sha1')
            .hasRepository('flutter/flutter')
            .hasStatus(success)
            .hasUpdates(1),
      ]),
    );

    // The record is stored where the next run looks for it.
    expect(
      firestore.tryPeekDocumentByPath(kGithubBuildStatusCollectionId, 'sha1_1'),
      isNotNull,
    );
    posts.clear();
    await tester.get(handler);
    expect(posts, isEmpty);
  });

  test('posts to the newest pull requests first', () async {
    // It takes minutes for a new status to get to every open pull request.
    open([pullRequest(2), pullRequest(5), pullRequest(1), pullRequest(4)]);
    treeIsRed();
    await tester.get(handler);

    expect(posts, [
      'sha5: failure',
      'sha4: failure',
      'sha2: failure',
      'sha1: failure',
    ]);
  });

  test('reads the records of a batch of pull requests together', () async {
    final flaky = _FlakyFirestoreService(firestore);
    handler = handlerFor(flaky);
    const batchSize = PushBuildStatusToGithub.batchSize;
    final prs = [for (var n = 1; n <= batchSize + 1; n++) pullRequest(n)];
    open(prs);
    record(prs, success);

    treeIsGreen();
    await tester.get(handler);

    // One read for each batch, which finds every record: nothing is posted.
    expect(flaky.reads, [batchSize, 1]);
    expect(posts, isEmpty);
  });

  test('matches the records to the pull requests by name', () async {
    // Firestore returns the records of a batch in no particular order.
    final flaky = _FlakyFirestoreService(firestore)..reverseReads = true;
    handler = handlerFor(flaky);
    final prs = [pullRequest(3), pullRequest(2), pullRequest(1)];
    open(prs);

    // PR 3 shows a red tree and PR 2 a green one. PR 1 has no record yet.
    record([prs[0]], failure);
    record([prs[1]], success);

    treeIsRed();
    await tester.get(handler);

    expect(posts, ['sha2: failure', 'sha1: failure']);
    expect(recorded(), {3: failure, 2: failure, 1: failure});
  });

  // A status is posted to GitHub first and recorded in Firestore afterwards,
  // and a pull request is only posted to when its record differs from the
  // tree. So Firestore must never be left saying that a pull request shows a
  // status that GitHub might not show: nothing would ever correct it.
  group('does not leave Firestore out of step with GitHub', () {
    test('when a run is cut off while posting', () async {
      // Two batches of pull requests, newest first, all showing a green tree.
      const batchSize = PushBuildStatusToGithub.batchSize;
      final prs = [for (var n = batchSize + 1; n >= 1; n--) pullRequest(n)];
      final firstBatch = prs.sublist(0, batchSize);
      open(prs);
      record(prs, success);

      // The tree turns red. The run posts to the first PR and is then cut off
      // while posting to the second, say because its instance is shut down:
      // GitHub may or may not have received that status, and the request never
      // returns.
      treeIsRed();
      final [first, second, ...] = firstBatch;
      final cutOff = Completer<void>();
      answerPost = (sha, state) {
        if (sha != second.head!.sha) {
          return accept(sha, state);
        }
        cutOff.complete();
        return Completer<RepositoryStatus>().future;
      };
      unawaited(
        tester.get(handler).whenComplete(() {
          if (!cutOff.isCompleted) {
            cutOff.completeError(StateError('run ended before cut-off'));
          }
        }),
      );
      await cutOff.future;
      expect(posts, [
        '${first.head!.sha}: failure',
        '${second.head!.sha}: failure',
      ]);

      // Firestore no longer says that either of them shows a green tree.
      expect(recorded(), containsPair(first.number, unknown));
      expect(recorded(), containsPair(second.number, unknown));

      // The tree is green again by the time the next run starts.
      treeIsGreen();
      posts.clear();
      answerPost = accept;
      await tester.get(handler);

      // Both are set back to green. Doing so costs posting to the rest of the
      // batch that was cut off, but to nothing outside of it.
      expect(posts, [for (final pr in firstBatch) '${pr.head!.sha}: success']);
      expect(recorded(), {for (final pr in prs) pr.number: success});
    });

    test('when the records of a batch cannot be read', () async {
      final flaky = _FlakyFirestoreService(firestore);
      handler = handlerFor(flaky);

      // Two batches of pull requests, newest first, all showing a green tree.
      const batchSize = PushBuildStatusToGithub.batchSize;
      final prs = [for (var n = batchSize + 1; n >= 1; n--) pullRequest(n)];
      final firstBatch = prs.sublist(0, batchSize);
      final first = prs.first;
      final last = prs.last;
      open(prs);
      record(prs, success);

      // The tree turns red, and Firestore does not answer for the first batch.
      treeIsRed();
      flaky.failRead = (names) {
        return names.any(
          (name) => name.endsWith('/${first.head!.sha}_${first.number}'),
        );
      };
      final body = await tester.get(handler);
      expect(body, same(Response.emptyOk));

      // That batch is left alone, and the next one is not held up.
      expect(posts, ['${last.head!.sha}: failure']);
      expect(recorded(), {
        for (final pr in firstBatch) pr.number: success,
        last.number: failure,
      });
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              severity: atLeastError,
              message: contains('flutter/flutter#${first.number}'),
            ),
          ),
        ),
      );

      // The next run takes care of it.
      flaky.failRead = null;
      posts.clear();
      await tester.get(handler);
      expect(posts, [for (final pr in firstBatch) '${pr.head!.sha}: failure']);
    });

    test('when GitHub lists a pull request twice', () async {
      // The list is fetched a page at a time. A pull request opened in the
      // meantime moves the others down, so that the last one of a page is also
      // the first one of the next page. Firestore rejects a write that has the
      // same document in it twice.
      handler = handlerFor(_FlakyFirestoreService(firestore));
      final prs = [pullRequest(3), pullRequest(2), pullRequest(1)];
      record(prs, success);

      treeIsRed();
      open([pullRequest(3), pullRequest(2), pullRequest(2), pullRequest(1)]);
      final body = await tester.get(handler);
      expect(body, same(Response.emptyOk));

      // The pull request is posted to once, and what was posted is on record.
      expect(posts, ['sha3: failure', 'sha2: failure', 'sha1: failure']);
      expect(recorded(), {3: failure, 2: failure, 1: failure});
    });

    test('when a pull request has the emergency label', () async {
      final prs = [pullRequest(1, emergency: true)];
      openOnFakeGitHub(prs);
      record(prs, failure);

      treeIsRed();
      await tester.get(handler);

      // GitHub takes the status, so it is on record ...
      expect(posts, ['sha1: success']);
      expect(recorded(), {1: success});

      // ... and it is not posted again on the next run.
      posts.clear();
      await tester.get(handler);
      expect(posts, isEmpty);
    });

    test('when GitHub rejects a status', () async {
      final prs = [pullRequest(2), pullRequest(1)];
      final rejected = {'sha2'};
      openOnFakeGitHub(prs, rejected: rejected);
      record(prs, success);

      treeIsRed();
      await tester.get(handler);

      // PR 1 is not held up, and what PR 2 shows is recorded as unknown.
      expect(posts, ['sha2: failure', 'sha1: failure']);
      expect(recorded(), {2: unknown, 1: failure});
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              severity: atLeastError,
              message: contains('flutter/flutter#2'),
            ),
          ),
        ),
      );

      // The next run tries PR 2 again.
      rejected.clear();
      posts.clear();
      await tester.get(handler);
      expect(posts, ['sha2: failure']);
      expect(recorded(), {2: failure, 1: failure});
    });

    test('when posting a status fails', () async {
      final prs = [pullRequest(2), pullRequest(1)];
      open(prs);
      record(prs, success);

      treeIsRed();
      answerPost = (sha, state) async {
        if (sha == 'sha2') {
          throw StateError('GitHub is unavailable');
        }
        return accept(sha, state);
      };
      await tester.get(handler);

      // PR 1 is not held up, and what PR 2 shows is recorded as unknown.
      expect(posts, ['sha2: failure', 'sha1: failure']);
      expect(recorded(), {2: unknown, 1: failure});

      // The next run tries PR 2 again.
      posts.clear();
      answerPost = accept;
      await tester.get(handler);
      expect(posts, ['sha2: failure']);
      expect(recorded(), {2: failure, 1: failure});
    });

    test('when Firestore fails to set a status to unknown', () async {
      final flaky = _FlakyFirestoreService(firestore);
      handler = handlerFor(flaky);
      final prs = [pullRequest(1), pullRequest(2)];
      open(prs);
      record(prs, success);

      // The tree turns red, but Firestore keeps saying PR 1 shows it as green.
      treeIsRed();
      flaky.rejectWrite = (status) => status.prNumber == 1;
      await tester.get(handler);

      // PR 1 is left alone for now, instead of being posted to regardless.
      expect(posts, ['sha2: failure']);
      expect(recorded(), {1: success, 2: failure});
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              severity: atLeastError,
              message: contains('flutter/flutter#1'),
            ),
          ),
        ),
      );

      // The next run picks it up.
      flaky.rejectWrite = null;
      posts.clear();
      await tester.get(handler);
      expect(posts, ['sha1: failure']);
      expect(recorded(), {1: failure, 2: failure});
    });

    test('when Firestore fails to record a posted status', () async {
      final flaky = _FlakyFirestoreService(firestore);
      handler = handlerFor(flaky);
      final prs = [pullRequest(1), pullRequest(2)];
      open(prs);
      record(prs, success);

      treeIsRed();
      flaky.rejectWrite = (status) {
        return status.prNumber == 1 && status.status == failure;
      };
      await tester.get(handler);

      // Not knowing what PR 1 shows is fine: it only means posting again.
      expect(posts, ['sha2: failure', 'sha1: failure']);
      expect(recorded(), {1: unknown, 2: failure});
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              severity: atLeastError,
              message: contains('flutter/flutter#1'),
            ),
          ),
        ),
      );

      flaky.rejectWrite = null;
      posts.clear();
      await tester.get(handler);
      expect(posts, ['sha1: failure']);
      expect(recorded(), {1: failure, 2: failure});
    });

    test('when Firestore does not say whether a write succeeded', () async {
      final flaky = _FlakyFirestoreService(firestore);
      handler = handlerFor(flaky);
      final prs = [pullRequest(2), pullRequest(1)];
      open(prs);
      record(prs, success);

      treeIsRed();
      flaky.omitWriteStatuses = true;
      await tester.get(handler);

      // Nothing is posted, as the records may still have the old status.
      expect(posts, isEmpty);
      expect(recorded(), {2: success, 1: success});
      expect(
        log,
        bufferedLoggerOf(
          contains(
            logThat(
              severity: atLeastError,
              message: contains('flutter/flutter#2'),
            ),
          ),
        ),
      );
    });

    test('when the status on record is unknown already', () async {
      // As it is after a run that was cut off.
      final flaky = _FlakyFirestoreService(firestore);
      handler = handlerFor(flaky);
      final prs = [pullRequest(1)];
      open(prs);
      record(prs, unknown);

      treeIsRed();
      await tester.get(handler);

      // The record is only written to once, with the status that was posted.
      expect(posts, ['sha1: failure']);
      expect(flaky.writes, [
        [failure],
      ]);
    });

    test('when Firestore is not taking writes at all', () async {
      // Firestore has a status for PR 1, has never heard of PR 2, and has the
      // status of PR 3 as unknown.
      final prs = [pullRequest(3), pullRequest(2), pullRequest(1)];
      open(prs);
      record([prs[2]], success);
      record([prs[0]], unknown);

      treeIsRed();
      firestore.failOnWriteCollection(kGithubBuildStatusCollectionId);
      final body = await tester.get(handler);
      expect(body, same(Response.emptyOk));

      // PR 1 is left alone, as its record cannot be set to unknown. The others
      // are posted to: there is no status on record for them that could end up
      // being wrong.
      expect(posts, ['sha3: failure', 'sha2: failure']);
      expect(recorded(), {3: unknown, 1: success});
    });
  });
}

/// A [FirestoreService] that keeps its documents in a [FakeFirestoreService],
/// notes what is read from it, and can be made to fail.
final class _FlakyFirestoreService extends Fake implements FirestoreService {
  _FlakyFirestoreService(this._firestore);

  final FakeFirestoreService _firestore;

  /// How many documents each read asked for, in the order they were made.
  final reads = <int>[];

  /// The statuses that each write asked to store, in the order they were made.
  final writes = <List<String>>[];

  /// Whether the read of the documents with these [names] fails.
  bool Function(List<String> names)? failRead;

  /// Whether a read returns the documents in the reverse of the order in which
  /// they were asked for. Firestore does not return them in any given order.
  bool reverseReads = false;

  /// Whether a write is answered without saying which documents were written,
  /// in which case none are.
  bool omitWriteStatuses = false;

  /// Whether the write that would store [status] fails.
  ///
  /// Firestore applies each write of a batch on its own, and reports the ones
  /// that fail in [g.BatchWriteResponse.status] instead of failing the request.
  /// [FakeFirestoreService] can only fail the request as a whole, by throwing.
  bool Function(GithubBuildStatus status)? rejectWrite;

  @override
  Future<g.BatchGetDocumentsResponse> batchGetDocuments(
    List<String> names, {
    Transaction? transaction,
  }) async {
    reads.add(names.length);
    if (failRead?.call(names) ?? false) {
      throw g.DetailedApiRequestError(503, 'Firestore is unavailable');
    }
    final response = await _firestore.batchGetDocuments(
      names,
      transaction: transaction,
    );
    return reverseReads ? [...response.reversed] : response;
  }

  @override
  Future<g.BatchWriteResponse> batchWriteDocuments(
    g.BatchWriteRequest request,
    String database,
  ) async {
    // Like Firestore, do not take a request that writes a document twice.
    final names = {for (final write in request.writes!) write.update!.name};
    if (names.length != request.writes!.length) {
      throw g.DetailedApiRequestError(
        400,
        'The same document cannot be written more than once in a single '
        'request.',
      );
    }
    writes.add([
      for (final write in request.writes!)
        GithubBuildStatus.fromDocument(write.update!).status,
    ]);
    if (omitWriteStatuses) {
      return g.BatchWriteResponse();
    }
    final statuses = <g.Status>[];
    for (final write in request.writes!) {
      final status = GithubBuildStatus.fromDocument(write.update!);
      if (rejectWrite?.call(status) ?? false) {
        statuses.add(g.Status(code: 14, message: 'Unavailable'));
        continue;
      }
      final response = await _firestore.batchWriteDocuments(
        g.BatchWriteRequest(writes: [write]),
        database,
      );
      statuses.addAll(response.status!);
    }
    return g.BatchWriteResponse(status: statuses);
  }
}

// Copyright 2025 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/suppressed_test.dart';
import 'package:cocoon_service/src/request_handlers/update_suppressed_test.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/service/cache_service.dart';
import 'package:cocoon_service/src/service/extensions/cache_service_test_suppression.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:cocoon_service/src/service/flags/dynamic_config.dart';
import 'package:cocoon_service/src/service/test_suppression.dart';
import 'package:github/github.dart';
import 'package:test/test.dart';

import '../src/request_handling/api_request_handler_tester.dart';

void main() {
  useTestLoggerPerTest();

  late FakeFirestoreService firestore;
  late ApiRequestHandlerTester tester;
  late UpdateSuppressedTest handler;
  late FakeConfig config;
  late FakeGithubServiceWithIssue githubService;
  late CacheService cache;

  final fakeNow = DateTime.now().toUtc();

  setUp(() {
    firestore = FakeFirestoreService();
    tester = ApiRequestHandlerTester();
    githubService = FakeGithubServiceWithIssue();
    cache = CacheService.inMemory();

    // Enable feature flag by default for most tests
    final dynamicConfig = DynamicConfig.fromJson({
      'dynamicTestSuppression': true,
    });

    config = FakeConfig(
      githubService: githubService,
      dynamicConfig: dynamicConfig,
    );

    final suppression = TestSuppression(
      firestore: firestore,
      cache: cache,
      now: () => fakeNow,
    );

    handler = UpdateSuppressedTest(
      config: config,
      authenticationProvider: FakeDashboardAuthentication(),
      suppressionService: suppression,
    );
  });

  test('throws MethodNotAllowed if feature flag is disabled', () async {
    config.dynamicConfig = DynamicConfig.fromJson({
      'dynamicTestSuppression': false,
    });

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
    });

    await expectLater(tester.post(handler), throwsA(isA<MethodNotAllowed>()));
  });

  test('throws BadRequestException if missing parameters', () async {
    tester.request.body = jsonEncode({
      'testName': 'my_test',
      // Missing repository, action, issueLink
    });

    await expectLater(
      tester.post(handler),
      throwsA(isA<BadRequestException>()),
    );
  });

  test('throws BadRequestException if invalid action', () async {
    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'INVALID',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
    });

    await expectLater(
      tester.post(handler),
      throwsA(isA<BadRequestException>()),
    );
  });

  test('throws BadRequestException if invalid issue link', () async {
    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://example.com/flutter/flutter/issuez/abcd',
    });

    await expectLater(
      tester.post(handler),
      throwsA(isA<BadRequestException>()),
    );
  });

  test('throws if missing issue link for suppression', () async {
    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
    });

    await expectLater(
      tester.post(handler),
      throwsA(isA<BadRequestException>()),
    );
  });

  test('does not throw if missing issue link for unsuppression', () async {
    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'UNSUPPRESS',
    });

    await expectLater(
      tester.post(handler),
      completes,
      reason: 'Issue link is not required for UNSUPPRESS action',
    );
  });

  test('throws BadRequestException if issue search fails (SUPPRESS)', () async {
    githubService.error = Exception('GitHub error');

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
    });

    await expectLater(
      tester.post(handler),
      throwsA(
        isA<BadRequestException>().having(
          (e) => e.message,
          'message',
          contains('Error searching for issue'),
        ),
      ),
    );
  });

  test('throws BadRequestException if issue not found (SUPPRESS)', () async {
    githubService.issueResponse = null; // Issue not found

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
    });

    await expectLater(
      tester.post(handler),
      throwsA(isA<BadRequestException>()),
    );
  });

  test('throws BadRequestException if issue closed (SUPPRESS)', () async {
    githubService.issueResponse = Issue(state: 'closed');

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
    });

    await expectLater(
      tester.post(handler),
      throwsA(isA<BadRequestException>()),
    );
  });

  test('creates new suppression if not exists (SUPPRESS)', () async {
    githubService.issueResponse = Issue(state: 'open');

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
      'note': 'This is a note',
    });

    await tester.post(handler);

    // Verify document created
    expect(
      githubService.requestedIssueSlug,
      RepositorySlug('flutter', 'flutter'),
    );
    expect(githubService.requestedIssueNumber, 123);
    expect(
      firestore,
      existsInStorage(SuppressedTest.metadata, [
        isSuppressedTest
            .hasIssueLink('https://github.com/flutter/flutter/issues/123')
            .hasTestName('my_test')
            .hasRepository('flutter/flutter')
            .hasIsSuppressed(isTrue)
            .hasCreateTimestamp(fakeNow.toUtc())
            .hasUpdates([
              {
                'user': 'fake@example.com',
                'note': 'This is a note',
                'updateTimestamp': fakeNow.toUtc(),
                'action': 'SUPPRESS',
              },
            ]),
      ]),
    );
  });

  test(
    'queries issue from issueLink repository when suppressing flutter/packages test',
    () async {
      githubService.issueResponse = Issue(state: 'open');

      tester.request.body = jsonEncode({
        'testName': 'Linux repo_checks',
        'repository': 'flutter/packages',
        'action': 'SUPPRESS',
        'issueLink': 'https://github.com/flutter/flutter/issues/456',
        'note': 'Flaky in packages',
      });

      await tester.post(handler);

      expect(
        githubService.requestedIssueSlug,
        RepositorySlug('flutter', 'flutter'),
      );
      expect(githubService.requestedIssueNumber, 456);
      expect(
        firestore,
        existsInStorage(SuppressedTest.metadata, [
          isSuppressedTest
              .hasIssueLink('https://github.com/flutter/flutter/issues/456')
              .hasTestName('Linux repo_checks')
              .hasRepository('flutter/packages')
              .hasIsSuppressed(isTrue),
        ]),
      );
    },
  );

  test('creates new suppression when issueLink has trailing slash', () async {
    githubService.issueResponse = Issue(state: 'open');

    tester.request.body = jsonEncode({
      'testName': 'my_test_trailing',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123/',
      'note': 'Trailing slash test',
    });

    await tester.post(handler);

    expect(
      firestore,
      existsInStorage(SuppressedTest.metadata, [
        isSuppressedTest
            .hasIssueLink('https://github.com/flutter/flutter/issues/123')
            .hasTestName('my_test_trailing')
            .hasRepository('flutter/flutter')
            .hasIsSuppressed(isTrue),
      ]),
    );
  });

  test(
    'creates new suppression and sanitizes issueLink with fragment anchor',
    () async {
      githubService.issueResponse = Issue(state: 'open');

      tester.request.body = jsonEncode({
        'testName': 'my_test_fragment',
        'repository': 'flutter/flutter',
        'action': 'SUPPRESS',
        'issueLink':
            'https://github.com/flutter/flutter/issues/123#issuecomment-98765',
        'note': 'Fragment anchor test',
      });

      await tester.post(handler);

      expect(
        firestore,
        existsInStorage(SuppressedTest.metadata, [
          isSuppressedTest
              .hasIssueLink('https://github.com/flutter/flutter/issues/123')
              .hasTestName('my_test_fragment')
              .hasRepository('flutter/flutter')
              .hasIsSuppressed(isTrue),
        ]),
      );
    },
  );

  test(
    'creates new suppression and sanitizes issueLink with query parameters',
    () async {
      githubService.issueResponse = Issue(state: 'open');

      tester.request.body = jsonEncode({
        'testName': 'my_test_query',
        'repository': 'flutter/flutter',
        'action': 'SUPPRESS',
        'issueLink':
            'https://github.com/flutter/flutter/issues/123?notification_referrer_id=abc',
        'note': 'Query params test',
      });

      await tester.post(handler);

      expect(
        firestore,
        existsInStorage(SuppressedTest.metadata, [
          isSuppressedTest
              .hasIssueLink('https://github.com/flutter/flutter/issues/123')
              .hasTestName('my_test_query')
              .hasRepository('flutter/flutter')
              .hasIsSuppressed(isTrue),
        ]),
      );
    },
  );

  test('Creates a new record for new suppressions', () async {
    githubService.issueResponse = Issue(state: 'open');

    // Pre-populate existing suppression (unsuppressed or suppressed)
    final existingDoc = SuppressedTest(
      name: 'my_test',
      repository: 'flutter/flutter',
      issueLink: 'https://github.com/flutter/flutter/issues/old',
      isSuppressed: false,
      createTimestamp: DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true),
      updates: [],
    )..name = '$kDatabase/documents/${SuppressedTest.kCollectionId}/existing_doc';
    firestore.putDocument(existingDoc);

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
    });

    await tester.post(handler);

    // Verify the existing record is unchanged and a new suppressed one exists
    expect(
      firestore,
      existsInStorage(SuppressedTest.metadata, [
        isSuppressedTest
            .hasIssueLink('https://github.com/flutter/flutter/issues/old')
            .hasTestName('my_test')
            .hasRepository('flutter/flutter')
            .hasIsSuppressed(isFalse)
            .hasCreateTimestamp(
              DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true),
            ),
        isSuppressedTest
            .hasIssueLink('https://github.com/flutter/flutter/issues/123')
            .hasTestName('my_test')
            .hasRepository('flutter/flutter')
            .hasIsSuppressed(isTrue)
            .hasCreateTimestamp(fakeNow.toUtc()),
      ]),
    );
  });

  test('unsuppress works', () async {
    githubService.issueResponse = Issue(state: 'closed');

    final earlier = fakeNow.subtract(const Duration(hours: 1)).toUtc();

    // Pre-populate existing suppression (unsuppressed or suppressed)
    final existingDoc = SuppressedTest(
      name: 'my_test',
      repository: 'flutter/flutter',
      issueLink: 'https://github.com/flutter/flutter/issues/123',
      isSuppressed: true,
      createTimestamp: earlier,
      updates: [
        {
          'user': 'fake@example.com',
          'note': 'This is a note',
          'updateTimestamp': earlier,
          'action': 'SUPPRESS',
        },
      ],
    )..name = '$kDatabase/documents/${SuppressedTest.kCollectionId}/existing_doc';
    firestore.putDocument(existingDoc);

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'UNSUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/345',
      'note': 'Closing issue',
    });

    await tester.post(handler);

    // Verify it is now unsuppressed and has updates
    expect(
      firestore,
      existsInStorage(SuppressedTest.metadata, [
        isSuppressedTest
            .hasIssueLink('https://github.com/flutter/flutter/issues/123')
            .hasTestName('my_test')
            .hasRepository('flutter/flutter')
            .hasIsSuppressed(isFalse)
            .hasCreateTimestamp(earlier)
            .hasUpdates([
              {
                'user': 'fake@example.com',
                'note': 'This is a note',
                'updateTimestamp': earlier,
                'action': 'SUPPRESS',
              },
              {
                'user': 'fake@example.com',
                'note': 'Closing issue',
                'updateTimestamp': fakeNow.toUtc(),
                'action': 'UNSUPPRESS',
              },
            ]),
      ]),
    );
  });

  test('updates cache on SUPPRESS', () async {
    githubService.issueResponse = Issue(state: 'open');

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'SUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
    });

    await tester.post(handler);

    // Verify cache was updated
    final isSuppressed = await cache.isTestSuppressed(
      testName: 'my_test',
      repository: RepositorySlug('flutter', 'flutter'),
      firestore: firestore,
    );
    expect(isSuppressed, isTrue);
  });

  test('updates cache on UNSUPPRESS', () async {
    githubService.issueResponse = Issue(state: 'open');

    // Pre-populate Firestore so that the handler doesn't return early.
    final existingDoc =
        SuppressedTest(
            name: 'my_test',
            repository: 'flutter/flutter',
            issueLink: 'https://github.com/flutter/flutter/issues/123',
            isSuppressed: true,
            createTimestamp: DateTime.now().toUtc(),
          )
          ..name = firestore.resolveDocumentName(
            SuppressedTest.kCollectionId,
            'existing_doc',
          );
    firestore.putDocument(existingDoc);

    // Ensure cache is initially true
    await cache.setTestSuppression(
      testName: 'my_test',
      repository: RepositorySlug('flutter', 'flutter'),
      isSuppressed: true,
    );

    tester.request.body = jsonEncode({
      'testName': 'my_test',
      'repository': 'flutter/flutter',
      'action': 'UNSUPPRESS',
      'issueLink': 'https://github.com/flutter/flutter/issues/123',
    });

    await tester.post(handler);

    // Verify cache was updated to false
    final isSuppressed = await cache.isTestSuppressed(
      testName: 'my_test',
      repository: RepositorySlug('flutter', 'flutter'),
      firestore: firestore,
    );
    expect(isSuppressed, isFalse);
  });

  test('TestSuppression throws ArgumentError if issueLink is null', () async {
    final suppression = TestSuppression(
      firestore: firestore,
      cache: cache,
      now: () => fakeNow,
    );
    await expectLater(
      suppression.updateSuppression(
        testName: 'my_test',
        email: 'test@example.com',
        repository: RepositorySlug('flutter', 'flutter'),
        action: SuppressingAction.suppress,
        note: 'test note',
        issueLink: null,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });
}

class FakeGithubServiceWithIssue extends FakeGithubService {
  Issue? issueResponse;
  Object? error;
  RepositorySlug? requestedIssueSlug;
  int? requestedIssueNumber;

  @override
  Future<Issue>? getIssue(RepositorySlug slug, {int? issueNumber}) {
    requestedIssueSlug = slug;
    requestedIssueNumber = issueNumber;
    if (error != null) {
      throw error!;
    }
    if (issueResponse == null) {
      return null;
    }
    return Future.value(issueResponse!);
  }
}

// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter/material.dart';
import 'package:flutter_dashboard/widgets/commit_author_avatar.dart';
import 'package:flutter_dashboard/widgets/optional_image.dart';
import 'package:flutter_test/flutter_test.dart';

import '../utils/generate_commit_for_tests.dart';

void main() {
  testWidgets('Authors with same initial have differently coloured avatars', (
    WidgetTester tester,
  ) async {
    final commit1 = generateCommitForTest(author: 'Mike');
    final commit2 = generateCommitForTest(author: 'Michael');

    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: <Widget>[
            CommitAuthorAvatar(commit: commit1),
            CommitAuthorAvatar(commit: commit2),
          ],
        ),
      ),
    );

    expect(find.text('M'), findsNWidgets(2));
    final avatars = tester
        .widgetList<CircleAvatar>(find.byType(CircleAvatar))
        .toList();
    expect(avatars, hasLength(2));
    expect(avatars.first.backgroundColor, isNot(avatars.last.backgroundColor));
  });

  group('sizedAvatarUrl', () {
    test('asks GitHub for a small avatar', () {
      expect(
        CommitAuthorAvatar.sizedAvatarUrl(
          'https://avatars.githubusercontent.com/u/154381524?v=4',
        ),
        'https://avatars.githubusercontent.com/u/154381524?v=4&s=100',
      );
      expect(
        CommitAuthorAvatar.sizedAvatarUrl(
          'https://avatars.githubusercontent.com/u/154381524',
        ),
        'https://avatars.githubusercontent.com/u/154381524?s=100',
      );
    });

    test('keeps a size that is already there', () {
      const url = 'https://avatars.githubusercontent.com/u/154381524?s=40&v=4';
      expect(CommitAuthorAvatar.sizedAvatarUrl(url), url);
    });

    test('leaves other URLs alone', () {
      for (final url in [
        '',
        'not a url',
        'https://example.com/avatar.png?v=4',
        // Not the avatar host, even though it looks like it.
        'https://avatars.githubusercontent.com.example.com/u/1?v=4',
      ]) {
        expect(CommitAuthorAvatar.sizedAvatarUrl(url), url, reason: url);
      }
    });

    test('leaves a URL whose query cannot be decoded alone', () {
      // These parse as URLs, but reading their query parameters throws: the
      // escapes are not UTF-8.
      for (final url in [
        'https://avatars.githubusercontent.com/u/1?v=%FF',
        'https://avatars.githubusercontent.com/u/1?%C3%28=4',
      ]) {
        expect(
          () => Uri.parse(url).queryParameters,
          throwsFormatException,
          reason: url,
        );
        expect(CommitAuthorAvatar.sizedAvatarUrl(url), url, reason: url);
      }
    });

    test('adds the size to a query with a stray percent sign', () {
      // Not an escape at all, so it is taken literally.
      expect(
        CommitAuthorAvatar.sizedAvatarUrl(
          'https://avatars.githubusercontent.com/u/1?v=%zz',
        ),
        'https://avatars.githubusercontent.com/u/1?v=%25zz&s=100',
      );
    });
  });

  testWidgets(
    'shows the placeholder for an avatar URL that cannot be decoded',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: CommitAuthorAvatar(
            commit: generateCommitForTest(
              author: 'Mike',
              avatarUrl: 'https://avatars.githubusercontent.com/u/1?v=%FF',
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(find.text('M'), findsOneWidget);
      expect(
        tester.widget<OptionalImage>(find.byType(OptionalImage)).imageUrl,
        'https://avatars.githubusercontent.com/u/1?v=%FF',
      );
    },
  );

  testWidgets('requests the avatar at a small size', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: CommitAuthorAvatar(
          commit: generateCommitForTest(
            author: 'Mike',
            avatarUrl: 'https://avatars.githubusercontent.com/u/1?v=4',
          ),
        ),
      ),
    );

    expect(
      tester.widget<OptionalImage>(find.byType(OptionalImage)).imageUrl,
      'https://avatars.githubusercontent.com/u/1?v=4&s=100',
    );
  });
}

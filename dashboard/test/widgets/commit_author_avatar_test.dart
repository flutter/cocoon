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
  });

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

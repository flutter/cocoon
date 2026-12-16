// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter/widgets.dart';
import 'package:flutter_dashboard/widgets/deferred_markdown.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

void main() {
  const markdown = 'Some **bold** words';

  // Whether the renderer has been loaded is remembered from one test to the
  // next, and the tests run in a random order.
  setUp(DeferredMarkdown.resetForTesting);
  tearDown(DeferredMarkdown.resetForTesting);

  Widget app(Widget child) {
    return Directionality(textDirection: TextDirection.ltr, child: child);
  }

  testWidgets('shows the text as it is until the renderer has loaded', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(app(const DeferredMarkdown(markdown)));

    expect(find.text(markdown), findsOneWidget);
    expect(find.byType(GptMarkdown), findsNothing);

    await tester.pumpAndSettle();

    expect(find.text(markdown), findsNothing);
    expect(find.byType(GptMarkdown), findsOneWidget);
    expect(tester.widget<GptMarkdown>(find.byType(GptMarkdown)).data, markdown);
  });

  testWidgets('uses the same style before and after', (
    WidgetTester tester,
  ) async {
    const style = TextStyle(fontSize: 21);
    await tester.pumpWidget(
      app(const DeferredMarkdown(markdown, style: style)),
    );

    expect(tester.widget<Text>(find.text(markdown)).style, style);

    await tester.pumpAndSettle();

    expect(tester.widget<GptMarkdown>(find.byType(GptMarkdown)).style, style);
  });

  testWidgets('renders Markdown from the first frame once the renderer has '
      'loaded', (WidgetTester tester) async {
    await tester.pumpWidget(app(const DeferredMarkdown(markdown)));
    await tester.pumpAndSettle();
    expect(find.byType(GptMarkdown), findsOneWidget);

    // Another one, later on: opening the details of another job.
    await tester.pumpWidget(app(const SizedBox()));
    await tester.pumpWidget(app(const DeferredMarkdown('Other *words*')));

    expect(find.text('Other *words*'), findsNothing);
    expect(find.byType(GptMarkdown), findsOneWidget);
  });

  testWidgets('keeps the text and reports the error when the renderer '
      'cannot be loaded', (WidgetTester tester) async {
    final error = StateError('the file is gone');
    DeferredMarkdown.loadRenderer = () async => throw error;

    await tester.pumpWidget(app(const DeferredMarkdown(markdown)));
    await tester.pump();

    expect(tester.takeException(), same(error));
    expect(find.text(markdown), findsOneWidget);
    expect(find.byType(GptMarkdown), findsNothing);

    // And it stays that way.
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text(markdown), findsOneWidget);
  });

  testWidgets('tries to load the renderer again the next time, after it '
      'could not be loaded', (WidgetTester tester) async {
    var attempts = 0;
    final load = DeferredMarkdown.loadRenderer;
    DeferredMarkdown.loadRenderer = () async {
      attempts += 1;
      if (attempts == 1) {
        throw StateError('the file is gone');
      }
      await load();
    };

    await tester.pumpWidget(app(const DeferredMarkdown(markdown)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isStateError);
    expect(find.text(markdown), findsOneWidget);

    await tester.pumpWidget(app(const SizedBox()));
    await tester.pumpWidget(app(const DeferredMarkdown(markdown)));
    await tester.pumpAndSettle();

    expect(attempts, 2);
    expect(find.text(markdown), findsNothing);
    expect(find.byType(GptMarkdown), findsOneWidget);
  });

  testWidgets('does nothing when the renderer arrives after the widget is '
      'gone', (WidgetTester tester) async {
    await tester.pumpWidget(app(const DeferredMarkdown(markdown)));
    await tester.pumpWidget(app(const SizedBox()));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);

    // It did arrive, though: the next one does not wait.
    await tester.pumpWidget(app(const DeferredMarkdown(markdown)));
    expect(find.byType(GptMarkdown), findsOneWidget);
  });
}

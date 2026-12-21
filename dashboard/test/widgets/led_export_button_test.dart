// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_dashboard/service/cocoon.dart';
import 'package:flutter_dashboard/widgets/led_export_button.dart';
import 'package:flutter_test/flutter_test.dart';

import '../utils/fake_build.dart';

void main() {
  group('LedExportButton', () {
    late FakeBuildState buildState;
    String? clipboardText;

    setUp(() {
      buildState = FakeBuildState();
      clipboardText = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>;
              clipboardText = args['text'] as String?;
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    testWidgets('copies prod led JSON to clipboard by default', (
      WidgetTester tester,
    ) async {
      const job = <String, Object?>{
        'buildbucket': <String, Object?>{
          'name': 'get-builder flutter:prod:linux_android',
          'real_build': true,
        },
      };
      buildState.fetchLedJobResponse = const CocoonResponse.data(job);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LedExportButton(
              builderName: 'linux_android',
              buildState: buildState,
              showSnackBarCallback: (SnackBar snackBar) {
                ScaffoldMessenger.of(
                  tester.element(find.byType(Scaffold)),
                ).showSnackBar(snackBar);
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('Copy led JSON'));
      await tester.pump();
      await tester.pump();

      expect(buildState.fetchLedJobCalls, [
        (builderName: 'linux_android', bucket: 'prod'),
      ]);
      expect(clipboardText, const JsonEncoder.withIndent('  ').convert(job));
      expect(find.text('Copied prod led JSON to clipboard'), findsOneWidget);
    });

    testWidgets(
      'allows selecting try and staging buckets inside an OverlayEntry',
      (WidgetTester tester) async {
        var closed = false;
        OverlayEntry? entry;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (BuildContext context) {
                  return TextButton(
                    onPressed: () {
                      entry = OverlayEntry(
                        builder: (BuildContext overlayContext) => Stack(
                          children: [
                            GestureDetector(
                              onTap: () {
                                closed = true;
                                entry?.remove();
                                entry = null;
                              },
                              behavior: HitTestBehavior.opaque,
                              child: const SizedBox.expand(),
                            ),
                            Center(
                              child: Card(
                                child: LedExportButton(
                                  builderName: 'linux_android',
                                  buildState: buildState,
                                  showSnackBarCallback: (_) {},
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                      Overlay.of(context).insert(entry!);
                    },
                    child: const Text('Open'),
                  );
                },
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        for (final bucket in ['try', 'staging']) {
          await tester.tap(find.byKey(const Key('led bucket dropdown')));
          await tester.pumpAndSettle();
          await tester.tap(find.text(bucket).last);
          await tester.pumpAndSettle();

          expect(closed, isFalse);

          await tester.tap(find.text('Copy led JSON'));
          await tester.pumpAndSettle();
        }

        expect(buildState.fetchLedJobCalls, [
          (builderName: 'linux_android', bucket: 'try'),
          (builderName: 'linux_android', bucket: 'staging'),
        ]);
        expect(clipboardText, isNotNull);

        entry?.remove();
      },
    );

    testWidgets('disables controls and shows spinner while fetching', (
      WidgetTester tester,
    ) async {
      final completer = Completer<void>();
      buildState.pauseLedJobUntilCompleted = completer.future;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LedExportButton(
              builderName: 'linux_android',
              buildState: buildState,
              showSnackBarCallback: (_) {},
            ),
          ),
        ),
      );

      await tester.tap(find.text('Copy led JSON'));
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      final dropdown = tester.widget<OutlinedButton>(
        find.byKey(const Key('led bucket dropdown')),
      );
      expect(dropdown.onPressed, isNull);

      completer.complete();
      await tester.pumpAndSettle();

      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('shows error snackbar when fetch fails', (
      WidgetTester tester,
    ) async {
      buildState.fetchLedJobResponse = const CocoonResponse.error(
        'Not found: Builder "linux_android" not found in bucket "prod"',
        statusCode: 404,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LedExportButton(
              builderName: 'linux_android',
              buildState: buildState,
              showSnackBarCallback: (SnackBar snackBar) {
                ScaffoldMessenger.of(
                  tester.element(find.byType(Scaffold)),
                ).showSnackBar(snackBar);
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('Copy led JSON'));
      await tester.pump();
      await tester.pump();

      expect(clipboardText, isNull);
      expect(
        find.text(
          'Failed to fetch led JSON: '
          'Not found: Builder "linux_android" not found in bucket "prod"',
        ),
        findsOneWidget,
      );
    });
  });
}

// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter/material.dart';
import 'package:flutter_dashboard/dashboard_navigation_drawer.dart';
import 'package:flutter_dashboard/logic/links.dart';
import 'package:flutter_dashboard/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import 'utils/fake_url_launcher.dart';
import 'utils/wrapper.dart';

void main() {
  void configureView(TestFlutterView view) {
    view.devicePixelRatio = 1.0;
    view.physicalSize = const Size(1080, 2280);
    addTearDown(view.reset);
  }

  group('DashboardNavigationDrawer', () {
    late FakeUrlLauncher urlLauncher;

    setUp(() {
      urlLauncher = FakeUrlLauncher();
      UrlLauncherPlatform.instance = urlLauncher;
    });

    testWidgets('lists all pages', (WidgetTester tester) async {
      configureView(tester.view);
      await tester.pumpWidget(
        const MaterialApp(title: 'Test', home: DashboardNavigationDrawer()),
      );

      expect(find.text('Build'), findsOneWidget);
      expect(find.text('Framework Benchmarks'), findsOneWidget);
      expect(find.text('Engine Benchmarks'), findsOneWidget);
      expect(find.text('Source Code'), findsOneWidget);
      expect(find.text('Privacy Policy'), findsOneWidget);
      await tester.drag(find.text('Source Code'), const Offset(0.0, -100));
      await tester.pump();
      expect(find.text('About Test'), findsOneWidget);
    });

    testWidgets('lists page actions above the pages', (
      WidgetTester tester,
    ) async {
      configureView(tester.view);
      await tester.pumpWidget(
        MaterialApp(
          home: DashboardNavigationDrawer(
            pageActions: <CocoonLink>[
              CocoonLink(
                name: 'Page Action',
                icon: const Icon(Icons.star),
                action: () {},
              ),
            ],
          ),
        ),
      );

      expect(find.text('Page Action'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Page Action')).dy,
        lessThan(tester.getTopLeft(find.text('Build')).dy),
      );
    });

    testWidgets('closes when a page action runs', (WidgetTester tester) async {
      configureView(tester.view);
      final scaffoldKey = GlobalKey<ScaffoldState>();
      var actionRuns = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            key: scaffoldKey,
            drawer: DashboardNavigationDrawer(
              pageActions: <CocoonLink>[
                CocoonLink(
                  name: 'Page Action',
                  icon: const Icon(Icons.star),
                  action: () => actionRuns++,
                ),
              ],
            ),
          ),
        ),
      );
      scaffoldKey.currentState!.openDrawer();
      await tester.pumpAndSettle();

      await tester.tap(find.text('Page Action'));
      await tester.pumpAndSettle();

      expect(actionRuns, 1);
      expect(scaffoldKey.currentState!.isDrawerOpen, isFalse);
    });

    testWidgets('build navigates to build Flutter route', (
      WidgetTester tester,
    ) async {
      configureView(tester.view);
      final navigatorObserver = MockNavigatorObserver();
      await tester.pumpWidget(
        MaterialApp(
          home: const DashboardNavigationDrawer(),
          initialRoute: '/',
          routes: <String, WidgetBuilder>{
            '/build': (BuildContext context) => const Text('i am build'),
          },
          navigatorObservers: <NavigatorObserver>[navigatorObserver],
        ),
      );

      verifyNever(navigatorObserver.didReplace());
      expect(find.text('i am build'), findsNothing);

      // Click the nav item for build
      await tester.tap(find.text('Build'));
      await tester.pumpAndSettle();

      verify(
        navigatorObserver.didReplace(
          newRoute: anyNamed('newRoute'),
          oldRoute: anyNamed('oldRoute'),
        ),
      ).called(1);
      expect(find.text('i am build'), findsOneWidget);
    });

    testWidgets('skia perf links opens skia perf url', (
      WidgetTester tester,
    ) async {
      configureView(tester.view);
      await tester.pumpWidget(
        const MaterialApp(home: DashboardNavigationDrawer()),
      );

      const skiaPerfText = 'Engine Benchmarks';
      expect(find.text(skiaPerfText), findsOneWidget);
      await tester.tap(find.text(skiaPerfText));
      await tester.pump();

      expect(urlLauncher.launches, isNotEmpty);
      expect(
        urlLauncher.launches.single,
        'https://flutter-engine-perf.skia.org/',
      );
    });

    testWidgets('source code opens github cocoon url', (
      WidgetTester tester,
    ) async {
      configureView(tester.view);
      await tester.pumpWidget(
        const MaterialApp(home: DashboardNavigationDrawer()),
      );

      expect(find.text('Source Code'), findsOneWidget);
      await tester.tap(find.text('Source Code'));
      await tester.pump();

      expect(urlLauncher.launches, isNotEmpty);
      expect(urlLauncher.launches.single, 'https://github.com/flutter/cocoon');
    });

    testWidgets('privacy policy opens google privacy policy url', (
      WidgetTester tester,
    ) async {
      configureView(tester.view);
      await tester.pumpWidget(
        const MaterialApp(home: DashboardNavigationDrawer()),
      );

      expect(find.text('Privacy Policy'), findsOneWidget);
      await tester.tap(find.text('Privacy Policy'));
      await tester.pump();

      expect(urlLauncher.launches, isNotEmpty);
      expect(
        urlLauncher.launches.single,
        'https://policies.google.com/privacy',
      );
    });

    testWidgets('current route shows highlighted', (WidgetTester tester) async {
      configureView(tester.view);
      await tester.pumpWidget(const FakeInserter(child: MyApp()));

      void test() {
        final build =
            tester.widget(
                  find.ancestor(
                    of: find.text('Build'),
                    matching: find.byType(ListTile),
                  ),
                )
                as ListTile;
        expect(build.selected, isTrue);
      }

      await tester.tap(find.byIcon(Icons.menu));
      await tester.pump(); // start animation of drawer opening
      await tester.pump(
        const Duration(seconds: 1),
      ); // end animation of drawer opening
      test();

      await tester.tap(find.text('Build'));
      await tester.pump(); // drawer closes and new page arrives
      await tester.pump(const Duration(seconds: 1)); // end of those animations

      await tester.tap(find.byIcon(Icons.menu));
      await tester.pump(); // start animation of drawer opening
      await tester.pump(
        const Duration(seconds: 1),
      ); // end animation of drawer opening
      test();
    });
  });
}

/// Class for testing interactions on [NavigatorObserver].
class MockNavigatorObserver extends Mock implements NavigatorObserver {}

// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:cocoon_common/rpc_model.dart';
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/cocoon_integration_test.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_app_icons/flutter_app_icons_platform_interface.dart';
import 'package:flutter_dashboard/logic/task_grid_filter.dart';
import 'package:flutter_dashboard/service/integration_server_adapter.dart';
import 'package:flutter_dashboard/state/build.dart';
import 'package:flutter_dashboard/widgets/commit_box.dart';
import 'package:flutter_dashboard/widgets/lattice.dart';
import 'package:flutter_dashboard/widgets/state_provider.dart';
import 'package:flutter_dashboard/widgets/task_box.dart';
import 'package:flutter_dashboard/widgets/task_grid.dart';
import 'package:flutter_test/flutter_test.dart';

import '../utils/fake_build.dart';
import '../utils/fake_flutter_app_icons.dart';
import '../utils/generate_commit_for_tests.dart';
import '../utils/generate_task_for_tests.dart';
import '../utils/golden.dart';
import '../utils/mocks.dart';
import '../utils/task_icons.dart';

const double _cellSize = 36;

void main() {
  setUp(() {
    FlutterAppIconsPlatform.instance = FakeFlutterAppIcons();
  });

  testWidgets(
    'TaskGridContainer shows loading indicator when statuses is empty',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ValueProvider<BuildState>(
            value: FakeBuildState(),
            child: const Material(child: TaskGridContainer()),
          ),
        ),
      );
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.byType(LatticeScrollView), findsNothing);
    },
  );

  testWidgets('TaskGridContainer with IntegrationServerAdapter', (
    WidgetTester tester,
  ) async {
    await precacheTaskIcons(tester);
    final service = IntegrationServerAdapter(IntegrationServer());
    final buildState = BuildState(
      cocoonService: service,
      authService: MockFirebaseAuthService(),
    );
    void listener1() {}
    buildState.addListener(listener1);

    await tester.pumpWidget(
      TaskBox(
        cellSize: _cellSize,
        child: MaterialApp(
          theme: ThemeData(useMaterial3: false),
          home: ValueProvider<BuildState>(
            value: buildState,
            child: const Material(child: TaskGridContainer()),
          ),
        ),
      ),
    );
    await tester.pump();

    final commitCount = tester.elementList(find.byType(CommitBox)).length;
    expect(commitCount, 16); // based on screen size this is how many show up

    final xPosition = tester.getTopLeft(find.byType(CommitBox).first).dx;

    for (var index = 0; index < commitCount; index += 1) {
      // All the x positions should match the first instance if they're all in the same column
      expect(tester.getTopLeft(find.byType(CommitBox).at(index)).dx, xPosition);
    }

    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.origin.png',
    );

    // Check if the LOADING... indicator appears.
    service.paused = true;
    await tester.drag(find.byType(TaskGrid), const Offset(0.0, -5000.0));
    await tester.pumpAndSettle();
    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.scroll_y.png',
    );
    service.paused = false;
    await tester.pumpAndSettle();

    // Check the right edge after the data comes in.
    service.paused = true;
    await tester.drag(find.byType(TaskGrid), const Offset(-5000.0, 0.0));
    await tester.pumpAndSettle();
    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.scroll_x.png',
    );
    service.paused = false;
    await tester.pumpAndSettle();

    await tester.pumpWidget(Container());
    buildState.dispose();
  });

  testWidgets('TaskGridContainer supports mouse drag', (
    WidgetTester tester,
  ) async {
    await precacheTaskIcons(tester);
    final service = IntegrationServerAdapter(IntegrationServer());
    final buildState = BuildState(
      cocoonService: service,
      authService: MockFirebaseAuthService(),
    );
    void listener1() {}
    buildState.addListener(listener1);

    await tester.pumpWidget(
      TaskBox(
        cellSize: _cellSize,
        child: MaterialApp(
          theme: ThemeData(useMaterial3: false),
          home: ValueProvider<BuildState>(
            value: buildState,
            child: const Material(child: TaskGridContainer()),
          ),
        ),
      ),
    );
    await tester.pump();

    final commitCount = tester.elementList(find.byType(CommitBox)).length;
    expect(commitCount, 16); // based on screen size this is how many show up

    final xPosition = tester.getTopLeft(find.byType(CommitBox).first).dx;

    for (var index = 0; index < commitCount; index += 1) {
      // All the x positions should match the first instance if they're all in the same column
      expect(tester.getTopLeft(find.byType(CommitBox).at(index)).dx, xPosition);
    }

    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.origin.png',
    );

    // Check if the LOADING... indicator appears.
    service.paused = true;

    var gesture = await tester.startGesture(
      tester.getCenter(find.byType(TaskGrid)),
      kind: PointerDeviceKind.mouse,
    );
    for (var i = 0; i < 100; i += 1) {
      await gesture.moveBy(const Offset(0.0, -50.0));
    }
    await gesture.up();

    await tester.pumpAndSettle();
    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.mouse_scroll_y.png',
    );

    await gesture.removePointer();
    service.paused = false;
    await tester.pumpAndSettle();

    // Check the right edge after the data comes in.
    service.paused = true;

    gesture = await tester.startGesture(
      tester.getCenter(find.byType(TaskGrid)),
      kind: PointerDeviceKind.mouse,
    );

    for (var i = 0; i < 100; i += 1) {
      await gesture.moveBy(const Offset(-50.0, 0));
    }
    //await gesture.moveBy(const Offset(-5000, 0));
    await gesture.up();

    await tester.pumpAndSettle();
    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.mouse_scroll_x.png',
    );

    service.paused = false;
    await gesture.removePointer();

    await tester.pumpWidget(Container());
    buildState.dispose();
  });

  testWidgets('TaskGridContainer with IntegrationServerAdapter - dark', (
    WidgetTester tester,
  ) async {
    await precacheTaskIcons(tester);
    final service = IntegrationServerAdapter(IntegrationServer());
    final buildState = BuildState(
      cocoonService: service,
      authService: MockFirebaseAuthService(),
    );
    void listener1() {}
    buildState.addListener(listener1);

    await tester.pumpWidget(
      TaskBox(
        cellSize: _cellSize,
        child: MaterialApp(
          theme: ThemeData.dark(useMaterial3: false),
          home: ValueProvider<BuildState>(
            value: buildState,
            child: const Material(child: TaskGridContainer()),
          ),
        ),
      ),
    );
    await tester.pump();

    final commitCount = tester.elementList(find.byType(CommitBox)).length;
    expect(commitCount, 16); // based on screen size this is how many show up

    final xPosition = tester.getTopLeft(find.byType(CommitBox).first).dx;

    for (var index = 0; index < commitCount; index += 1) {
      // All the x positions should match the first instance if they're all in the same column
      expect(tester.getTopLeft(find.byType(CommitBox).at(index)).dx, xPosition);
    }

    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.origin.dark.png',
    );

    // Check if the LOADING... indicator appears.
    service.paused = true;
    await tester.drag(find.byType(TaskGrid), const Offset(0.0, -5000.0));
    await tester.pumpAndSettle();
    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.scroll_y.dark.png',
    );
    service.paused = false;
    await tester.pumpAndSettle();

    // Check the right edge after the data comes in.
    service.paused = true;
    await tester.drag(find.byType(TaskGrid), const Offset(-5000.0, 0.0));
    await tester.pumpAndSettle();
    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.dev.scroll_x.dark.png',
    );
    service.paused = false;
    await tester.pumpAndSettle();

    await tester.pumpWidget(Container());
    buildState.dispose();
  });

  Future<void> testGrid(
    WidgetTester tester,
    TaskGridFilter? filter,
    int rows,
    int cols,
  ) async {
    final buildState = BuildState(
      cocoonService: IntegrationServerAdapter(IntegrationServer()),
      authService: MockFirebaseAuthService(),
    );
    void listener1() {}
    buildState.addListener(listener1);

    await tester.pumpWidget(
      TaskBox(
        cellSize: _cellSize,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: ValueProvider<BuildState>(
            value: buildState,
            child: Material(child: TaskGridContainer(filter: filter)),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(LatticeScrollView), findsOneWidget);
    final lattice =
        find.byType(LatticeScrollView).evaluate().first.widget
            as LatticeScrollView;

    expect(lattice.cells.length, rows);
    for (final row in lattice.cells) {
      expect(row.length, cols);
    }

    await tester.pumpWidget(Container());
    buildState.dispose();
  }

  testWidgets('Task name filter affects grid', (WidgetTester tester) async {
    // Default filters
    await testGrid(tester, null, 27, 101);
    await testGrid(tester, TaskGridFilter(), 27, 101);
    await testGrid(tester, TaskGridFilter.fromMap(null), 27, 101);
    await testGrid(tester, TaskGridFilter()..showBringup = false, 27, 100);

    // QualifiedTask (column) filters
    await testGrid(
      tester,
      TaskGridFilter()..taskFilter = RegExp('Linux_android 2'),
      27,
      12,
    );

    // CommitStatus (row) filters
    await testGrid(
      tester,
      TaskGridFilter()..authorFilter = RegExp('yegor'),
      4,
      101,
    );
    await testGrid(
      tester,
      TaskGridFilter()..messageFilter = RegExp('developer'),
      18,
      101,
    );
    await testGrid(
      tester,
      TaskGridFilter()
        ..hashFilter = RegExp('fb75b2b671c7702b549a80a420144097f4fab5a9'),
      2, // codefu: these are magic numbers and this test is bad.
      101,
    );
  });

  testWidgets('Skipped tasks do not break the grid', (
    WidgetTester tester,
  ) async {
    await precacheTaskIcons(tester);
    // Matrix Diagram:
    //
    // ✓☐☐
    // ☐✓☐
    // ☐☐✓
    //
    // To construct the matrix from this diagram, each [CommitStatus] must have a unique [Task]
    // that does not share its name with any other [Task]. This will make that [CommitStatus] have
    // its task on its own unique row and column.

    final statusesWithSkips = [
      CommitStatus(
        commit: generateCommitForTest(),
        tasks: [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: '1'),
        ],
      ),
      CommitStatus(
        commit: generateCommitForTest(),
        tasks: [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: '2'),
        ],
      ),
      CommitStatus(
        commit: generateCommitForTest(),
        tasks: [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: '3'),
        ],
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: false),
        home: Material(
          child: TaskGrid(
            buildState: FakeBuildState(),
            commitStatuses: statusesWithSkips,
          ),
        ),
      ),
    );

    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.withSkips.png',
    );
  });

  testWidgets('Tasks with the same builder name share the same column', (
    WidgetTester tester,
  ) async {
    await precacheTaskIcons(tester);
    // Matrix Diagram:
    //
    // ✓
    // ✓
    //
    // To construct the matrix from this diagram, each [CommitStatus] will have a [Task]
    // with the same builder name.

    final statuses = [
      CommitStatus(
        commit: generateCommitForTest(),
        tasks: [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: '1'),
        ],
      ),
      CommitStatus(
        commit: generateCommitForTest(),
        tasks: [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: '1'),
        ],
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: TaskGrid(
            buildState: FakeBuildState(),
            commitStatuses: statuses,
          ),
        ),
      ),
    );

    expect(find.byType(LatticeScrollView), findsOneWidget);
    final lattice =
        find.byType(LatticeScrollView).evaluate().first.widget
            as LatticeScrollView;

    // Rows (task icon, two commits, load more row)
    expect(lattice.cells.length, 4);
    // Columns (commit box, task)
    expect(lattice.cells.first.length, 2);
    expect(lattice.cells[1].length, 2);
  });

  testWidgets('TaskGrid honors moreStatusesExist', (WidgetTester tester) async {
    await precacheTaskIcons(tester);
    final commitStatuses = <CommitStatus>[
      CommitStatus(
        commit: generateCommitForTest(),
        tasks: [
          generateTaskForTest(
            status: TaskStatus.succeeded,
            builderName: 'Task Name',
          ),
        ],
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: false),
        home: Material(
          child: TaskGrid(
            buildState: FakeBuildState(moreStatusesExist: false),
            commitStatuses: commitStatuses,
          ),
        ),
      ),
    );

    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.withoutL.png',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: false),
        home: Material(
          child: TaskGrid(
            buildState: FakeBuildState(moreStatusesExist: true),
            commitStatuses: commitStatuses,
          ),
        ),
      ),
    );

    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.withL.png',
    );
  });

  testWidgets('TaskGrid shows icon for rerun tasks', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: TaskGrid(
            buildState: FakeBuildState(
              authService: MockFirebaseAuthService(),
              cocoonService: MockCocoonService(),
            ),
            commitStatuses: [
              CommitStatus(
                commit: generateCommitForTest(author: 'Cast'),
                tasks: [
                  generateTaskForTest(
                    status: TaskStatus.succeeded,
                    attempts: 2,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.priority_high), findsOneWidget);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: TaskGrid(
            buildState: FakeBuildState(
              authService: MockFirebaseAuthService(),
              cocoonService: MockCocoonService(),
            ),
            commitStatuses: [
              CommitStatus(
                commit: generateCommitForTest(author: 'Cast'),
                tasks: [
                  generateTaskForTest(
                    status: TaskStatus.succeeded,
                    attempts: 1,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.priority_high), findsNothing);
  });

  testWidgets(
    'TaskGrid shows icon for Task.isFlaky tasks with multiple attempts',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: TaskGrid(
              buildState: FakeBuildState(
                authService: MockFirebaseAuthService(),
                cocoonService: MockCocoonService(),
              ),
              commitStatuses: [
                CommitStatus(
                  commit: generateCommitForTest(author: 'Cast'),
                  tasks: [
                    generateTaskForTest(
                      status: TaskStatus.succeeded,
                      builderName: '1',
                      attempts: 3,
                    ),
                  ],
                ),
                CommitStatus(
                  commit: generateCommitForTest(author: 'Cast'),
                  tasks: [
                    generateTaskForTest(
                      status: TaskStatus.succeeded,
                      builderName: '2',
                      attempts: 1,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      expect(find.byIcon(Icons.priority_high), findsNWidgets(1));

      // check the order of the items. The flaky should be to the left and first.
      expect(find.byType(TaskGrid).first, findsAtLeastNWidgets(1));

      final latticeScrollView =
          tester.firstWidget(find.byType(LatticeScrollView))
              as LatticeScrollView;
      final cells = latticeScrollView.cells;
      final myCells = cells.first;
      expect(myCells.length, 3);
      myCells.removeAt(0); // the first element is the empty corner cell.
      expect(myCells[0].taskName, '1');
      expect(myCells[1].taskName, '2');
    },
  );

  testWidgets('TaskGrid can handle all the various different statuses', (
    WidgetTester tester,
  ) async {
    await precacheTaskIcons(tester);
    final statuses = [
      CommitStatus(
        commit: generateCommitForTest(author: 'Cast'),
        tasks: [
          for (final status in TaskBox.statusColor.keys)
            generateTaskForTest(status: status, builderName: 'task_$status'),
        ],
      ),
      CommitStatus(
        commit: generateCommitForTest(author: 'Cast'),
        tasks: [
          for (final status in TaskBox.statusColor.keys)
            generateTaskForTest(
              status: status,
              builderName: 'task_attempts2_$status',
              attempts: 2,
            ),
        ],
      ),
      CommitStatus(
        commit: generateCommitForTest(author: 'Cast'),
        tasks: [
          for (final status in TaskBox.statusColor.keys)
            generateTaskForTest(
              status: status,
              builderName: 'task_bringup_$status',
              bringup: true,
            ),
        ],
      ),
      CommitStatus(
        commit: generateCommitForTest(author: 'Cast'),
        tasks: [
          for (final status in TaskBox.statusColor.keys)
            generateTaskForTest(
              status: status,
              builderName: 'task_attempts2_bringup_$status',
              attempts: 2,
              bringup: true,
            ),
        ],
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: false),
        home: Material(
          child: TaskGrid(
            buildState: FakeBuildState(),
            commitStatuses: statuses,
            filter: TaskGridFilter()..showBringup = true,
          ),
        ),
      ),
    );

    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.filterShowBringup.differentTypes.png',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: false),
        home: Material(
          child: TaskGrid(
            buildState: FakeBuildState(),
            commitStatuses: statuses,
            filter: TaskGridFilter(),
          ),
        ),
      ),
    );

    await expectGoldenMatches(
      find.byType(TaskGrid),
      'task_grid_test.filterDefault.differentTypes.png',
    );
  });

  group('TaskGrid caching', () {
    // The grid is rebuilt every time the BuildState notifies, so it caches
    // what it derives from the statuses. These tests cover what must make it
    // derive things again, and what must not.

    late FakeBuildState defaultBuildState;

    setUp(() {
      defaultBuildState = FakeBuildState();
    });

    LatticeScrollView latticeOf(WidgetTester tester) {
      return tester.widget<LatticeScrollView>(find.byType(LatticeScrollView));
    }

    /// The [Paint] of everything [cell] draws, in order.
    List<({Symbol method, Paint paint})> paintedBy(LatticeCell cell) {
      final canvas = TestRecordingCanvas();
      cell.painter!(canvas, const Rect.fromLTWH(0, 0, _cellSize, _cellSize));
      return [
        for (final recorded in canvas.invocations)
          (
            method: recorded.invocation.memberName,
            paint: recorded.invocation.positionalArguments.last as Paint,
          ),
      ];
    }

    /// Everything [cell] draws, in order, with the ARGB value of its color.
    List<({Symbol method, int color})> drawnBy(LatticeCell cell) {
      return [
        for (final (:method, :paint) in paintedBy(cell))
          (method: method, color: paint.color.toARGB32()),
      ];
    }

    /// The color [cell] fills its square with.
    Color colorOf(LatticeCell cell) => paintedBy(cell).first.paint.color;

    CommitStatus commitWith(String sha, List<Task> tasks) {
      return CommitStatus(
        commit: generateCommitForTest(sha: sha),
        tasks: tasks,
      );
    }

    Widget gridFor(
      List<CommitStatus> statuses, {
      BuildState? buildState,
      TaskGridFilter? filter,
      ThemeData? theme,
    }) {
      return MaterialApp(
        theme: theme,
        home: Material(
          child: TaskGrid(
            buildState: buildState ?? defaultBuildState,
            commitStatuses: statuses,
            filter: filter,
          ),
        ),
      );
    }

    testWidgets('reuses the lattice when rebuilt with the same data', (
      WidgetTester tester,
    ) async {
      final statuses = [
        commitWith('1', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
        ]),
      ];
      await tester.pumpWidget(gridFor(statuses));
      final cells = latticeOf(tester).cells;

      // The same list again, as when the BuildState notifies for something
      // that has nothing to do with the statuses.
      await tester.pumpWidget(gridFor(statuses));
      expect(latticeOf(tester).cells, same(cells));

      // A different list holding the same statuses.
      await tester.pumpWidget(gridFor([...statuses]));
      expect(latticeOf(tester).cells, same(cells));
    });

    testWidgets('TaskGridContainer reuses the lattice when the build state '
        'notifies without new statuses', (WidgetTester tester) async {
      final buildState = FakeBuildState(
        statuses: [
          commitWith('1', [
            generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
          ]),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: ValueProvider<BuildState>(
            value: buildState,
            child: const Material(child: TaskGridContainer()),
          ),
        ),
      );
      final cells = latticeOf(tester).cells;

      buildState.notifyListeners();
      await tester.pump();
      expect(latticeOf(tester).cells, same(cells));
    });

    testWidgets('shows a replaced commit and reuses the rows of the others', (
      WidgetTester tester,
    ) async {
      final older = commitWith('older', [
        generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
      ]);
      await tester.pumpWidget(
        gridFor([
          commitWith('newer', [
            generateTaskForTest(
              status: TaskStatus.inProgress,
              builderName: 'A',
              buildNumberList: [1],
            ),
          ]),
          older,
        ]),
      );
      final before = latticeOf(tester).cells;
      expect(
        colorOf(before[1][1]),
        isSameColorAs(TaskBox.statusColor[TaskStatus.inProgress]!),
      );

      // What a poll does: the most recent commits come back as new objects,
      // here with the task now finished; older ones are kept as they are.
      await tester.pumpWidget(
        gridFor([
          commitWith('newer', [
            generateTaskForTest(status: TaskStatus.failed, builderName: 'A'),
          ]),
          older,
        ]),
      );
      final after = latticeOf(tester).cells;
      expect(after, isNot(same(before)));
      expect(
        colorOf(after[1][1]),
        isSameColorAs(TaskBox.statusColor[TaskStatus.failed]!),
      );
      expect(after[2][0], same(before[2][0]));
      expect(after[2][1], same(before[2][1]));
    });

    testWidgets('gives a replaced commit its new position in the columns', (
      WidgetTester tester,
    ) async {
      // Failures sort before successes, so "B" starts in the first column.
      final older = commitWith('older', [
        generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
        generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
      ]);
      await tester.pumpWidget(
        gridFor([
          commitWith('newer', [
            generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
            generateTaskForTest(status: TaskStatus.failed, builderName: 'B'),
          ]),
          older,
        ]),
      );
      var cells = latticeOf(tester).cells;
      expect(cells[0][1].taskName, 'B');
      expect(cells[0][2].taskName, 'A');
      final olderA = cells[2][2];
      final olderB = cells[2][1];

      // Now "A" is the one failing. The older commit's row is reused, but its
      // cells have to follow their columns.
      await tester.pumpWidget(
        gridFor([
          commitWith('newer', [
            generateTaskForTest(status: TaskStatus.failed, builderName: 'A'),
            generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
          ]),
          older,
        ]),
      );
      cells = latticeOf(tester).cells;
      expect(cells[0][1].taskName, 'A');
      expect(cells[0][2].taskName, 'B');
      expect(cells[2][1], same(olderA));
      expect(cells[2][2], same(olderB));
    });

    testWidgets('shows commits appended to the same list', (
      WidgetTester tester,
    ) async {
      // BuildState appends older commits to its list in place.
      final statuses = [
        commitWith('1', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
        ]),
      ];
      await tester.pumpWidget(gridFor(statuses));
      // Task icons, one commit, and the row that loads more.
      expect(latticeOf(tester).cells, hasLength(3));

      statuses.add(
        commitWith('2', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
        ]),
      );
      await tester.pumpWidget(gridFor(statuses));
      final cells = latticeOf(tester).cells;
      expect(cells, hasLength(4));
      expect(cells[0].map((cell) => cell.taskName), [null, 'A', 'B']);
    });

    testWidgets('applies changes made to the filter after the first build', (
      WidgetTester tester,
    ) async {
      final statuses = [
        commitWith('1', [
          generateTaskForTest(
            status: TaskStatus.succeeded,
            builderName: 'Linux A',
          ),
          generateTaskForTest(
            status: TaskStatus.succeeded,
            builderName: 'Mac B',
          ),
        ]),
      ];
      final filter = TaskGridFilter();
      await tester.pumpWidget(gridFor(statuses, filter: filter));
      expect(latticeOf(tester).cells[0].map((cell) => cell.taskName), [
        null,
        'Linux A',
        'Mac B',
      ]);

      filter.taskFilter = RegExp('Linux');
      await tester.pump();
      expect(latticeOf(tester).cells[0].map((cell) => cell.taskName), [
        null,
        'Linux A',
      ]);

      filter.showLinux = false;
      await tester.pump();
      expect(latticeOf(tester).cells[0].map((cell) => cell.taskName), [null]);

      filter.reset();
      await tester.pump();
      expect(latticeOf(tester).cells[0].map((cell) => cell.taskName), [
        null,
        'Linux A',
        'Mac B',
      ]);
    });

    testWidgets('filters bringup tasks commit by commit', (
      WidgetTester tester,
    ) async {
      // The same task can be a bringup task for one commit and not for
      // another; hiding bringup tasks only hides the former.
      final statuses = [
        commitWith('newer', [
          generateTaskForTest(
            status: TaskStatus.succeeded,
            builderName: 'A',
            bringup: true,
          ),
        ]),
        commitWith('older', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
        ]),
      ];
      final filter = TaskGridFilter()..showBringup = false;
      await tester.pumpWidget(gridFor(statuses, filter: filter));
      var cells = latticeOf(tester).cells;
      expect(cells[0].map((cell) => cell.taskName), [null, 'A']);
      expect(cells[1][1].painter, isNull);
      expect(cells[2][1].painter, isNotNull);

      filter.showBringup = true;
      await tester.pump();
      cells = latticeOf(tester).cells;
      expect(cells[1][1].painter, isNotNull);
      expect(cells[2][1].painter, isNotNull);
    });

    testWidgets('updates when the suppressed tests change', (
      WidgetTester tester,
    ) async {
      await precacheTaskIcons(tester);
      final buildState = FakeBuildState();
      final statuses = [
        commitWith('1', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
        ]),
      ];
      await tester.pumpWidget(gridFor(statuses, buildState: buildState));
      var cells = latticeOf(tester).cells;
      expect(cells[0].map((cell) => cell.taskName), [null, 'A', 'B']);
      expect(colorOf(cells[1][2]).a, 1.0);
      expect(find.byIcon(Icons.snooze), findsNothing);

      buildState.suppressedTests = [
        SuppressedTest(
          name: 'B',
          repository: 'flutter/flutter',
          issueLink: 'https://github.com/flutter/flutter/issues/1',
          createTimestamp: 0,
        ),
      ];
      await tester.pumpWidget(gridFor(statuses, buildState: buildState));
      cells = latticeOf(tester).cells;
      // Suppressed tests come first, and are faded.
      expect(cells[0].map((cell) => cell.taskName), [null, 'B', 'A']);
      expect(colorOf(cells[1][1]).a, 0.5);
      expect(colorOf(cells[1][2]).a, 1.0);
      expect(find.byIcon(Icons.snooze), findsOneWidget);

      buildState.suppressedTests = [];
      await tester.pumpWidget(gridFor(statuses, buildState: buildState));
      cells = latticeOf(tester).cells;
      expect(cells[0].map((cell) => cell.taskName), [null, 'A', 'B']);
      expect(colorOf(cells[1][2]).a, 1.0);
      expect(find.byIcon(Icons.snooze), findsNothing);
    });

    testWidgets('paints with the current theme after the theme changes', (
      WidgetTester tester,
    ) async {
      // A task that ran more than once has a hole in the canvas color.
      final statuses = [
        commitWith('1', [
          generateTaskForTest(
            status: TaskStatus.succeeded,
            builderName: 'A',
            attempts: 2,
          ),
        ]),
      ];
      final light = ThemeData.light();
      final dark = ThemeData.dark();
      expect(light.canvasColor, isNot(dark.canvasColor));
      final green = TaskBox.statusColor[TaskStatus.succeeded]!.toARGB32();

      await tester.pumpWidget(gridFor(statuses, theme: light));
      expect(drawnBy(latticeOf(tester).cells[1][1]), [
        (method: #drawRect, color: green),
        (method: #drawCircle, color: light.canvasColor.toARGB32()),
      ]);

      await tester.pumpWidget(gridFor(statuses, theme: dark));
      await tester.pumpAndSettle();
      expect(drawnBy(latticeOf(tester).cells[1][1]), [
        (method: #drawRect, color: green),
        (method: #drawCircle, color: dark.canvasColor.toARGB32()),
      ]);
    });

    testWidgets('paints each kind of task its own way', (
      WidgetTester tester,
    ) async {
      // Tasks that are painted the same way share a painter, so make sure
      // that everything that affects how a task is painted keeps them apart.
      final tasks = <String, Task>{
        'succeeded': generateTaskForTest(
          status: TaskStatus.succeeded,
          builderName: 'succeeded',
        ),
        'succeeded again': generateTaskForTest(
          status: TaskStatus.succeeded,
          builderName: 'succeeded again',
        ),
        'flaky': generateTaskForTest(
          status: TaskStatus.succeeded,
          builderName: 'flaky',
          attempts: 2,
        ),
        'bringup': generateTaskForTest(
          status: TaskStatus.succeeded,
          builderName: 'bringup',
          bringup: true,
        ),
        'running': generateTaskForTest(
          status: TaskStatus.inProgress,
          builderName: 'running',
          buildNumberList: [1],
        ),
        'queued': generateTaskForTest(
          status: TaskStatus.inProgress,
          builderName: 'queued',
          buildNumberList: [],
        ),
        'rerunning': generateTaskForTest(
          status: TaskStatus.inProgress,
          builderName: 'rerunning',
          attempts: 2,
        ),
      };
      final theme = ThemeData.light();
      await tester.pumpWidget(
        gridFor([commitWith('1', tasks.values.toList())], theme: theme),
      );
      final cells = latticeOf(tester).cells;
      final cellFor = <String, LatticeCell>{
        for (var column = 1; column < cells[0].length; column += 1)
          cells[0][column].taskName!: cells[1][column],
      };
      expect(cellFor.keys, unorderedEquals(tasks.keys));

      final green = TaskBox.statusColor[TaskStatus.succeeded]!.toARGB32();
      final canvasColor = theme.canvasColor.toARGB32();
      expect(drawnBy(cellFor['succeeded']!), [
        (method: #drawRect, color: green),
      ]);
      expect(
        cellFor['succeeded again']!.painter,
        same(cellFor['succeeded']!.painter),
      );
      expect(drawnBy(cellFor['flaky']!), [
        (method: #drawRect, color: green),
        (method: #drawCircle, color: canvasColor),
      ]);
      expect(drawnBy(cellFor['bringup']!), [(method: #drawRect, color: green)]);
      expect(
        cellFor['bringup']!.painter,
        isNot(same(cellFor['succeeded']!.painter)),
      );
      expect(drawnBy(cellFor['running']!), [
        (
          method: #drawRect,
          color: TaskBox.statusColor[TaskStatus.inProgress]!.toARGB32(),
        ),
      ]);
      expect(drawnBy(cellFor['queued']!), [
        (
          method: #drawRect,
          color: TaskBox.statusColorInProgressButQueued.toARGB32(),
        ),
      ]);
      expect(drawnBy(cellFor['rerunning']!), [
        (
          method: #drawRect,
          color: TaskBox.statusColorFailedAndRerunning.toARGB32(),
        ),
        (method: #drawCircle, color: canvasColor),
      ]);
    });

    testWidgets('leaves the lattice alone while another page is on top', (
      WidgetTester tester,
    ) async {
      final statuses = [
        commitWith('1', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
        ]),
      ];
      final buildState = FakeBuildState(statuses: statuses);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ValueProvider<BuildState>(
          value: buildState,
          child: MaterialApp(
            navigatorKey: navigator,
            home: const Material(child: TaskGridContainer()),
          ),
        ),
      );
      final cells = latticeOf(tester).cells;
      expect(cells, hasLength(3));

      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => const Material(child: Text('on top')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(LatticeScrollView), findsNothing);

      // New data arrives while the grid is covered: it is still mounted, and
      // rebuilt, but nobody can see it.
      statuses.add(
        commitWith('2', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
        ]),
      );
      buildState.notifyListeners();
      await tester.pump();
      final covered = tester.widget<LatticeScrollView>(
        find.byType(LatticeScrollView, skipOffstage: false),
      );
      expect(covered.cells, same(cells));

      // Once it is shown again it catches up.
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      expect(latticeOf(tester).cells, hasLength(4));
    });

    testWidgets('keeps the lattice up to date under a menu or a dialog', (
      WidgetTester tester,
    ) async {
      final statuses = [
        commitWith('1', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
        ]),
      ];
      final buildState = FakeBuildState(statuses: statuses);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ValueProvider<BuildState>(
          value: buildState,
          child: MaterialApp(
            navigatorKey: navigator,
            home: const Material(child: TaskGridContainer()),
          ),
        ),
      );
      expect(latticeOf(tester).cells, hasLength(3));

      // A dialog is a route too, but it does not hide the page under it.
      unawaited(
        showDialog<void>(
          context: navigator.currentContext!,
          builder: (_) => const AlertDialog(content: Text('on top')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('on top'), findsOneWidget);

      statuses.add(
        commitWith('2', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
        ]),
      );
      buildState.notifyListeners();
      await tester.pump();
      expect(latticeOf(tester).cells, hasLength(4));
    });

    testWidgets('lets go of the lattice while another page is on top, once '
        'the build state is on another repository', (
      WidgetTester tester,
    ) async {
      final statuses = [
        commitWith('1', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
        ]),
      ];
      final buildState = FakeBuildState(statuses: statuses);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ValueProvider<BuildState>(
          value: buildState,
          child: MaterialApp(
            navigatorKey: navigator,
            home: const Material(child: TaskGridContainer()),
          ),
        ),
      );
      expect(latticeOf(tester).cells, hasLength(3));

      // What choosing another repository does: the build state is told, and
      // a page for that repository is put on top of this one.
      unawaited(buildState.updateCurrentRepoBranch('cocoon', 'main'));
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => const Material(child: Text('on top')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(LatticeScrollView), findsNothing);

      LatticeScrollView covered() {
        return tester.widget<LatticeScrollView>(
          find.byType(LatticeScrollView, skipOffstage: false),
        );
      }

      // Nothing of the repository that was left is kept under there, and
      // that did not take hearing from the build state again.
      expect(covered().cells, isEmpty);

      // What the build state then loads is for the page on top.
      statuses
        ..clear()
        ..add(
          commitWith('2', [
            generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
            generateTaskForTest(status: TaskStatus.succeeded, builderName: 'C'),
          ]),
        );
      buildState.notifyListeners();
      await tester.pump();
      expect(covered().cells, isEmpty);

      // Shown again, the grid shows what the build state has by then.
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      final cells = latticeOf(tester).cells;
      expect(cells, hasLength(3));
      expect(
        [for (final cell in cells.first.skip(1)) cell.taskName],
        ['B', 'C'],
      );
    });

    testWidgets('starts afresh when the build state moves to another '
        'repository or branch', (WidgetTester tester) async {
      final statuses = [
        commitWith('1', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
        ]),
      ];
      final buildState = FakeBuildState();
      await tester.pumpWidget(gridFor(statuses, buildState: buildState));
      var before = latticeOf(tester).cells;

      for (final (repo, branch) in [
        ('flutter', 'beta'),
        ('cocoon', 'beta'),
        ('flutter', 'master'),
      ]) {
        unawaited(buildState.updateCurrentRepoBranch(repo, branch));
        await tester.pumpWidget(gridFor(statuses, buildState: buildState));
        final after = latticeOf(tester).cells;

        // Nothing is reused, not even for a commit that is the same object.
        final reason = '$repo/$branch';
        expect(after, isNot(same(before)), reason: reason);
        expect(after[1][1], isNot(same(before[1][1])), reason: reason);
        // It is the same lattice all the same.
        expect(after, hasLength(before.length), reason: reason);
        expect(
          [for (final cell in after.first) cell.taskName],
          [for (final cell in before.first) cell.taskName],
          reason: reason,
        );

        // And it is kept from then on.
        await tester.pumpWidget(gridFor(statuses, buildState: buildState));
        expect(latticeOf(tester).cells, same(after), reason: reason);
        before = after;
      }
    });

    testWidgets('shows the tasks of one repository after those of another', (
      WidgetTester tester,
    ) async {
      // The repositories have a task of the same name, "B", and each has
      // tasks that the other does not.
      final flutter = [
        commitWith('f', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
          generateTaskForTest(status: TaskStatus.failed, builderName: 'B'),
        ]),
      ];
      final cocoon = [
        commitWith('c', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'B'),
          generateTaskForTest(status: TaskStatus.failed, builderName: 'C'),
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'D'),
        ]),
      ];
      final buildState = FakeBuildState();

      /// The names of the columns, and the color of the task in each.
      List<(String?, int)> columns() {
        final cells = latticeOf(tester).cells;
        expect(cells, hasLength(3));
        return [
          for (var i = 1; i < cells.first.length; i++)
            (cells.first[i].taskName, colorOf(cells[1][i]).toARGB32()),
        ];
      }

      final succeeded = TaskBox.statusColor[TaskStatus.succeeded]!.toARGB32();
      final failed = TaskBox.statusColor[TaskStatus.failed]!.toARGB32();

      for (var round = 0; round < 2; round++) {
        unawaited(buildState.updateCurrentRepoBranch('flutter', 'master'));
        await tester.pumpWidget(gridFor(flutter, buildState: buildState));
        expect(columns(), [('B', failed), ('A', succeeded)]);

        unawaited(buildState.updateCurrentRepoBranch('cocoon', 'main'));
        await tester.pumpWidget(gridFor(cocoon, buildState: buildState));
        expect(columns(), [('C', failed), ('B', succeeded), ('D', succeeded)]);
      }
    });

    testWidgets('adds and removes the row that loads more commits', (
      WidgetTester tester,
    ) async {
      final buildState = _MutableBuildState();
      final statuses = [
        commitWith('1', [
          generateTaskForTest(status: TaskStatus.succeeded, builderName: 'A'),
        ]),
      ];
      await tester.pumpWidget(gridFor(statuses, buildState: buildState));
      expect(latticeOf(tester).cells, hasLength(3));

      buildState.moreStatusesExist = false;
      await tester.pumpWidget(gridFor(statuses, buildState: buildState));
      expect(latticeOf(tester).cells, hasLength(2));

      buildState.moreStatusesExist = true;
      await tester.pumpWidget(gridFor(statuses, buildState: buildState));
      expect(latticeOf(tester).cells, hasLength(3));
    });
  });

  // Table Driven Approach to ensure every message does show the corresponding color
  TaskBox.statusColor.forEach((status, color) {
    testWidgets('Is the color $color when given the status $status', (
      WidgetTester tester,
    ) async {
      await _expectTaskBoxColorWithStatus(tester, status, color);
    });
  });
}

/// A [FakeBuildState] whose [moreStatusesExist] can change.
class _MutableBuildState extends FakeBuildState {
  bool _moreStatusesExist = true;

  @override
  bool get moreStatusesExist => _moreStatusesExist;
  set moreStatusesExist(bool value) {
    _moreStatusesExist = value;
  }
}

Future<void> _expectTaskBoxColorWithStatus(
  WidgetTester tester,
  TaskStatus status,
  Color expectedColor,
) async {
  const double cellSize = 20;
  const cellPixelSize = cellSize * 3.0;
  const cellPixelArea = cellPixelSize * cellPixelSize;
  await tester.pumpWidget(
    MaterialApp(
      home: Material(
        child: Center(
          child: SizedBox(
            height: cellPixelSize,
            width: cellPixelSize,
            child: RepaintBoundary(
              child: TaskGrid(
                buildState: FakeBuildState(
                  authService: MockFirebaseAuthService(),
                  cocoonService: MockCocoonService(),
                ),
                commitStatuses: <CommitStatus>[
                  CommitStatus(
                    commit: generateCommitForTest(author: 'Mathilda'),
                    tasks: [generateTaskForTest(status: status)],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  final renderObject =
      tester.renderObject(find.byType(TaskGrid)).parent
          as RenderRepaintBoundary?;
  final pixels = await tester.runAsync<ByteData?>(() async {
    return (await renderObject!.toImage()).toByteData();
  });
  expect(pixels!.lengthInBytes, (cellPixelArea * 4).round());
  const padding = 2.0;
  final rgba = pixels.getUint32(
    (((cellPixelSize * (cellSize + padding)) + cellSize + padding).ceil()) * 4,
  );
  final actualColor = Color((rgba >> 8) | (rgba << 24) & 0xFFFFFFFF);
  expect(actualColor, isSameColorAs(expectedColor));
}

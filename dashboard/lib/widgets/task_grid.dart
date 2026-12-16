// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:math';

import 'package:cocoon_common/is_dart_internal.dart';
import 'package:cocoon_common/rpc_model.dart';
import 'package:cocoon_common/task_status.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../logic/qualified_task.dart';
import '../logic/task_grid_filter.dart';
import '../state/build.dart';
import 'commit_box.dart';
import 'lattice.dart';
import 'task_box.dart';
import 'task_icon.dart';
import 'task_overlay.dart';
import 'test_details_popover.dart';

/// Container that manages the layout and data handling for [TaskGrid].
///
/// If there's no data for [TaskGrid], it shows [CircularProgressIndicator]
/// while [BuildState.moreStatusesExist], and 'No commits found.' otherwise.
class TaskGridContainer extends StatelessWidget {
  const TaskGridContainer({
    super.key,
    this.filter,
    this.useAnimatedLoading = false,
    this.schedulePostsubmitBuildForReleaseBranch,
  });

  /// A [TaskGridFilter] object to control the visibility of various rows and columns of
  /// the task grid. This filter may be updated dynamically from elsewhere if the user
  /// starts editing the filter parameters in the settings dialog.
  final TaskGridFilter? filter;

  final Future<void> Function(Commit commit)?
  schedulePostsubmitBuildForReleaseBranch;

  final bool useAnimatedLoading;

  @override
  Widget build(BuildContext context) {
    final buildState = Provider.of<BuildState>(context);
    return AnimatedBuilder(
      animation: buildState,
      builder: (BuildContext context, Widget? child) {
        final commitStatuses = buildState.statuses;

        if (commitStatuses.isEmpty) {
          if (buildState.moreStatusesExist) {
            return const Center(child: CircularProgressIndicator());
          } else {
            return const Center(child: Text('No commits found.'));
          }
        }

        return TaskGrid(
          buildState: buildState,
          commitStatuses: commitStatuses,
          filter: filter,
          useAnimatedLoading: useAnimatedLoading,
          schedulePostsubmitBuildForReleaseBranch:
              schedulePostsubmitBuildForReleaseBranch,
        );
      },
    );
  }
}

/// Display results from a repository's continuous integration.
///
/// Results are displayed in a matrix format. Rows are commits and columns
/// are the results from tasks.
class TaskGrid extends StatefulWidget {
  const TaskGrid({
    super.key,
    // TODO(ianh): We really shouldn't take both of these, since buildState exposes status as well;
    // it's asking for trouble because the tests can (and do) describe a mutually inconsistent state.
    required this.buildState,
    required this.commitStatuses,
    this.schedulePostsubmitBuildForReleaseBranch,
    this.filter,
    this.useAnimatedLoading = false,
  });

  /// The build status data to display in the grid.
  final List<CommitStatus> commitStatuses;

  /// Reference to the build state to perform actions on tasks, like rerunning them.
  final BuildState buildState;

  final Future<void> Function(Commit commit)?
  schedulePostsubmitBuildForReleaseBranch;

  final bool useAnimatedLoading;

  /// A [TaskGridFilter] object to control the visibility of various rows and columns of
  /// the task grid. This filter may be updated dynamically from elsewhere if the user
  /// starts editing the filter parameters in the settings dialog.
  final TaskGridFilter? filter;

  @override
  State<TaskGrid> createState() => _TaskGridState();
}

/// Look up table for task status weights in the grid.
///
/// Weights should be in the range [0, 1.0] otherwise too much emphasis is placed on the first N rows, where N is the
/// largest integer weight.
const Map<String, double> _statusScores = <String, double>{
  'Release Builder': 1.0,
  'Failed - Rerun': 1.0,
  'In Progress - Broke Tree': 0.7,
  'Failed': 0.7,
  'Infra Failure - Rerun': 0.69,
  'Infra Failure': 0.68,
  'Failed - Flaky': 0.67,
  'Infra Failure - Flaky': 0.65,
  'In Progress - Flaky': 0.64,
  'New - Flaky': 0.63,
  'Succeeded - Flaky': 0.61,
  'New - Rerun': 0.5,
  'In Progress - Rerun': 0.4,
  'Unknown': 0.2,
  'In Progress': 0.1,
  'New': 0.1,
  'Succeeded': 0.01,
  'Skipped': 0.0,
};

class _TaskGridState extends State<TaskGrid> {
  ScrollController? verticalController;
  ScrollController? horizontalController;

  @override
  void initState() {
    super.initState();
    verticalController ??= ScrollController();
    horizontalController ??= ScrollController();
    widget.filter?.addListener(() {
      setState(() {});
    });
  }

  @override
  void dispose() {
    verticalController?.dispose();
    horizontalController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // A page stays mounted, and keeps being rebuilt, while another page covers
    // it (see BuildDashboardPage). Nobody can see this grid then, and the
    // BuildState may well be tracking another repository by now, so leave the
    // lattice alone until this page is shown again. The navigator turns
    // tickers off in pages that are completely covered, which is how to tell;
    // a menu or a dialog on top of the page does not count.
    final isShown = TickerMode.valuesOf(context).enabled;
    final canvasColor = Theme.of(context).canvasColor;
    return LatticeScrollView(
      // TODO(ianh): Provide some vertical scroll physics that disable
      // the clamping in the vertical direction, so that you can keep
      // scrolling past the end instead of hitting a wall every time
      // we load.
      // TODO(ianh): Trigger the loading from the scroll offset,
      // rather than the current hack of loading during build.
      cells: isShown
          ? _cellsFor(widget, canvasColor: canvasColor)
          : _cellsWhileCovered(widget),
      verticalController: verticalController,
      horizontalController: horizontalController,
    );
  }

  // CACHING
  //
  // This widget is rebuilt every time the [BuildState] notifies its listeners.
  // That happens several times for each poll of the backend (once per request
  // that completes) and for reasons that do not affect the grid at all, such
  // as the tree status changing. One page of data is 30 commits by roughly 500
  // tasks, and people scroll back through many pages, so computing every cell
  // again on every notification is far too slow. Two caches avoid that:
  //
  //  * [_cells] is the whole lattice for [_inputs]. While the inputs stay the
  //    same, the very same list is handed to the [LatticeScrollView], which
  //    then has nothing to lay out again either.
  //
  //  * [_rows] holds what was derived from each [CommitStatus]. Commits keep
  //    their [CommitStatus] object when older commits are loaded, and all but
  //    the most recent page keep theirs when the backend is polled, so only
  //    rows for new data are derived; the rest of the work per commit is a
  //    few array operations per task.
  //
  // All of it is for one repository and branch, [_source]. When the
  // [BuildState] moves to another, everything is dropped, see [_forget].

  /// The repository and branch that everything below was derived for, or
  /// null while nothing is being kept.
  (String, String)? _source;

  /// The inputs [_cells] was computed from, or null before the first build.
  _LatticeInputs? _inputs;

  /// The lattice for [_inputs].
  List<List<LatticeCell>> _cells = const <List<LatticeCell>>[];

  /// What [_rows] and the per-column caches were derived from.
  _RowInputs? _rowInputs;

  /// The row derived from each [CommitStatus] since [_rowInputs] last changed.
  Expando<_Row> _rows = Expando<_Row>();

  /// Every task name seen so far, in the order they were first seen.
  ///
  /// A task's index in this list identifies its column, which lets the
  /// per-build work use arrays instead of maps keyed by task name.
  ///
  /// Columns are only ever added, so that the rows kept in [_rows] can go on
  /// referring to theirs by index. One that no commit has a task in any more
  /// is left out of the lattice and costs next to nothing; they all go when
  /// the [BuildState] moves to another repository or branch.
  final List<_Column> _columns = <_Column>[];
  final Map<String, _Column> _columnsByName = <String, _Column>{};

  /// The [Painter] for each of the keys computed by [_painterFor], created on
  /// demand.
  ///
  /// Painters depend on the theme, so these are reset with [_rowInputs].
  final List<Painter?> _painters = List<Painter?>.filled(
    TaskStatus.values.length * _painterVariants * 8,
    null,
  );

  /// Returns the lattice for [taskGrid], reusing the previous one if nothing
  /// that it depends on has changed.
  List<List<LatticeCell>> _cellsFor(
    TaskGrid taskGrid, {
    required Color canvasColor,
  }) {
    final source = _sourceOf(taskGrid);
    if (source != _source) {
      _forget();
      _source = source;
    }
    final inputs = _LatticeInputs(
      // The list is copied because [BuildState] appends to it in place.
      statuses: List<CommitStatus>.of(taskGrid.commitStatuses, growable: false),
      rows: _RowInputs(
        filterValues: taskGrid.filter?.toMap() ?? const <String, String>{},
        suppressedTests: <String>{
          for (final test in taskGrid.buildState.suppressedTests) test.name,
        },
        canvasColor: canvasColor,
      ),
      moreStatusesExist: taskGrid.buildState.moreStatusesExist,
      canSchedulePostsubmitBuild:
          taskGrid.schedulePostsubmitBuildForReleaseBranch != null,
      useAnimatedLoading: taskGrid.useAnimatedLoading,
      buildState: taskGrid.buildState,
    );
    if (_inputs case final previous? when inputs.sameAs(previous)) {
      return _cells;
    }
    final previousRowInputs = _rowInputs;
    if (previousRowInputs == null || !inputs.rows.sameAs(previousRowInputs)) {
      // Everything derived per row or per column is out of date.
      _rowInputs = inputs.rows;
      _rows = Expando<_Row>();
      _painters.fillRange(0, _painters.length, null);
      for (final column in _columns) {
        column.reset(
          isSuppressed: inputs.rows.suppressedTests.contains(column.name),
        );
      }
    }
    final cells = _processCommitStatuses(taskGrid, inputs);
    _inputs = inputs;
    _cells = cells;
    return cells;
  }

  /// Returns what to hand to the [LatticeScrollView] while the page of this
  /// grid is covered by another: the lattice as it was when the page was last
  /// shown, unless the [BuildState] has moved to another repository or branch
  /// since.
  ///
  /// The page on top is often there because another repository or branch was
  /// chosen (see BuildDashboardPage). The lattice is of no use after that:
  /// when this grid is shown again, it shows what the [BuildState] has then.
  /// Keeping it would keep every commit and task that had been loaded for
  /// the repository that was left, for as long as this page stays underneath.
  List<List<LatticeCell>> _cellsWhileCovered(TaskGrid taskGrid) {
    if (_source != null && _source != _sourceOf(taskGrid)) {
      _forget();
    }
    return _cells;
  }

  static (String, String) _sourceOf(TaskGrid taskGrid) {
    final buildState = taskGrid.buildState;
    return (buildState.currentRepo, buildState.currentBranch);
  }

  /// Lets go of the lattice and of everything that was derived to make it.
  void _forget() {
    _source = null;
    _inputs = null;
    _cells = const <List<LatticeCell>>[];
    _rowInputs = null;
    _rows = Expando<_Row>();
    _columns.clear();
    _columnsByName.clear();
    _painters.fillRange(0, _painters.length, null);
  }

  /// This is the logic for turning the raw data from the [BuildState] object, a list of
  /// [CommitStatus] objects, into the data that describes the rendering as used by the
  /// [LatticeScrollView], a list of lists of [LatticeCell]s.
  ///
  /// The process is as follows:
  ///
  /// 1. We create `rows`, a list of [_Row] objects which represent each row in the
  ///    data, where a row basically represents a [Commit].
  ///
  ///    These are derived from the `commitStatuses` directly -- each [CommitStatus] is one
  ///    row, representing one [Commit] and all its [Task]s. A [_Row] holds, for each
  ///    [Task] that passes the filter, its column, its [LatticeCell], and its weight for
  ///    the scoring below. The color of the square is derived from [_painterFor], the
  ///    builder, if any, is derived from [_builderFor], and the tap handler from
  ///    [_tapHandlerFor]. Rows are cached in [_rows], see [_rowFor].
  ///
  /// 2. We walk the `rows`, examining each task of each row.
  ///
  ///    For the first 25 rows, we compute a score for each task, one commit at a time, so
  ///    that we'll be able to sort the tasks later. The score is based on [_statusScores]
  ///    (the map defined above). Each row is weighted in the score inversely proportional to how
  ///    far from the first row it is, so the first row has a weight of 1.0, the second a
  ///    weight of 1/2, the third a weight of 1/3, etc.
  ///
  /// 3. We create a list that represents all the tasks we've seen so far, sorted by
  ///    their score (tie-breaking on task names), with tasks for suppressed tests
  ///    placed first.
  ///
  /// 4. Finally, we generate the output, by putting together all the data collected in
  ///    the first step, walking the tasks in the order determined in the third step.
  List<List<LatticeCell>> _processCommitStatuses(
    TaskGrid taskGrid,
    _LatticeInputs inputs,
  ) {
    final filter = taskGrid.filter ?? TaskGridFilter();

    // 1: PREPARE ROWS
    final rows = <_Row>[
      for (final commitStatus in inputs.statuses)
        if (filter.matchesCommit(commitStatus))
          _rows[commitStatus] ??= _rowFor(commitStatus, filter),
    ];

    // 2: WALK ALL TASKS
    //
    // Both lists are indexed by [_Column.index]. A null header means that no
    // row has a task in that column.
    final scores = Float64List(_columns.length);
    final headers = List<QualifiedTask?>.filled(_columns.length, null);
    for (var rowIndex = 0; rowIndex < rows.length; rowIndex += 1) {
      final row = rows[rowIndex];
      final commitCount = rowIndex + 1;
      // Tasks that don't exist in the first 25 rows keep a score of zero; we
      // still need to know about them to give them a column.
      final isScored = commitCount <= 25;
      for (var i = 0; i < row.columns.length; i += 1) {
        final column = row.columns[i].index;
        headers[column] ??= row.tasks[i];
        if (isScored) {
          // Make the score relative to how long ago it was run.
          scores[column] += row.weights[i] / commitCount;
        }
      }
    }

    // 3: SORT
    final tasks =
        <_Column>[
          for (final column in _columns)
            if (headers[column.index] != null) column,
        ]..sort((_Column a, _Column b) {
          // Suppressed tests go first (far left)
          if (a.isSuppressed && !b.isSuppressed) {
            return -1;
          }
          if (!a.isSuppressed && b.isSuppressed) {
            return 1;
          }

          final scoreComparison = scores[b.index].compareTo(scores[a.index]);
          if (scoreComparison != 0) {
            return scoreComparison;
          }
          return a.name.compareTo(b.name);
        });
    // Where each column ended up, by [_Column.index].
    final positions = Int32List(_columns.length);
    for (var position = 0; position < tasks.length; position += 1) {
      positions[tasks[position].index] = position;
    }

    // 4: GENERATE RESULTING LIST OF LISTS
    return <List<LatticeCell>>[
      <LatticeCell>[
        const LatticeCell(),
        for (final column in tasks)
          _headerCellFor(
            headers[column.index]!,
            isSuppressed: column.isSuppressed,
          ),
      ],
      for (final row in rows) row.cellsInOrder(positions, tasks.length),
      if (taskGrid.buildState.moreStatusesExist)
        _generateLoadingRow(tasks.length),
    ];
  }

  /// Derives the [_Row] for [commitStatus].
  ///
  /// The result depends only on [commitStatus] and on [_rowInputs] (which
  /// [filter] is part of), so it can be reused until [_rowInputs] changes.
  _Row _rowFor(CommitStatus commitStatus, TaskGridFilter filter) {
    final commit = commitStatus.commit;
    final columns = <_Column>[];
    final tasks = <QualifiedTask>[];
    final weights = <double>[];
    final cells = <LatticeCell>[];
    for (final task in commitStatus.tasks) {
      final column = _columnFor(task.builderName);
      final qualifiedTask = column.qualifiedTaskFor(task);
      if (!column.isVisible(qualifiedTask, filter)) {
        continue;
      }
      columns.add(column);
      tasks.add(qualifiedTask);
      weights.add(_weightFor(task, column));
      cells.add(
        LatticeCell(
          painter: _painterFor(task, column.isSuppressed),
          builder: _builderFor(task, column.isSuppressed),
          onTap: _tapHandlerFor(commit, task),
        ),
      );
    }
    return _Row(
      commitCell: LatticeCell(
        builder: (BuildContext context) => CommitBox(
          commit: commit,
          schedulePostsubmitBuild: () {
            if (widget.schedulePostsubmitBuildForReleaseBranch
                case final schedule?) {
              return () async => schedule(commit);
            }
            return null;
          }(),
        ),
      ),
      columns: columns,
      tasks: tasks,
      weights: weights,
      cells: cells,
    );
  }

  /// Returns the column for tasks named [name], creating it if necessary.
  _Column _columnFor(String name) {
    var column = _columnsByName[name];
    if (column == null) {
      column = _Column(
        _columns.length,
        name,
        isSuppressed: _rowInputs!.suppressedTests.contains(name),
      );
      _columns.add(column);
      _columnsByName[name] = column;
    }
    return column;
  }

  /// Returns how much [task] counts towards the score of its [column].
  ///
  /// See [_statusScores].
  static double _weightFor(Task task, _Column column) {
    var weightStatus = task.status.value;
    if (column.isDartInternal) {
      weightStatus = 'Release Builder';
    } else if (task.lastAttemptFailed) {
      weightStatus += ' - Broke Tree';
    } else if (task.isBringup) {
      // Bringup tasks should be shown after failures and reruns as they take up infra capacity.
      weightStatus += ' - Flaky';
    } else if (task.isFlaky) {
      // Reruns take up extra infra capacity and should be prioritized.
      weightStatus += ' - Rerun';
    }
    return _statusScores[weightStatus] ?? _statusScores['Unknown']!;
  }

  /// Returns the cell at the top of the column for [task].
  LatticeCell _headerCellFor(QualifiedTask task, {required bool isSuppressed}) {
    return LatticeCell(
      builder: (BuildContext context) {
        final icon = TaskIcon(
          qualifiedTask: task,
          onTap: (BuildContext context) => _showTestDetails(context, task),
        );
        if (isSuppressed) {
          return Stack(
            alignment: Alignment.bottomRight,
            children: [
              Opacity(opacity: 0.3, child: icon),
              const IgnorePointer(
                child: Icon(
                  Icons.snooze,
                  fontWeight: FontWeight.bold,
                  size: 20,
                  color: Colors.red,
                ),
              ),
            ],
          );
        }
        return icon;
      },
      taskName: task.task,
    );
  }

  /// The number of different colors a task of a given [TaskStatus] can have.
  static const int _painterVariants = 3;

  /// Returns the [Painter] for [task].
  ///
  /// How a task is painted depends only on the properties that make up the
  /// key computed here (and on the theme), so tasks that agree on them share
  /// one painter rather than each allocating its own [Paint] objects.
  Painter _painterFor(Task task, bool isSuppressed) {
    var variant = 0;
    if (task.status == TaskStatus.inProgress) {
      if (task.lastAttemptFailed) {
        variant = 1;
      } else if (task.currentBuildNumber == null) {
        variant = 2;
      }
    }
    final key =
        ((task.status.index * _painterVariants + variant) << 3) |
        (isSuppressed ? 4 : 0) |
        (task.isBringup ? 2 : 0) |
        (task.isFlaky ? 1 : 0);
    return _painters[key] ??= _createPainter(task, isSuppressed);
  }

  Painter _createPainter(Task task, bool isSuppressed) {
    final backgroundPaint = Paint()..color = _rowInputs!.canvasColor;

    assert(
      TaskBox.statusColor.containsKey(task.status),
      'Unknown or unexpected status: ${task.status}',
    );

    var color = TaskBox.statusColor.containsKey(task.status)
        ? TaskBox.statusColor[task.status]!
        : Colors.transparent;
    if (task.status == TaskStatus.inProgress) {
      if (task.lastAttemptFailed) {
        color = TaskBox.statusColorFailedAndRerunning;
      } else if (task.currentBuildNumber == null) {
        color = TaskBox.statusColorInProgressButQueued;
      }
    }

    // Apply "Ghost Mode" for suppressed tests
    if (isSuppressed) {
      // Apply "ghost mode" to the color.
      color = color.withValues(alpha: 0.5);
    }

    final paint = Paint()..color = color;
    if (task.isBringup) {
      paint.style = PaintingStyle.stroke;
      paint.strokeWidth = 2.0;
      return (Canvas canvas, Rect rect) {
        canvas.drawRect(rect.deflate(6.0), paint);
      };
    }
    // The painter is shared, so it must not hold on to this particular task.
    final isFlaky = task.isFlaky;
    return (Canvas canvas, Rect rect) {
      canvas.drawRect(rect.deflate(2.0), paint);
      if (isFlaky) {
        canvas.drawCircle(
          rect.center,
          (rect.shortestSide / 2.0) - 6.0,
          backgroundPaint,
        );
      }
    };
  }

  WidgetBuilder? _builderFor(Task task, bool isSuppressed) {
    if (task.isFlaky) {
      return isSuppressed ? _buildSuppressedFlakyIcon : _buildFlakyIcon;
    }
    if (task.status == TaskStatus.skipped) {
      return isSuppressed ? _buildSuppressedSkippedIcon : _buildSkippedIcon;
    }
    return null;
  }

  static Widget _buildFlakyIcon(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(4.0),
      child: Icon(Icons.priority_high, size: TaskBox.of(context) * 0.4),
    );
  }

  static Widget _buildSuppressedFlakyIcon(BuildContext context) {
    return Opacity(opacity: 0.5, child: _buildFlakyIcon(context));
  }

  static Widget _buildSkippedIcon(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(4.0),
      child: Icon(Icons.network_ping, size: TaskBox.of(context) * 0.6),
    );
  }

  static Widget _buildSuppressedSkippedIcon(BuildContext context) {
    return Opacity(opacity: 0.5, child: _buildSkippedIcon(context));
  }

  static final List<String> _loadingMessage = 'LOADING...'.runes
      .map<String>(String.fromCharCode)
      .toList();

  List<LatticeCell> _generateLoadingRow(int length) {
    return <LatticeCell>[
      LatticeCell(
        builder: (BuildContext context) {
          return FittedBox(
            fit: BoxFit.contain,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: widget.useAnimatedLoading
                  ? const RepaintBoundary(child: CircularProgressIndicator())
                  : const Icon(Icons.refresh),
            ),
          );
        },
      ),
      for (int index = 0; index < max(length, _loadingMessage.length); index++)
        LatticeCell(
          builder: (BuildContext context) {
            unawaited(
              widget.buildState.fetchMoreCommitStatuses(),
            ); // This is safe to call many times.
            return Text(
              _loadingMessage[index % _loadingMessage.length],
              style: TextStyle(
                fontSize: TaskBox.of(context) * 0.9,
                fontWeight: FontWeight.w900,
              ),
              textAlign: TextAlign.center,
            );
          },
        ),
    ];
  }

  OverlayEntry? _taskOverlay;

  LatticeTapCallback _tapHandlerFor(Commit commit, Task task) {
    return (Offset? localPosition) {
      _taskOverlay?.remove();
      _taskOverlay = OverlayEntry(
        builder: (BuildContext context) => TaskOverlayEntry(
          position: (this.context.findRenderObject() as RenderBox)
              .localToGlobal(
                localPosition!,
                ancestor: Overlay.of(context).context.findRenderObject(),
              ),
          task: task,
          showSnackBarCallback: ScaffoldMessenger.of(context).showSnackBar,
          closeCallback: _closeOverlay,
          buildState: widget.buildState,
          commit: commit,
        ),
      );
      Overlay.of(context).insert(_taskOverlay!);
    };
  }

  void _showTestDetails(BuildContext context, QualifiedTask task) {
    _taskOverlay?.remove();

    final renderBox = context.findRenderObject() as RenderBox;
    final position = renderBox.localToGlobal(Offset.zero);

    _taskOverlay = OverlayEntry(
      builder: (BuildContext context) => Stack(
        children: <Widget>[
          GestureDetector(
            onTap: _closeOverlay,
            behavior: HitTestBehavior.opaque,
            child: const SizedBox.expand(),
          ),
          Positioned(
            child: CustomSingleChildLayout(
              delegate: TaskOverlayEntryPositionDelegate(
                position,
                cellSize: TaskBox.of(context),
              ),
              child: TestDetailsPopover(
                qualifiedTask: task,
                buildState: widget.buildState,
                showSnackBarCallback: ScaffoldMessenger.of(
                  context,
                ).showSnackBar,
                closeCallback: _closeOverlay,
              ),
            ),
          ),
        ],
      ),
    );
    Overlay.of(context).insert(_taskOverlay!);
  }

  void _closeOverlay() {
    _taskOverlay!.remove();
    _taskOverlay = null;
  }
}

/// Everything the lattice built by [_TaskGridState] depends on.
@immutable
class _LatticeInputs {
  const _LatticeInputs({
    required this.statuses,
    required this.rows,
    required this.moreStatusesExist,
    required this.canSchedulePostsubmitBuild,
    required this.useAnimatedLoading,
    required this.buildState,
  });

  /// The commits to show, most recent first.
  final List<CommitStatus> statuses;

  /// What the row of an individual commit depends on.
  final _RowInputs rows;

  /// Whether the lattice ends with a row that loads more commits.
  final bool moreStatusesExist;

  /// Whether the commit cells offer to schedule a post-submit build.
  final bool canSchedulePostsubmitBuild;

  final bool useAnimatedLoading;

  final BuildState buildState;

  /// Whether a lattice built from [other] would be the same as one built from
  /// these inputs.
  bool sameAs(_LatticeInputs other) {
    if (statuses.length != other.statuses.length ||
        moreStatusesExist != other.moreStatusesExist ||
        canSchedulePostsubmitBuild != other.canSchedulePostsubmitBuild ||
        useAnimatedLoading != other.useAnimatedLoading ||
        !identical(buildState, other.buildState)) {
      return false;
    }
    for (var i = 0; i < statuses.length; i += 1) {
      // Deliberately not `==`: that compares the JSON form of every task of
      // the commit. New data always comes as new objects.
      if (!identical(statuses[i], other.statuses[i])) {
        return false;
      }
    }
    return rows.sameAs(other.rows);
  }
}

/// Everything, other than the commit itself, that a commit's [_Row] depends on.
@immutable
class _RowInputs {
  const _RowInputs({
    required this.filterValues,
    required this.suppressedTests,
    required this.canvasColor,
  });

  /// The non-default settings of the [TaskGridFilter], see
  /// [TaskGridFilter.toMap].
  final Map<String, String> filterValues;

  /// The names of the suppressed tests.
  final Set<String> suppressedTests;

  /// The color behind the cells, which some of the cells paint with.
  final Color canvasColor;

  bool sameAs(_RowInputs other) {
    return canvasColor == other.canvasColor &&
        mapEquals(filterValues, other.filterValues) &&
        setEquals(suppressedTests, other.suppressedTests);
  }
}

/// A column of the lattice: all the tasks with a particular name.
class _Column {
  _Column(this.index, this.name, {required this.isSuppressed})
    : isDartInternal = isTaskFromDartInternalBuilder(builderName: name);

  /// The position of this column in [_TaskGridState._columns].
  ///
  /// This is not where the column is displayed; that depends on its score.
  final int index;

  /// The [Task.builderName] of the tasks in this column.
  final String name;

  final bool isDartInternal;

  /// Whether this is the column of a suppressed test.
  bool isSuppressed;

  // Both of these depend on the task's name and on whether it is a bringup
  // task, which can differ from commit to commit, hence two of each.
  QualifiedTask? _qualifiedTask;
  QualifiedTask? _qualifiedBringupTask;
  bool? _isVisible;
  bool? _isBringupVisible;

  /// Returns the [QualifiedTask] for [task], which must be in this column.
  QualifiedTask qualifiedTaskFor(Task task) {
    assert(task.builderName == name);
    if (task.isBringup) {
      return _qualifiedBringupTask ??= QualifiedTask.fromTask(task);
    }
    return _qualifiedTask ??= QualifiedTask.fromTask(task);
  }

  /// Whether [filter] shows [task], which must be in this column.
  ///
  /// The answer is remembered until [reset] is called, which has to happen
  /// whenever the filter changes.
  bool isVisible(QualifiedTask task, TaskGridFilter filter) {
    assert(task.task == name);
    if (task.isBringup) {
      return _isBringupVisible ??= filter.matchesTask(task);
    }
    return _isVisible ??= filter.matchesTask(task);
  }

  /// Forgets everything that depends on the [_RowInputs].
  void reset({required bool isSuppressed}) {
    this.isSuppressed = isSuppressed;
    _isVisible = null;
    _isBringupVisible = null;
  }
}

/// What a row of the lattice shows for one [CommitStatus].
///
/// [columns], [tasks], [weights] and [cells] are parallel lists with one entry
/// for each of the commit's tasks that the filter shows.
class _Row {
  _Row({
    required this.commitCell,
    required this.columns,
    required this.tasks,
    required this.weights,
    required this.cells,
  });

  /// The cell at the start of the row, which describes the commit.
  final LatticeCell commitCell;

  final List<_Column> columns;

  final List<QualifiedTask> tasks;

  /// How much each task counts towards the score of its column, before
  /// taking into account how far down the commit is.
  final List<double> weights;

  final List<LatticeCell> cells;

  /// Returns the cells of this row, with each task's cell where
  /// [positions] says its column is displayed.
  ///
  /// [positions] is indexed by [_Column.index]. Columns in which this commit
  /// has no task get an empty cell.
  List<LatticeCell> cellsInOrder(Int32List positions, int columnCount) {
    final result = List<LatticeCell>.filled(
      columnCount + 1,
      const LatticeCell(),
    );
    result[0] = commitCell;
    for (var i = 0; i < cells.length; i += 1) {
      result[positions[columns[i].index] + 1] = cells[i];
    }
    return result;
  }
}

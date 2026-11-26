// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_server/logging.dart';

import 'actor.dart';
import 'planner.dart';
import 'src/config_provider.dart';

/// Controller that lets `SIGINT`/`SIGTERM` signal handlers (or unit tests) wake
/// [depsAutorollLoop] from its inter-tick sleep and shut down cleanly.
class DepsAutorollLoopController {
  Completer<void>? _wakeCompleter;
  bool _stopRequested = false;

  /// Whether a graceful loop stop has been requested via [stop].
  bool get stopRequested => _stopRequested;

  /// Requests that [depsAutorollLoop] exit cleanly, waking any in-progress
  /// inter-tick [sleep] immediately.
  void stop() {
    _stopRequested = true;
    final completer = _wakeCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  /// Waits for [duration] using [delay] (or a cancellable [Timer] when [delay]
  /// is omitted), returning early once [stop] is called.
  Future<void> sleep(
    Duration duration, [
    Future<void> Function(Duration)? delay,
  ]) async {
    if (_stopRequested) {
      return;
    }
    final completer = Completer<void>();
    _wakeCompleter = completer;
    Timer? timer;
    try {
      if (delay != null) {
        await Future.any<void>(<Future<void>>[
          delay(duration),
          completer.future,
        ]);
      } else {
        timer = Timer(duration, () {
          if (!completer.isCompleted) {
            completer.complete();
          }
        });
        await completer.future;
      }
    } finally {
      timer?.cancel();
      _wakeCompleter = null;
    }
  }
}

/// Runs the continuous Planner–Actor reconciliation loop for the Flutter
/// Automated DEPS Roller on Cloud Run Gen2.
///
/// On each tick:
/// 1. Reads the runtime configuration once from [configProvider].
/// 2. If [DepsAutorollConfig.pauseAll] is `true`, skips both the Planner and
///    the Actor for this tick.
/// 3. Otherwise calls [planDepsRollActions] with the active configuration and
///    executes the planned actions via [DepsRollActor.performActions].
/// 4. Sleeps for [pollInterval] unless [maxIterations] or
///    [DepsAutorollLoopController.stop] is reached.
Future<void> depsAutorollLoop({
  required DepsAutorollConfigProvider configProvider,
  required DepsRollActor actor,
  Duration pollInterval = const Duration(minutes: 2),
  int? maxIterations,
  Future<void> Function(Duration)? delayFn,
  DepsAutorollLoopController? controller,
}) async {
  final delay = delayFn ?? Future<void>.delayed;
  var iterations = 0;

  log.info(
    'Starting depsAutorollLoop (poll_interval=${pollInterval.inSeconds}s, '
    'max_iterations=${maxIterations ?? "unbounded"}).',
  );
  // TODO(chingjun): Record loop/tick/stream status and raise alerts after N failures (timeline).
  try {
    while (true) {
      if (controller != null && controller.stopRequested) {
        log.info('Exiting depsAutorollLoop: stop requested.');
        return;
      }

      final tickNumber = iterations + 1;
      try {
        // TODO(chingjun): Clear the UpstreamRevisionChecker per-tick cache.
        // TODO(chingjun): Clear the FlutterCommitChecker per-tick cache.
        final config = await configProvider.getConfig();
        // TODO(chingjun): Log runtime config changes between ticks and the active config.

        if (config.pauseAll) {
          log.info(
            'Tick #$tickNumber paused: pause_all=true in operator '
            'configuration; skipping Planner and Actor.',
          );
        } else {
          final plan = await planDepsRollActions(config: config);
          await actor.performActions(plan.actions);
          // TODO(chingjun): Count consecutive failed ticks and Actor stream errors.
        }
      } on Object catch (e, stackTrace) {
        // TODO(chingjun): Exit cleanly when shutdown cancels a tick (ProcessCancelledException).
        log.error(
          'Unhandled error in depsAutorollLoop tick #$tickNumber',
          e,
          stackTrace,
        );
      }

      iterations++;
      final reachedMaxIterations =
          maxIterations != null && iterations >= maxIterations;
      final stopRequested = controller != null && controller.stopRequested;
      if (reachedMaxIterations) {
        log.info(
          'Exiting depsAutorollLoop: reached maxIterations ($maxIterations).',
        );
        return;
      }
      if (stopRequested) {
        log.info('Exiting depsAutorollLoop: stop requested.');
        return;
      }

      if (controller != null) {
        await controller.sleep(pollInterval, delayFn);
      } else {
        await delay(pollInterval);
      }
    }
  } finally {
    log.info('depsAutorollLoop stopped after $iterations tick(s).');
  }
}

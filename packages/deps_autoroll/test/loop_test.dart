// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server_test/test_logging.dart';
import 'package:deps_autoroll/actor.dart';
import 'package:deps_autoroll/loop.dart';
import 'package:deps_autoroll/src/config_provider.dart';
import 'package:deps_autoroll/src/roll_models.dart';
import 'package:test/test.dart';

import 'test_fakes.dart';

class _RecordingActor implements DepsRollActor {
  _RecordingActor([this.onPerform]);

  final void Function(List<DepsRollAction> actions)? onPerform;
  int performCallCount = 0;
  final List<List<DepsRollAction>> recordedBatches = <List<DepsRollAction>>[];

  @override
  Future<ActorExecutionReport> performActions(
    List<DepsRollAction> actions, {
    StreamProgressCallback? onProgress,
    void Function(String streamId)? onActionStarted,
    void Function(String streamId)? onActionCompleted,
  }) async {
    performCallCount++;
    recordedBatches.add(List<DepsRollAction>.unmodifiable(actions));
    onPerform?.call(actions);
    return ActorExecutionReport(results: const <ActorStreamResult>[]);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SequencedConfigProvider implements DepsAutorollConfigProvider {
  _SequencedConfigProvider(this._steps);

  final List<Future<DepsAutorollConfig> Function()> _steps;
  int callCount = 0;

  @override
  Future<DepsAutorollConfig> getConfig() {
    final index = callCount < _steps.length ? callCount : _steps.length - 1;
    callCount++;
    return _steps[index]();
  }
}

void main() {
  useTestLoggerPerTest();

  group('depsAutorollLoop outline', () {
    test('pauseAll skips both Planner and Actor on that tick', () async {
      final configProvider = StaticConfigProvider(
        const DepsAutorollConfig(
          enabledDependencies: <String>['skia'],
          pauseAll: true,
        ),
      );
      final actor = _RecordingActor();
      final sleeps = <Duration>[];

      await depsAutorollLoop(
        configProvider: configProvider,
        actor: actor,
        pollInterval: const Duration(seconds: 30),
        maxIterations: 2,
        delayFn: (d) async => sleeps.add(d),
      );

      expect(configProvider.getConfigCallCount, 2);
      expect(actor.performCallCount, 0);
      expect(sleeps, <Duration>[const Duration(seconds: 30)]);
    });

    test('executes config read -> plan -> actor -> sleep in order', () async {
      final events = <String>[];
      final configProvider = _SequencedConfigProvider(
        <Future<DepsAutorollConfig> Function()>[
          () async {
            events.add('config');
            return const DepsAutorollConfig(
              enabledDependencies: <String>['skia'],
            );
          },
        ],
      );
      final actor = _RecordingActor((_) => events.add('actor'));

      await depsAutorollLoop(
        configProvider: configProvider,
        actor: actor,
        maxIterations: 2,
        delayFn: (_) async => events.add('sleep'),
      );

      expect(events, <String>['config', 'actor', 'sleep', 'config', 'actor']);
      expect(actor.performCallCount, 2);
    });

    test('isolates unhandled tick errors and continues next tick', () async {
      final configProvider = _SequencedConfigProvider(
        <Future<DepsAutorollConfig> Function()>[
          () async => throw StateError('transient Firestore error'),
          () async =>
              const DepsAutorollConfig(enabledDependencies: <String>['skia']),
        ],
      );
      final actor = _RecordingActor();

      await depsAutorollLoop(
        configProvider: configProvider,
        actor: actor,
        maxIterations: 2,
        delayFn: (_) async {},
      );

      expect(configProvider.callCount, 2);
      expect(actor.performCallCount, 1);
    });
  });

  group('DepsAutorollLoopController', () {
    test('sleep waits for the delay when stop is not requested', () async {
      final controller = DepsAutorollLoopController();
      final delays = <Duration>[];

      await controller.sleep(const Duration(minutes: 2), (duration) async {
        delays.add(duration);
      });

      expect(delays, <Duration>[const Duration(minutes: 2)]);
      expect(controller.stopRequested, isFalse);
    });

    test('default timer sleep cancels timer cleanly on stop()', () async {
      final controller = DepsAutorollLoopController();
      final sleep = controller.sleep(const Duration(hours: 1));
      await Future<void>.delayed(Duration.zero);

      controller.stop();

      await sleep.timeout(const Duration(seconds: 5));
      expect(controller.stopRequested, isTrue);
    });
  });
}

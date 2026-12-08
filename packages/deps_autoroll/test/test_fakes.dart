// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:deps_autoroll/src/config_provider.dart';
import 'package:deps_autoroll/src/constants.dart';

/// Default bot login shared across in-memory test fixtures.
const String kTestBotAuthor = kDepsAutorollBotAuthor;

/// Test-only in-memory [DepsAutorollConfigProvider].
class StaticConfigProvider implements DepsAutorollConfigProvider {
  StaticConfigProvider(this.config);

  DepsAutorollConfig config;
  int getConfigCallCount = 0;

  @override
  Future<DepsAutorollConfig> getConfig() async {
    getConfigCallCount++;
    return config;
  }
}

/// Test-only [DepsAutorollConfigProvider] that throws [error] on [getConfig].
class ThrowingConfigProvider implements DepsAutorollConfigProvider {
  ThrowingConfigProvider([Object? error])
    : error = error ?? ArgumentError('bad config');

  final Object error;

  @override
  Future<DepsAutorollConfig> getConfig() async => throw error;
}

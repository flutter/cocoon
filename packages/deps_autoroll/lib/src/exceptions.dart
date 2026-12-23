// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// Exception thrown when a dependency roll operation fails.
class const RollException(
  /// Description of the failure.
  final String message,
) implements Exception {
  @override
  String toString() => 'RollException: $message';
}

/// Exception thrown when an in-flight subprocess is aborted due to a graceful
/// shutdown signal (`SIGTERM` or `SIGINT`).
class const ProcessCancelledException(super.message) extends RollException {
  @override
  String toString() => 'ProcessCancelledException: $message';
}

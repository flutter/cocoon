// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:meta/meta.dart';

/// Runtime operator configuration for the Flutter DEPS autoroller.
@immutable
class const DepsAutorollConfig({
  /// Canonical names of dependencies enabled for automated rolling.
  required final List<String> enabledDependencies,

  /// Whether all automated rolling is globally paused.
  final bool pauseAll = false,

  /// Whether adding the `autosubmit` label after presubmit checks pass is
  /// skipped.
  final bool skipAutosubmit = false,

  /// Optional identity (email or service name) that last updated the
  /// configuration.
  final String? updatedBy,

  /// Optional UTC timestamp when the configuration was last updated.
  final DateTime? updatedAt,
}) {
  /// Parses and validates a [DepsAutorollConfig] from a JSON or decoded
  /// Firestore field map.
  factory DepsAutorollConfig.fromJson(Map<String, Object?> json) {
    final rawDeps = json['enabled_dependencies'];
    if (rawDeps is! List<Object?>) {
      throw const FormatException(
        'Missing or invalid "enabled_dependencies" field: expected a JSON '
        'list of dependency name strings.',
      );
    }

    final enabledDeps = <String>[];
    final seen = <String>{};
    for (final item in rawDeps) {
      if (item is! String || item.trim().isEmpty) {
        throw FormatException(
          'Invalid entry in "enabled_dependencies": expected non-empty '
          'string, got ${Error.safeToString(item)}.',
        );
      }
      final name = item.trim();
      if (seen.add(name)) {
        enabledDeps.add(name);
      }
    }

    final rawPauseAll = json['pause_all'];
    if (rawPauseAll != null && rawPauseAll is! bool) {
      throw FormatException(
        'Invalid "pause_all" field: expected a boolean, got '
        '${Error.safeToString(rawPauseAll)}.',
      );
    }

    final rawSkipAutosubmit = json['skip_autosubmit'];
    if (rawSkipAutosubmit != null && rawSkipAutosubmit is! bool) {
      throw FormatException(
        'Invalid "skip_autosubmit" field: expected a boolean, got '
        '${Error.safeToString(rawSkipAutosubmit)}.',
      );
    }

    final rawUpdatedBy = json['updated_by'];
    if (rawUpdatedBy != null && rawUpdatedBy is! String) {
      throw FormatException(
        'Invalid "updated_by" field: expected a string, got '
        '${Error.safeToString(rawUpdatedBy)}.',
      );
    }
    final trimmedUpdatedBy = (rawUpdatedBy as String?)?.trim();
    final updatedBy = (trimmedUpdatedBy != null && trimmedUpdatedBy.isNotEmpty)
        ? trimmedUpdatedBy
        : null;

    final rawUpdatedAt = json['updated_at'];
    DateTime? updatedAt;
    if (rawUpdatedAt != null) {
      if (rawUpdatedAt is DateTime) {
        updatedAt = rawUpdatedAt.toUtc();
      } else if (rawUpdatedAt is int) {
        updatedAt = DateTime.fromMillisecondsSinceEpoch(
          rawUpdatedAt,
          isUtc: true,
        );
      } else if (rawUpdatedAt is String) {
        final parsed = DateTime.tryParse(rawUpdatedAt.trim());
        if (parsed == null) {
          throw FormatException(
            'Invalid "updated_at" timestamp string: "$rawUpdatedAt".',
          );
        }
        updatedAt = parsed.toUtc();
      } else {
        throw FormatException(
          'Invalid "updated_at" field: expected ISO-8601 string, epoch millis '
          'integer, or DateTime, got ${Error.safeToString(rawUpdatedAt)}.',
        );
      }
    }

    return DepsAutorollConfig(
      enabledDependencies: List<String>.unmodifiable(enabledDeps),
      pauseAll: (rawPauseAll as bool?) ?? false,
      skipAutosubmit: (rawSkipAutosubmit as bool?) ?? false,
      updatedBy: updatedBy,
      updatedAt: updatedAt,
    );
  }

  /// Returns a copy of this [DepsAutorollConfig] with the specified fields
  /// replaced.
  DepsAutorollConfig copyWith({
    List<String>? enabledDependencies,
    bool? pauseAll,
    bool? skipAutosubmit,
    String? updatedBy,
    DateTime? updatedAt,
  }) {
    return DepsAutorollConfig(
      enabledDependencies: enabledDependencies != null
          ? List<String>.unmodifiable(enabledDependencies)
          : this.enabledDependencies,
      pauseAll: pauseAll ?? this.pauseAll,
      skipAutosubmit: skipAutosubmit ?? this.skipAutosubmit,
      updatedBy: updatedBy ?? this.updatedBy,
      updatedAt: (updatedAt ?? this.updatedAt)?.toUtc(),
    );
  }

  /// Serializes this configuration to a JSON-compatible map.
  Map<String, Object?> toJson() => <String, Object?>{
    'enabled_dependencies': enabledDependencies,
    'pause_all': pauseAll,
    'skip_autosubmit': skipAutosubmit,
    'updated_by': ?updatedBy,
    if (updatedAt != null) 'updated_at': updatedAt!.toUtc().toIso8601String(),
  };

  /// Serializes this configuration to a native Firestore document field map
  /// (storing `updated_at` as a [DateTime] so it encodes to a Firestore
  /// `timestampValue`).
  Map<String, Object?> toFirestoreMap() {
    return <String, Object?>{
      'enabled_dependencies': enabledDependencies,
      'pause_all': pauseAll,
      'skip_autosubmit': skipAutosubmit,
      'updated_by': ?updatedBy,
      if (updatedAt != null) 'updated_at': updatedAt!.toUtc(),
    };
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! DepsAutorollConfig) {
      return false;
    }
    if (other.pauseAll != pauseAll ||
        other.skipAutosubmit != skipAutosubmit ||
        other.updatedBy != updatedBy ||
        other.updatedAt != updatedAt ||
        other.enabledDependencies.length != enabledDependencies.length) {
      return false;
    }
    for (var i = 0; i < enabledDependencies.length; i++) {
      if (other.enabledDependencies[i] != enabledDependencies[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    Object.hashAll(enabledDependencies),
    pauseAll,
    skipAutosubmit,
    updatedBy,
    updatedAt,
  );

  @override
  String toString() =>
      'DepsAutorollConfig(enabledDependencies: $enabledDependencies, '
      'pauseAll: $pauseAll, skipAutosubmit: $skipAutosubmit, '
      'updatedBy: $updatedBy, updatedAt: $updatedAt)';
}

/// Pluggable provider interface for fetching the active [DepsAutorollConfig] on
/// each loop tick.
abstract interface class DepsAutorollConfigProvider {
  /// Returns the current runtime configuration.
  Future<DepsAutorollConfig> getConfig();
}

// TODO(chingjun): Validate against defaultDependencies and add FirestoreConfigProvider.

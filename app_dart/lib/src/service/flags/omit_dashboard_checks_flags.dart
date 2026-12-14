// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:json_annotation/json_annotation.dart';
import 'package:meta/meta.dart';

part 'omit_dashboard_checks_flags.g.dart';

/// Flag that controls whether to omit the legacy "Dashboard Checks" check run.
@JsonSerializable()
@immutable
final class OmitDashboardChecks {
  /// Default configuration for [OmitDashboardChecks].
  static const defaultInstance = OmitDashboardChecks._(
    useForAll: false,
    useForUsers: [],
  );

  /// Whether to omit the "Dashboard Checks" check run for all users.
  @JsonKey()
  final bool useForAll;

  /// List of users for whom the "Dashboard Checks" check run is omitted.
  @JsonKey()
  final List<String> useForUsers;

  const OmitDashboardChecks._({
    required this.useForAll,
    required this.useForUsers,
  });

  /// Creates [OmitDashboardChecks] flags from the provided fields.
  ///
  /// Any omitted fields default to the values in [defaultInstance].
  factory OmitDashboardChecks({bool? useForAll, List<String>? useForUsers}) {
    return OmitDashboardChecks._(
      useForAll: useForAll ?? defaultInstance.useForAll,
      useForUsers: useForUsers != null
          ? List<String>.unmodifiable(useForUsers)
          : defaultInstance.useForUsers,
    );
  }

  /// Creates [OmitDashboardChecks] flags from a [json] object.
  ///
  /// Any omitted fields default to the values in [defaultInstance].
  factory OmitDashboardChecks.fromJson(Map<String, Object?>? json) {
    return _$OmitDashboardChecksFromJson(json ?? {});
  }

  /// The inverse operation of [OmitDashboardChecks.fromJson].
  Map<String, Object?> toJson() => _$OmitDashboardChecksToJson(this);
}

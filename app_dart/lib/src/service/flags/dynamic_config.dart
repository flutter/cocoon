// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// @docImport '../config.dart';
/// @docImport 'dynamic_config_updater.dart';
library;

import 'package:github/github.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:meta/meta.dart';
import 'package:yaml/yaml.dart';

import '../../generated_config.dart';
import '../cloud_kms_service.dart';
import 'ci_yaml_flags.dart';
import 'content_aware_hashing_flags.dart';
import 'dynamic_config_updater.dart';
import 'omit_dashboard_checks_flags.dart';
import 'ordered_presubmit_flags.dart';
import 'want_lgtm_flags.dart';

part 'dynamic_config.g.dart';

/// Flags for the service that can be updated dynamically without a restart.
///
/// Normally, this object is from [Config.flags], and is updated in the
/// background automatically by [DynamicConfigUpdater], where the latest copy
/// of `//app_dart/config.yaml` is fetched periodically.
///
/// To get a one-time copy of the file, see also:
///
/// - [DynamicConfig.fromRemoteLatest]
/// - [DynamicConfig.fromLocalFileSystem]
@JsonSerializable(explicitToJson: true)
@immutable
final class DynamicConfig {
  /// Default configuration for flags.
  static final defaultInstance = DynamicConfig._(
    backfillerCommitLimit: 50,
    ciEnabledRepos: const <String>[
      'flutter/cocoon',
      'flutter/flutter',
      'flutter/packages',
    ],
    ciYaml: CiYamlFlags.defaultInstance,
    contentAwareHashing: ContentAwareHashing.defaultInstance,
    closeMqGuardAfterPresubmit: false,
    enableGeminiLogAnalysis: false,
    githubAppInstallations: const <String, int>{},
    omitDashboardChecks: OmitDashboardChecks.defaultInstance,
    orderedPresubmit: OrderedPresubmit.defaultInstance,
    dynamicTestSuppression: false,
    statusRowCache: false,
    geminiModel: 'gemini-3-flash-preview',
    wantLgtm: WantLgtmFlags.defaultInstance,
    jwksKmsKeyName: null,
  );

  /// Upper limit of commit rows to be backfilled in API call.
  ///
  /// This limits the number of commits to be checked to backfill. When bots
  /// are idle, we hope to scan as many commit rows as possible.
  @JsonKey()
  final int backfillerCommitLimit;

  /// GitHub repository slugs (`owner/name`) enabled for Flutter CI.
  @JsonKey()
  final List<String> ciEnabledRepos;

  /// Precomputed unmodifiable [RepositorySlug] set for [ciEnabledRepos].
  @JsonKey(includeFromJson: false, includeToJson: false)
  final Set<RepositorySlug> ciEnabledRepoSlugs;

  /// GitHub App installation IDs keyed by `owner/name` slug.
  @JsonKey()
  final Map<String, int> githubAppInstallations;

  /// Flags associated with content-aware hashing.
  @JsonKey()
  final ContentAwareHashing contentAwareHashing;

  /// Flags related to resolving `.ci.yaml`.
  @JsonKey()
  final CiYamlFlags ciYaml;

  /// Whether to close the MQ guard right after LUCI presubmit completed
  /// instead of doing that as part of the `check_run` GitHub event handling.
  @JsonKey()
  final bool closeMqGuardAfterPresubmit;

  /// Whether to enable Gemini log analysis feature.
  @JsonKey()
  final bool enableGeminiLogAnalysis;

  /// Flags controlling whether to omit the legacy "Dashboard Checks" check run.
  @JsonKey()
  final OmitDashboardChecks omitDashboardChecks;

  /// Flags related to ordered presubmit configuration.
  @JsonKey()
  final OrderedPresubmit orderedPresubmit;

  /// Whether to allow the tree status to be suppressed for specific failed tests.
  @JsonKey()
  final bool dynamicTestSuppression;

  /// Whether the tasks of a commit are taken from its status row in the
  /// cache, instead of read from Firestore each time, for
  /// `/api/public/get-status` and for the tree status. This also turns on
  /// the job that keeps the rows up to date, which `cron.yaml` requests once
  /// a minute.
  ///
  /// The job finds what was written by the time that Firestore records on
  /// each write to a task. Turn this on only once every instance runs a
  /// version that has Firestore record it, and turn it off before rolling
  /// back to one that does not: the job does not see a write by an instance
  /// that records nothing, and the row of its commit stays as it was.
  ///
  /// Turning it off takes effect at once and is always safe.
  @JsonKey()
  final bool statusRowCache;

  /// The Gemini model to use for log analysis.
  @JsonKey()
  final String geminiModel;

  /// Flags related to WANT_LGTM pull request merge blocking.
  @JsonKey()
  final WantLgtmFlags wantLgtm;

  /// Cloud KMS CryptoKey resource name storing Ed25519 signing keys exposed by `GET /api/v1/jwks`.
  ///
  /// Format: `projects/{project}/locations/{location}/keyRings/{keyRing}/cryptoKeys/{cryptoKey}`.
  @JsonKey()
  final String? jwksKmsKeyName;

  DynamicConfig._({
    required this.backfillerCommitLimit,
    required this.ciEnabledRepos,
    required this.ciYaml,
    required this.contentAwareHashing,
    required this.closeMqGuardAfterPresubmit,
    required this.enableGeminiLogAnalysis,
    required this.githubAppInstallations,
    required this.omitDashboardChecks,
    required this.orderedPresubmit,
    required this.dynamicTestSuppression,
    required this.statusRowCache,
    required this.geminiModel,
    required this.wantLgtm,
    required this.jwksKmsKeyName,
  }) : ciEnabledRepoSlugs = Set<RepositorySlug>.unmodifiable(
         ciEnabledRepos.map(RepositorySlug.full),
       );

  /// Creates [DynamicConfig] flags from the provided fields.
  ///
  /// Any omitted fields default to the values in [defaultInstance].
  factory DynamicConfig({
    int? backfillerCommitLimit,
    List<String>? ciEnabledRepos,
    CiYamlFlags? ciYaml,
    ContentAwareHashing? contentAwareHashing,
    bool? closeMqGuardAfterPresubmit,
    bool? enableGeminiLogAnalysis,
    Map<String, int>? githubAppInstallations,
    OmitDashboardChecks? omitDashboardChecks,
    OrderedPresubmit? orderedPresubmit,
    bool? dynamicTestSuppression,
    bool? statusRowCache,
    String? geminiModel,
    WantLgtmFlags? wantLgtm,
    String? jwksKmsKeyName,
  }) {
    final resolvedJwksKmsKeyName =
        jwksKmsKeyName ?? defaultInstance.jwksKmsKeyName;
    if (resolvedJwksKmsKeyName != null &&
        !CloudKmsService.isValidCryptoKeyName(resolvedJwksKmsKeyName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKey resource name for jwksKmsKeyName: '
        '"$resolvedJwksKmsKeyName".',
      );
    }
    return DynamicConfig._(
      backfillerCommitLimit:
          backfillerCommitLimit ?? defaultInstance.backfillerCommitLimit,
      ciEnabledRepos: ciEnabledRepos != null
          ? List<String>.unmodifiable(ciEnabledRepos)
          : defaultInstance.ciEnabledRepos,
      ciYaml: ciYaml ?? defaultInstance.ciYaml,
      contentAwareHashing:
          contentAwareHashing ?? defaultInstance.contentAwareHashing,
      closeMqGuardAfterPresubmit:
          closeMqGuardAfterPresubmit ??
          defaultInstance.closeMqGuardAfterPresubmit,
      enableGeminiLogAnalysis:
          enableGeminiLogAnalysis ?? defaultInstance.enableGeminiLogAnalysis,
      githubAppInstallations: githubAppInstallations != null
          ? Map<String, int>.unmodifiable(githubAppInstallations)
          : defaultInstance.githubAppInstallations,
      omitDashboardChecks:
          omitDashboardChecks ?? defaultInstance.omitDashboardChecks,
      orderedPresubmit: orderedPresubmit ?? defaultInstance.orderedPresubmit,
      dynamicTestSuppression:
          dynamicTestSuppression ?? defaultInstance.dynamicTestSuppression,
      statusRowCache: statusRowCache ?? defaultInstance.statusRowCache,
      geminiModel: geminiModel ?? defaultInstance.geminiModel,
      wantLgtm: wantLgtm ?? defaultInstance.wantLgtm,
      jwksKmsKeyName: resolvedJwksKmsKeyName,
    );
  }

  /// Creates [DynamicConfig] flags from a [json] object.
  ///
  /// Any omitted fields default to the values in [defaultInstance].
  factory DynamicConfig.fromJson(Map<String, Object?>? json) {
    return _$DynamicConfigFromJson(json ?? {});
  }

  /// Creates [DynamicConfig] flags from a [yaml] object.
  factory DynamicConfig.fromYaml(YamlMap? yaml) {
    return DynamicConfig.fromJson(yaml?.asMap);
  }

  /// Returns the latest copy of [DynamicConfig] fetched from tip-of-tree.
  ///
  /// Equivalent to a single call to [DynamicConfigUpdater.fetchDynamicConfig].
  static Future<DynamicConfig> fromRemoteLatest() {
    return DynamicConfigUpdater().fetchDynamicConfig();
  }

  /// Returns the copy of [DynamicConfig] that was created at build time.
  static DynamicConfig fromLocalFileSystem() {
    final yaml = loadYaml(configFileContent) as YamlMap;
    return DynamicConfig.fromYaml(yaml);
  }

  /// The inverse operation of [DynamicConfig.fromJson].
  Map<String, Object?> toJson() => _$DynamicConfigToJson(this);

  /// Returns whether omitting `Dashboard Checks` is enabled for
  /// [githubUsername] (matched case-insensitively).
  bool isOmitDashboardChecksEnabledForUser(String githubUsername) {
    if (omitDashboardChecks.useForAll) {
      return true;
    }
    final usernameLower = githubUsername.toLowerCase();
    return omitDashboardChecks.useForUsers.any(
      (user) => user.toLowerCase() == usernameLower,
    );
  }

  bool isOrderedPresubmitEnabledForUser(String githubUsername) {
    if (orderedPresubmit.useForAll) {
      return true;
    }
    return orderedPresubmit.useForUsers.contains(githubUsername);
  }

  /// Returns whether WANT_LGTM is enabled for the given [slug].
  bool isWantLgtmEnabledForRepo(RepositorySlug slug) =>
      wantLgtm.isEnabledForRepo(slug);

  /// Returns whether WANT_LGTM is a required status check for the given [slug].
  bool isWantLgtmRequiredForRepo(RepositorySlug slug) =>
      wantLgtm.isRequiredForRepo(slug);
}

extension _YamlMapToMap on YamlMap {
  Map<String, Object?> get asMap => <String, Object?>{
    for (final MapEntry(:key, :value) in entries)
      if (value is YamlMap)
        '$key': value.asMap
      else if (value is YamlList)
        '$key': value.asList
      else if (value is YamlScalar)
        '$key': value.value
      else
        '$key': value,
  };
}

extension _YamlListToList on YamlList {
  List<Object?> get asList => <Object?>[
    for (final node in nodes)
      if (node is YamlMap)
        node.asMap
      else if (node is YamlList)
        node.asList
      else if (node is YamlScalar)
        node.value
      else
        node,
  ];
}

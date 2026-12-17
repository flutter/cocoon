// GENERATED CODE - DO NOT MODIFY BY HAND

// ignore_for_file: always_specify_types, implicit_dynamic_parameter

part of 'dynamic_config.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

DynamicConfig _$DynamicConfigFromJson(Map<String, dynamic> json) =>
    DynamicConfig(
      backfillerCommitLimit: (json['backfillerCommitLimit'] as num?)?.toInt(),
      ciEnabledRepos: (json['ciEnabledRepos'] as List<dynamic>?)
          ?.map((e) => e as String)
          .toList(),
      ciYaml: json['ciYaml'] == null
          ? null
          : CiYamlFlags.fromJson(json['ciYaml'] as Map<String, dynamic>?),
      contentAwareHashing: json['contentAwareHashing'] == null
          ? null
          : ContentAwareHashing.fromJson(
              json['contentAwareHashing'] as Map<String, dynamic>?,
            ),
      closeMqGuardAfterPresubmit: json['closeMqGuardAfterPresubmit'] as bool?,
      enableGeminiLogAnalysis: json['enableGeminiLogAnalysis'] as bool?,
      githubAppInstallations:
          (json['githubAppInstallations'] as Map<String, dynamic>?)?.map(
            (k, e) => MapEntry(k, (e as num).toInt()),
          ),
      omitDashboardChecks: json['omitDashboardChecks'] == null
          ? null
          : OmitDashboardChecks.fromJson(
              json['omitDashboardChecks'] as Map<String, dynamic>?,
            ),
      orderedPresubmit: json['orderedPresubmit'] == null
          ? null
          : OrderedPresubmit.fromJson(
              json['orderedPresubmit'] as Map<String, dynamic>?,
            ),
      dynamicTestSuppression: json['dynamicTestSuppression'] as bool?,
      statusRowCache: json['statusRowCache'] as bool?,
      geminiModel: json['geminiModel'] as String?,
      wantLgtm: json['wantLgtm'] == null
          ? null
          : WantLgtmFlags.fromJson(json['wantLgtm'] as Map<String, dynamic>?),
      jwksKmsKeyName: json['jwksKmsKeyName'] as String?,
    );

Map<String, dynamic> _$DynamicConfigToJson(DynamicConfig instance) =>
    <String, dynamic>{
      'backfillerCommitLimit': instance.backfillerCommitLimit,
      'ciEnabledRepos': instance.ciEnabledRepos,
      'githubAppInstallations': instance.githubAppInstallations,
      'contentAwareHashing': instance.contentAwareHashing.toJson(),
      'ciYaml': instance.ciYaml.toJson(),
      'closeMqGuardAfterPresubmit': instance.closeMqGuardAfterPresubmit,
      'enableGeminiLogAnalysis': instance.enableGeminiLogAnalysis,
      'omitDashboardChecks': instance.omitDashboardChecks.toJson(),
      'orderedPresubmit': instance.orderedPresubmit.toJson(),
      'dynamicTestSuppression': instance.dynamicTestSuppression,
      'statusRowCache': instance.statusRowCache,
      'geminiModel': instance.geminiModel,
      'wantLgtm': instance.wantLgtm.toJson(),
      'jwksKmsKeyName': instance.jwksKmsKeyName,
    };

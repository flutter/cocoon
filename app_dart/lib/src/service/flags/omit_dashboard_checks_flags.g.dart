// GENERATED CODE - DO NOT MODIFY BY HAND

// ignore_for_file: always_specify_types, implicit_dynamic_parameter

part of 'omit_dashboard_checks_flags.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

OmitDashboardChecks _$OmitDashboardChecksFromJson(Map<String, dynamic> json) =>
    OmitDashboardChecks(
      useForAll: json['useForAll'] as bool?,
      useForUsers: (json['useForUsers'] as List<dynamic>?)
          ?.map((e) => e as String)
          .toList(),
    );

Map<String, dynamic> _$OmitDashboardChecksToJson(
  OmitDashboardChecks instance,
) => <String, dynamic>{
  'useForAll': instance.useForAll,
  'useForUsers': instance.useForUsers,
};

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:meta/meta.dart';

/// Runtime configuration for the `dummy_ci` Partner CI Cloud Run service.
@immutable
final class DummyCiConfig {
  /// Default GCP project ID hosting `dummy_ci`.
  static const String defaultProjectId = 'flutter-dashboard-dev';

  /// Default GCP region for Cloud Run and Cloud Tasks.
  static const String defaultLocation = 'us-central1';

  /// Default Cloud KMS key ring name for `dummy_ci` JWKS keys.
  static const String defaultKmsKeyRing = 'dummy-ci-jwks';

  /// Default Cloud KMS CryptoKey name for `dummy_ci` JWKS keys.
  static const String defaultKmsCryptoKey = 'dummy-ci';

  /// Default Firestore named database ID (hyphens only; Firestore forbids `_`).
  static const String defaultFirestoreDatabaseId = 'dummy-ci';

  /// Default Firestore collection name for task records.
  static const String defaultFirestoreTaskCollection = 'task';

  /// Default Cloud Tasks queue ID.
  static const String defaultCloudTasksQueue = 'dummy-ci-delay-queue';

  /// Default delay before `complete-run` fires (5 minutes).
  static const int defaultTaskDelaySeconds = 300;

  /// Default expected `iss` claim on inbound Cocoon JWTs.
  static const String defaultCocoonIssuer = 'cocoon';

  /// Default `iss` claim on outbound callback JWTs.
  static const String defaultPartnerIssuer = 'dummy-ci';

  /// Default in-memory cache TTL for JWKS responses (5 minutes).
  static const int defaultJwksCacheTtlSeconds = 300;

  /// Default cooldown between forced Cocoon JWKS refreshes on unknown `kid`.
  static const int defaultJwksRefreshCooldownSeconds = 30;

  /// Default allowed clock skew for JWT `exp`/`iat` validation.
  static const int defaultJwtClockSkewSeconds = 60;

  /// Default lifetime of outbound signed callback JWTs.
  static const int defaultJwtOutboundTtlSeconds = 300;

  /// Builds the default Cloud KMS CryptoKey resource name for [projectId].
  static String defaultJwksKmsKeyName(String projectId) =>
      'projects/$projectId/locations/global/'
      'keyRings/$defaultKmsKeyRing/cryptoKeys/$defaultKmsCryptoKey';

  /// Builds the default Cloud Tasks OIDC service account email for [projectId].
  static String defaultCloudTasksServiceAccountEmail(String projectId) =>
      'dummy-ci@$projectId.iam.gserviceaccount.com';

  /// Creates a [DummyCiConfig] with explicit values and validates domain
  /// invariants.
  DummyCiConfig({
    this.projectId = defaultProjectId,
    this.location = defaultLocation,
    String? jwksKmsKeyName,
    this.firestoreDatabaseId = defaultFirestoreDatabaseId,
    this.firestoreTaskCollection = defaultFirestoreTaskCollection,
    this.cloudTasksQueue = defaultCloudTasksQueue,
    this.taskDelaySeconds = defaultTaskDelaySeconds,
    required String serviceBaseUrl,
    required this.cocoonJwksUrl,
    required this.cocoonCallbackUrl,
    this.cocoonIssuer = defaultCocoonIssuer,
    this.partnerIssuer = defaultPartnerIssuer,
    String? cloudTasksServiceAccountEmail,
    this.jwksCacheTtlSeconds = defaultJwksCacheTtlSeconds,
    this.jwksRefreshCooldownSeconds = defaultJwksRefreshCooldownSeconds,
    this.jwtClockSkewSeconds = defaultJwtClockSkewSeconds,
    this.jwtOutboundTtlSeconds = defaultJwtOutboundTtlSeconds,
    this.allowInsecureLocalUrls = false,
  }) : jwksKmsKeyName = jwksKmsKeyName ?? defaultJwksKmsKeyName(projectId),
       serviceBaseUrl = _stripTrailingSlashes(serviceBaseUrl),
       cloudTasksServiceAccountEmail =
           cloudTasksServiceAccountEmail ??
           defaultCloudTasksServiceAccountEmail(projectId) {
    _validateInvariants();
  }

  /// Parses runtime configuration from environment variables [env].
  ///
  /// Throws a [FormatException] if any required variable is missing or invalid.
  /// Set [requireUrls] to `false` only when running endpoints that do not yet
  /// require `SERVICE_BASE_URL`, `COCOON_JWKS_URL`, or `COCOON_CALLBACK_URL`.
  /// When [fallbackProjectId] is provided (for example from the GCP metadata
  /// server), it is used if neither `GCP_PROJECT_ID` nor `GOOGLE_CLOUD_PROJECT`
  /// is set.
  factory DummyCiConfig.fromEnvironment(
    Map<String, String> env, {
    bool requireUrls = true,
    String? fallbackProjectId,
  }) {
    final allowInsecureLocalUrls = _parseBool(
      env,
      'ALLOW_INSECURE_LOCAL_URLS',
      defaultValue: false,
    );

    final projectId =
        _nonEmptyTrimmedOrNull(env['GCP_PROJECT_ID']) ??
        _nonEmptyTrimmedOrNull(env['GOOGLE_CLOUD_PROJECT']) ??
        _nonEmptyTrimmedOrNull(fallbackProjectId) ??
        defaultProjectId;
    final location =
        _nonEmptyTrimmedOrNull(env['GCP_LOCATION']) ?? defaultLocation;
    final jwksKmsKeyName =
        env['JWKS_KMS_KEY_NAME']?.trim() ?? defaultJwksKmsKeyName(projectId);
    final firestoreDatabaseId =
        _nonEmptyTrimmedOrNull(env['FIRESTORE_DATABASE_ID']) ??
        defaultFirestoreDatabaseId;
    final firestoreTaskCollection =
        _nonEmptyTrimmedOrNull(env['FIRESTORE_TASK_COLLECTION']) ??
        defaultFirestoreTaskCollection;
    final cloudTasksQueue =
        _nonEmptyTrimmedOrNull(env['CLOUD_TASKS_QUEUE']) ??
        defaultCloudTasksQueue;

    final taskDelaySeconds = _parseInt(
      env,
      'TASK_DELAY_SECONDS',
      defaultValue: defaultTaskDelaySeconds,
      minValue: 0,
    );

    final serviceBaseUrl = _readEnvUrl(
      env,
      'SERVICE_BASE_URL',
      required: requireUrls,
    );
    final cocoonJwksUrl = _readEnvUrl(
      env,
      'COCOON_JWKS_URL',
      required: requireUrls,
    );
    final cocoonCallbackUrl = _readEnvUrl(
      env,
      'COCOON_CALLBACK_URL',
      required: requireUrls,
    );

    final cocoonIssuer =
        _nonEmptyTrimmedOrNull(env['COCOON_ISSUER']) ?? defaultCocoonIssuer;
    final partnerIssuer =
        _nonEmptyTrimmedOrNull(env['PARTNER_ISSUER']) ?? defaultPartnerIssuer;
    final cloudTasksServiceAccountEmail =
        _nonEmptyTrimmedOrNull(env['CLOUD_TASKS_SERVICE_ACCOUNT_EMAIL']) ??
        defaultCloudTasksServiceAccountEmail(projectId);

    final jwksCacheTtlSeconds = _parseInt(
      env,
      'JWKS_CACHE_TTL_SECONDS',
      defaultValue: defaultJwksCacheTtlSeconds,
      minValue: 0,
    );
    final jwksRefreshCooldownSeconds = _parseInt(
      env,
      'JWKS_REFRESH_COOLDOWN_SECONDS',
      defaultValue: defaultJwksRefreshCooldownSeconds,
      minValue: 0,
    );
    final jwtClockSkewSeconds = _parseInt(
      env,
      'JWT_CLOCK_SKEW_SECONDS',
      defaultValue: defaultJwtClockSkewSeconds,
      minValue: 0,
    );
    final jwtOutboundTtlSeconds = _parseInt(
      env,
      'JWT_OUTBOUND_TTL_SECONDS',
      defaultValue: defaultJwtOutboundTtlSeconds,
      minValue: 1,
    );

    return DummyCiConfig(
      projectId: projectId,
      location: location,
      jwksKmsKeyName: jwksKmsKeyName,
      firestoreDatabaseId: firestoreDatabaseId,
      firestoreTaskCollection: firestoreTaskCollection,
      cloudTasksQueue: cloudTasksQueue,
      taskDelaySeconds: taskDelaySeconds,
      serviceBaseUrl: serviceBaseUrl,
      cocoonJwksUrl: cocoonJwksUrl,
      cocoonCallbackUrl: cocoonCallbackUrl,
      cocoonIssuer: cocoonIssuer,
      partnerIssuer: partnerIssuer,
      cloudTasksServiceAccountEmail: cloudTasksServiceAccountEmail,
      jwksCacheTtlSeconds: jwksCacheTtlSeconds,
      jwksRefreshCooldownSeconds: jwksRefreshCooldownSeconds,
      jwtClockSkewSeconds: jwtClockSkewSeconds,
      jwtOutboundTtlSeconds: jwtOutboundTtlSeconds,
      allowInsecureLocalUrls: allowInsecureLocalUrls,
    );
  }

  /// GCP project ID.
  final String projectId;

  /// GCP region for Cloud Run and Cloud Tasks.
  final String location;

  /// Full Cloud KMS CryptoKey resource name used for JWKS and signing.
  final String jwksKmsKeyName;

  /// Named Firestore database ID.
  final String firestoreDatabaseId;

  /// Firestore collection name storing task documents.
  final String firestoreTaskCollection;

  /// Cloud Tasks queue ID for delayed task completion.
  final String cloudTasksQueue;

  /// Delay in seconds before `complete-run` fires.
  final int taskDelaySeconds;

  /// Public base URL of this Cloud Run service (without trailing `/`).
  final String serviceBaseUrl;

  /// URL of Cocoon's `GET /api/v1/jwks` endpoint.
  final String cocoonJwksUrl;

  /// URL of Cocoon's `POST /api/v1/partner/callback` endpoint.
  final String cocoonCallbackUrl;

  /// Expected `iss` claim on inbound Cocoon JWTs.
  final String cocoonIssuer;

  /// `iss` claim on outbound callback JWTs.
  final String partnerIssuer;

  /// Service account email used for Cloud Tasks OIDC token creation and
  /// verification on `/complete-run`.
  final String cloudTasksServiceAccountEmail;

  /// In-memory cache TTL (seconds) for both `/api/v1/jwks` and Cocoon JWKS.
  final int jwksCacheTtlSeconds;

  /// Cooldown (seconds) between forced Cocoon JWKS refreshes on unknown `kid`.
  final int jwksRefreshCooldownSeconds;

  /// Allowed clock skew (seconds) for JWT `exp`/`iat` checks.
  final int jwtClockSkewSeconds;

  /// Lifetime (seconds) of outbound signed callback JWTs.
  final int jwtOutboundTtlSeconds;

  /// Whether `http://` loopback URLs are permitted (for local dev/tests).
  final bool allowInsecureLocalUrls;

  String _requireServiceBaseUrl() {
    if (serviceBaseUrl.isEmpty) {
      throw StateError('SERVICE_BASE_URL is not configured.');
    }
    return serviceBaseUrl;
  }

  /// Derived webhook endpoint URL and expected JWT `aud` claim.
  String get webhookUrl => '${_requireServiceBaseUrl()}/webhook';

  /// Derived status endpoint URL and expected JWT `aud` claim.
  String get statusUrl => '${_requireServiceBaseUrl()}/status';

  /// Derived complete-run worker endpoint URL and expected OIDC `aud` claim.
  String get completeRunUrl => '${_requireServiceBaseUrl()}/complete-run';

  /// Derived mock log viewer URL for [uid] and [testName].
  String logUrl(String uid, String testName) =>
      '${_requireServiceBaseUrl()}/logs/'
      '${Uri.encodeComponent(uid)}/${Uri.encodeComponent(testName)}';

  /// Full Cloud Tasks queue resource path.
  String get cloudTasksQueuePath =>
      'projects/$projectId/locations/$location/queues/$cloudTasksQueue';

  /// Delay before `complete-run` fires as a [Duration].
  Duration get taskDelay => Duration(seconds: taskDelaySeconds);

  /// JWKS cache TTL as a [Duration].
  Duration get jwksCacheTtl => Duration(seconds: jwksCacheTtlSeconds);

  /// Forced JWKS refresh cooldown as a [Duration].
  Duration get jwksRefreshCooldown =>
      Duration(seconds: jwksRefreshCooldownSeconds);

  /// Allowed JWT clock skew as a [Duration].
  Duration get jwtClockSkew => Duration(seconds: jwtClockSkewSeconds);

  /// Lifetime of outbound callback JWTs as a [Duration].
  Duration get jwtOutboundTtl => Duration(seconds: jwtOutboundTtlSeconds);

  void _validateInvariants() {
    _validatePathSegment(projectId, 'GCP_PROJECT_ID');
    _validatePathSegment(location, 'GCP_LOCATION');
    _validatePathSegment(cloudTasksQueue, 'CLOUD_TASKS_QUEUE');
    _validatePathSegment(firestoreDatabaseId, 'FIRESTORE_DATABASE_ID');
    if (firestoreDatabaseId.contains('_')) {
      throw FormatException(
        'Invalid FIRESTORE_DATABASE_ID "$firestoreDatabaseId": '
        'Firestore database IDs cannot contain underscores.',
      );
    }
    _validatePathSegment(firestoreTaskCollection, 'FIRESTORE_TASK_COLLECTION');

    if (jwksKmsKeyName.isNotEmpty &&
        !CloudKmsService.isValidCryptoKeyName(jwksKmsKeyName)) {
      throw FormatException(
        'Invalid JWKS_KMS_KEY_NAME "$jwksKmsKeyName": '
        'expected Cloud KMS CryptoKey resource name.',
      );
    }

    _validateMinInt(taskDelaySeconds, 'TASK_DELAY_SECONDS', minValue: 0);
    _validateMinInt(jwksCacheTtlSeconds, 'JWKS_CACHE_TTL_SECONDS', minValue: 0);
    _validateMinInt(
      jwksRefreshCooldownSeconds,
      'JWKS_REFRESH_COOLDOWN_SECONDS',
      minValue: 0,
    );
    _validateMinInt(jwtClockSkewSeconds, 'JWT_CLOCK_SKEW_SECONDS', minValue: 0);
    _validateMinInt(
      jwtOutboundTtlSeconds,
      'JWT_OUTBOUND_TTL_SECONDS',
      minValue: 1,
    );

    if (serviceBaseUrl.isNotEmpty) {
      _validateUrl(
        serviceBaseUrl,
        'SERVICE_BASE_URL',
        allowInsecureHttp: allowInsecureLocalUrls,
        disallowQueryOrFragment: true,
      );
    }
    if (cocoonJwksUrl.isNotEmpty) {
      _validateUrl(
        cocoonJwksUrl,
        'COCOON_JWKS_URL',
        allowInsecureHttp: allowInsecureLocalUrls,
      );
    }
    if (cocoonCallbackUrl.isNotEmpty) {
      _validateUrl(
        cocoonCallbackUrl,
        'COCOON_CALLBACK_URL',
        allowInsecureHttp: allowInsecureLocalUrls,
      );
    }
  }
}

String? _nonEmptyTrimmedOrNull(String? value) {
  return switch (value?.trim()) {
    null || '' => null,
    final trimmed => trimmed,
  };
}

String _stripTrailingSlashes(String value) {
  var result = value.trim();
  while (result.endsWith('/')) {
    result = result.substring(0, result.length - 1);
  }
  return result;
}

void _validatePathSegment(String value, String name) {
  if (value.isEmpty || value.contains('/')) {
    throw FormatException(
      'Invalid $name "$value": must be non-empty and cannot contain "/".',
    );
  }
}

void _validateMinInt(int value, String name, {required int minValue}) {
  if (value < minValue) {
    throw FormatException(
      'Invalid integer for $name: "$value" (expected integer >= $minValue).',
    );
  }
}

bool _parseBool(
  Map<String, String> env,
  String name, {
  required bool defaultValue,
}) {
  final raw = _nonEmptyTrimmedOrNull(env[name]);
  if (raw == null) {
    return defaultValue;
  }
  return switch (raw.toLowerCase()) {
    'true' => true,
    'false' => false,
    _ => throw FormatException(
      'Invalid boolean for $name: "$raw" (expected "true" or "false").',
    ),
  };
}

int _parseInt(
  Map<String, String> env,
  String name, {
  required int defaultValue,
  required int minValue,
}) {
  assert(
    defaultValue >= minValue,
    'defaultValue ($defaultValue) must be >= minValue ($minValue).',
  );
  final raw = _nonEmptyTrimmedOrNull(env[name]);
  if (raw == null) {
    return defaultValue;
  }
  if (int.tryParse(raw) case final parsed? when parsed >= minValue) {
    return parsed;
  }
  throw FormatException(
    'Invalid integer for $name: "$raw" (expected integer >= $minValue).',
  );
}

String _readEnvUrl(
  Map<String, String> env,
  String name, {
  required bool required,
}) {
  final raw = _nonEmptyTrimmedOrNull(env[name]);
  if (raw == null) {
    if (required) {
      throw FormatException('Missing required environment variable: $name.');
    }
    return '';
  }
  return raw;
}

bool _isLoopbackHost(String host) {
  final normalized = host.toLowerCase();
  if (normalized == 'localhost' || normalized == '::1') {
    return true;
  }
  final address = InternetAddress.tryParse(normalized);
  return address != null && address.isLoopback;
}

void _validateUrl(
  String value,
  String name, {
  required bool allowInsecureHttp,
  bool disallowQueryOrFragment = false,
}) {
  final uri = Uri.tryParse(value);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    throw FormatException('Invalid URL for $name: "$value".');
  }
  if (uri.userInfo.isNotEmpty) {
    throw FormatException(
      'Invalid URL for $name: "$value" '
      '(must not contain embedded credentials).',
    );
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'https') {
    // Allowed for all hosts.
  } else if (allowInsecureHttp &&
      scheme == 'http' &&
      _isLoopbackHost(uri.host)) {
    // Allowed only for loopback hosts in local development/tests.
  } else {
    throw FormatException(
      'Invalid URL scheme or host for $name: "$value" '
      '(expected https://; set ALLOW_INSECURE_LOCAL_URLS=true for loopback '
      'http://).',
    );
  }
  if (disallowQueryOrFragment && (uri.hasQuery || uri.hasFragment)) {
    throw FormatException(
      'Invalid URL for $name: "$value" (must not contain query or fragment).',
    );
  }
}

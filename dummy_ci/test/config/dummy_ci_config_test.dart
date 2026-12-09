// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:dummy_ci/dummy_ci.dart';
import 'package:test/test.dart';

void main() {
  const requiredProdEnv = <String, String>{
    'SERVICE_BASE_URL': 'https://dummy-ci.example.run.app/',
    'COCOON_JWKS_URL': 'https://flutter-dashboard-dev.appspot.com/api/v1/jwks',
    'COCOON_CALLBACK_URL':
        'https://flutter-dashboard-dev.appspot.com/api/v1/partner/callback',
  };

  Matcher throwsFormatExceptionContaining(String substring) {
    return throwsA(
      isA<FormatException>().having(
        (FormatException e) => e.message,
        'message',
        contains(substring),
      ),
    );
  }

  group('DummyCiConfig', () {
    test('uses flutter-dashboard-dev defaults and derives endpoint URLs', () {
      final config = DummyCiConfig.fromEnvironment(requiredProdEnv);

      expect(config.projectId, 'flutter-dashboard-dev');
      expect(config.location, 'us-central1');
      expect(
        config.jwksKmsKeyName,
        'projects/flutter-dashboard-dev/locations/global/'
        'keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci',
      );
      expect(config.firestoreDatabaseId, 'dummy-ci');
      expect(config.firestoreTaskCollection, 'task');
      expect(config.cloudTasksQueue, 'dummy-ci-delay-queue');
      expect(config.taskDelaySeconds, 300);
      expect(config.taskDelay, const Duration(seconds: 300));
      expect(config.serviceBaseUrl, 'https://dummy-ci.example.run.app');
      expect(config.webhookUrl, 'https://dummy-ci.example.run.app/webhook');
      expect(config.statusUrl, 'https://dummy-ci.example.run.app/status');
      expect(
        config.completeRunUrl,
        'https://dummy-ci.example.run.app/complete-run',
      );
      expect(
        config.logUrl('task-123', 'device_1_test_suite_1'),
        'https://dummy-ci.example.run.app/logs/task-123/device_1_test_suite_1',
      );
      expect(
        config.logUrl('uid/1', 'suite #1'),
        'https://dummy-ci.example.run.app/logs/uid%2F1/suite%20%231',
      );
      expect(
        config.cloudTasksQueuePath,
        'projects/flutter-dashboard-dev/locations/us-central1/'
        'queues/dummy-ci-delay-queue',
      );
      expect(config.cocoonIssuer, 'cocoon');
      expect(config.partnerIssuer, 'dummy-ci');
      expect(
        config.cloudTasksServiceAccountEmail,
        'dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com',
      );
      expect(config.jwksCacheTtlSeconds, 300);
      expect(config.jwksCacheTtl, const Duration(seconds: 300));
      expect(config.jwksRefreshCooldownSeconds, 30);
      expect(config.jwksRefreshCooldown, const Duration(seconds: 30));
      expect(config.jwtClockSkewSeconds, 60);
      expect(config.jwtClockSkew, const Duration(seconds: 60));
      expect(config.jwtOutboundTtlSeconds, 300);
      expect(config.jwtOutboundTtl, const Duration(seconds: 300));
      expect(config.allowInsecureLocalUrls, isFalse);
    });

    test('honors GOOGLE_CLOUD_PROJECT fallback and custom overrides', () {
      final config = DummyCiConfig.fromEnvironment(<String, String>{
        ...requiredProdEnv,
        'GOOGLE_CLOUD_PROJECT': 'custom-project',
        'GCP_LOCATION': 'us-east1',
        'FIRESTORE_DATABASE_ID': 'custom-db',
        'FIRESTORE_TASK_COLLECTION': 'runs',
        'CLOUD_TASKS_QUEUE': 'custom-queue',
        'TASK_DELAY_SECONDS': '0',
        'COCOON_ISSUER': 'cocoon-dev',
        'PARTNER_ISSUER': 'partner-dev',
        'JWKS_CACHE_TTL_SECONDS': '120',
        'JWKS_REFRESH_COOLDOWN_SECONDS': '15',
        'JWT_CLOCK_SKEW_SECONDS': '30',
        'JWT_OUTBOUND_TTL_SECONDS': '600',
        'ALLOW_INSECURE_LOCAL_URLS': 'false',
      });

      expect(config.projectId, 'custom-project');
      expect(config.location, 'us-east1');
      expect(
        config.jwksKmsKeyName,
        'projects/custom-project/locations/global/'
        'keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci',
      );
      expect(
        config.cloudTasksServiceAccountEmail,
        'dummy-ci@custom-project.iam.gserviceaccount.com',
      );
      expect(config.firestoreDatabaseId, 'custom-db');
      expect(config.firestoreTaskCollection, 'runs');
      expect(config.cloudTasksQueue, 'custom-queue');
      expect(config.taskDelaySeconds, 0);
      expect(config.cocoonIssuer, 'cocoon-dev');
      expect(config.partnerIssuer, 'partner-dev');
      expect(config.jwksCacheTtlSeconds, 120);
      expect(config.jwksRefreshCooldownSeconds, 15);
      expect(config.jwtClockSkewSeconds, 30);
      expect(config.jwtOutboundTtlSeconds, 600);
      expect(config.allowInsecureLocalUrls, isFalse);
    });

    test('prefers GCP_PROJECT_ID over GOOGLE_CLOUD_PROJECT and '
        'fallbackProjectId', () {
      final config = DummyCiConfig.fromEnvironment(<String, String>{
        ...requiredProdEnv,
        'GCP_PROJECT_ID': 'primary-project',
        'GOOGLE_CLOUD_PROJECT': 'fallback-project',
      }, fallbackProjectId: 'metadata-project');
      expect(config.projectId, 'primary-project');

      final fromFallback = DummyCiConfig.fromEnvironment(
        requiredProdEnv,
        fallbackProjectId: 'metadata-project',
      );
      expect(fromFallback.projectId, 'metadata-project');
      expect(
        fromFallback.jwksKmsKeyName,
        'projects/metadata-project/locations/global/'
        'keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci',
      );
    });

    test('preserves explicitly empty JWKS_KMS_KEY_NAME', () {
      final config = DummyCiConfig.fromEnvironment(<String, String>{
        ...requiredProdEnv,
        'JWKS_KMS_KEY_NAME': '  ',
      });
      expect(config.jwksKmsKeyName, isEmpty);
    });

    test('requires SERVICE_BASE_URL, COCOON_JWKS_URL, and '
        'COCOON_CALLBACK_URL by default', () {
      expect(
        () => DummyCiConfig.fromEnvironment(const <String, String>{}),
        throwsFormatExceptionContaining('SERVICE_BASE_URL'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          'SERVICE_BASE_URL': 'https://dummy-ci.example.run.app',
          'COCOON_CALLBACK_URL':
              'https://cocoon.example.com/api/v1/partner/callback',
        }),
        throwsFormatExceptionContaining('COCOON_JWKS_URL'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          'SERVICE_BASE_URL': 'https://dummy-ci.example.run.app',
          'COCOON_JWKS_URL': 'https://cocoon.example.com/api/v1/jwks',
        }),
        throwsFormatExceptionContaining('COCOON_CALLBACK_URL'),
      );
    });

    test('allows missing URLs when requireUrls is false and guards derived '
        'URL getters', () {
      final config = DummyCiConfig.fromEnvironment(
        const <String, String>{},
        requireUrls: false,
      );
      expect(config.serviceBaseUrl, isEmpty);
      expect(config.cocoonJwksUrl, isEmpty);
      expect(config.cocoonCallbackUrl, isEmpty);
      expect(() => config.webhookUrl, throwsStateError);
      expect(() => config.statusUrl, throwsStateError);
      expect(() => config.completeRunUrl, throwsStateError);
      expect(() => config.logUrl('uid', 'test'), throwsStateError);
    });

    test('enforces https and restricts ALLOW_INSECURE_LOCAL_URLS to loopback '
        'hosts', () {
      const httpEnv = <String, String>{
        'SERVICE_BASE_URL': 'http://localhost:8080/',
        'COCOON_JWKS_URL': 'http://127.0.0.1:8081/api/v1/jwks',
        'COCOON_CALLBACK_URL': 'http://[::1]:8081/api/v1/partner/callback',
      };

      expect(
        () => DummyCiConfig.fromEnvironment(httpEnv),
        throwsFormatExceptionContaining('SERVICE_BASE_URL'),
      );

      final localConfig = DummyCiConfig.fromEnvironment(<String, String>{
        ...httpEnv,
        'ALLOW_INSECURE_LOCAL_URLS': 'true',
      });
      expect(localConfig.allowInsecureLocalUrls, isTrue);
      expect(localConfig.serviceBaseUrl, 'http://localhost:8080');
      expect(localConfig.cocoonJwksUrl, 'http://127.0.0.1:8081/api/v1/jwks');
      expect(
        localConfig.cocoonCallbackUrl,
        'http://[::1]:8081/api/v1/partner/callback',
      );

      // Non-loopback cleartext HTTP must still be rejected.
      expect(
        () => DummyCiConfig.fromEnvironment(const <String, String>{
          'ALLOW_INSECURE_LOCAL_URLS': 'true',
          'SERVICE_BASE_URL': 'http://localhost:8080',
          'COCOON_JWKS_URL': 'http://example.com/api/v1/jwks',
          'COCOON_CALLBACK_URL':
              'http://localhost:8081/api/v1/partner/callback',
        }),
        throwsFormatExceptionContaining('COCOON_JWKS_URL'),
      );
    });

    test('constructor enforces domain invariants directly', () {
      expect(
        () => DummyCiConfig(
          serviceBaseUrl: 'http://example.com?foo=bar',
          cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
          cocoonCallbackUrl:
              'https://cocoon.example.com/api/v1/partner/callback',
        ),
        throwsFormatExceptionContaining('SERVICE_BASE_URL'),
      );
      expect(
        () => DummyCiConfig(
          serviceBaseUrl: 'https://dummy-ci.example.run.app',
          cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
          cocoonCallbackUrl:
              'https://cocoon.example.com/api/v1/partner/callback',
          firestoreDatabaseId: 'dummy_ci',
        ),
        throwsFormatExceptionContaining('FIRESTORE_DATABASE_ID'),
      );
      expect(
        () => DummyCiConfig(
          serviceBaseUrl: 'https://dummy-ci.example.run.app',
          cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
          cocoonCallbackUrl:
              'https://cocoon.example.com/api/v1/partner/callback',
          taskDelaySeconds: -1,
        ),
        throwsFormatExceptionContaining('TASK_DELAY_SECONDS'),
      );
      expect(
        () => DummyCiConfig(
          serviceBaseUrl: 'https://dummy-ci.example.run.app',
          cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
          cocoonCallbackUrl:
              'https://cocoon.example.com/api/v1/partner/callback',
          jwtOutboundTtlSeconds: 0,
        ),
        throwsFormatExceptionContaining('JWT_OUTBOUND_TTL_SECONDS'),
      );
    });

    test('rejects invalid env values', () {
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'TASK_DELAY_SECONDS': '-1',
        }),
        throwsFormatExceptionContaining('TASK_DELAY_SECONDS'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'JWT_OUTBOUND_TTL_SECONDS': '0',
        }),
        throwsFormatExceptionContaining('JWT_OUTBOUND_TTL_SECONDS'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'ALLOW_INSECURE_LOCAL_URLS': 'yes',
        }),
        throwsFormatExceptionContaining('ALLOW_INSECURE_LOCAL_URLS'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'FIRESTORE_DATABASE_ID': 'dummy_ci',
        }),
        throwsFormatExceptionContaining('FIRESTORE_DATABASE_ID'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'FIRESTORE_DATABASE_ID': 'bad/db',
        }),
        throwsFormatExceptionContaining('FIRESTORE_DATABASE_ID'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'FIRESTORE_TASK_COLLECTION': 'runs/sub',
        }),
        throwsFormatExceptionContaining('FIRESTORE_TASK_COLLECTION'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'GCP_PROJECT_ID': 'bad/project',
        }),
        throwsFormatExceptionContaining('GCP_PROJECT_ID'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'GCP_LOCATION': 'us/central1',
        }),
        throwsFormatExceptionContaining('GCP_LOCATION'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'CLOUD_TASKS_QUEUE': 'q/../other',
        }),
        throwsFormatExceptionContaining('CLOUD_TASKS_QUEUE'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'JWKS_KMS_KEY_NAME':
              'projects/p/locations/global/keyRings/r/'
              'cryptoKeys/k/cryptoKeyVersions/1',
        }),
        throwsFormatExceptionContaining('JWKS_KMS_KEY_NAME'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'SERVICE_BASE_URL': 'https://dummy-ci.example.run.app?foo=bar',
        }),
        throwsFormatExceptionContaining('query or fragment'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'SERVICE_BASE_URL': 'https://dummy-ci.example.run.app#frag',
        }),
        throwsFormatExceptionContaining('query or fragment'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'SERVICE_BASE_URL': 'https://',
        }),
        throwsFormatExceptionContaining('SERVICE_BASE_URL'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'SERVICE_BASE_URL': 'https://[::1',
        }),
        throwsFormatExceptionContaining('SERVICE_BASE_URL'),
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'COCOON_JWKS_URL': 'https://user:pass@cocoon.example.com/api/v1/jwks',
        }),
        throwsFormatExceptionContaining('embedded credentials'),
      );
    });
  });
}

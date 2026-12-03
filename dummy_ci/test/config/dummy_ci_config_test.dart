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
      expect(config.jwksRefreshCooldownSeconds, 30);
      expect(config.jwtClockSkewSeconds, 60);
      expect(config.jwtOutboundTtlSeconds, 300);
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
    });

    test('prefers GCP_PROJECT_ID over GOOGLE_CLOUD_PROJECT', () {
      final config = DummyCiConfig.fromEnvironment(<String, String>{
        ...requiredProdEnv,
        'GCP_PROJECT_ID': 'primary-project',
        'GOOGLE_CLOUD_PROJECT': 'fallback-project',
      });
      expect(config.projectId, 'primary-project');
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
        throwsFormatException,
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          'SERVICE_BASE_URL': 'https://dummy-ci.example.run.app',
          'COCOON_JWKS_URL': 'https://cocoon.example.com/api/v1/jwks',
        }),
        throwsFormatException,
      );
    });

    test('allows missing URLs when requireUrls is false', () {
      final config = DummyCiConfig.fromEnvironment(
        const <String, String>{},
        requireUrls: false,
      );
      expect(config.serviceBaseUrl, isEmpty);
      expect(config.cocoonJwksUrl, isEmpty);
      expect(config.cocoonCallbackUrl, isEmpty);
    });

    test('enforces https unless ALLOW_INSECURE_LOCAL_URLS is true', () {
      const httpEnv = <String, String>{
        'SERVICE_BASE_URL': 'http://localhost:8080/',
        'COCOON_JWKS_URL': 'http://localhost:8081/api/v1/jwks',
        'COCOON_CALLBACK_URL': 'http://localhost:8081/api/v1/partner/callback',
      };

      expect(
        () => DummyCiConfig.fromEnvironment(httpEnv),
        throwsFormatException,
      );

      final localConfig = DummyCiConfig.fromEnvironment(<String, String>{
        ...httpEnv,
        'ALLOW_INSECURE_LOCAL_URLS': 'true',
      });
      expect(localConfig.allowInsecureLocalUrls, isTrue);
      expect(localConfig.serviceBaseUrl, 'http://localhost:8080');
      expect(localConfig.cocoonJwksUrl, 'http://localhost:8081/api/v1/jwks');
      expect(
        localConfig.cocoonCallbackUrl,
        'http://localhost:8081/api/v1/partner/callback',
      );
    });

    test('rejects invalid env values', () {
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'TASK_DELAY_SECONDS': '-1',
        }),
        throwsFormatException,
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'JWT_OUTBOUND_TTL_SECONDS': '0',
        }),
        throwsFormatException,
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'ALLOW_INSECURE_LOCAL_URLS': 'yes',
        }),
        throwsFormatException,
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'FIRESTORE_DATABASE_ID': 'dummy_ci',
        }),
        throwsFormatException,
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'SERVICE_BASE_URL': 'https://dummy-ci.example.run.app?foo=bar',
        }),
        throwsFormatException,
      );
      expect(
        () => DummyCiConfig.fromEnvironment(<String, String>{
          ...requiredProdEnv,
          'SERVICE_BASE_URL': 'https://[::1',
        }),
        throwsA(
          isA<FormatException>().having(
            (FormatException e) => e.message,
            'message',
            contains('SERVICE_BASE_URL'),
          ),
        ),
      );
    });
  });
}

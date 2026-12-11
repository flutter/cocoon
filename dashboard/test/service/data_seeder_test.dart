// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/cocoon_integration_test.dart';
import 'package:flutter_dashboard/service/data_seeder.dart';
import 'package:flutter_dashboard/service/scenarios.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('DataSeeder seeds tree status changes', () async {
    final server = IntegrationServer();
    final seeder = DataSeeder(server);
    seeder.seed();

    final firestore = server.firestore;
    expect(
      firestore.documents.where((d) => d.name!.contains('tree_status_change')),
      isNotEmpty,
    );
  });

  test('DataSeeder seeds suppressed tests', () async {
    final server = IntegrationServer();
    final seeder = DataSeeder(server);
    seeder.seed();

    final firestore = server.firestore;
    expect(
      firestore.documents.where((d) => d.name!.contains('suppressed_tests')),
      isNotEmpty,
    );
  });

  test('DataSeeder seeds packages repo', () async {
    final server = IntegrationServer();
    final seeder = DataSeeder(server);
    seeder.seed();

    final firestore = server.firestore;
    expect(
      firestore.documents.where(
        (d) => d.name!.contains(
          'commits/8dcfd1186ef968be1398f80432f94bb0a36e6d9e',
        ),
      ),
      isNotEmpty,
    );
    expect(
      firestore.documents.where(
        (d) =>
            d.name!.contains('tasks/8dcfd1186ef968be1398f80432f94bb0a36e6d9e'),
      ),
      isNotEmpty,
    );
  });

  test('DataSeeder seeds presubmit data', () async {
    final server = IntegrationServer();
    final seeder = DataSeeder(server);
    seeder.seed();

    final firestore = server.firestore;
    expect(
      firestore.documents.where((d) => d.name!.contains('presubmit_guards')),
      isNotEmpty,
    );

    expect(
      firestore.documents.where((d) => d.name!.contains('presubmit_jobs')),
      isNotEmpty,
    );

    expect(
      firestore.documents.where((d) => d.name!.contains('prCheckRuns')),
      isNotEmpty,
    );
  });

  test('DataSeeder seeds cancelled tasks', () async {
    final server = IntegrationServer();
    // Cancelled is the least likely status. A fixed time makes the random
    // statuses reproducible, and the high load scenario seeds enough tasks
    // for it to be picked.
    final seeder = DataSeeder(server, scenario: Scenario.highLoad);
    seeder.seed(now: DateTime.utc(2020));

    final firestore = server.firestore;
    expect(
      firestore.documents,
      contains(isTask.hasStatus(TaskStatus.cancelled)),
    );
  });
}

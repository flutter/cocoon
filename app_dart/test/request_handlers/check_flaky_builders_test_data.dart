// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:cocoon_service/src/service/big_query.dart';

const int existingIssueNumber = 85578;
const String existingIssueURL =
    'https://github.com/flutter/flutter/issues/$existingIssueNumber';

const String ciYamlContent =
    '''
# Describes the targets run in continuous integration environment.
#
# Flutter infra uses this file to generate a checklist of tasks to be performed
# for every commit.
#
# More information at:
#  * https://github.com/flutter/cocoon/blob/master/scheduler/README.md
enabled_branches:
  - master

targets:
  - name: Mac_android android_semantics_integration_test
    presubmit: false
    bringup: true # Flaky $existingIssueURL
    scheduler: luci
    properties:
      tags: >
        ["devicelab"]
      task_name: android_semantics_integration_test
  - name: Mac_android ignore_myflakiness
    bringup: true
    presubmit: false
    scheduler: luci
    properties:
      ignore_flakiness: "true"
      tags: >
        ["devicelab"]
      task_name: ignore_myflakiness
  - name: Linux analyze
    scheduler: luci
    properties:
      tags: >
        ["framework","hostonly"]
  - name: Windows framework_tests_misc
    presubmit: false
    scheduler: luci
    properties:
      tags: >
        ["shard"]
''';

const String ciYamlContentFlakyInIgnoreList = '''
# Describes the targets run in continuous integration environment.
#
# Flutter infra uses this file to generate a checklist of tasks to be performed
# for every commit.
#
# More information at:
#  * https://github.com/flutter/cocoon/blob/master/scheduler/README.md
enabled_branches:
  - master

targets:
  - name: Mac_ios32 native_ui_tests_ios
    presubmit: false
    bringup: true
    scheduler: luci
    properties:
      tags: >
        ["devicelab"]
      task_name: native_ui_tests_ios
''';

const String testOwnersContent = '''

# Below is a list of Flutter team members' GitHub handles who are
# test owners of this repository.
#
# These owners are mainly team leaders and their sub-teams. Please feel
# free to claim ownership by adding your handle to corresponding tests.
#
# This file will be used as a reference when new flaky bugs are filed and
# the TL will be assigned and the sub-team will be labeled by default
# for further triage.

## Linux Android DeviceLab tests
/dev/devicelab/bin/tasks/android_semantics_integration_test.dart @HansMuller @flutter/framework

## Host only framework tests
# Linux analyze
/dev/bots/analyze.dart @HansMuller @flutter/framework

## Shards tests
# framework_tests @HansMuller @flutter/framework


/dev/devicelab/bin/tasks/android_semantics_integration_test.dart @HansMuller @flutter/framework
''';

final List<BuilderRecord> semanticsIntegrationTestRecordsAllPassed =
    <BuilderRecord>[
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
    ];

final List<BuilderRecord> semanticsIntegrationTestRecordsFlaky =
    <BuilderRecord>[
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: true, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
    ];

final List<BuilderRecord> semanticsIntegrationTestRecordsFailed =
    <BuilderRecord>[
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: true),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
      BuilderRecord(commit: 'abc', isFlaky: false, isFailed: false),
    ];

const String expectedSemanticsIntegrationTestBuilderName =
    'Mac_android android_semantics_integration_test';

String gitHubEncode(String source) {
  final List<int> utf8Characters = utf8.encode(source);
  final base64encoded = base64Encode(utf8Characters);
  return base64encoded;
}

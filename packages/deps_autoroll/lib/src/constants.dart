// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

export 'package:cocoon_common/labels.dart' show kAutosubmitLabel;

/// GitHub username of the bot account that authors DEPS autoroll pull requests.
const String kDepsAutorollBotAuthor = 'engine-flutter-autoroll';

/// Default GCP project ID hosting Cocoon's Firestore database and secrets.
const String kDefaultCocoonGcpProjectId = 'flutter-dashboard';

/// Default named Firestore database ID used by Cocoon (`app_dart`).
const String kDefaultCocoonFirestoreDatabaseId = 'cocoon';

/// Stream identifier for the single combined dependency roll stream.
const String kCombinedRollStreamId = 'combined';

/// Git branch name used on `flutter/flutter` for combined dependency rolls.
const String kCombinedRollBranch = 'deps-roll/combined';

/// Prefix for per-dependency split roll stream identifiers.
const String kSplitRollStreamPrefix = 'split-';

/// Prefix for per-dependency split roll Git branch names on `flutter/flutter`.
const String kSplitRollBranchPrefix = 'deps-roll/split-';

/// Default GitHub labels applied to every newly created roll pull request.
const List<String> kDefaultRollPrLabels = <String>['engine', 'CICD'];

/// Maximum number of in-place LUCI presubmit deflake retries per roll PR.
const int kMaxDeflakeRetries = 2;

/// Deduplication key for recurring Actor stream execution alerts.
const String kActorErrorNotificationKey = 'actor-error';

/// Deduplication key for recurring unhandled reconciliation-loop alerts.
const String kLoopErrorNotificationKey = 'loop-error';

/// Deduplication key for fatal daemon termination alerts.
const String kDaemonFatalNotificationKey = 'daemon-fatal';

/// Returns the split roll stream identifier for [depName].
String splitStreamIdForDep(String depName) => '$kSplitRollStreamPrefix$depName';

/// Returns the split roll Git branch name for [depName].
String splitBranchForDep(String depName) => '$kSplitRollBranchPrefix$depName';

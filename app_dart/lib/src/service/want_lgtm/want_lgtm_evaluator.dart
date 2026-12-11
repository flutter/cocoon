// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'want_lgtm_models.dart';

const int _kMaxTitleLength = 255;

String _clampTitleLength(String title) {
  if (title.length <= _kMaxTitleLength) {
    return title;
  }
  return '${title.substring(0, _kMaxTitleLength - 3)}...';
}

/// Evaluates a PR's review status against a parsed `WANT_LGTM=` directive.
WantLgtmVerdict evaluateWantLgtm({
  required ParsedWantLgtmDirective directive,
  required WantLgtmGraphQLSnapshot snapshot,
  required Set<String> rollerAccounts,
}) {
  return switch (directive) {
    NoWantLgtmDirective() => const WantLgtmSatisfied(
      approvedBy: [],
      latestApprovalAt: null,
      title: 'WANT_LGTM satisfied',
      summary: 'No WANT_LGTM directive specified.',
    ),
    InvalidWantLgtmDirective(:final invalidTokens) => WantLgtmInvalid(
      invalidTokens: invalidTokens,
      title: _clampTitleLength(
        'Invalid WANT_LGTM directive: ${invalidTokens.join(', ')}',
      ),
      summary:
          'The following clauses in WANT_LGTM= are invalid: '
          '${invalidTokens.join(', ')}. Use GitHub user logins, "all", or '
          '"login||login" OR-groups (GitHub teams like @org/team and "all" '
          'inside OR-groups are not supported).',
    ),
    ValidWantLgtmDirective(:final requiresAll, :final explicitGroups) =>
      _evaluateValidDirective(
        requiresAll: requiresAll,
        explicitGroups: explicitGroups,
        snapshot: snapshot,
        rollerAccounts: rollerAccounts,
      ),
  };
}

/// Computes the cohort of reviewers requested via GitHub sidebar / timeline.
Set<String> _resolveAllCohort(
  WantLgtmGraphQLSnapshot snapshot,
  Set<String> rollerAccounts,
) {
  final normalizedAuthor = snapshot.authorLogin.trim().toLowerCase();
  final normalizedRollers = <String>{
    for (final s in rollerAccounts) s.trim().toLowerCase(),
  };

  final timelineRequested = <String>{};
  for (final event in snapshot.timelineEvents) {
    final login = event.reviewerLogin.toLowerCase();
    switch (event.action) {
      case .requested:
        timelineRequested.add(login);
      case .removed:
        timelineRequested.remove(login);
    }
  }

  return <String>{
    for (final s in snapshot.openReviewRequestLogins) s.toLowerCase(),
    ...timelineRequested,
  }..removeWhere(
    (login) => login == normalizedAuthor || normalizedRollers.contains(login),
  );
}

typedef _EvaluatedClauses = ({
  List<String> approvedBy,
  List<String> waitingOn,
  List<String> changesRequestedBy,
  List<String> waitingClauses,
  List<String> blockingGroups,
  DateTime? latestApprovalAt,
});

/// Combines explicit OR-groups and `all` cohort members into deduplicated,
/// canonically sorted clauses.
List<List<String>> _resolveRequiredClauses({
  required bool requiresAll,
  required List<List<String>> explicitGroups,
  required WantLgtmGraphQLSnapshot snapshot,
  required Set<String> rollerAccounts,
}) {
  // Key by sorted `||`-joined logins to deduplicate set-equivalent clauses
  // (e.g. `alice||bob` and `bob||alice`, or a reviewer in both `explicitGroups`
  // and the `all` cohort) and guarantee deterministic clause ordering.
  final clausesByKey = <String, List<String>>{};

  void addClause(Iterable<String> logins) {
    final normalized = <String>{
      for (final login in logins) login.toLowerCase(),
    };
    if (normalized.isEmpty) {
      return;
    }
    final sorted = [...normalized]..sort();
    clausesByKey[sorted.join('||')] = sorted;
  }

  for (final group in explicitGroups) {
    addClause(group);
  }
  if (requiresAll) {
    for (final login in _resolveAllCohort(snapshot, rollerAccounts)) {
      addClause([login]);
    }
  }

  final sortedKeys = [...clausesByKey.keys]..sort();
  return [for (final key in sortedKeys) clausesByKey[key]!];
}

String _formatWaitingClause(List<String> waiting, List<String> blockers) {
  final waitingText = waiting.join('||');
  if (blockers.isEmpty) {
    return waitingText;
  }
  return '$waitingText (${blockers.join('||')} requested changes)';
}

/// Returns the earliest time all currently satisfied clauses became fulfilled.
///
/// This populates [WantLgtmSatisfied.latestApprovalAt] for
/// `approval_to_green_ms` telemetry. Within an OR-group, the earliest standing
/// approval satisfied the clause, so later redundant approvals do not push the
/// time forward. Across AND clauses, the directive is fulfilled only after the
/// slowest clause finishes, so this function keeps the maximum timestamp across
/// clauses.
///
/// Edge cases:
/// - [approvers] includes only reviewers whose current status is approved;
///   stale approvals from dismissed, re-requested, or change-requesting
///   reviewers are excluded before calling this helper.
/// - Each reviewer's timestamp comes from their latest `APPROVED` review, so a
///   dismissed and re-approved reviewer uses the re-approval time.
/// - Null `submittedAt` timestamps are ignored; if every approver in a clause
///   has a null timestamp, [currentLatest] stays unchanged.
DateTime? _latestClauseApprovalTime(
  List<String> approvers,
  List<WantLgtmReviewRecord> reviews,
  DateTime? currentLatest,
) {
  DateTime? groupEarliest;
  for (final user in approvers) {
    final approvalAt = _findLatestApprovalTime(user, reviews);
    if (approvalAt != null &&
        (groupEarliest == null || approvalAt.isBefore(groupEarliest))) {
      groupEarliest = approvalAt;
    }
  }
  if (groupEarliest != null &&
      (currentLatest == null || groupEarliest.isAfter(currentLatest))) {
    return groupEarliest;
  }
  return currentLatest;
}

/// Evaluates review status across all required clauses using pure-OR semantics
/// within each group and AND semantics across clauses.
_EvaluatedClauses _evaluateClauses(
  List<List<String>> clauses,
  WantLgtmGraphQLSnapshot snapshot,
) {
  final statusCache = <String, _UserReviewStatus>{};
  final approvedBy = <String>{};
  final waitingOn = <String>{};
  final changesRequestedBy = <String>{};
  final waitingClauses = <String>[];
  final blockingGroups = <String>[];
  DateTime? latestApprovalAt;

  for (final group in clauses) {
    final groupApproved = <String>[];
    final groupWaiting = <String>[];
    final groupBlockers = <String>[];

    for (final user in group) {
      final status = statusCache.putIfAbsent(
        user,
        () => _determineUserReviewStatus(user, snapshot),
      );
      switch (status) {
        case .approved:
          groupApproved.add(user);
        case .changesRequested:
          groupBlockers.add(user);
        case .waiting:
          groupWaiting.add(user);
      }
    }

    if (groupApproved.isNotEmpty) {
      approvedBy.addAll(groupApproved);
      latestApprovalAt = _latestClauseApprovalTime(
        groupApproved,
        snapshot.reviews,
        latestApprovalAt,
      );
      continue;
    }

    waitingOn.addAll(groupWaiting);
    changesRequestedBy.addAll(groupBlockers);
    if (groupWaiting.isNotEmpty) {
      waitingClauses.add(_formatWaitingClause(groupWaiting, groupBlockers));
    } else {
      blockingGroups.add(groupBlockers.join('||'));
    }
  }

  return (
    approvedBy: [...approvedBy]..sort(),
    waitingOn: [...waitingOn]..sort(),
    changesRequestedBy: [...changesRequestedBy]..sort(),
    waitingClauses: waitingClauses,
    blockingGroups: blockingGroups,
    latestApprovalAt: latestApprovalAt,
  );
}

/// Builds the final verdict from evaluated clause results.
WantLgtmVerdict _buildVerdict(_EvaluatedClauses evaluated) {
  final (
    :approvedBy,
    :waitingOn,
    :changesRequestedBy,
    :waitingClauses,
    :blockingGroups,
    :latestApprovalAt,
  ) = evaluated;

  if (waitingClauses.isNotEmpty || blockingGroups.isNotEmpty) {
    final titleParts = <String>[
      if (waitingClauses.isNotEmpty) 'Waiting on ${waitingClauses.join(', ')}',
      for (final group in blockingGroups) '$group requested changes',
    ];

    final summaryBuffer = StringBuffer('### WANT_LGTM Pending\n\n');
    if (blockingGroups.isNotEmpty) {
      summaryBuffer.writeln(
        '- **Changes requested by**: ${blockingGroups.join(', ')}',
      );
    }
    if (waitingClauses.isNotEmpty) {
      summaryBuffer.writeln('- **Waiting on**: ${waitingClauses.join(', ')}');
    }
    if (approvedBy.isNotEmpty) {
      summaryBuffer.writeln('- **Approved by**: ${approvedBy.join(', ')}');
    }

    return WantLgtmPending(
      waitingOn: waitingOn,
      changesRequestedBy: changesRequestedBy,
      title: _clampTitleLength(titleParts.join('; ')),
      summary: summaryBuffer.toString().trim(),
    );
  }

  return WantLgtmSatisfied(
    approvedBy: approvedBy,
    latestApprovalAt: latestApprovalAt,
    title: _clampTitleLength('Approved by ${approvedBy.join(', ')}'),
    summary: 'All required reviewers have approved: ${approvedBy.join(', ')}',
  );
}

WantLgtmVerdict _evaluateValidDirective({
  required bool requiresAll,
  required List<List<String>> explicitGroups,
  required WantLgtmGraphQLSnapshot snapshot,
  required Set<String> rollerAccounts,
}) {
  final clauses = _resolveRequiredClauses(
    requiresAll: requiresAll,
    explicitGroups: explicitGroups,
    snapshot: snapshot,
    rollerAccounts: rollerAccounts,
  );

  if (requiresAll && clauses.isEmpty) {
    return const WantLgtmPending(
      waitingOn: [],
      changesRequestedBy: [],
      title: 'No reviewers requested',
      summary: 'No reviewers have been requested on GitHub.',
    );
  }

  return _buildVerdict(_evaluateClauses(clauses, snapshot));
}

enum _UserReviewStatus { approved, changesRequested, waiting }

DateTime? _findLatestApprovalTime(
  String user,
  List<WantLgtmReviewRecord> reviews,
) {
  for (var i = reviews.length - 1; i >= 0; i--) {
    final review = reviews[i];
    if (review.authorLogin.toLowerCase() == user &&
        review.state == WantLgtmReviewState.approved) {
      return review.submittedAt;
    }
  }
  return null;
}

WantLgtmReviewRecord? _findLatestReview(
  String user,
  List<WantLgtmReviewRecord> reviews,
) {
  for (var i = reviews.length - 1; i >= 0; i--) {
    final review = reviews[i];
    if (review.authorLogin.toLowerCase() == user) {
      return review;
    }
  }
  return null;
}

({bool isRequested, DateTime? requestedAt}) _findUnremovedTimelineRequest(
  String user,
  List<WantLgtmTimelineEvent> timelineEvents,
) {
  var isRequested = false;
  DateTime? latestRequestTime;

  for (final event in timelineEvents) {
    if (event.reviewerLogin.toLowerCase() != user) {
      continue;
    }
    switch (event.action) {
      case TimelineReviewAction.requested:
        isRequested = true;
        latestRequestTime = event.createdAt;
      case TimelineReviewAction.removed:
        isRequested = false;
        latestRequestTime = null;
    }
  }

  return (isRequested: isRequested, requestedAt: latestRequestTime);
}

_UserReviewStatus _determineUserReviewStatus(
  String user,
  WantLgtmGraphQLSnapshot snapshot,
) {
  if (snapshot.openReviewRequestLogins.any(
    (login) => login.toLowerCase() == user,
  )) {
    return _UserReviewStatus.waiting;
  }

  final latestReview = _findLatestReview(user, snapshot.reviews);
  if (latestReview == null ||
      latestReview.state == WantLgtmReviewState.dismissed) {
    return _UserReviewStatus.waiting;
  }

  final (:isRequested, :requestedAt) = _findUnremovedTimelineRequest(
    user,
    snapshot.timelineEvents,
  );
  if (isRequested) {
    final reviewTime = latestReview.submittedAt;
    if (reviewTime == null ||
        requestedAt == null ||
        requestedAt.isAfter(reviewTime)) {
      return _UserReviewStatus.waiting;
    }
  }

  if (latestReview.state == WantLgtmReviewState.changesRequested) {
    return _UserReviewStatus.changesRequested;
  }

  return _UserReviewStatus.approved;
}

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_evaluator.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_models.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_parser.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  final rollerAccounts = {'skia-flutter-autoroll', 'engine-flutter-autoroll'};

  WantLgtmGraphQLSnapshot makeSnapshot({
    String authorLogin = 'author',
    Set<String> openReviewRequestLogins = const {},
    List<WantLgtmReviewRecord> reviews = const [],
    List<WantLgtmTimelineEvent> timelineEvents = const [],
  }) {
    return WantLgtmGraphQLSnapshot(
      prState: 'OPEN',
      body: 'PR body',
      headRefOid: 'abcdef123456',
      authorLogin: authorLogin,
      openReviewRequestLogins: openReviewRequestLogins,
      reviews: reviews,
      timelineEvents: timelineEvents,
      queryCount: 1,
    );
  }

  group('evaluateWantLgtm - RFC 610.0001 Section 3.3 Truth Table', () {
    test('Row 1: alice,bob | alice APPROVED -> pending (Waiting on bob)', () {
      const directive = ValidWantLgtmDirective(
        requiresAll: false,
        explicitGroups: [
          ['alice'],
          ['bob'],
        ],
      );
      final snapshot = makeSnapshot(
        reviews: [
          WantLgtmReviewRecord(
            authorLogin: 'alice',
            state: WantLgtmReviewState.approved,
            submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
          ),
        ],
      );

      final verdict = evaluateWantLgtm(
        directive: directive,
        snapshot: snapshot,
        rollerAccounts: rollerAccounts,
      );

      expect(verdict, isA<WantLgtmPending>());
      final pending = verdict as WantLgtmPending;
      expect(pending.waitingOn, ['bob']);
      expect(pending.changesRequestedBy, isEmpty);
      expect(pending.title, 'Waiting on bob');
    });

    test(
      'Row 2: alice | alice APPROVED, then CHANGES_REQUESTED -> pending (alice requested changes)',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: [
            ['alice'],
          ],
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 11, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.changesRequestedBy, ['alice']);
        expect(pending.title, 'alice requested changes');
      },
    );

    test('Row 3: alice | alice APPROVED, then COMMENTED -> satisfied', () {
      const directive = ValidWantLgtmDirective(
        requiresAll: false,
        explicitGroups: [
          ['alice'],
        ],
      );
      // Non-comment reviews are stored in snapshot; comments are not in reviews list.
      final snapshot = makeSnapshot(
        reviews: [
          WantLgtmReviewRecord(
            authorLogin: 'alice',
            state: WantLgtmReviewState.approved,
            submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
          ),
        ],
      );

      final verdict = evaluateWantLgtm(
        directive: directive,
        snapshot: snapshot,
        rollerAccounts: rollerAccounts,
      );

      expect(verdict, isA<WantLgtmSatisfied>());
      final satisfied = verdict as WantLgtmSatisfied;
      expect(satisfied.approvedBy, ['alice']);
      expect(satisfied.latestApprovalAt, DateTime.utc(2026, 1, 1, 10, 0));
      expect(satisfied.title, 'Approved by alice');
    });

    test(
      'Row 4: alice | alice APPROVED, then re-requested -> pending (Waiting on alice)',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: [
            ['alice'],
          ],
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
          timelineEvents: [
            WantLgtmTimelineEvent(
              reviewerLogin: 'alice',
              action: TimelineReviewAction.requested,
              createdAt: DateTime.utc(2026, 1, 1, 11, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['alice']);
        expect(pending.title, 'Waiting on alice');
      },
    );

    test(
      'Row 5: alice | alice never requested, drive-by APPROVED -> satisfied',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: [
            ['alice'],
          ],
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['alice']);
        expect(satisfied.title, 'Approved by alice');
      },
    );

    test(
      'Row 6: all | alice & bob requested; alice APPROVED; bob COMMENTED -> pending (Waiting on bob)',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: true,
          explicitGroups: [],
        );
        // When bob commented, GitHub dropped him from open requests, but timeline records his request.
        final snapshot = makeSnapshot(
          openReviewRequestLogins: {},
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
          timelineEvents: [
            WantLgtmTimelineEvent(
              reviewerLogin: 'alice',
              action: TimelineReviewAction.requested,
              createdAt: DateTime.utc(2026, 1, 1, 9, 0),
            ),
            WantLgtmTimelineEvent(
              reviewerLogin: 'bob',
              action: TimelineReviewAction.requested,
              createdAt: DateTime.utc(2026, 1, 1, 9, 1),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['bob']);
        expect(pending.title, 'Waiting on bob');
      },
    );

    test(
      'Row 7: all | alice requested then removed; bob requested & APPROVED -> satisfied',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: true,
          explicitGroups: [],
        );
        final snapshot = makeSnapshot(
          openReviewRequestLogins: {},
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
          timelineEvents: [
            WantLgtmTimelineEvent(
              reviewerLogin: 'alice',
              action: TimelineReviewAction.requested,
              createdAt: DateTime.utc(2026, 1, 1, 9, 0),
            ),
            WantLgtmTimelineEvent(
              reviewerLogin: 'bob',
              action: TimelineReviewAction.requested,
              createdAt: DateTime.utc(2026, 1, 1, 9, 5),
            ),
            WantLgtmTimelineEvent(
              reviewerLogin: 'alice',
              action: TimelineReviewAction.removed,
              createdAt: DateTime.utc(2026, 1, 1, 9, 10),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['bob']);
        expect(satisfied.title, 'Approved by bob');
      },
    );

    test(
      'Row 8: all | no reviewers requested -> pending (No reviewers requested)',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: true,
          explicitGroups: [],
        );
        final snapshot = makeSnapshot(
          openReviewRequestLogins: {},
          reviews: [],
          timelineEvents: [],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.title, 'No reviewers requested');
        expect(pending.waitingOn, isEmpty);
        expect(pending.changesRequestedBy, isEmpty);
      },
    );

    test(
      'Row 9: all,carol | no sidebar reviewers requested; carol APPROVED -> satisfied',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: true,
          explicitGroups: [
            ['carol'],
          ],
        );
        final snapshot = makeSnapshot(
          openReviewRequestLogins: {},
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'carol',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
          timelineEvents: [],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['carol']);
        expect(satisfied.title, 'Approved by carol');
      },
    );

    test('Row 10: invalid directive returns WantLgtmInvalid', () {
      const directive = InvalidWantLgtmDirective(
        invalidTokens: ['@flutter/engine'],
      );
      final snapshot = makeSnapshot();

      final verdict = evaluateWantLgtm(
        directive: directive,
        snapshot: snapshot,
        rollerAccounts: rollerAccounts,
      );

      expect(verdict, isA<WantLgtmInvalid>());
      final invalid = verdict as WantLgtmInvalid;
      expect(invalid.invalidTokens, ['@flutter/engine']);
      expect(invalid.title, contains('Invalid WANT_LGTM directive'));
    });
  });

  group('evaluateWantLgtm - Special cases and exclusions', () {
    test('excludes PR author and roller accounts from all cohort', () {
      const directive = ValidWantLgtmDirective(
        requiresAll: true,
        explicitGroups: [],
      );
      final snapshot = makeSnapshot(
        authorLogin: 'pr-author',
        openReviewRequestLogins: {'pr-author', 'skia-flutter-autoroll'},
        reviews: [
          WantLgtmReviewRecord(
            authorLogin: 'alice',
            state: WantLgtmReviewState.approved,
            submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
          ),
        ],
        timelineEvents: [
          WantLgtmTimelineEvent(
            reviewerLogin: 'alice',
            action: TimelineReviewAction.requested,
            createdAt: DateTime.utc(2026, 1, 1, 9, 0),
          ),
          WantLgtmTimelineEvent(
            reviewerLogin: 'pr-author',
            action: TimelineReviewAction.requested,
            createdAt: DateTime.utc(2026, 1, 1, 9, 0),
          ),
          WantLgtmTimelineEvent(
            reviewerLogin: 'skia-flutter-autoroll',
            action: TimelineReviewAction.requested,
            createdAt: DateTime.utc(2026, 1, 1, 9, 0),
          ),
        ],
      );

      final verdict = evaluateWantLgtm(
        directive: directive,
        snapshot: snapshot,
        rollerAccounts: rollerAccounts,
      );

      expect(verdict, isA<WantLgtmSatisfied>());
      expect((verdict as WantLgtmSatisfied).approvedBy, ['alice']);
    });

    test(
      'enforces strict unremovedRequestAt.isAfter(latestApprovalAt) for re-requests',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: [
            ['alice'],
          ],
        );
        final tApproval = DateTime.utc(2026, 1, 1, 12, 0, 0);

        // Re-request at tApproval (same second as initial request/approval) does not invalidate approval.
        final sameSecondSnapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: tApproval,
            ),
          ],
          timelineEvents: [
            WantLgtmTimelineEvent(
              reviewerLogin: 'alice',
              action: TimelineReviewAction.requested,
              createdAt: tApproval,
            ),
          ],
        );

        final sameSecondVerdict = evaluateWantLgtm(
          directive: directive,
          snapshot: sameSecondSnapshot,
          rollerAccounts: rollerAccounts,
        );
        expect(sameSecondVerdict, isA<WantLgtmSatisfied>());

        // Re-request at tApproval + 1s is strictly after approval, so alice is waiting.
        final afterSnapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: tApproval,
            ),
          ],
          timelineEvents: [
            WantLgtmTimelineEvent(
              reviewerLogin: 'alice',
              action: TimelineReviewAction.requested,
              createdAt: tApproval.add(const Duration(seconds: 1)),
            ),
          ],
        );

        final afterVerdict = evaluateWantLgtm(
          directive: directive,
          snapshot: afterSnapshot,
          rollerAccounts: rollerAccounts,
        );
        expect(afterVerdict, isA<WantLgtmPending>());
        expect((afterVerdict as WantLgtmPending).waitingOn, ['alice']);
      },
    );

    test(
      'caps titles at <= 255 characters when many reviewers are pending',
      () {
        final manyGroups = List.generate(40, (i) => ['reviewer$i']);
        final directive = ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: manyGroups,
        );
        final snapshot = makeSnapshot();

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        expect(verdict.title.length, lessThanOrEqualTo(255));
        expect(verdict.title.endsWith('...'), isTrue);
      },
    );

    test('NoWantLgtmDirective returns satisfied', () {
      const directive = NoWantLgtmDirective();
      final snapshot = makeSnapshot();

      final verdict = evaluateWantLgtm(
        directive: directive,
        snapshot: snapshot,
        rollerAccounts: rollerAccounts,
      );

      expect(verdict, isA<WantLgtmSatisfied>());
      expect((verdict as WantLgtmSatisfied).approvedBy, isEmpty);
    });
  });

  group('evaluateWantLgtm - OR-groups (RFC 610.0001 Addendum 1 Sections 3.3 & 3.4)', () {
    test(
      'alice||bob,carol | alice APPROVED, carol APPROVED, bob no review -> satisfied',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob,carol',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'carol',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 11, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['alice', 'carol']);
        expect(satisfied.latestApprovalAt, DateTime.utc(2026, 1, 1, 11, 0));
        expect(satisfied.title, 'Approved by alice, carol');
      },
    );

    test(
      'alice||bob,carol | carol APPROVED, alice & bob no review -> pending (Waiting on alice||bob)',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob,carol',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'carol',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['alice', 'bob']);
        expect(pending.changesRequestedBy, isEmpty);
        expect(pending.title, 'Waiting on alice||bob');
      },
    );

    test(
      'alice||bob | alice CHANGES_REQUESTED, bob no review -> pending with blocker annotation',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['bob']);
        expect(pending.changesRequestedBy, ['alice']);
        expect(pending.title, 'Waiting on bob (alice requested changes)');
        expect(
          pending.summary,
          '### WANT_LGTM Pending\n\n'
          '- **Waiting on**: bob (alice requested changes)',
        );
      },
    );

    test(
      'alice||bob | alice APPROVED, bob CHANGES_REQUESTED -> pure-OR satisfied',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 11, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['alice']);
        expect(satisfied.title, 'Approved by alice');
      },
    );

    test(
      'alice||bob (author: alice) | bob no review -> pending (Waiting on bob)',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob',
          authorLogin: 'alice',
        );
        final snapshot = makeSnapshot(authorLogin: 'alice');

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['bob']);
        expect(pending.changesRequestedBy, isEmpty);
        expect(pending.title, 'Waiting on bob');
      },
    );

    test(
      'alice||bob | both CHANGES_REQUESTED -> all-blocking clause title',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 11, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, isEmpty);
        expect(pending.changesRequestedBy, ['alice', 'bob']);
        expect(pending.title, 'alice||bob requested changes');
      },
    );

    test(
      'alice,dave | alice CHANGES_REQUESTED, dave waiting -> semicolon-separated title',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice,dave',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['dave']);
        expect(pending.changesRequestedBy, ['alice']);
        expect(pending.title, 'Waiting on dave; alice requested changes');
      },
    );

    test(
      'mixed waiting-with-blocker and all-blocking OR-groups format cleanly',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob, carol||dave, erin',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'carol',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 1),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'dave',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 2),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'erin',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 3),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['bob']);
        expect(pending.changesRequestedBy, ['alice', 'carol', 'dave', 'erin']);
        expect(
          pending.title,
          'Waiting on bob (alice requested changes); carol||dave requested changes; erin requested changes',
        );
        expect(
          pending.summary,
          '### WANT_LGTM Pending\n\n'
          '- **Changes requested by**: carol||dave, erin\n'
          '- **Waiting on**: bob (alice requested changes)',
        );
      },
    );

    test(
      'all,alice||bob | dave requested & APPROVED, bob APPROVED -> satisfied',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=all,alice||bob',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'dave',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 11, 0),
            ),
          ],
          timelineEvents: [
            WantLgtmTimelineEvent(
              reviewerLogin: 'dave',
              action: TimelineReviewAction.requested,
              createdAt: DateTime.utc(2026, 1, 1, 9, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['bob', 'dave']);
        expect(satisfied.title, 'Approved by bob, dave');
      },
    );

    test(
      'satisfied OR-group ignores its other members who requested changes while another clause is pending',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob,dave',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 11, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['dave']);
        expect(pending.changesRequestedBy, isEmpty);
        expect(pending.title, 'Waiting on dave');
      },
    );

    test(
      'deduplicates approving reviewer who satisfies multiple OR-groups',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob,alice||carol',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['alice']);
        expect(satisfied.title, 'Approved by alice');
      },
    );

    test(
      're-requesting review from the only approver in an OR-group returns pending',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
          ],
          timelineEvents: [
            WantLgtmTimelineEvent(
              reviewerLogin: 'alice',
              action: TimelineReviewAction.requested,
              createdAt: DateTime.utc(2026, 1, 1, 11, 0),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['alice', 'bob']);
        expect(pending.title, 'Waiting on alice||bob');
      },
    );

    test(
      'latestApprovalAt records the earliest time the full directive was fulfilled',
      () {
        // Clause 1 (`alice||bob`) is fulfilled at 10:00 when alice approves.
        // Clause 2 (`carol`) is fulfilled at 11:00 when carol approves, which
        // makes 11:00 the earliest time the whole directive is fulfilled.
        // Bob's redundant approval at 12:00 must not push latestApprovalAt past
        // 11:00.
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob,carol',
          authorLogin: 'author',
        );
        final tAlice = DateTime.utc(2026, 1, 1, 10, 0);
        final tCarol = DateTime.utc(2026, 1, 1, 11, 0);
        final tBob = DateTime.utc(2026, 1, 1, 12, 0);
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: tAlice,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'carol',
              state: WantLgtmReviewState.approved,
              submittedAt: tCarol,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.approved,
              submittedAt: tBob,
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['alice', 'bob', 'carol']);
        expect(satisfied.latestApprovalAt, tCarol);
      },
    );

    test(
      'latestApprovalAt ignores stale approvals from superseded OR-group members',
      () {
        // Alice approved at 10:00, then requested changes at 10:30, so alice is
        // not currently approved. Bob's standing approval at 11:00 satisfies
        // `alice||bob`, and alice's superseded 10:00 approval must be ignored.
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob',
          authorLogin: 'author',
        );
        final tAliceApproved = DateTime.utc(2026, 1, 1, 10, 0);
        final tAliceChanges = DateTime.utc(2026, 1, 1, 10, 30);
        final tBobApproved = DateTime.utc(2026, 1, 1, 11, 0);
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: tAliceApproved,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: tAliceChanges,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.approved,
              submittedAt: tBobApproved,
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['bob']);
        expect(satisfied.latestApprovalAt, tBobApproved);
      },
    );

    test(
      'latestApprovalAt uses re-approval time after dismissal inside an OR-group',
      () {
        // Alice's 10:00 approval was dismissed at 10:30 and replaced by a
        // re-approval at 12:00. Bob's standing approval at 11:00 is earlier
        // than alice's standing 12:00 re-approval, so 11:00 wins.
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob',
          authorLogin: 'author',
        );
        final tAliceInitial = DateTime.utc(2026, 1, 1, 10, 0);
        final tAliceDismissed = DateTime.utc(2026, 1, 1, 10, 30);
        final tBobApproved = DateTime.utc(2026, 1, 1, 11, 0);
        final tAliceReapproved = DateTime.utc(2026, 1, 1, 12, 0);
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: tAliceInitial,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.dismissed,
              submittedAt: tAliceDismissed,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.approved,
              submittedAt: tBobApproved,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: tAliceReapproved,
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmSatisfied>());
        final satisfied = verdict as WantLgtmSatisfied;
        expect(satisfied.approvedBy, ['alice', 'bob']);
        expect(satisfied.latestApprovalAt, tBobApproved);
      },
    );

    test(
      'latestApprovalAt ignores null submittedAt timestamps in OR-groups',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob,carol',
          authorLogin: 'author',
        );
        final tBob = DateTime.utc(2026, 1, 1, 11, 0);

        // Null on alice is skipped in favor of bob's 11:00 timestamp; null on
        // carol preserves currentLatest (11:00) instead of clearing it.
        final mixedNullSnapshot = makeSnapshot(
          reviews: [
            const WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: null,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'bob',
              state: WantLgtmReviewState.approved,
              submittedAt: tBob,
            ),
            const WantLgtmReviewRecord(
              authorLogin: 'carol',
              state: WantLgtmReviewState.approved,
              submittedAt: null,
            ),
          ],
        );
        final mixedVerdict = evaluateWantLgtm(
          directive: directive,
          snapshot: mixedNullSnapshot,
          rollerAccounts: rollerAccounts,
        );
        expect(mixedVerdict, isA<WantLgtmSatisfied>());
        expect((mixedVerdict as WantLgtmSatisfied).latestApprovalAt, tBob);

        // When every approving review has a null timestamp, latestApprovalAt
        // stays null.
        final allNullSnapshot = makeSnapshot(
          reviews: const [
            WantLgtmReviewRecord(
              authorLogin: 'alice',
              state: WantLgtmReviewState.approved,
              submittedAt: null,
            ),
            WantLgtmReviewRecord(
              authorLogin: 'carol',
              state: WantLgtmReviewState.approved,
              submittedAt: null,
            ),
          ],
        );
        final allNullVerdict = evaluateWantLgtm(
          directive: directive,
          snapshot: allNullSnapshot,
          rollerAccounts: rollerAccounts,
        );
        expect(allNullVerdict, isA<WantLgtmSatisfied>());
        expect((allNullVerdict as WantLgtmSatisfied).latestApprovalAt, isNull);
      },
    );

    test(
      'deduplicates pending reviewer present in both all and explicitGroups',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=all, alice',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(openReviewRequestLogins: {'alice'});

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['alice']);
        expect(pending.title, 'Waiting on alice');
      },
    );

    test(
      'normalizes and deduplicates mixed-case direct ValidWantLgtmDirective groups',
      () {
        const directive = ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: [
            ['Bob', 'alice'],
            ['ALICE', 'bob'],
          ],
        );
        final snapshot = makeSnapshot();

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(pending.waitingOn, ['alice', 'bob']);
        expect(pending.title, 'Waiting on alice||bob');
      },
    );

    test(
      'renders blocking, waiting, and approved bullets in pending summary',
      () {
        final directive = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob, carol, dave',
          authorLogin: 'author',
        );
        final snapshot = makeSnapshot(
          reviews: [
            WantLgtmReviewRecord(
              authorLogin: 'carol',
              state: WantLgtmReviewState.changesRequested,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 0),
            ),
            WantLgtmReviewRecord(
              authorLogin: 'dave',
              state: WantLgtmReviewState.approved,
              submittedAt: DateTime.utc(2026, 1, 1, 10, 5),
            ),
          ],
        );

        final verdict = evaluateWantLgtm(
          directive: directive,
          snapshot: snapshot,
          rollerAccounts: rollerAccounts,
        );

        expect(verdict, isA<WantLgtmPending>());
        final pending = verdict as WantLgtmPending;
        expect(
          pending.summary,
          '### WANT_LGTM Pending\n\n'
          '- **Changes requested by**: carol\n'
          '- **Waiting on**: alice||bob\n'
          '- **Approved by**: dave',
        );
      },
    );
  });
}

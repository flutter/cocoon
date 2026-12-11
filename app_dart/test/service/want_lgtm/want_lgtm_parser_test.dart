// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_models.dart';
import 'package:cocoon_service/src/service/want_lgtm/want_lgtm_parser.dart';
import 'package:test/test.dart';

void main() {
  useTestLoggerPerTest();

  group('parseWantLgtmDirective', () {
    test('returns NoWantLgtmDirective on null or empty body', () {
      expect(
        parseWantLgtmDirective(null, authorLogin: 'author'),
        const NoWantLgtmDirective(),
      );
      expect(
        parseWantLgtmDirective('', authorLogin: 'author'),
        const NoWantLgtmDirective(),
      );
      expect(
        parseWantLgtmDirective('   \n  \t  ', authorLogin: 'author'),
        const NoWantLgtmDirective(),
      );
    });

    test('returns NoWantLgtmDirective when no directive is present', () {
      const body = '''
## Description
Fixes https://github.com/flutter/flutter/issues/12345.
This PR updates the engine build configuration.
''';
      expect(
        parseWantLgtmDirective(body, authorLogin: 'author'),
        const NoWantLgtmDirective(),
      );
    });

    test('requires WANT_LGTM= to start at column 0 of a line', () {
      const nonStartOfLine = '''
  WANT_LGTM=indented
> WANT_LGTM=quoted
<!-- WANT_LGTM=inline-comment -->
See WANT_LGTM=prose for details.
''';
      expect(
        parseWantLgtmDirective(nonStartOfLine, authorLogin: 'author'),
        const NoWantLgtmDirective(),
      );

      const inCodeBlockAtStartOfLine = '''
```text
WANT_LGTM=alice
```
''';
      expect(
        parseWantLgtmDirective(inCodeBlockAtStartOfLine, authorLogin: 'author'),
        const ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: [
            ['alice'],
          ],
        ),
      );
    });

    test(
      'parses explicit usernames (including single internal hyphens) and strips @',
      () {
        const body = 'WANT_LGTM=@alice, bob-2, @Carol-Dev';
        final directive = parseWantLgtmDirective(body, authorLogin: 'author');

        expect(
          directive,
          const ValidWantLgtmDirective(
            requiresAll: false,
            explicitGroups: [
              ['alice'],
              ['bob-2'],
              ['carol-dev'],
            ],
          ),
        );
      },
    );

    test('handles CRLF line endings cleanly', () {
      const body = 'Fixes bug\r\nWANT_LGTM=alice\r\nMore details\r\n';
      final directive = parseWantLgtmDirective(body, authorLogin: 'author');

      expect(
        directive,
        const ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: [
            ['alice'],
          ],
        ),
      );
    });

    test(
      'treats "all" and "@all" as the special requiresAll keyword, never a user',
      () {
        const bodyAll = 'WANT_LGTM=all';
        expect(
          parseWantLgtmDirective(bodyAll, authorLogin: 'author'),
          const ValidWantLgtmDirective(requiresAll: true, explicitGroups: []),
        );

        const bodyAtAll = 'WANT_LGTM=@all';
        expect(
          parseWantLgtmDirective(bodyAtAll, authorLogin: 'author'),
          const ValidWantLgtmDirective(requiresAll: true, explicitGroups: []),
        );

        const bodyCombined = 'WANT_LGTM=all, @all, @ALL, bob';
        expect(
          parseWantLgtmDirective(bodyCombined, authorLogin: 'author'),
          const ValidWantLgtmDirective(
            requiresAll: true,
            explicitGroups: [
              ['bob'],
            ],
          ),
        );
      },
    );

    test('merges multiple WANT_LGTM lines and deduplicates logins', () {
      const body = '''
WANT_LGTM=alice, Bob
want_lgtm = BOB, carol
WANT_LGTM=all
''';
      final directive = parseWantLgtmDirective(body, authorLogin: 'author');

      expect(
        directive,
        const ValidWantLgtmDirective(
          requiresAll: true,
          explicitGroups: [
            ['alice'],
            ['bob'],
            ['carol'],
          ],
        ),
      );
    });

    test('automatically excludes the PR author', () {
      const body = 'WANT_LGTM=alice, author, bob';
      final directive = parseWantLgtmDirective(body, authorLogin: 'AUTHOR');

      expect(
        directive,
        const ValidWantLgtmDirective(
          requiresAll: false,
          explicitGroups: [
            ['alice'],
            ['bob'],
          ],
        ),
      );
    });

    test('ignores self-only and blank directives as NoWantLgtmDirective', () {
      const bodyAuthor = 'WANT_LGTM=author';
      expect(
        parseWantLgtmDirective(bodyAuthor, authorLogin: 'author'),
        const NoWantLgtmDirective(),
      );

      const bodyBlank = 'WANT_LGTM=   ';
      expect(
        parseWantLgtmDirective(bodyBlank, authorLogin: 'author'),
        const NoWantLgtmDirective(),
      );
    });

    test(
      'rejects team handles, underscores, bad hyphens, and malformed tokens',
      () {
        const body =
            'WANT_LGTM=alice, @flutter/engine, bad_underscore, -leading, trailing-, two--hyphens, bad*token';
        final directive = parseWantLgtmDirective(body, authorLogin: 'author');

        expect(
          directive,
          const InvalidWantLgtmDirective(
            invalidTokens: [
              '@flutter/engine',
              'bad_underscore',
              '-leading',
              'trailing-',
              'two--hyphens',
              'bad*token',
            ],
          ),
        );
      },
    );

    test('rejects tokens exceeding 39 characters', () {
      final valid39 = 'a' * 39;
      final invalid40 = 'a' * 40;

      final directiveValid = parseWantLgtmDirective(
        'WANT_LGTM=$valid39',
        authorLogin: 'author',
      );
      expect(directiveValid, isA<ValidWantLgtmDirective>());

      final directiveInvalid = parseWantLgtmDirective(
        'WANT_LGTM=$invalid40',
        authorLogin: 'author',
      );
      expect(
        directiveInvalid,
        InvalidWantLgtmDirective(invalidTokens: [invalid40]),
      );
    });
  });

  group('parseWantLgtmDirective - OR-groups (RFC 610.0001 Addendum 1)', () {
    test(
      'parses OR-groups and normalizes whitespace around || before splitting',
      () {
        final compact = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob,carol',
          authorLogin: 'author',
        );
        expect(compact, isA<ValidWantLgtmDirective>());
        expect(
          (compact as ValidWantLgtmDirective).canonicalStorageValue,
          'alice||bob,carol',
        );
        expect(compact.requiresAll, isFalse);

        final spaced = parseWantLgtmDirective(
          'WANT_LGTM=alice || bob, carol',
          authorLogin: 'author',
        );
        expect(spaced, equals(compact));

        final spaceSeparatedClauses = parseWantLgtmDirective(
          'WANT_LGTM=@Alice || @Bob || carol dave',
          authorLogin: 'author',
        );
        expect(spaceSeparatedClauses, isA<ValidWantLgtmDirective>());
        expect(
          (spaceSeparatedClauses as ValidWantLgtmDirective)
              .canonicalStorageValue,
          'alice||bob||carol,dave',
        );

        final combinedWithAll = parseWantLgtmDirective(
          'WANT_LGTM=all, alice || bob, carol',
          authorLogin: 'author',
        );
        expect(combinedWithAll, isA<ValidWantLgtmDirective>());
        expect((combinedWithAll as ValidWantLgtmDirective).requiresAll, isTrue);
        expect(combinedWithAll.canonicalStorageValue, 'all,alice||bob,carol');
      },
    );

    test(
      'strips PR author case-insensitively from OR-groups and drops empty groups',
      () {
        final reduced = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob||carol',
          authorLogin: 'ALICE',
        );
        expect(reduced, isA<ValidWantLgtmDirective>());
        expect(
          (reduced as ValidWantLgtmDirective).canonicalStorageValue,
          'bob||carol',
        );

        final reducedToSingle = parseWantLgtmDirective(
          'WANT_LGTM=alice||bob',
          authorLogin: 'alice',
        );
        expect(reducedToSingle, isA<ValidWantLgtmDirective>());
        expect(
          (reducedToSingle as ValidWantLgtmDirective).canonicalStorageValue,
          'bob',
        );

        final selfOnlyGroup = parseWantLgtmDirective(
          'WANT_LGTM=alice||Alice',
          authorLogin: 'alice',
        );
        expect(selfOnlyGroup, const NoWantLgtmDirective());

        final selfGroupDroppedOtherKept = parseWantLgtmDirective(
          'WANT_LGTM=alice||Alice, bob',
          authorLogin: 'alice',
        );
        expect(selfGroupDroppedOtherKept, isA<ValidWantLgtmDirective>());
        expect(
          (selfGroupDroppedOtherKept as ValidWantLgtmDirective)
              .canonicalStorageValue,
          'bob',
        );
      },
    );

    test('validates clauses before stripping the PR author', () {
      expect(
        parseWantLgtmDirective(
          'WANT_LGTM=author||bad_user',
          authorLogin: 'author',
        ),
        const InvalidWantLgtmDirective(invalidTokens: ['author||bad_user']),
      );
      expect(
        parseWantLgtmDirective('WANT_LGTM=author||all', authorLogin: 'author'),
        const InvalidWantLgtmDirective(invalidTokens: ['author||all']),
      );
      expect(
        parseWantLgtmDirective('WANT_LGTM=author||', authorLogin: 'author'),
        const InvalidWantLgtmDirective(invalidTokens: ['author||']),
      );
    });

    test(
      'deduplicates logins within groups and set-equivalent groups across clauses',
      () {
        final dupWithin = parseWantLgtmDirective(
          'WANT_LGTM=alice||Alice',
          authorLogin: 'author',
        );
        expect(dupWithin, isA<ValidWantLgtmDirective>());
        expect(
          (dupWithin as ValidWantLgtmDirective).canonicalStorageValue,
          'alice',
        );

        final sameLineEquivalent = parseWantLgtmDirective(
          'WANT_LGTM=bob||alice, alice||bob',
          authorLogin: 'author',
        );
        expect(sameLineEquivalent, isA<ValidWantLgtmDirective>());
        expect(
          (sameLineEquivalent as ValidWantLgtmDirective).canonicalStorageValue,
          'alice||bob',
        );

        final multiLineEquivalent = parseWantLgtmDirective('''
WANT_LGTM=alice||bob
WANT_LGTM=Bob || Alice
WANT_LGTM=carol
''', authorLogin: 'author');
        expect(multiLineEquivalent, isA<ValidWantLgtmDirective>());
        expect(
          (multiLineEquivalent as ValidWantLgtmDirective).canonicalStorageValue,
          'alice||bob,carol',
        );

        final collapsedMatchesSingle = parseWantLgtmDirective(
          'WANT_LGTM=alice||Alice, alice',
          authorLogin: 'author',
        );
        expect(collapsedMatchesSingle, isA<ValidWantLgtmDirective>());
        expect(
          (collapsedMatchesSingle as ValidWantLgtmDirective)
              .canonicalStorageValue,
          'alice',
        );
      },
    );

    test(
      'rejects malformed pipe expressions, all inside OR-groups, and invalid members',
      () {
        final invalidCases = <({String body, List<String> expectedTokens})>[
          (body: 'WANT_LGTM=alice||', expectedTokens: ['alice||']),
          (body: 'WANT_LGTM=||bob', expectedTokens: ['||bob']),
          (body: 'WANT_LGTM=alice||||bob', expectedTokens: ['alice||||bob']),
          (body: 'WANT_LGTM=alice || || bob', expectedTokens: ['alice||||bob']),
          (body: 'WANT_LGTM=||', expectedTokens: ['||']),
          (body: 'WANT_LGTM=alice | bob', expectedTokens: ['|']),
          (body: 'WANT_LGTM=alice | | bob', expectedTokens: ['|', '|']),
          (body: 'WANT_LGTM=alice|bob', expectedTokens: ['alice|bob']),
          (body: 'WANT_LGTM=alice|||bob', expectedTokens: ['alice|||bob']),
          (body: 'WANT_LGTM=alice ||| bob', expectedTokens: ['alice|||bob']),
          (body: 'WANT_LGTM=alice |||| bob', expectedTokens: ['alice||||bob']),
          (body: 'WANT_LGTM=all||alice', expectedTokens: ['all||alice']),
          (body: 'WANT_LGTM=alice||ALL', expectedTokens: ['alice||ALL']),
          (body: 'WANT_LGTM=@all||alice', expectedTokens: ['@all||alice']),
          (
            body: 'WANT_LGTM=alice||@flutter/engine',
            expectedTokens: ['alice||@flutter/engine'],
          ),
          (body: 'WANT_LGTM=alice , || bob', expectedTokens: ['||bob']),
          (body: 'WANT_LGTM=alice || , bob', expectedTokens: ['alice||']),
        ];

        for (final (:body, :expectedTokens) in invalidCases) {
          expect(
            parseWantLgtmDirective(body, authorLogin: 'author'),
            InvalidWantLgtmDirective(invalidTokens: expectedTokens),
            reason: 'Expected invalid directive for: $body',
          );
        }
      },
    );

    test(
      'handles long whitespace runs in linear time without backtracking stalls',
      () {
        final spaces = ' ' * 65000;
        expect(
          parseWantLgtmDirective(
            'WANT_LGTM=alice${spaces}bob',
            authorLogin: 'author',
          ),
          const ValidWantLgtmDirective(
            requiresAll: false,
            explicitGroups: [
              ['alice'],
              ['bob'],
            ],
          ),
        );
        expect(
          parseWantLgtmDirective(
            'WANT_LGTM=alice$spaces||$spaces bob',
            authorLogin: 'author',
          ),
          const ValidWantLgtmDirective(
            requiresAll: false,
            explicitGroups: [
              ['alice', 'bob'],
            ],
          ),
        );
      },
      timeout: const Timeout(Duration(seconds: 5)),
    );
  });
}

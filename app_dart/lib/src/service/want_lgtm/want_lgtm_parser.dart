// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'want_lgtm_models.dart';

/// Matches `WANT_LGTM=<tokens>` anchored strictly at column 0 of a line.
///
/// Indented, blockquoted (`> WANT_LGTM=...`), or inline (`<!-- WANT_LGTM=... -->`)
/// occurrences do not start at column 0 and are ignored.
final _kDirectiveLineRegExp = RegExp(
  r'^WANT_LGTM\s*=\s*(.*)$',
  multiLine: true,
  caseSensitive: false,
);

/// Matches a valid GitHub username (after any leading `@` is stripped):
/// - `^[a-z\d]`: must start with an ASCII letter or digit (`caseSensitive: false`).
/// - `(?:[a-z\d]|-(?=[a-z\d])){0,38}$`: up to 38 additional characters (GitHub's
///   39-character limit), allowing ASCII letters, digits, and single internal
///   hyphens (`-(?=[a-z\d])` rejects consecutive `--` and trailing `-`).
/// - `\w` is intentionally avoided because underscores (`_`) are invalid in
///   GitHub usernames.
final _kGitHubLoginRegExp = RegExp(
  r'^[a-z\d](?:[a-z\d]|-(?=[a-z\d])){0,38}$',
  caseSensitive: false,
);

/// Normalizes optional whitespace around `||` (or longer `|` runs) before
/// splitting AND clauses.
///
/// Requires at least two consecutive pipes so separated single pipes like
/// `alice | | bob` cannot collapse into a valid `alice||bob` clause, and
/// guards leading whitespace with `(?<!\s)` to avoid quadratic backtracking on
/// long whitespace runs.
final _kOrOperatorWhitespaceRegExp = RegExp(r'(?:(?<!\s)\s+)?(\|{2,})\s*');

/// Splits directive payloads into AND clauses on commas and whitespace.
final _kClauseSplitRegExp = RegExp(r'[,\s]+');

/// Extracts raw AND-clause tokens from all `^WANT_LGTM=` lines in [body].
({bool hasDirective, List<String> clauses}) _extractDirectives(String body) {
  final matches = _kDirectiveLineRegExp.allMatches(
    body.replaceAll('\r\n', '\n'),
  );
  if (matches.isEmpty) {
    return (hasDirective: false, clauses: const []);
  }

  final clauses = <String>[
    for (final match in matches)
      for (final clause
          in match
              .group(1)!
              .replaceAllMapped(
                _kOrOperatorWhitespaceRegExp,
                (pipeMatch) => pipeMatch.group(1)!,
              )
              .split(_kClauseSplitRegExp))
        if (clause.isNotEmpty) clause,
  ];
  return (hasDirective: true, clauses: clauses);
}

/// Validates and normalizes an OR-group clause (containing `||`).
///
/// Returns lowercase, `@`-stripped logins if every member is a valid GitHub
/// login (and not `all`), or `null` if any member is empty or invalid.
List<String>? _parseOrGroupClause(String clause) {
  final rawMembers = clause.split('||');
  final logins = <String>[];

  for (final member in rawMembers) {
    if (member.isEmpty) {
      return null;
    }
    final candidate = member.startsWith('@') ? member.substring(1) : member;
    final lower = candidate.toLowerCase();
    if (lower == 'all' || !_kGitHubLoginRegExp.hasMatch(candidate)) {
      return null;
    }
    logins.add(lower);
  }
  return logins;
}

/// Strips [normalizedAuthor], deduplicates, sorts, and inserts a group into
/// [groupsByKey] keyed by its canonical `||`-joined representation.
void _addExplicitGroup(
  Map<String, List<String>> groupsByKey,
  List<String> logins,
  String normalizedAuthor,
) {
  final filtered = <String>{
    for (final login in logins)
      if (login != normalizedAuthor) login,
  };
  if (filtered.isEmpty) {
    return;
  }
  final sorted = [...filtered]..sort();
  groupsByKey[sorted.join('||')] = sorted;
}

/// Classifies raw clauses into `requiresAll`, `explicitGroups`, and `invalidTokens`.
({
  bool requiresAll,
  List<List<String>> explicitGroups,
  List<String> invalidTokens,
})
_classifyClauses(List<String> rawClauses, String normalizedAuthor) {
  var requiresAll = false;
  final groupsByKey = <String, List<String>>{};
  final invalidTokens = <String>[];

  for (final clause in rawClauses) {
    if (clause.contains('||')) {
      final parsed = _parseOrGroupClause(clause);
      if (parsed == null) {
        invalidTokens.add(clause);
        continue;
      }
      _addExplicitGroup(groupsByKey, parsed, normalizedAuthor);
      continue;
    }

    final candidate = clause.startsWith('@') ? clause.substring(1) : clause;
    final lower = candidate.toLowerCase();
    if (lower == 'all') {
      requiresAll = true;
      continue;
    }

    if (!_kGitHubLoginRegExp.hasMatch(candidate)) {
      invalidTokens.add(clause);
      continue;
    }

    _addExplicitGroup(groupsByKey, [lower], normalizedAuthor);
  }

  final sortedKeys = [...groupsByKey.keys]..sort();
  return (
    requiresAll: requiresAll,
    explicitGroups: [for (final key in sortedKeys) groupsByKey[key]!],
    invalidTokens: invalidTokens,
  );
}

/// Parses a PR [body] to extract and validate any `WANT_LGTM=` directives.
///
/// Only directives starting at column 0 of a line are matched. Clauses are
/// validated before [authorLogin] is stripped from explicit groups.
ParsedWantLgtmDirective parseWantLgtmDirective(
  String? body, {
  required String authorLogin,
}) {
  if (body == null || body.trim().isEmpty) {
    return const NoWantLgtmDirective();
  }

  final (:hasDirective, :clauses) = _extractDirectives(body);
  if (!hasDirective) {
    return const NoWantLgtmDirective();
  }

  final (:requiresAll, :explicitGroups, :invalidTokens) = _classifyClauses(
    clauses,
    authorLogin.trim().toLowerCase(),
  );

  if (invalidTokens.isNotEmpty) {
    return InvalidWantLgtmDirective(invalidTokens: invalidTokens);
  }

  if (!requiresAll && explicitGroups.isEmpty) {
    return const NoWantLgtmDirective();
  }

  return ValidWantLgtmDirective(
    requiresAll: requiresAll,
    explicitGroups: explicitGroups,
  );
}

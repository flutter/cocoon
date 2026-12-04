// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

final RegExp _validRepoSlugPattern = RegExp(
  r'^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$',
);

/// Parses and canonicalizes `owner/name` repository slugs from dynamic config.
///
/// Trims and lowercases each entry, drops duplicates while preserving order,
/// and throws [FormatException] when an entry is not a valid `owner/name` slug.
List<String> parseCanonicalRepoSlugs(Iterable<String> raw) {
  final seen = <String>{};
  for (final entry in raw) {
    final trimmed = entry.trim();
    if (!_validRepoSlugPattern.hasMatch(trimmed)) {
      throw FormatException(
        'Invalid repository slug "$entry": expected "owner/name".',
      );
    }
    seen.add(trimmed.toLowerCase());
  }
  return List<String>.unmodifiable(seen);
}

// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

const int _kMaxJwksKeyIdLength = 128;

final RegExp _validKidPattern = RegExp(r'^[A-Za-z0-9_-]+$');

/// Returns whether [kid] is a non-empty base64url Key ID within length limits.
bool isValidJwksKeyId(String kid) =>
    kid.isNotEmpty &&
    kid.length <= _kMaxJwksKeyIdLength &&
    _validKidPattern.hasMatch(kid);

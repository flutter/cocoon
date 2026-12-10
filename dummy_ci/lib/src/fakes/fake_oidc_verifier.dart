// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:collection';

import '../auth/oidc_verifier.dart';

/// In-memory fake implementation of [OidcVerifier] for tests and local dev.
final class FakeOidcVerifier implements OidcVerifier {
  /// Creates a [FakeOidcVerifier].
  ///
  /// When [acceptAll] is `true`, accepts any non-empty bearer token unless
  /// [expectedToken] or [error] is set.
  FakeOidcVerifier({this.acceptAll = true, this.expectedToken, this.error});

  /// Whether to accept arbitrary tokens when [expectedToken] is `null`.
  bool acceptAll;

  /// Optional exact bearer token required for verification to succeed.
  String? expectedToken;

  /// Optional exception (such as [OidcVerificationException] or
  /// `JwksFetchException`) thrown by [verify].
  Exception? error;

  final List<String> _verifiedTokens = <String>[];

  /// Tokens passed to [verify].
  List<String> get verifiedTokens =>
      UnmodifiableListView<String>(_verifiedTokens);

  @override
  Future<Map<String, Object?>> verify(
    String compactJwt, {
    required String expectedAudience,
    required String expectedEmail,
  }) async {
    _verifiedTokens.add(compactJwt);
    if (error != null) {
      throw error!;
    }
    if (expectedToken != null && compactJwt != expectedToken) {
      throw const OidcVerificationException('Unexpected OIDC token.');
    }
    if (!acceptAll && expectedToken == null) {
      throw const OidcVerificationException('OIDC token rejected.');
    }
    return <String, Object?>{
      'iss': 'https://accounts.google.com',
      'aud': expectedAudience,
      'email': expectedEmail,
      'email_verified': true,
    };
  }
}

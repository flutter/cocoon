// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter/material.dart';
import 'package:flutter_dashboard/service/firebase_auth.dart';
import 'package:flutter_dashboard/widgets/sign_in_button/sign_in_button_web.dart';
import 'package:flutter_dashboard/widgets/state_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';

import '../utils/mocks.dart';

void main() {
  late MockFirebaseAuthService authService;

  setUp(() {
    GoogleSignInPlatform.instance = _FakeGoogleSignIn();
    authService = MockFirebaseAuthService();
  });

  Widget buildApp({bool compact = false}) {
    return ValueProvider<FirebaseAuthService?>(
      value: authService,
      child: MaterialApp(
        home: Scaffold(
          body: Center(child: SignInButton(compact: compact)),
        ),
      ),
    );
  }

  testWidgets('keeps showing the button when rebuilt', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(buildApp());
    await tester.pump(); // Google Sign In is initialized.

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Sign in with GitHub'), findsOneWidget);

    // A new widget, like the one the app bar builds when the dashboard
    // refreshes.
    await tester.pumpWidget(buildApp());

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Sign in with GitHub'), findsOneWidget);
  });

  testWidgets('shows only the GitHub logo when compact', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(buildApp(compact: true));
    await tester.pump(); // Google Sign In is initialized.

    expect(find.text('Sign in with GitHub'), findsNothing);
    expect(find.byTooltip('Sign in with GitHub'), findsOneWidget);
  });
}

/// A Google Sign In implementation that does nothing.
class _FakeGoogleSignIn extends GoogleSignInPlatform {
  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(
    AttemptLightweightAuthenticationParameters params,
  ) => null;

  @override
  bool supportsAuthenticate() => false;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) =>
      throw UnimplementedError();

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}

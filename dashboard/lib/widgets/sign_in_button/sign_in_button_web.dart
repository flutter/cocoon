// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// import 'package:firebase_ui_oauth_google/firebase_ui_oauth_google.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:google_sign_in/google_sign_in.dart'
    show
        GoogleSignIn,
        GoogleSignInAuthenticationEventSignIn,
        GoogleSignInAuthenticationEventSignOut;
import 'package:provider/provider.dart';
import 'package:sign_in_button/sign_in_button.dart' as sib;

import '../../service/firebase_auth.dart';

/// Widget that users can click to initiate the Sign In process.
class SignInButton extends StatefulWidget {
  const SignInButton({super.key, this.compact = false});

  /// Whether to show only the GitHub logo, for small screens.
  final bool compact;

  @override
  State<StatefulWidget> createState() => _SignInButtonState();
}

class _SignInButtonState extends State<SignInButton> {
  static Future<void>? _initializing;

  /// Completes when Google Sign In is initialized.
  ///
  /// Created once rather than in [build]: a new future on every rebuild would
  /// restart the [FutureBuilder], which then shows the progress indicator for
  /// a frame instead of the button.
  late final Future<void> _initialized = _initGoogleSignIn();

  Future<void> _initGoogleSignIn() async {
    if (_initializing != null) return _initializing;

    _initializing = GoogleSignIn.instance.initialize();

    GoogleSignIn.instance.authenticationEvents.listen((data) async {
      try {
        final user = switch (data) {
          GoogleSignInAuthenticationEventSignIn() => data.user,
          GoogleSignInAuthenticationEventSignOut() => null,
        };
        final fireAuth = FirebaseAuth.instance;

        if (user == null) {
          await fireAuth.signOut();
          print('signed out');
          return;
        }
        final credential = GoogleAuthProvider.credential(
          idToken: user.authentication.idToken,
        );
        final cred = await fireAuth.signInWithCredential(credential);
        print('${cred.user!.email} signed in');
      } catch (e) {
        print('error signing into firebase');
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final authService = Provider.of<FirebaseAuthService>(context);

    return FutureBuilder(
      future: _initialized,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.done) {
          final button = sib.SignInButton(
            sib.Buttons.gitHub,
            text: 'Sign in with GitHub',
            mini: widget.compact,
            onPressed: () {
              authService.signInWithGithub();
            },
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8.0),
            ),
          );
          if (widget.compact) {
            // The mini button only shows the logo. Center it so that it keeps
            // its square shape instead of taking the height of the app bar.
            return Center(
              child: Tooltip(message: 'Sign in with GitHub', child: button),
            );
          }
          return button;
          // return gsw.renderButton();
        }
        return const CircularProgressIndicator();
      },
    );
  }
}

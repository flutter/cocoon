// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../service/firebase_auth.dart';

/// Widget that users can click to initiate the Sign In process.
class SignInButton extends StatelessWidget {
  const SignInButton({super.key, this.compact = false});

  /// Whether to show an icon instead of the text button, for small screens.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final authService = Provider.of<FirebaseAuthService>(context);
    if (compact) {
      return IconButton(
        tooltip: 'Sign in',
        icon: const Icon(Icons.login),
        onPressed: authService.signInWithGithub,
      );
    }

    final textButtonForeground = Theme.of(context).brightness == Brightness.dark
        ? Colors.white
        : Colors.black87;

    return TextButton(
      style: TextButton.styleFrom(foregroundColor: textButtonForeground),
      onPressed: authService.signInWithGithub,
      child: const Text('SIGN IN'),
    );
  }
}

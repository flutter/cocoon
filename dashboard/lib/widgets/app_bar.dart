// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter/material.dart';

import 'user_sign_in.dart';

/// Cocoon-specific variant of the [AppBar] widget.
///
/// The [actions] will always have a [UserSignIn] added.
class CocoonAppBar extends StatelessWidget implements PreferredSizeWidget {
  const CocoonAppBar({
    super.key,
    this.title,
    this.actions,
    this.backgroundColor,
    this.compact = false,
  });

  final Widget? title;

  final List<Widget>? actions;

  final Color? backgroundColor;

  /// Whether to lay out the app bar for a small screen, such as a phone.
  ///
  /// A compact app bar has less space around the [title] and shows a smaller
  /// [UserSignIn], which leaves more room for the title.
  final bool compact;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return AppBar(
      title: title,
      titleSpacing: compact ? 8 : null,
      backgroundColor: backgroundColor,
      actions: <Widget>[
        ...?actions,
        Padding(
          padding: const EdgeInsets.only(right: 8.0),
          child: UserSignIn(compact: compact),
        ),
      ],
    );
  }
}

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

  /// The space on each side of the [title] of a [compact] app bar, in logical
  /// pixels.
  static const double compactTitleSpacing = 8;

  /// The text style of an app bar's title in [context], for measuring titles.
  ///
  /// This is the default of [AppBar.titleTextStyle], without its color.
  static TextStyle? titleTextStyleOf(BuildContext context) {
    final theme = Theme.of(context);
    return theme.appBarTheme.titleTextStyle ?? theme.textTheme.titleLarge;
  }

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return AppBar(
      title: title,
      titleSpacing: compact ? compactTitleSpacing : null,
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

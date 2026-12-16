// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:cocoon_common/rpc_model.dart';
import 'package:flutter/material.dart';

import 'optional_image.dart';

/// Shows the appropriate avatar for a [Commit]'s author.
///
/// Uses the author's image from GitHub, unless [OptionalImage] has network
/// images disabled (as it does by default in tests), in which case it uses a
/// [CircleAvatar] with the first letter of the author's login and a color
/// arbitrarily but deterministically generated from that login.
class CommitAuthorAvatar extends StatelessWidget {
  const CommitAuthorAvatar({super.key, this.commit});

  final Commit? commit;

  /// The size, in pixels, that avatars are requested at.
  ///
  /// Avatars are shown at 50 logical pixels at most (in the commit overlay;
  /// they are smaller in the grid), so this is enough for high density
  /// displays too.
  @visibleForTesting
  static const int avatarPixelSize = 100;

  /// Returns [url] changed to ask for an image of [avatarPixelSize] pixels, if
  /// it is the URL of a GitHub avatar.
  ///
  /// Without a size GitHub serves the image the way the author uploaded it,
  /// which is commonly a few hundred kilobytes, for something drawn in a
  /// square a few dozen pixels wide.
  @visibleForTesting
  static String sizedAvatarUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host != 'avatars.githubusercontent.com') {
      return url;
    }
    final Map<String, String> parameters;
    try {
      parameters = uri.queryParameters;
    } on FormatException {
      // [Uri.tryParse] accepts a query with an escape that is not UTF-8
      // (`%FF`, for example); decoding the parameters is what fails. This
      // runs while the avatar is being built, so leave such a URL as it is.
      return url;
    }
    if (parameters.containsKey('s')) {
      return url;
    }
    return uri
        .replace(
          queryParameters: <String, String>{
            ...parameters,
            's': '$avatarPixelSize',
          },
        )
        .toString();
  }

  @override
  Widget build(BuildContext context) {
    assert(commit!.author.login.isNotEmpty);
    final authorName = commit!.author.login;
    final authorInitial = authorName.substring(0, 1).toUpperCase();
    final authorHash = authorName.hashCode;
    final theme = Theme.of(context);

    final hue = (360.0 * authorHash / (1 << 15)) % 360.0;
    final themeValue = HSVColor.fromColor(theme.colorScheme.surface).value;
    var authorColor = HSVColor.fromAHSV(1.0, hue, 0.4, themeValue).toColor();
    if (theme.brightness == Brightness.dark) {
      authorColor = HSLColor.fromColor(
        authorColor,
      ).withLightness(.65).toColor();
    }

    /// Fallback widget that shows the initial of the commit author. This is
    /// only seen when network images are disabled, such as in tests.
    final Widget avatar = CircleAvatar(
      backgroundColor: authorColor,
      child: Text(
        authorInitial,
        style: TextStyle(
          color: authorColor.computeLuminance() > 0.25
              ? Colors.black
              : Colors.white,
        ),
      ),
    );

    return OptionalImage(
      imageUrl: sizedAvatarUrl(commit!.author.avatarUrl),
      placeholder: avatar,
    );
  }
}

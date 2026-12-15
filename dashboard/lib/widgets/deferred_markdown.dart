// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter/widgets.dart';
import 'package:gpt_markdown/gpt_markdown.dart' deferred as gpt_markdown;

/// Renders [data] as Markdown, loading the Markdown renderer on first use.
///
/// `package:gpt_markdown` bundles a LaTeX engine whose embedded math font
/// tables alone are over 2 MB of JavaScript, roughly a third of the whole
/// compiled dashboard. Only the presubmit details view renders Markdown, so
/// the renderer is imported `deferred`: on the web it is compiled into a
/// separate file that is fetched the first time this widget is built, rather
/// than being downloaded, parsed and compiled by every visitor of every page.
///
/// Until the renderer is available (or if it fails to load), [data] is shown
/// as plain text in [style], so the content is readable either way.
class DeferredMarkdown extends StatefulWidget {
  const DeferredMarkdown(this.data, {super.key, this.style});

  /// The Markdown source to render.
  final String data;

  /// The base text style, also used for the plain-text fallback.
  final TextStyle? style;

  @override
  State<DeferredMarkdown> createState() => _DeferredMarkdownState();
}

class _DeferredMarkdownState extends State<DeferredMarkdown> {
  /// Whether the deferred library has finished loading.
  ///
  /// Shared by all instances so that only the first one ever shows the
  /// plain-text fallback.
  static bool _loaded = false;

  @override
  void initState() {
    super.initState();
    if (!_loaded) {
      // `loadLibrary` may be called any number of times; it only loads once.
      gpt_markdown.loadLibrary().then(
        (_) {
          _loaded = true;
          if (mounted) {
            setState(() {});
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          // Keep showing the plain-text fallback, but make the failure
          // visible rather than swallowing it.
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'Flutter Dashboard',
              context: ErrorDescription('while loading the Markdown renderer'),
            ),
          );
        },
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return Text(widget.data, style: widget.style);
    }
    return gpt_markdown.GptMarkdown(widget.data, style: widget.style);
  }
}

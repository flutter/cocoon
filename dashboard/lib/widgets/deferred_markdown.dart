// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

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

  /// Loads the renderer.
  ///
  /// Tests of what is shown when the renderer cannot be loaded replace this
  /// with something that fails. Anything put here that succeeds has to load
  /// the renderer as well: [DeferredMarkdown] uses it from then on.
  @visibleForTesting
  static Future<void> Function() loadRenderer = gpt_markdown.loadLibrary;

  /// Forgets that the renderer has been loaded, and puts [loadRenderer] back.
  ///
  /// The renderer is loaded once and for all, which in a test file means
  /// once for all of its tests: only the first test to build a
  /// [DeferredMarkdown] would see the plain-text fallback and wait for the
  /// renderer, and which test that is depends on the order they run in.
  /// Tests that build one call this first, so that every one of them starts
  /// with the renderer not loaded yet, and has to give it the time to load
  /// (`pumpAndSettle`) before looking for Markdown or coming to an end.
  @visibleForTesting
  static void resetForTesting() {
    _DeferredMarkdownState._loaded = false;
    loadRenderer = gpt_markdown.loadLibrary;
  }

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
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    try {
      // `loadLibrary` may be called any number of times; it only loads once.
      await DeferredMarkdown.loadRenderer();
    } catch (error, stackTrace) {
      // Keep showing the plain-text fallback, but make the failure visible
      // rather than swallowing it.
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'Flutter Dashboard',
          context: ErrorDescription('while loading the Markdown renderer'),
        ),
      );
      return;
    }
    _loaded = true;
    if (mounted) {
      setState(() {});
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

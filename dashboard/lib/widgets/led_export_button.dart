// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../state/build.dart';

/// Controls to choose a LUCI bucket (`try`, `staging`, or `prod`), fetch the
/// synthesized `led` job definition JSON for [builderName], and copy it to the
/// clipboard.
class LedExportButton extends StatefulWidget {
  const LedExportButton({
    super.key,
    required this.builderName,
    required this.buildState,
    required this.showSnackBarCallback,
  });

  final String builderName;
  final BuildState buildState;
  final void Function(SnackBar) showSnackBarCallback;

  @override
  State<LedExportButton> createState() => _LedExportButtonState();
}

class _LedExportButtonState extends State<LedExportButton> {
  static const List<String> _ledBuckets = <String>['try', 'staging', 'prod'];

  bool _isPending = false;
  String _selectedBucket = 'prod';

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton.icon(
          onPressed: _isPending ? null : _copyLedJson,
          icon: _isPending
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.copy),
          label: const Text('Copy led JSON'),
        ),
        const SizedBox(width: 8),
        // Use MenuAnchor (OverlayPortal) instead of DropdownButton because
        // callers like TestDetailsPopover are mounted inside an OverlayEntry,
        // and Navigator-pushed dropdown routes render behind it.
        MenuAnchor(
          menuChildren: [
            for (final bucket in _ledBuckets)
              MenuItemButton(
                onPressed: () {
                  setState(() {
                    _selectedBucket = bucket;
                  });
                },
                child: Text(bucket),
              ),
          ],
          builder:
              (BuildContext context, MenuController controller, Widget? child) {
                return OutlinedButton.icon(
                  key: const Key('led bucket dropdown'),
                  onPressed: _isPending
                      ? null
                      : () {
                          if (controller.isOpen) {
                            controller.close();
                          } else {
                            controller.open();
                          }
                        },
                  icon: const Icon(Icons.arrow_drop_down),
                  iconAlignment: IconAlignment.end,
                  label: Text(_selectedBucket),
                );
              },
        ),
      ],
    );
  }

  Future<void> _copyLedJson() async {
    final bucket = _selectedBucket;
    setState(() {
      _isPending = true;
    });
    try {
      final response = await widget.buildState.fetchLedJob(
        builderName: widget.builderName,
        bucket: bucket,
      );
      final data = response.data;
      if (response.error != null || data == null) {
        final message = response.error != null
            ? 'Failed to fetch led JSON: ${response.error}'
            : 'Failed to fetch led JSON';
        widget.showSnackBarCallback(SnackBar(content: Text(message)));
        return;
      }
      final formattedJson = const JsonEncoder.withIndent('  ').convert(data);
      await Clipboard.setData(ClipboardData(text: formattedJson));
      widget.showSnackBarCallback(
        SnackBar(content: Text('Copied $bucket led JSON to clipboard')),
      );
    } catch (_) {
      widget.showSnackBarCallback(
        const SnackBar(content: Text('Failed to copy led JSON')),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isPending = false;
        });
      }
    }
  }
}

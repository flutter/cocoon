// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:meta/meta.dart';

import '../../request_handling/api_request_handler.dart';
import '../../request_handling/request_handler.dart';
import '../../request_handling/response.dart';
import '../../service/status_row_cache.dart';

/// Cron handler that rebuilds the cached status rows of the commits whose
/// tasks were written since its previous run. See [StatusRowCache.refresh].
///
/// Meant to be called about once a minute. It runs whether or not the
/// `statusRowCache` flag is on, so that the rows are up to date when the
/// flag is turned back on.
///
/// Fails if the run fails, and also if the cache cannot be reached, so
/// that an outage shows in the status of the cron job.
///
/// GET: /api/scheduler/refresh-status-rows
@immutable
final class RefreshStatusRows extends ApiRequestHandler {
  const RefreshStatusRows({
    required super.config,
    required super.authenticationProvider,
    required StatusRowCache statusRows,
  }) : _statusRows = statusRows;

  final StatusRowCache _statusRows;

  @override
  Future<Response> get(Request request) async {
    final result = await _statusRows.refresh();
    if (result == null) {
      return Response.emptyOk;
    }
    return Response.json({
      'NewGeneration': result.newGeneration,
      'TasksChanged': result.tasksChanged,
      'RowsRebuilt': result.rowsRebuilt,
    });
  }
}

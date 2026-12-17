// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:meta/meta.dart';

import '../../request_handling/api_request_handler.dart';
import '../../request_handling/request_handler.dart';
import '../../request_handling/response.dart';
import '../../service/status_row_cache.dart';

/// Makes again the status rows of the commits whose tasks were written
/// since this last ran: see [StatusRowCache.refresh].
///
/// To be requested about once a minute. Does nothing while the
/// `statusRowCache` flag is off.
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
    final done = await _statusRows.refresh();
    if (done == null) {
      return Response.emptyOk;
    }
    return Response.json({
      'Began': done.began,
      'TasksWritten': done.tasksWritten,
      'CommitsMade': done.commitsMade,
    });
  }
}

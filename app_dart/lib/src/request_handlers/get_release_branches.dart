// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import '../request_handling/public_api_request_handler.dart';
import '../request_handling/request_handler.dart';
import '../request_handling/response.dart';
import '../service/branch_service.dart';
import '../service/config.dart';

/// Return a list of release branch information.
///
/// GET: /api/public/get-release-branches
///
/// Response: Status 200 OK
///[
///    {
///        "reference":"flutter-2.13-candidate.0",
///        "channel":"stable"
///    },
///    {
///        "reference":"flutter-3.2-candidate.5",
///        "channel":"beta"
///    },
///    {
///        "reference":"flutter-3.4-candidate.5",
///        "channel":"staging"
///    }
///]

final class GetReleaseBranches extends PublicApiRequestHandler {
  GetReleaseBranches({
    required super.config,
    required BranchService branchService,
  }) : _branchService = branchService;

  final BranchService _branchService;

  @override
  Future<Response> get(Request request) async {
    return Response.json(
      await _branchService.getReleaseBranches(slug: Config.flutterSlug),
    );
  }
}

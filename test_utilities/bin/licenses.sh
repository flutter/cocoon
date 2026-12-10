#!/usr/bin/env bash
# Copyright 2020 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

# Runner for the license checks. It verifies that every LICENSE file matches
# the root LICENSE and that source files start with the license header.

set -ex

dir=$(dirname $0)

pushd $dir/../../licenses > /dev/null
dart pub get
dart check_licenses.dart

popd > /dev/null

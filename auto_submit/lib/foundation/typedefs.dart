// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:http/http.dart' as http;

/// Signature for a function that returns an [http.Client].
typedef HttpClientProvider = http.Client Function();

// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:device_doctor/src/ios_device.dart';
import 'package:process/process.dart';

class FakeIosDeviceDiscovery extends IosDeviceDiscovery {
  FakeIosDeviceDiscovery(super._outputFilePath) : super.testing();

  List<dynamic>? _outputs;
  int _pos = 0;

  set outputs(List<dynamic> outputs) {
    _pos = 0;
    _outputs = outputs;
  }

  @override
  Future<String> deviceListOutput({
    ProcessManager processManager = const LocalProcessManager(),
  }) async {
    _pos++;
    final Object? output = _outputs?[_pos - 1];
    if (output is String) {
      return output;
    } else {
      throw output ?? StateError('No output configured');
    }
  }
}

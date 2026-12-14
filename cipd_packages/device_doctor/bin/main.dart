// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:args/args.dart';

import 'package:device_doctor/device_doctor.dart';

const String actionFlag = 'action';
const String deviceOSFlag = 'device-os';
const String helpFlag = 'help';
const String outputFlag = 'output';
const List<String> supportedOptions = <String>[
  'healthcheck',
  'prepare',
  'recovery',
  'properties',
];
const List<String> supportedDeviceOS = <String>['ios', 'android'];
const String defaultOutputPath = '.output';

/// These values are initialized from the parsed command-line arguments and
/// used in the `main` function.
String? _action;
String? _deviceOS;
File? _output;

/// Manage `healthcheck`, `prepare`, `recovery`, and `properties` for devices.
///
/// For `healthcheck`, the result of each health check is written as JSON to
/// the output file (see `--output`). If no device is found, the
/// `attached_device` check is reported as failed.
///
/// For `recovery`, it will do cleanup, reboot, etc. to try bringing device back to a working state.
///
/// For `prepare`, it will prepare the device before running tasks, like kill running processes, etc.
///
/// For `properties`, it will return device properties/dimensions, like product_brand, build_id, etc.
///
/// Usage:
/// ```
/// dart main.dart --action <healthcheck|prepare|recovery|properties> --device-os <android|ios>
/// ```
Future<void> main(List<String> args) async {
  final parser = ArgParser();
  parser
    ..addFlag(
      helpFlag,
      help: 'Prints usage info.',
      abbr: 'h',
      callback: (bool value) {
        if (value) {
          stdout.write('${parser.usage}\n');
          exit(1);
        }
      },
    )
    ..addOption(
      actionFlag,
      help: 'Supported actions.',
      allowed: supportedOptions,
      allowedHelp: {
        'healthcheck': 'Check device health status.',
        'prepare': 'Prepare device before running tasks.',
        'recovery': 'Clean up and reboot device.',
        'properties': 'Return device properties/dimensions.',
      },
    )
    ..addOption(outputFlag, help: 'Path to the output file')
    ..addOption(
      deviceOSFlag,
      help: 'Supported device OS.',
      allowed: supportedDeviceOS,
      allowedHelp: {
        'android': 'Available for linux, mac, and windows.',
        'ios': 'Available for mac.',
      },
    );

  final argResults = parser.parse(args);
  _action = argResults[actionFlag] as String?;
  _deviceOS = argResults[deviceOSFlag] as String?;
  _output = File(argResults[outputFlag] as String? ?? defaultOutputPath);

  final deviceDiscovery = DeviceDiscovery(_deviceOS, _output);

  switch (_action) {
    case 'healthcheck':
      await deviceDiscovery.checkDevices();
      break;
    case 'prepare':
      await deviceDiscovery.prepareDevices();
      break;
    case 'recovery':
      await deviceDiscovery.recoverDevices();
      break;
    case 'properties':
      await deviceDiscovery.deviceProperties();
  }
}

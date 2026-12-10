// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:codesign/codesign.dart' as cs;
import 'package:codesign/src/log.dart';
import 'package:codesign/src/utils.dart';
import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:logging/logging.dart';
import 'package:retry/retry.dart';
import 'package:test/test.dart';

import './src/fake_process_manager.dart';

void main() {
  const randomString = 'abcd1234';
  const fakeAppleID = 'flutter-appleID';
  const fakePassword = 'flutter-password';
  const fakeTeamID = 'flutter-teamID';
  const uuid = 'uuid';
  const appSpecificPasswordFilePath = '/tmp/passwords.txt';
  const codesignAppstoreIDFilePath = '/tmp/appID.txt';
  const codesignTeamIDFilePath = '/tmp/teamID.txt';
  const inputZipPath = '/tmp/input.zip';
  const outputZipPath = '/tmp/output.zip';
  final records = <LogRecord>[];

  late MemoryFileSystem fileSystem;
  late FakeProcessManager processManager;
  late cs.FileCodesignVisitor codesignVisitor;
  late Directory rootDirectory;

  setUp(() {
    fileSystem = MemoryFileSystem.test();
    rootDirectory = fileSystem.systemTempDirectory.createTempSync(
      'conductor_codesign',
    );
    processManager = FakeProcessManager.list(<FakeCommand>[]);
    records.clear();
    log.onRecord.listen(records.add);
  });

  group('test reading in passwords: ', () {
    setUp(() {
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        notarizationTimerDuration: Duration.zero,
        dryrun: false,
        retryOptions: const RetryOptions(maxAttempts: 0),
      );
      codesignVisitor.directoriesVisited.clear();
    });

    test('lacking password file throws exception', () async {
      expect(() async {
        await codesignVisitor.readPassword(appSpecificPasswordFilePath);
      }, throwsA(isA<CodesignException>()));
    });

    test('providing correctly formatted password returns normally', () async {
      fileSystem.file(appSpecificPasswordFilePath)
        ..createSync(recursive: true, exclusive: true)
        ..writeAsStringSync('123', mode: FileMode.write, encoding: utf8);

      expect(() async {
        await codesignVisitor.readPassword(appSpecificPasswordFilePath);
        await fileSystem.file(appSpecificPasswordFilePath).delete();
      }, returnsNormally);
    });
  });

  group('test utils function to join virtual entitlement path: ', () {
    test('omits slash for the first path', () async {
      expect(joinEntitlementPaths('', randomString), randomString);
    });

    test('concat with slash', () async {
      expect(
        joinEntitlementPaths(randomString, randomString),
        '$randomString/$randomString',
      );
    });
  });

  group('test google cloud storage and processRemoteZip workflow', () {
    setUp(() {
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        notarizationTimerDuration: Duration.zero,
        dryrun: false,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        retryOptions: const RetryOptions(maxAttempts: 0),
      );
      codesignVisitor.directoriesVisited.clear();
      codesignVisitor.appSpecificPassword = fakePassword;
      codesignVisitor.codesignAppstoreId = fakeAppleID;
      codesignVisitor.codesignTeamId = fakeTeamID;
      codesignVisitor.redactPasswords();
    });

    test('processRemoteZip triggers correct workflow', () async {
      final zipFileName = '${rootDirectory.path}/remote_zip_4/folder_1/zip_1';
      fileSystem.file(zipFileName).createSync(recursive: true);
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'unzip',
            codesignVisitor.inputZipPath,
            '-d',
            '${rootDirectory.absolute.path}/single_artifact',
          ],
          onRun: () => fileSystem
            ..file(
              '${rootDirectory.path}/single_artifact/entitlements.txt',
            ).createSync(recursive: true)
            ..file(
              '${rootDirectory.path}/single_artifact/without_entitlements.txt',
            ).createSync(recursive: true)
            ..file(
              '${rootDirectory.path}/single_artifact/unsigned_binaries.txt',
            ).createSync(recursive: true),
        ),
        FakeCommand(
          command: <String>[
            'zip',
            '--symlinks',
            '--recurse-paths',
            codesignVisitor.outputZipPath,
            '.',
            '--include',
            '*',
          ],
        ),
        FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'submit',
            codesignVisitor.outputZipPath,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
            '--verbose',
          ],
          stdout: 'id: $uuid',
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'info',
            uuid,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
          ],
          stdout: 'status: Accepted',
        ),
      ]);

      await codesignVisitor.processRemoteZip();
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toSet();
      expect(
        messages,
        contains(
          'The downloaded file is unzipped from ${codesignVisitor.inputZipPath} to ${rootDirectory.path}/single_artifact',
        ),
      );
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.absolute.path}/single_artifact',
        ),
      );
      expect(messages, contains('parsed binaries with entitlements are {}'));
      expect(messages, contains('parsed binaries without entitlements are {}'));
      expect(
        messages,
        contains(
          'uploading to notary: xcrun notarytool submit ${codesignVisitor.outputZipPath} --apple-id <appleID-redacted> --password <appSpecificPassword-redacted> '
          '--team-id <teamID-redacted> --verbose',
        ),
      );
      expect(
        messages,
        contains('RequestUUID for ${codesignVisitor.outputZipPath} is: $uuid'),
      );
      expect(
        messages,
        contains(
          'checking notary info: xcrun notarytool info $uuid --apple-id <appleID-redacted> --password <appSpecificPassword-redacted> '
          '--team-id <teamID-redacted>',
        ),
      );
      expect(
        messages,
        contains('successfully notarized ${codesignVisitor.outputZipPath}'),
      );
    });
  });

  group('visit directory/zip api calls: ', () {
    setUp(() {
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        notarizationTimerDuration: Duration.zero,
        retryOptions: const RetryOptions(
          maxAttempts: 3,
          delayFactor: Duration.zero,
        ),
      );
      codesignVisitor.directoriesVisited.clear();
      codesignVisitor.appSpecificPassword = randomString;
      codesignVisitor.codesignAppstoreId = randomString;
      codesignVisitor.codesignTeamId = randomString;
    });

    test('visitDirectory correctly list files', () async {
      fileSystem
        ..file(
          '${rootDirectory.path}/remote_zip_0/file_a',
        ).createSync(recursive: true)
        ..file(
          '${rootDirectory.path}/remote_zip_0/file_b',
        ).createSync(recursive: true)
        ..file(
          '${rootDirectory.path}/remote_zip_0/file_c',
        ).createSync(recursive: true);
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_0/file_a',
          ],
          stdout: 'other_files',
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_0/file_b',
          ],
          stdout: 'other_files',
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_0/file_c',
          ],
          stdout: 'other_files',
        ),
      ]);
      final testDirectory = fileSystem.directory(
        '${rootDirectory.path}/remote_zip_0',
      );
      await codesignVisitor.visitDirectory(
        directory: testDirectory,
        parentVirtualPath: 'a.zip',
      );
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toList();
      expect(
        messages,
        contains('Visiting directory ${rootDirectory.path}/remote_zip_0'),
      );
      expect(
        messages,
        contains('Child file of directory remote_zip_0 is file_a'),
      );
      expect(
        messages,
        contains('Child file of directory remote_zip_0 is file_b'),
      );
      expect(
        messages,
        contains('Child file of directory remote_zip_0 is file_c'),
      );
    });

    test('visitDirectory recursively visits directory', () async {
      fileSystem
        ..file(
          '${rootDirectory.path}/remote_zip_1/file_a',
        ).createSync(recursive: true)
        ..file(
          '${rootDirectory.path}/remote_zip_1/folder_a/file_b',
        ).createSync(recursive: true);
      final testDirectory = fileSystem.directory(
        '${rootDirectory.path}/remote_zip_1',
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_1/file_a',
          ],
          stdout: 'other_files',
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_1/folder_a/file_b',
          ],
          stdout: 'other_files',
        ),
      ]);
      await codesignVisitor.visitDirectory(
        directory: testDirectory,
        parentVirtualPath: '',
      );
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toList();
      expect(
        messages,
        contains('Visiting directory ${rootDirectory.path}/remote_zip_1'),
      );
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.path}/remote_zip_1/folder_a',
        ),
      );
      expect(
        messages,
        contains('Child file of directory remote_zip_1 is file_a'),
      );
      expect(messages, contains('Child file of directory folder_a is file_b'));
    });

    test('visit directory inside a zip', () async {
      final zipFileName = '${rootDirectory.path}/remote_zip_2/zip_1';
      fileSystem.file(zipFileName).createSync(recursive: true);
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'unzip',
            '${rootDirectory.absolute.path}/remote_zip_2/zip_1',
            '-d',
            '${rootDirectory.absolute.path}/embedded_zip_${zipFileName.hashCode}',
          ],
          onRun: () => fileSystem
            ..file(
              '${rootDirectory.path}/embedded_zip_${zipFileName.hashCode}/file_1',
            ).createSync(recursive: true)
            ..file(
              '${rootDirectory.path}/embedded_zip_${zipFileName.hashCode}/file_2',
            ).createSync(recursive: true),
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/embedded_zip_${zipFileName.hashCode}/file_1',
          ],
          stdout: 'other_files',
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/embedded_zip_${zipFileName.hashCode}/file_2',
          ],
          stdout: 'other_files',
        ),
        FakeCommand(
          command: <String>[
            'zip',
            '--symlinks',
            '--recurse-paths',
            '${rootDirectory.absolute.path}/remote_zip_2/zip_1',
            '.',
            '--include',
            '*',
          ],
          onRun: () => fileSystem
              .file('${rootDirectory.path}/remote_zip_2/zip_1')
              .createSync(recursive: true),
        ),
      ]);

      await codesignVisitor.visitEmbeddedZip(
        zipEntity: fileSystem.file('${rootDirectory.path}/remote_zip_2/zip_1'),
        parentVirtualPath: 'a.zip',
      );
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toList();
      expect(
        messages,
        contains(
          'The downloaded file is unzipped from ${rootDirectory.path}/remote_zip_2/zip_1 to ${rootDirectory.path}/embedded_zip_${zipFileName.hashCode}',
        ),
      );
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.path}/embedded_zip_${zipFileName.hashCode}',
        ),
      );
      expect(
        messages,
        contains(
          'Child file of directory embedded_zip_${zipFileName.hashCode} is file_1',
        ),
      );
      expect(
        messages,
        contains(
          'Child file of directory embedded_zip_${zipFileName.hashCode} is file_2',
        ),
      );
    });

    test('visit zip inside a directory', () async {
      final zipFileName = '${rootDirectory.path}/remote_zip_4/folder_1/zip_1';
      fileSystem.file(zipFileName).createSync(recursive: true);
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_4/folder_1/zip_1',
          ],
          stdout: 'application/zip',
        ),
        FakeCommand(
          command: <String>[
            'unzip',
            '${rootDirectory.absolute.path}/remote_zip_4/folder_1/zip_1',
            '-d',
            '${rootDirectory.absolute.path}/embedded_zip_${zipFileName.hashCode}',
          ],
          onRun: () => fileSystem
              .directory(
                '${rootDirectory.path}/embedded_zip_${zipFileName.hashCode}',
              )
              .createSync(recursive: true),
        ),
        FakeCommand(
          command: <String>[
            'zip',
            '--symlinks',
            '--recurse-paths',
            '${rootDirectory.absolute.path}/remote_zip_4/folder_1/zip_1',
            '.',
            '--include',
            '*',
          ],
        ),
      ]);

      await codesignVisitor.visitDirectory(
        directory: fileSystem.directory('${rootDirectory.path}/remote_zip_4'),
        parentVirtualPath: 'a.zip',
      );
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toList();
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.absolute.path}/remote_zip_4',
        ),
      );
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.absolute.path}/remote_zip_4/folder_1',
        ),
      );
      expect(
        messages,
        contains(
          'The downloaded file is unzipped from ${rootDirectory.path}/remote_zip_4/folder_1/zip_1 to ${rootDirectory.path}/embedded_zip_${zipFileName.hashCode}',
        ),
      );
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.absolute.path}/embedded_zip_${zipFileName.hashCode}',
        ),
      );
    });

    test('throw exception when the same directory is visited', () async {
      fileSystem
          .file('${rootDirectory.path}/parent_1/child_1/file_1')
          .createSync(recursive: true);
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/parent_1/child_1/file_1',
          ],
          stdout: 'other_files',
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/parent_1/child_1/file_1',
          ],
          stdout: 'other_files',
        ),
      ]);

      await codesignVisitor.visitDirectory(
        directory: fileSystem.directory(
          '${rootDirectory.path}/parent_1/child_1',
        ),
        parentVirtualPath: 'a.zip',
      );
      var warnings = records
          .where((LogRecord record) => record.level == Level.WARNING)
          .map((LogRecord record) => record.message)
          .toList();
      expect(warnings, isEmpty);

      await codesignVisitor.visitDirectory(
        directory: fileSystem.directory('${rootDirectory.path}/parent_1'),
        parentVirtualPath: 'a.zip',
      );
      warnings = records
          .where((LogRecord record) => record.level == Level.WARNING)
          .map((LogRecord record) => record.message)
          .toList();
      expect(
        warnings,
        contains(
          'Warning! You are visiting a directory that has been visited before, the directory is ${rootDirectory.path}/parent_1/child_1',
        ),
      );
    });

    test('visitDirectory skips file or directory that is a symlink', () async {
      fileSystem
        ..file(
          '${rootDirectory.path}/remote_zip_5/target_dir/file_b',
        ).createSync(recursive: true)
        ..directory(
          '${rootDirectory.path}/remote_zip_5/symlink_dir',
        ).createSync(recursive: true)
        ..link(
          '${rootDirectory.path}/remote_zip_5/symlink_dir/file_a',
        ).createSync('${rootDirectory.path}/remote_zip_5/target_dir/file_b')
        ..link(
          '${rootDirectory.path}/remote_zip_5/symlink_dir_2',
        ).createSync('${rootDirectory.path}/remote_zip_5/target_dir');
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_5/target_dir/file_b',
          ],
          stdout: 'other_files',
        ),
      ]);
      final testDirectory = fileSystem.directory(
        '${rootDirectory.path}/remote_zip_5',
      );
      await codesignVisitor.visitDirectory(
        directory: testDirectory,
        parentVirtualPath: 'a.zip',
      );
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toSet();
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.path}/remote_zip_5/target_dir',
        ),
      );
      expect(
        messages,
        contains('Child file of directory target_dir is file_b'),
      );

      // Skip code signing a file that is a symlink.
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.path}/remote_zip_5/symlink_dir',
        ),
      );
      expect(
        messages,
        contains(
          'current file or directory ${rootDirectory.path}/remote_zip_5/symlink_dir/file_a is a symlink to '
          '${rootDirectory.path}/remote_zip_5/target_dir/file_b, codesign is therefore skipped for the current file or directory.',
        ),
      );
      expect(
        messages,
        isNot(contains('Child file of directory symlink_dir is file_a')),
      );

      // Skip code signing a directory that is a symlink.
      expect(
        messages,
        contains(
          'current file or directory ${rootDirectory.path}/remote_zip_5/symlink_dir_2 is a symlink to '
          '${rootDirectory.path}/remote_zip_5/target_dir, codesign is therefore skipped for the current file or directory.',
        ),
      );
    });

    test('visitDirectory codesigns framework bundle', () async {
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        dryrun: false,
        notarizationTimerDuration: Duration.zero,
        retryOptions: const RetryOptions(
          maxAttempts: 3,
          delayFactor: Duration.zero,
        ),
      );
      fileSystem
        ..file(
          '${rootDirectory.path}/remote_zip_6/non_bundle/file_a',
        ).createSync(recursive: true)
        ..file(
          '${rootDirectory.path}/remote_zip_6/bundle.xcframework/bundle.framework/file_b',
        ).createSync(recursive: true);
      final testDirectory = fileSystem.directory(
        '${rootDirectory.path}/remote_zip_6',
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_6/non_bundle/file_a',
          ],
          stdout: 'other_files',
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_6/bundle.xcframework/bundle.framework/file_b',
          ],
          stdout: 'other_files',
        ),
        FakeCommand(
          command: <String>[
            '/usr/bin/codesign',
            '--keychain',
            'build.keychain',
            '-f',
            '-s',
            randomString,
            '${rootDirectory.absolute.path}/remote_zip_6/bundle.xcframework/bundle.framework',
            '--timestamp',
            '--options=runtime',
          ],
          exitCode: 0,
        ),
        FakeCommand(
          command: <String>[
            '/usr/bin/codesign',
            '--keychain',
            'build.keychain',
            '-f',
            '-s',
            randomString,
            '${rootDirectory.absolute.path}/remote_zip_6/bundle.xcframework',
            '--timestamp',
            '--options=runtime',
          ],
          exitCode: 0,
        ),
      ]);
      await codesignVisitor.visitDirectory(
        directory: testDirectory,
        parentVirtualPath: '',
      );
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toSet();
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.path}/remote_zip_6/non_bundle',
        ),
      );
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.path}/remote_zip_6/bundle.xcframework/bundle.framework',
        ),
      );
      expect(
        messages,
        contains(
          'Executing: /usr/bin/codesign --keychain build.keychain -f -s $randomString ${rootDirectory.path}/remote_zip_6/bundle.xcframework/bundle.framework --timestamp --options=runtime\n',
        ),
      );
      expect(
        messages,
        contains(
          'Executing: /usr/bin/codesign --keychain build.keychain -f -s $randomString ${rootDirectory.path}/remote_zip_6/bundle.xcframework --timestamp --options=runtime\n',
        ),
      );
    });

    test('visitDirectory does not sign framework bundle in a dryrun', () async {
      fileSystem
          .file(
            '${rootDirectory.path}/remote_zip_6/bundle.xcframework/bundle.framework/file_b',
          )
          .createSync(recursive: true);
      final testDirectory = fileSystem.directory(
        '${rootDirectory.path}/remote_zip_6',
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_6/bundle.xcframework/bundle.framework/file_b',
          ],
          stdout: 'other_files',
        ),
      ]);
      // The visitor of this group is built with the default `dryrun: true`.
      await codesignVisitor.visitDirectory(
        directory: testDirectory,
        parentVirtualPath: '',
      );
      expect(processManager, hasNoRemainingExpectations);
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toSet();
      expect(
        messages,
        contains(
          'Visiting directory ${rootDirectory.path}/remote_zip_6/bundle.xcframework/bundle.framework',
        ),
      );
      expect(
        messages,
        isNot(contains(startsWith('Executing: /usr/bin/codesign'))),
      );
    });

    test('visitBinary codesigns binary with / without entitlement', () async {
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        dryrun: false,
        notarizationTimerDuration: Duration.zero,
        retryOptions: const RetryOptions(maxAttempts: 0),
      );
      codesignVisitor.appSpecificPassword = randomString;
      codesignVisitor.codesignAppstoreId = randomString;
      codesignVisitor.codesignTeamId = randomString;
      codesignVisitor.withEntitlementsFiles = <String>{'root/folder_a/file_a'};
      codesignVisitor.withoutEntitlementsFiles = <String>{
        'root/folder_b/file_b',
      };
      codesignVisitor.unsignedBinaryFiles = <String>{'root/folder_c/file_c'};
      fileSystem
        ..file(
          '${rootDirectory.path}/remote_zip_6/folder_a/file_a',
        ).createSync(recursive: true)
        ..file(
          '${rootDirectory.path}/remote_zip_6/folder_b/file_b',
        ).createSync(recursive: true)
        ..file(
          '${rootDirectory.path}/remote_zip_6/folder_c/file_c',
        ).createSync(recursive: true);
      final testDirectory = fileSystem.directory(
        '${rootDirectory.path}/remote_zip_6',
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_6/folder_a/file_a',
          ],
          stdout: 'application/x-mach-binary',
        ),
        FakeCommand(
          command: <String>[
            '/usr/bin/codesign',
            '--keychain',
            'build.keychain',
            '-f',
            '-s',
            randomString,
            '${rootDirectory.absolute.path}/remote_zip_6/folder_a/file_a',
            '--timestamp',
            '--options=runtime',
            '--entitlements',
            '${rootDirectory.absolute.path}/Entitlements.plist',
          ],
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_6/folder_b/file_b',
          ],
          stdout: 'application/x-mach-binary',
        ),
        FakeCommand(
          command: <String>[
            '/usr/bin/codesign',
            '--keychain',
            'build.keychain',
            '-f',
            '-s',
            randomString,
            '${rootDirectory.absolute.path}/remote_zip_6/folder_b/file_b',
            '--timestamp',
            '--options=runtime',
          ],
        ),
        FakeCommand(
          command: <String>[
            'file',
            '--mime-type',
            '-b',
            '${rootDirectory.absolute.path}/remote_zip_6/folder_c/file_c',
          ],
          stdout: 'application/x-mach-binary',
        ),
      ]);
      await codesignVisitor.visitDirectory(
        directory: testDirectory,
        parentVirtualPath: 'root',
      );
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toList();
      expect(
        messages,
        contains(
          'Signing file at path ${rootDirectory.absolute.path}/remote_zip_6/folder_a/file_a',
        ),
      );
      expect(
        messages,
        contains(
          'The virtual entitlement path associated with file is root/folder_a/file_a',
        ),
      );
      expect(
        messages,
        contains('The decision to sign with entitlement is true'),
      );

      expect(
        messages,
        contains(
          'Signing file at path ${rootDirectory.absolute.path}/remote_zip_6/folder_b/file_b',
        ),
      );
      expect(
        messages,
        contains(
          'The virtual entitlement path associated with file is root/folder_b/file_b',
        ),
      );
      expect(
        messages,
        contains('The decision to sign with entitlement is false'),
      );

      expect(
        messages,
        contains(
          'Not signing file at path ${rootDirectory.absolute.path}/remote_zip_6/folder_c/file_c',
        ),
      );
    });
  });

  group('parse entitlement configs: ', () {
    setUp(() {
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        retryOptions: const RetryOptions(maxAttempts: 0),
      );
      codesignVisitor.directoriesVisited.clear();
      codesignVisitor.appSpecificPassword = randomString;
      codesignVisitor.codesignAppstoreId = randomString;
      codesignVisitor.codesignTeamId = randomString;
    });

    test('correctly store file paths', () async {
      fileSystem.file(
          '${rootDirectory.absolute.path}/test_entitlement/entitlements.txt',
        )
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '''file_a
file_b
file_c''',
          mode: FileMode.append,
          encoding: utf8,
        );

      fileSystem.file(
          '${rootDirectory.absolute.path}/test_entitlement/without_entitlements.txt',
        )
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '''file_d
file_e''',
          mode: FileMode.append,
          encoding: utf8,
        );

      fileSystem.file(
          '${rootDirectory.absolute.path}/test_entitlement/unsigned_binaries.txt',
        )
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '''file_f
file_g''',
          mode: FileMode.append,
          encoding: utf8,
        );
      final fileWithEntitlements = await codesignVisitor.parseCodesignConfig(
        fileSystem.directory('${rootDirectory.absolute.path}/test_entitlement'),
        cs.CodesignType.withEntitlements,
      );
      final fileWithoutEntitlements = await codesignVisitor.parseCodesignConfig(
        fileSystem.directory('${rootDirectory.absolute.path}/test_entitlement'),
        cs.CodesignType.withoutEntitlements,
      );
      final fileUnsigned = await codesignVisitor.parseCodesignConfig(
        fileSystem.directory('${rootDirectory.absolute.path}/test_entitlement'),
        cs.CodesignType.unsigned,
      );
      expect(fileWithEntitlements.length, 3);
      expect(
        fileWithEntitlements,
        containsAll(<String>['file_a', 'file_b', 'file_c']),
      );
      expect(fileWithoutEntitlements.length, 2);
      expect(
        fileWithoutEntitlements,
        containsAll(<String>['file_d', 'file_e']),
      );

      expect(fileUnsigned.length, 2);
      expect(fileUnsigned, containsAll(<String>['file_f', 'file_g']));
    });

    test('log warnings when configuration file is missing', () async {
      fileSystem.file(
          '${rootDirectory.absolute.path}/test_entitlement_2/entitlements.txt',
        )
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '''file_a
file_b
file_c''',
          mode: FileMode.append,
          encoding: utf8,
        );

      final fileWithEntitlements = await codesignVisitor.parseCodesignConfig(
        fileSystem.directory(
          '${rootDirectory.absolute.path}/test_entitlement_2',
        ),
        cs.CodesignType.withEntitlements,
      );
      expect(fileWithEntitlements.length, 3);
      expect(
        fileWithEntitlements,
        containsAll(<String>['file_a', 'file_b', 'file_c']),
      );
      await codesignVisitor.parseCodesignConfig(
        fileSystem.directory(
          '${rootDirectory.absolute.path}/test_entitlement_2',
        ),
        cs.CodesignType.withoutEntitlements,
      );
      final messages = records
          .where((LogRecord record) => record.level == Level.WARNING)
          .map((LogRecord record) => record.message)
          .toList();
      expect(
        messages,
        contains(
          '${rootDirectory.absolute.path}/test_entitlement_2/without_entitlements.txt not found. '
          'by default, system will assume there is no without_entitlements.txt file. '
          'As a result, no binary will be codesigned. '
          'if this is not intended, please provide them along with the engine artifacts.',
        ),
      );
    });
  });

  group('notarization tests: ', () {
    setUp(() {
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        retryOptions: const RetryOptions(
          maxAttempts: 3,
          delayFactor: Duration.zero,
        ),
      );
      codesignVisitor.directoriesVisited.clear();
      codesignVisitor.appSpecificPassword = fakePassword;
      codesignVisitor.codesignAppstoreId = fakeAppleID;
      codesignVisitor.codesignTeamId = fakeTeamID;
      codesignVisitor.redactPasswords();
    });

    test('successful notarization check returns true', () async {
      processManager.addCommands(<FakeCommand>[
        const FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'info',
            uuid,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
          ],
          stdout: '''createdDate: 2021-04-29T01:38:09.498Z
id: 2efe2717-52ef-43a5-96dc-0797e4ca1041
name: OvernightTextEditor_11.6.8.zip
status: Accepted''',
        ),
      ]);

      expect(codesignVisitor.checkNotaryJobFinished(uuid), true);
    });

    test('wrong format (such as altool) check throws exception', () async {
      processManager.addCommands(<FakeCommand>[
        const FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'info',
            uuid,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
          ],
          stdout: '''RequestUUID: 2EFE2717-52EF-43A5-96DC-0797E4CA1041
Date: 2021-07-02 20:32:01 +0000
Status: invalid
LogFileURL: https://osxapps.itunes.apple.com/...
Status Code: 2
Status Message: Package Invalid''',
        ),
      ]);

      expect(
        () => codesignVisitor.checkNotaryJobFinished(uuid),
        throwsA(isA<CodesignException>()),
      );
    });

    test('retryable failure throws exception with isRetryable=true', () async {
      processManager.addCommands(<FakeCommand>[
        const FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'info',
            uuid,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
          ],
          stdout: '''Error: HTTP status code: 500. Internal Server Error

Request ID: H3P576FAF6RI2OUED27ZGPMFMQ.0.0
 Please try again at a later time.''',
        ),
      ]);

      expect(
        () => codesignVisitor.checkNotaryJobFinished(uuid),
        throwsA(
          isA<CodesignException>().having(
            (e) => e.isRetryable,
            'isRetryable',
            true,
          ),
        ),
      );
    });

    test('in progress notarization check returns false', () async {
      processManager.addCommands(<FakeCommand>[
        const FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'info',
            uuid,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
          ],
          stdout: '''createdDate: 2021-04-29T01:38:09.498Z
id: 2efe2717-52ef-43a5-96dc-0797e4ca1041
name: OvernightTextEditor_11.6.8.zip
status: In Progress''',
        ),
      ]);

      expect(codesignVisitor.checkNotaryJobFinished(uuid), false);
    });

    test('invalid status check throws exception', () async {
      processManager.addCommands(<FakeCommand>[
        const FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'info',
            uuid,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
          ],
          stdout: '''createdDate: 2021-04-29T01:38:09.498Z
id: 2efe2717-52ef-43a5-96dc-0797e4ca1041
name: OvernightTextEditor_11.6.8.zip
status: Invalid''',
        ),
      ]);

      expect(
        () => codesignVisitor.checkNotaryJobFinished(uuid),
        throwsA(isA<CodesignException>()),
      );
    });

    test('upload notary retries upon failure', () async {
      fileSystem.file('${rootDirectory.absolute.path}/temp').createSync();
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'submit',
            '${rootDirectory.absolute.path}/temp',
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
            '--verbose',
          ],
          stdout: '''Error uploading file.
 Id: something that causes failure
 path: /Users/flutter/Desktop/OvernightTextEditor_11.6.8.zip''',
        ),
        FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'submit',
            '${rootDirectory.absolute.path}/temp',
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
            '--verbose',
          ],
          stdout: '''Successfully uploaded file.
 id: 2efe2717-52ef-43a5-96dc-0797e4ca1041
 RequestUUID: 2EFE2717-52EF-43A5-96DC-0797E4CA1041
 path: /Users/flutter/Desktop/OvernightTextEditor_11.6.8.zip''',
        ),
      ]);

      final uuid = await codesignVisitor.uploadZipToNotary(
        fileSystem.file('${rootDirectory.absolute.path}/temp'),
      );
      expect(uuid, '2efe2717-52ef-43a5-96dc-0797e4ca1041');
      final messages = records
          .where((LogRecord record) => record.level == Level.WARNING)
          .map((LogRecord record) => record.message)
          .toList();
      expect(messages, contains('Failed to upload to the notary service'));
    });

    test('upload notary throws exception if exit code is unnormal', () async {
      fileSystem.file('${rootDirectory.absolute.path}/temp').createSync();
      for (var i = 0; i < 3; i++) {
        processManager.addCommands(<FakeCommand>[
          FakeCommand(
            command: <String>[
              'xcrun',
              'notarytool',
              'submit',
              '${rootDirectory.absolute.path}/temp',
              '--apple-id',
              fakeAppleID,
              '--password',
              fakePassword,
              '--team-id',
              fakeTeamID,
              '--verbose',
            ],
            stdout: '''Error uploading file.
 Id: something that causes failure
 path: /Users/flutter/Desktop/OvernightTextEditor_11.6.8.zip''',
            exitCode: 1,
          ),
        ]);
      }
      expect(
        () async => codesignVisitor.uploadZipToNotary(
          fileSystem.file('${rootDirectory.absolute.path}/temp'),
        ),
        throwsA(isA<CodesignException>()),
      );
    });

    test('upload notary throws exception after 3 default tries', () async {
      fileSystem.file('${rootDirectory.absolute.path}/temp').createSync();
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'submit',
            '${rootDirectory.absolute.path}/temp',
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
            '--verbose',
          ],
          stdout: '''Error uploading file.
 Id: something that causes failure
 path: /Users/flutter/Desktop/OvernightTextEditor_11.6.8.zip''',
        ),
        FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'submit',
            '${rootDirectory.absolute.path}/temp',
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
            '--verbose',
          ],
          stdout: '''Error uploading file.
 Id: something that causes failure
 path: /Users/flutter/Desktop/OvernightTextEditor_11.6.8.zip''',
        ),
        FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'submit',
            '${rootDirectory.absolute.path}/temp',
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
            '--verbose',
          ],
          stdout: '''Error uploading file.
 Id: something that causes failure
 path: /Users/flutter/Desktop/OvernightTextEditor_11.6.8.zip''',
        ),
      ]);

      expect(
        () => codesignVisitor.uploadZipToNotary(
          fileSystem.file('${rootDirectory.absolute.path}/temp'),
        ),
        throwsA(isA<CodesignException>()),
      );
      final messages = records
          .map((LogRecord record) => record.message)
          .toList();
      expect(messages, contains('Failed to upload to the notary service'));
    });
  });

  group('support optional switches and dryrun :', () {
    setUp(() {
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        notarizationTimerDuration: Duration.zero,
        retryOptions: const RetryOptions(maxAttempts: 0),
      );
      codesignVisitor.directoriesVisited.clear();
      codesignVisitor.appSpecificPassword = fakePassword;
      codesignVisitor.codesignAppstoreId = fakeAppleID;
      codesignVisitor.codesignTeamId = fakeTeamID;
      fileSystem.file(codesignAppstoreIDFilePath)
        ..createSync(recursive: true)
        ..writeAsStringSync(fakeAppleID);
      fileSystem.file(codesignTeamIDFilePath)
        ..createSync(recursive: true)
        ..writeAsStringSync(fakeTeamID);
      fileSystem.file(appSpecificPasswordFilePath)
        ..createSync(recursive: true)
        ..writeAsStringSync(fakePassword);
    });

    test('codesign optional switches artifacts when dryrun is true', () async {
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'unzip',
            codesignVisitor.inputZipPath,
            '-d',
            '${rootDirectory.absolute.path}/single_artifact',
          ],
          onRun: () => fileSystem
            ..file(
              '${rootDirectory.path}/single_artifact/entitlements.txt',
            ).createSync(recursive: true)
            ..file(
              '${rootDirectory.path}/single_artifact/without_entitlements.txt',
            ).createSync(recursive: true),
        ),
        FakeCommand(
          command: <String>[
            'zip',
            '--symlinks',
            '--recurse-paths',
            codesignVisitor.outputZipPath,
            '.',
            '--include',
            '*',
          ],
        ),
        FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'submit',
            codesignVisitor.outputZipPath,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
            '--verbose',
          ],
          stdout: 'id: $uuid',
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'info',
            uuid,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
          ],
          stdout: 'status: Accepted',
        ),
      ]);
      await codesignVisitor.validateAll();
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toList();
      expect(
        messages,
        contains(
          'code signing dry run has completed, this is a quick sanity check without '
          'going through the notary service. To run the full codesign process, use --no-dryrun flag.',
        ),
      );
    });

    test('upload optional switch artifacts when dryrun is false', () async {
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            'unzip',
            codesignVisitor.inputZipPath,
            '-d',
            '${rootDirectory.absolute.path}/single_artifact',
          ],
          onRun: () => fileSystem
            ..file(
              '${rootDirectory.path}/single_artifact/entitlements.txt',
            ).createSync(recursive: true)
            ..file(
              '${rootDirectory.path}/single_artifact/without_entitlements.txt',
            ).createSync(recursive: true),
        ),
        FakeCommand(
          command: <String>[
            'zip',
            '--symlinks',
            '--recurse-paths',
            codesignVisitor.outputZipPath,
            '.',
            '--include',
            '*',
          ],
        ),
        FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'submit',
            codesignVisitor.outputZipPath,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
            '--verbose',
          ],
          stdout: 'id: $uuid',
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'notarytool',
            'info',
            uuid,
            '--apple-id',
            fakeAppleID,
            '--password',
            fakePassword,
            '--team-id',
            fakeTeamID,
          ],
          stdout: 'status: Accepted',
        ),
      ]);
      codesignVisitor = cs.FileCodesignVisitor(
        codesignCertName: randomString,
        inputZipPath: inputZipPath,
        outputZipPath: outputZipPath,
        fileSystem: fileSystem,
        appSpecificPasswordFilePath: appSpecificPasswordFilePath,
        codesignAppstoreIDFilePath: codesignAppstoreIDFilePath,
        codesignTeamIDFilePath: codesignTeamIDFilePath,
        processManager: processManager,
        rootDirectory: rootDirectory,
        notarizationTimerDuration: Duration.zero,
        retryOptions: const RetryOptions(maxAttempts: 0),
        dryrun: false,
      );
      codesignVisitor.appSpecificPassword = fakePassword;
      codesignVisitor.codesignAppstoreId = fakeAppleID;
      codesignVisitor.codesignTeamId = fakeTeamID;
      codesignVisitor.directoriesVisited.clear();
      await codesignVisitor.validateAll();
      final messages = records
          .where((LogRecord record) => record.level == Level.INFO)
          .map((LogRecord record) => record.message)
          .toSet();
      expect(
        messages,
        contains(
          'Codesign completed. Codesigned zip is located at ${codesignVisitor.outputZipPath}. '
          'If you have uploaded the artifacts back to google cloud storage, please delete'
          ' the folder ${codesignVisitor.outputZipPath} and ${codesignVisitor.inputZipPath}.',
        ),
      );
      expect(
        messages,
        isNot(
          contains(
            'code signing dry run has completed, this is a quick sanity check without '
            'going through the notary service. To run the full codesign process, use --no-dryrun flag.',
          ),
        ),
      );
    });
  });
}

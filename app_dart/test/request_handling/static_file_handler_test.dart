// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert' show latin1, utf8;
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:cocoon_service/src/request_handling/http_io.dart';
import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:http_parser/http_parser.dart';
import 'package:test/test.dart';

import '../src/request_handling/request_handler_tester.dart';

/// Matches an `ETag` as [StaticFileHandler] makes them.
final isEntityTag = matches(RegExp(r'^"[0-9a-f]{32}"$'));

void main() {
  useTestLoggerPerTest();

  group('StaticFileHandler', () {
    late RequestHandlerTester tester;
    late FileSystem fs;

    final config = FakeConfig();

    const indexFileName = 'index.html';
    const indexFileContent = 'some html';
    const dartMapFileName = 'main.dart.js.map';
    const assetManifestSmcbin = 'AssetManifest.smcbin';

    setUp(() {
      tester = RequestHandlerTester();
      fs = MemoryFileSystem();
      fs.file('build/web/$indexFileName').createSync(recursive: true);
      fs.file('build/web/$indexFileName').writeAsStringSync(indexFileContent);
      fs
          .file('build/web/$assetManifestSmcbin')
          .writeAsStringSync(assetManifestSmcbin);
      fs.file('build/web/$dartMapFileName').writeAsStringSync('[{}]');
    });

    Future<String> decodeHandlerBody(Response body) {
      return utf8.decoder.bind(body.body as Stream<List<int>>).first;
    }

    test('returns 404 response when file does not exist', () async {
      final staticFileHandler = StaticFileHandler(
        'i do not exist as a file',
        config: config,
        fs: fs,
      );

      expect(
        tester.get(staticFileHandler),
        throwsA(const TypeMatcher<NotFoundException>()),
      );
    });

    test('returns body when file does exist', () async {
      final staticFileHandler = StaticFileHandler(
        '/$indexFileName',
        config: config,
        fs: fs,
      );

      final body = await tester.get(staticFileHandler);
      expect(body, isNotNull);
      final response = await decodeHandlerBody(body);
      expect(response, indexFileContent);
    });

    test('DartMap file does not raise exception', () async {
      final staticFileHandler = StaticFileHandler(
        '/$dartMapFileName',
        config: config,
        fs: fs,
      );

      final body = await tester.get(staticFileHandler);
      expect(body, isNotNull);
      final response = await decodeHandlerBody(body);
      expect(response, '[{}]');
    });

    test('smcbin file extension is handled correctly', () async {
      final staticFileHandler = StaticFileHandler(
        '/$assetManifestSmcbin',
        config: config,
        fs: fs,
      );

      final body = await tester.get(staticFileHandler);
      expect(body, isNotNull);
      final response = await decodeHandlerBody(body);
      expect(response, assetManifestSmcbin);
    });

    test('No extension files default to plain text', () async {
      fs.file('build/web/NOTICE').writeAsStringSync('abc');
      final staticFileHandler = StaticFileHandler(
        '/NOTICE',
        config: config,
        fs: fs,
      );

      final body = await tester.get(staticFileHandler);
      expect(body, isNotNull);
      final response = await decodeHandlerBody(body);
      expect(response, 'abc');
      expect(body.contentType, isNotNull);
      expect(body.contentType!.mimeType, 'text/plain');
    });

    test('Unknown extensions do not throw', () async {
      fs.file('build/web/shader.frag').writeAsStringSync('abc');
      final staticFileHandler = StaticFileHandler(
        '/shader.frag',
        config: config,
        fs: fs,
      );

      final body = await tester.get(staticFileHandler);
      expect(body, isNotNull);
      final response = await decodeHandlerBody(body);
      expect(response, 'abc');
      expect(body.contentType, isNotNull);
      expect(body.contentType!.mimeType, 'application/octet-stream');
    });

    test('Basename overrides', () async {
      fs.file('build/web/apple-app-site-association').writeAsStringSync('abc');
      final staticFileHandler = StaticFileHandler(
        '/apple-app-site-association',
        config: config,
        fs: fs,
      );

      final body = await tester.get(staticFileHandler);
      expect(body, isNotNull);
      final response = await decodeHandlerBody(body);
      expect(response, 'abc');
      expect(body.contentType, isNotNull);
      expect(body.contentType!.mimeType, 'application/json');
    });

    group('caching', () {
      const mainJs = 'main.dart.js';
      const mainJsContent = 'console.log("the dashboard");';

      setUp(() {
        // This file system's clock moves on every time it is read, so that
        // files written one after the other have different modification times.
        fs = MemoryFileSystem.test();
        fs.file('build/web/$mainJs')
          ..createSync(recursive: true)
          ..writeAsStringSync(mainJsContent);
      });

      Future<Response> getFile(
        String name, {
        Map<String, String> headers = const {},
      }) {
        tester = RequestHandlerTester();
        headers.forEach(tester.request.headers.set);
        return tester.get(StaticFileHandler('/$name', config: config, fs: fs));
      }

      Future<void> expectNotModified(Response response) async {
        expect(response.statusCode, HttpStatus.notModified);
        expect(await response.body.toList(), isEmpty);
      }

      Future<void> expectFile(Response response, String content) async {
        expect(response.statusCode, HttpStatus.ok);
        expect(await decodeHandlerBody(response), content);
      }

      test('responses can be stored but must be revalidated', () async {
        final response = await getFile(mainJs);

        await expectFile(response, mainJsContent);
        expect(response.headers[HttpHeaders.cacheControlHeader], 'no-cache');
        expect(response.headers[HttpHeaders.etagHeader], isEntityTag);
        expect(
          parseHttpDate(response.headers[HttpHeaders.lastModifiedHeader]!),
          // HTTP dates are in whole seconds.
          DateTime.fromMillisecondsSinceEpoch(
            fs
                    .file('build/web/$mainJs')
                    .statSync()
                    .modified
                    .millisecondsSinceEpoch ~/
                1000 *
                1000,
            isUtc: true,
          ),
        );
      });

      test('ETag identifies the contents of the file', () async {
        fs.file('build/web/copy.js').writeAsStringSync(mainJsContent);
        fs
            .file('build/web/other.js')
            .writeAsStringSync(
              // Same length, to make sure it is not just the size that counts.
              mainJsContent.replaceFirst('the', 'thy'),
            );

        final etag = (await getFile(mainJs)).headers[HttpHeaders.etagHeader];
        expect(
          (await getFile('copy.js')).headers[HttpHeaders.etagHeader],
          etag,
        );
        expect(
          (await getFile('other.js')).headers[HttpHeaders.etagHeader],
          isNot(etag),
        );
      });

      test('ETag survives the file being written again unchanged', () async {
        // What a deployment without changes to the dashboard does.
        final before = await getFile(mainJs);
        fs.file('build/web/$mainJs').writeAsStringSync(mainJsContent);
        final after = await getFile(mainJs);

        expect(
          after.headers[HttpHeaders.lastModifiedHeader],
          isNot(before.headers[HttpHeaders.lastModifiedHeader]),
        );
        expect(
          after.headers[HttpHeaders.etagHeader],
          before.headers[HttpHeaders.etagHeader],
        );
      });

      test('ETag changes when the file changes', () async {
        final before = await getFile(mainJs);
        const newContent = 'console.log("thy dashboard");';
        expect(newContent, hasLength(mainJsContent.length));
        fs.file('build/web/$mainJs').writeAsStringSync(newContent);
        final after = await getFile(mainJs);

        await expectFile(after, newContent);
        expect(
          after.headers[HttpHeaders.etagHeader],
          isNot(before.headers[HttpHeaders.etagHeader]),
        );
      });

      test('304 when If-None-Match has the current ETag', () async {
        final first = await getFile(mainJs);
        final etag = first.headers[HttpHeaders.etagHeader]!;

        for (final ifNoneMatch in [
          etag,
          // As rewritten by a proxy that compressed the response.
          'W/$etag',
          '"something-else", $etag',
          '"something-else",W/$etag',
          '*',
        ]) {
          final response = await getFile(
            mainJs,
            headers: {HttpHeaders.ifNoneMatchHeader: ifNoneMatch},
          );
          await expectNotModified(response);
          // A 304 repeats the headers that describe the file.
          expect(response.headers, first.headers, reason: ifNoneMatch);
          expect(response.contentType!.mimeType, 'text/javascript');
        }
      });

      test('serves the file when If-None-Match has another ETag', () async {
        final etag = (await getFile(mainJs)).headers[HttpHeaders.etagHeader]!;
        fs.file('build/web/$mainJs').writeAsStringSync('console.log("v2");');

        for (final ifNoneMatch in [etag, 'W/$etag', '"a", "b"', '']) {
          final response = await getFile(
            mainJs,
            headers: {HttpHeaders.ifNoneMatchHeader: ifNoneMatch},
          );
          await expectFile(response, 'console.log("v2");');
        }
      });

      test('304 when not modified since If-Modified-Since', () async {
        final lastModified = (await getFile(
          mainJs,
        )).headers[HttpHeaders.lastModifiedHeader]!;
        final later = formatHttpDate(
          parseHttpDate(lastModified).add(const Duration(days: 1)),
        );

        for (final ifModifiedSince in [lastModified, later]) {
          await expectNotModified(
            await getFile(
              mainJs,
              headers: {HttpHeaders.ifModifiedSinceHeader: ifModifiedSince},
            ),
          );
        }
      });

      test('serves the file when modified after If-Modified-Since', () async {
        final lastModified = (await getFile(
          mainJs,
        )).headers[HttpHeaders.lastModifiedHeader]!;
        final earlier = formatHttpDate(
          parseHttpDate(lastModified).subtract(const Duration(seconds: 1)),
        );

        for (final ifModifiedSince in [earlier, 'yesterday']) {
          await expectFile(
            await getFile(
              mainJs,
              headers: {HttpHeaders.ifModifiedSinceHeader: ifModifiedSince},
            ),
            mainJsContent,
          );
        }
      });

      test('If-None-Match takes precedence over If-Modified-Since', () async {
        final first = await getFile(mainJs);

        await expectFile(
          await getFile(
            mainJs,
            headers: {
              HttpHeaders.ifNoneMatchHeader: '"an-older-version"',
              HttpHeaders.ifModifiedSinceHeader:
                  first.headers[HttpHeaders.lastModifiedHeader]!,
            },
          ),
          mainJsContent,
        );
      });

      test('a missing file is still not found', () async {
        expect(
          getFile('nope.js', headers: {HttpHeaders.ifNoneMatchHeader: '*'}),
          throwsA(const TypeMatcher<NotFoundException>()),
        );
      });

      test('304 for its own Last-Modified when the file changed between two '
          'seconds', () async {
        // Dates in HTTP are in whole seconds. Modification times are not.
        fs
            .file('build/web/$mainJs')
            .setLastModifiedSync(DateTime.utc(2026, 1, 1, 12, 0, 0, 500));

        final lastModified = (await getFile(
          mainJs,
        )).headers[HttpHeaders.lastModifiedHeader]!;
        expect(lastModified, 'Thu, 01 Jan 2026 12:00:00 GMT');

        await expectNotModified(
          await getFile(
            mainJs,
            headers: {HttpHeaders.ifModifiedSinceHeader: lastModified},
          ),
        );
      });

      test('ETag changes when the file changes size but not modification '
          'time', () async {
        final file = fs.file('build/web/$mainJs');
        final before = await getFile(mainJs);
        final modified = file.statSync().modified;
        file.writeAsStringSync('$mainJsContent // and more');
        file.setLastModifiedSync(modified);
        final after = await getFile(mainJs);

        expect(
          after.headers[HttpHeaders.lastModifiedHeader],
          before.headers[HttpHeaders.lastModifiedHeader],
        );
        expect(
          after.headers[HttpHeaders.etagHeader],
          isNot(before.headers[HttpHeaders.etagHeader]),
        );
      });

      test('W/* in If-None-Match is not a wildcard', () async {
        // `*` stands for whatever the file is now. A weak tag is `W/` and a
        // tag in quotes; `W/*` is neither.
        await expectFile(
          await getFile(
            mainJs,
            headers: {HttpHeaders.ifNoneMatchHeader: 'W/*'},
          ),
          mainJsContent,
        );
      });

      group('hashes the file', () {
        /// How many times main.dart.js was opened. Hashing it opens it once,
        /// and so does a response with the file in it, so these tests ask
        /// with [ifAny], which is answered without the file.
        late int opens;

        /// How many times main.dart.js was read whole.
        late int wholeReads;

        /// Makes the next attempt to open main.dart.js fail when set.
        Object? openError;

        const ifAny = {HttpHeaders.ifNoneMatchHeader: '*'};

        setUp(() {
          opens = 0;
          wholeReads = 0;
          openError = null;
          fs = MemoryFileSystem.test(
            opHandle: (String path, FileSystemOp operation) {
              if (!path.endsWith(mainJs)) {
                return;
              }
              if (operation == FileSystemOp.read) {
                wholeReads++;
              }
              if (operation == FileSystemOp.open) {
                opens++;
                if (openError case final error?) {
                  openError = null;
                  throw error;
                }
              }
            },
          );
          fs.file('build/web/nested/$mainJs')
            ..createSync(recursive: true)
            ..writeAsStringSync(mainJsContent);
          fs.file('build/web/$mainJs').writeAsStringSync(mainJsContent);
        });

        test('as it reads it, never reading it whole', () async {
          await expectFile(await getFile(mainJs), mainJsContent);

          expect(wholeReads, 0);
          // Once to hash it and once to send it.
          expect(opens, 2);
        });

        test('once for requests that arrive together', () async {
          final responses = await [
            for (var i = 0; i < 5; i++) getFile(mainJs, headers: ifAny),
          ].wait;

          expect(opens, 1);
          final etags = {
            for (final response in responses)
              response.headers[HttpHeaders.etagHeader],
          };
          expect(etags, hasLength(1));
          expect(etags.single, isEntityTag);
          for (final response in responses) {
            await expectNotModified(response);
          }

          // And not again for the requests after those.
          await getFile(mainJs, headers: ifAny);
          expect(opens, 1);
        });

        test('once however the path to it is spelled', () async {
          final etags = <String?>{};
          for (final path in [
            'nested/$mainJs',
            'nested//$mainJs',
            'nested///$mainJs',
            'nested/./$mainJs',
            './nested/$mainJs',
          ]) {
            final response = await getFile(path, headers: ifAny);
            await expectNotModified(response);
            etags.add(response.headers[HttpHeaders.etagHeader]);
          }

          expect(opens, 1);
          expect(etags.single, isEntityTag);
        });

        test('again after it could not be read', () async {
          openError = const FileSystemException('The disk is on fire');
          final failed = [
            for (var i = 0; i < 3; i++) getFile(mainJs, headers: ifAny),
          ];
          for (final response in failed) {
            await expectLater(response, throwsA(isA<FileSystemException>()));
          }
          expect(opens, 1);

          final response = await getFile(mainJs, headers: ifAny);
          await expectNotModified(response);
          expect(response.headers[HttpHeaders.etagHeader], isEntityTag);
          expect(opens, 2);
        });

        test('and keeps the hash of a newer file when hashing the one before '
            'it fails', () async {
          final memory = fs;
          final held = _HeldReadFileSystem(memory);
          fs = held;

          // The first request starts hashing the file, and is kept waiting.
          final reading = StreamController<List<int>>();
          held.nextRead = reading.stream;
          final first = getFile(mainJs, headers: ifAny);

          // Meanwhile the file is replaced, and a second request hashes the
          // new one.
          memory.file('build/web/$mainJs').writeAsStringSync('// v2');
          final second = await getFile(mainJs, headers: ifAny);
          expect(opens, 1);

          // Only now does reading the old one fail.
          final failure = expectLater(
            first,
            throwsA(isA<FileSystemException>()),
          );
          reading.addError(const FileSystemException('The disk is on fire'));
          await reading.close();
          await failure;

          final third = await getFile(mainJs, headers: ifAny);
          expect(
            third.headers[HttpHeaders.etagHeader],
            second.headers[HttpHeaders.etagHeader],
          );
          expect(opens, 1);
        });
      });
    });

    group('over HTTP', () {
      // RequestHandlerTester calls the handler's `get`. These tests go the
      // way a request really goes: through dart:io's reading of the request,
      // RequestHandler.service, and what dart:io then puts on the wire.

      const mainJs = 'main.dart.js';
      const mainJsContent = 'console.log("the dashboard");';

      late io.HttpServer server;

      /// How many times a file was opened: once each time it is hashed, and
      /// once for each response that has the file in it.
      late int opens;

      setUp(() async {
        opens = 0;
        fs = MemoryFileSystem.test(
          opHandle: (String path, FileSystemOp operation) {
            if (operation == FileSystemOp.open) {
              opens++;
            }
          },
        );
        fs.file('build/web/nested/$mainJs')
          ..createSync(recursive: true)
          ..writeAsStringSync(mainJsContent);
        fs.file('build/web/$mainJs').writeAsStringSync(mainJsContent);

        server = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
        server.listen((io.HttpRequest request) {
          unawaited(
            StaticFileHandler(
              request.uri.path,
              config: config,
              fs: fs,
            ).service(request.toRequest()),
          );
        });
      });

      tearDown(() async {
        await server.close(force: true);
      });

      /// Sends [requests], each a path and the lines of its headers, one
      /// after the other on one connection, and returns everything the
      /// server sent back. The last request asks for the connection to be
      /// closed.
      Future<String> exchange(
        List<(String path, List<String> headers)> requests,
      ) async {
        final socket = await io.Socket.connect(server.address, server.port);
        for (final (index, (path, headers)) in requests.indexed) {
          socket.write(
            [
              'GET $path HTTP/1.1',
              'Host: localhost',
              ...headers,
              if (index == requests.length - 1) 'Connection: close',
              '',
              '',
            ].join('\r\n'),
          );
        }
        await socket.flush();
        final received = await socket.fold(
          BytesBuilder(),
          (builder, chunk) => builder..add(chunk),
        );
        socket.destroy();
        return latin1.decode(received.takeBytes());
      }

      /// The `ETag` of the first response in [answer].
      String etagOf(String answer) {
        return RegExp(
          r'^etag: (.*)\r$',
          multiLine: true,
          caseSensitive: false,
        ).firstMatch(answer)!.group(1)!;
      }

      test('serves the file', () async {
        final answer = await exchange([('/$mainJs', [])]);

        expect(answer, startsWith('HTTP/1.1 200 OK\r\n'));
        expect(
          answer.toLowerCase(),
          contains('\r\ncache-control: no-cache\r\n'),
        );
        expect(etagOf(answer), isEntityTag);
        expect(answer, contains(mainJsContent));
      });

      test('a 304 ends with its headers', () async {
        final etag = etagOf(await exchange([('/$mainJs', [])]));

        // The same connection goes on to be used for another request.
        final answer = await exchange([
          ('/$mainJs', ['If-None-Match: $etag']),
          ('/$mainJs', []),
        ]);

        expect(answer, startsWith('HTTP/1.1 304 Not Modified\r\n'));
        final endOfHeaders = answer.indexOf('\r\n\r\n') + 4;
        final headers = answer.substring(0, endOfHeaders).toLowerCase();
        expect(headers, contains('\r\netag: $etag\r\n'));
        // It has no body, so nothing may say that it has one, or how long.
        expect(headers, isNot(contains('transfer-encoding')));
        expect(headers, isNot(contains('content-length')));
        // And nothing comes between it and the next response.
        final next = answer.substring(endOfHeaders);
        expect(next, startsWith('HTTP/1.1 200 OK\r\n'));
        expect(next, contains(mainJsContent));
      });

      test('If-None-Match may come in more than one line', () async {
        final etag = etagOf(await exchange([('/$mainJs', [])]));

        expect(
          await exchange([
            ('/$mainJs', ['If-None-Match: "another"', 'If-None-Match: $etag']),
          ]),
          startsWith('HTTP/1.1 304 Not Modified\r\n'),
        );
        expect(
          await exchange([
            ('/$mainJs', ['If-None-Match: "another"', 'If-None-Match: "one"']),
          ]),
          startsWith('HTTP/1.1 200 OK\r\n'),
        );
      });

      test('hashes a file once however the path to it is spelled', () async {
        final etags = <String>{};
        for (final path in [
          '/nested/$mainJs',
          '/nested//$mainJs',
          '/nested///$mainJs',
        ]) {
          final answer = await exchange([
            (path, ['If-None-Match: *']),
          ]);
          expect(answer, startsWith('HTTP/1.1 304 Not Modified\r\n'));
          etags.add(etagOf(answer));
        }

        expect(etags, hasLength(1));
        // A 304 does not open the file, so this is the hashing alone.
        expect(opens, 1);
      });
    });
  });
}

/// A file system in which the test decides what the next read of a file
/// gives, and when.
final class _HeldReadFileSystem extends ForwardingFileSystem {
  _HeldReadFileSystem(super.delegate);

  /// What the next [File.openRead] returns, instead of the file.
  Stream<List<int>>? nextRead;

  @override
  File file(dynamic path) => _HeldReadFile(delegate.file(path), this);
}

final class _HeldReadFile extends ForwardingFileSystemEntity<File, io.File>
    with ForwardingFile {
  _HeldReadFile(this.delegate, this.fileSystem);

  @override
  final io.File delegate;

  @override
  final _HeldReadFileSystem fileSystem;

  @override
  File wrapFile(io.File delegate) => _HeldReadFile(delegate, fileSystem);

  @override
  Directory wrapDirectory(io.Directory delegate) =>
      fileSystem.directory(delegate.path);

  @override
  Link wrapLink(io.Link delegate) => fileSystem.link(delegate.path);

  @override
  Stream<List<int>> openRead([int? start, int? end]) {
    if (fileSystem.nextRead case final held?) {
      fileSystem.nextRead = null;
      return held;
    }
    return delegate.openRead(start, end);
  }
}

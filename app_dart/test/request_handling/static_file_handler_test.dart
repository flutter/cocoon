// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert' show utf8;

import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/cocoon_service.dart';
import 'package:cocoon_service/src/request_handling/exceptions.dart';
import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:http_parser/http_parser.dart';
import 'package:test/test.dart';

import '../src/request_handling/request_handler_tester.dart';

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
        expect(
          response.headers[HttpHeaders.etagHeader],
          matches(RegExp(r'^"[0-9a-f]{32}"$')),
        );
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

      group('reads the file to compute its ETag', () {
        /// How many times the contents of main.dart.js were read whole,
        /// which is how the handler computes the tag. (Serving the file
        /// opens it instead.)
        late int reads;

        /// Makes the next read fail when set.
        Object? readError;

        setUp(() {
          reads = 0;
          readError = null;
          fs = MemoryFileSystem.test(
            opHandle: (String path, FileSystemOp operation) {
              if (operation == FileSystemOp.read && path.endsWith(mainJs)) {
                reads++;
                if (readError case final error?) {
                  readError = null;
                  throw error;
                }
              }
            },
          );
          fs.file('build/web/$mainJs')
            ..createSync(recursive: true)
            ..writeAsStringSync(mainJsContent);
        });

        test('once for requests that arrive together', () async {
          final responses = await Future.wait([
            for (var i = 0; i < 5; i++) getFile(mainJs),
          ]);

          expect(reads, 1);
          final etags = {
            for (final response in responses)
              response.headers[HttpHeaders.etagHeader],
          };
          expect(etags, hasLength(1));
          expect(etags.single, matches(RegExp(r'^"[0-9a-f]{32}"$')));
          for (final response in responses) {
            await expectFile(response, mainJsContent);
          }

          // And not again for the requests after those.
          await getFile(mainJs);
          expect(reads, 1);
        });

        test('again after it could not be read', () async {
          readError = const FileSystemException('The disk is on fire');
          final failed = [for (var i = 0; i < 3; i++) getFile(mainJs)];
          for (final response in failed) {
            await expectLater(response, throwsA(isA<FileSystemException>()));
          }
          expect(reads, 1);

          final response = await getFile(mainJs);
          await expectFile(response, mainJsContent);
          expect(
            response.headers[HttpHeaders.etagHeader],
            matches(RegExp(r'^"[0-9a-f]{32}"$')),
          );
          expect(reads, 2);
        });
      });
    });
  });
}

// Copyright 2019 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:http_parser/http_parser.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as path;

import '../../cocoon_service.dart';
import 'exceptions.dart';

/// A class based on [RequestHandler] for serving static files.
///
/// Responses carry validators (`ETag` and `Last-Modified`) and requests that
/// present a validator that still matches are answered with
/// `304 Not Modified` and no body. Together with `Cache-Control: no-cache`
/// this lets browsers keep the files (the compiled dashboard is several
/// megabytes) and only download them again when they have actually changed,
/// while still noticing a new deployment the next time the page is loaded.
final class StaticFileHandler extends RequestHandler {
  /// Creates a new [StaticFileHandler].
  const StaticFileHandler(
    this.filePath, {
    required super.config,
    this.fs = const LocalFileSystem(),
  });

  /// The current [FileSystem] to retrieve files from.
  final FileSystem fs;

  /// The location of the static file to serve to the client.
  final String filePath;

  /// The `Cache-Control` of every file.
  ///
  /// `no-cache` allows the file to be stored, but requires checking with the
  /// server before each use. The files keep the same names from one
  /// deployment to the next (`main.dart.js`, for example), so anything that
  /// lets browsers use them without checking would leave people running a
  /// stale dashboard, or a mix of old and new files.
  static const String _cacheControl = 'no-cache';

  /// The entity tags computed so far, for each file system and file path.
  ///
  /// A new handler is created for every request, so this has to be static.
  static final Expando<Map<String, _EntityTag>> _entityTags =
      Expando<Map<String, _EntityTag>>();

  /// Services an HTTP GET Request for static files.
  @override
  Future<Response> get(Request request) async {
    /// The map of mimeTypes not found in [mime] package.
    const mimeTypeMap = {
      '.map': 'application/json',
      '': 'text/plain',
      '.smcbin': 'application/octet-stream',
    };

    const mimeFileMap = {'apple-app-site-association': 'application/json'};

    final resultPath = filePath == '/' ? '/index.html' : filePath;

    /// The file path in app_dart to the files to serve
    const basePath = 'build/web';
    final file = fs.file('$basePath$resultPath');
    if (file.existsSync()) {
      final mimeType =
          mimeFileMap[path.basename(file.path)] ??
          mimeTypeMap[path.extension(file.path)] ??
          lookupMimeType(resultPath) ??
          'application/octet-stream';
      final contentType = MediaType.parse(mimeType);

      final stat = file.statSync();
      final entityTag = await _entityTagFor(file, stat);
      final headers = <String, String>{
        HttpHeaders.cacheControlHeader: _cacheControl,
        HttpHeaders.etagHeader: entityTag,
        HttpHeaders.lastModifiedHeader: formatHttpDate(stat.modified),
      };
      if (_isNotModified(request, entityTag, stat.modified)) {
        return Response.stream(
          const Stream<Uint8List>.empty(),
          statusCode: HttpStatus.notModified,
          contentType: contentType,
          headers: headers,
        );
      }
      return Response.stream(
        file.openRead().cast<Uint8List>(),
        contentType: contentType,
        headers: headers,
      );
    } else {
      throw NotFoundException(resultPath);
    }
  }

  /// Returns the `ETag` of [file], whose current [stat] is given.
  ///
  /// The tag is derived from the contents of the file, so that a file that is
  /// deployed again without having changed keeps its tag (its modification
  /// time, on the other hand, is that of the build). Reading the whole file
  /// for each request would defeat the purpose, so the tag is remembered for
  /// as long as the size and modification time of the file stay the same.
  ///
  /// What is remembered is the computation, from the moment it starts.
  /// Requests that arrive while a file is being read and hashed wait for
  /// that one result instead of each doing the same again.
  Future<String> _entityTagFor(File file, FileStat stat) async {
    final tags = _entityTags[fs] ??= <String, _EntityTag>{};
    // The path is as the client spelled it, and `a//b` is `a/b` to the file
    // system. Go by what the path comes to, so that each file has one tag,
    // however many ways of spelling its path there are.
    final key = fs.path.normalize(file.path);
    final known = tags[key];
    if (known != null &&
        known.size == stat.size &&
        known.modified == stat.modified) {
      return known.value;
    }
    final tag = _EntityTag(_computeEntityTag(file), stat.size, stat.modified);
    tags[key] = tag;
    try {
      return await tag.value;
    } catch (_) {
      // A failure is not remembered: the next request reads the file again.
      if (identical(tags[key], tag)) {
        tags.remove(key);
      }
      rethrow;
    }
  }

  /// Hashes [file] as it is read, a block at a time.
  ///
  /// Reading the whole file and then hashing it in one go would keep the
  /// server from answering anybody for as long as the hashing takes, which
  /// for the compiled dashboard (several megabytes) is over a tenth of a
  /// second. This way other requests get their turn between blocks.
  static Future<String> _computeEntityTag(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return '"${digest.toString().substring(0, 32)}"';
  }

  /// Whether [request] is conditional on the file having changed, and it has
  /// not.
  ///
  /// As HTTP requires, `If-Modified-Since` is only considered when the request
  /// has no `If-None-Match`.
  static bool _isNotModified(
    Request request,
    String entityTag,
    DateTime modified,
  ) {
    final ifNoneMatch = request.header(HttpHeaders.ifNoneMatchHeader);
    if (ifNoneMatch != null) {
      // Proxies that compress a response on the way out mark its tag as weak;
      // it still identifies the same file.
      final weakTag = 'W/$entityTag';
      for (final part in ifNoneMatch.split(',')) {
        final tag = part.trim();
        if (tag == '*' || tag == entityTag || tag == weakTag) {
          return true;
        }
      }
      return false;
    }
    final ifModifiedSince = request.header(HttpHeaders.ifModifiedSinceHeader);
    if (ifModifiedSince != null) {
      final DateTime since;
      try {
        since = parseHttpDate(ifModifiedSince);
      } on FormatException {
        return false;
      }
      // HTTP dates do not have fractions of a second.
      final modifiedSeconds = modified.millisecondsSinceEpoch ~/ 1000;
      return modifiedSeconds <= since.millisecondsSinceEpoch ~/ 1000;
    }
    return false;
  }
}

/// The `ETag` of a file as of when it had a given size and modification time.
final class _EntityTag {
  const _EntityTag(this.value, this.size, this.modified);

  /// The tag, once it has been computed.
  final Future<String> value;
  final int size;
  final DateTime modified;
}

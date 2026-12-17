// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

/// Enough of a Redis server for what `RedisCacheService` asks of one.
///
/// It listens on a local port and speaks the Redis protocol, so a test that
/// points `CacheService.memorystoreUri` at it goes through the real client,
/// and several caches can share it as several servers share Redis. It knows
/// `GET`, `MGET`, `SET` (with `NX` and `PX`), `DEL`, `EXISTS`, and the script
/// that releases a lock.
final class FakeRedis {
  FakeRedis._(this._server) : port = _server.port {
    _server.listen(_serve);
  }

  static Future<FakeRedis> start() async {
    return FakeRedis._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
  }

  final ServerSocket _server;
  final _sockets = <Socket>{};
  final _values = <String, ({String value, DateTime? expires})>{};

  String get host => _server.address.address;
  final int port;

  /// The commands that were received: the name and the keys, not the values.
  final List<String> commands = [];

  /// Stops listening and closes every connection.
  Future<void> stop() async {
    await _server.close();
    for (final socket in _sockets) {
      socket.destroy();
    }
  }

  void _serve(Socket socket) {
    _sockets.add(socket);
    // What RedisCacheService sends is text: it sends values as base64.
    var pending = '';
    socket.listen((chunk) {
      pending += latin1.decode(chunk);
      while (true) {
        final command = _command(pending);
        if (command == null) {
          break;
        }
        final (arguments, rest) = command;
        pending = rest;
        socket.add(latin1.encode(_answer(arguments)));
      }
    }, onError: (Object _) {});
  }

  /// The arguments of the command at the start of [text] and what follows
  /// it, or `null` if the whole of the command has not arrived yet.
  ///
  /// A command is an array of bulk strings: `*<n>` and then, n times,
  /// `$<length>` and that many bytes, each of these ended by CR LF.
  static (List<String>, String)? _command(String text) {
    var offset = 0;
    int? number(String prefix) {
      final end = text.indexOf('\r\n', offset);
      if (end < 0) {
        return null;
      }
      final line = text.substring(offset, end);
      if (!line.startsWith(prefix)) {
        throw FormatException('Expected "$prefix"', line);
      }
      offset = end + 2;
      return int.parse(line.substring(1));
    }

    final count = number('*');
    if (count == null) {
      return null;
    }
    final arguments = <String>[];
    for (var i = 0; i < count; i++) {
      final length = number(r'$');
      if (length == null || offset + length + 2 > text.length) {
        return null;
      }
      arguments.add(text.substring(offset, offset + length));
      offset += length + 2;
    }
    return (arguments, text.substring(offset));
  }

  /// The value of [key], unless there is none or its time is up.
  String? _valueOf(String key) {
    final entry = _values[key];
    if (entry == null) {
      return null;
    }
    if (entry.expires case final expires?
        when !DateTime.now().isBefore(expires)) {
      _values.remove(key);
      return null;
    }
    return entry.value;
  }

  String _answer(List<String> arguments) {
    String bulk(String? value) {
      return value == null ? '\$-1\r\n' : '\$${value.length}\r\n$value\r\n';
    }

    switch (arguments) {
      case ['GET', final key]:
        commands.add('GET $key');
        return bulk(_valueOf(key));
      case ['MGET', ...final keys]:
        commands.add('MGET ${keys.join(' ')}');
        return '*${keys.length}\r\n${keys.map(_valueOf).map(bulk).join()}';
      case ['SET', final key, final value, ...final options]:
        commands.add('SET $key');
        if (options.contains('NX') && _valueOf(key) != null) {
          return bulk(null);
        }
        final px = options.indexOf('PX');
        _values[key] = (
          value: value,
          expires: px < 0
              ? null
              : DateTime.now().add(
                  Duration(milliseconds: int.parse(options[px + 1])),
                ),
        );
        return '+OK\r\n';
      case ['DEL', final key]:
        commands.add('DEL $key');
        return ':${_valueOf(key) != null && _values.remove(key) != null ? 1 : 0}\r\n';
      case ['EXISTS', final key]:
        commands.add('EXISTS $key');
        return ':${_valueOf(key) == null ? 0 : 1}\r\n';
      // The one script there is: it deletes a lock if it is still held by
      // whoever asks.
      case ['EVAL', final script, '1', final key, final token]
          when script.contains('redis.call("get", KEYS[1]) == ARGV[1]') &&
              script.contains('redis.call("del", KEYS[1])'):
        commands.add('EVAL $key');
        if (_valueOf(key) != token) {
          return ':0\r\n';
        }
        _values.remove(key);
        return ':1\r\n';
      default:
        return "-ERR unknown command '${arguments.firstOrNull}'\r\n";
    }
  }
}

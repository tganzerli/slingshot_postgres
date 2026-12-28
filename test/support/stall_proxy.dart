/// A TCP proxy between the pool and the server that can stop reading what
/// the client sends, so that a large statement never gets fully sent, refuse
/// new connections, so that a reconnect fails, hold them open without ever
/// answering, as an unreachable server does, or lose one query on the way.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

/// Runs in its own isolate: starting a pool connects synchronously and blocks
/// the caller's, which could not serve the connection at the same time.
final class StallProxy {
  StallProxy._(this.port, this._commands, this._isolate);

  /// The port it listens on, at 127.0.0.1.
  final int port;

  final SendPort _commands;
  final Isolate _isolate;

  /// Starts a proxy to the server that [connInfo] names, or returns null when
  /// it is not plain `key=value` pairs with a TCP `host` (a URI, a quoted
  /// value, a Unix socket, several hosts).
  static Future<StallProxy?> start(String connInfo) async {
    final options = <String, String>{};
    for (final pair in connInfo.trim().split(RegExp(r'\s+'))) {
      final parts = RegExp(r"^(\w+)=([^'\\]+)$").firstMatch(pair);
      if (parts == null) return null;
      options[parts[1]!] = parts[2]!;
    }
    final host = options['host'];
    final port = int.tryParse(options['port'] ?? '5432');
    if (host == null ||
        host.contains(RegExp('[/,]')) ||
        port == null ||
        options.containsKey('hostaddr')) {
      return null;
    }
    final ready = ReceivePort();
    final isolate = await Isolate.spawn(_serve, (ready.sendPort, host, port),
        onError: ready.sendPort);
    final first = await ready.first;
    if (first is! (int, SendPort)) {
      throw StateError('the proxy did not start: $first');
    }
    return StallProxy._(first.$1, first.$2, isolate);
  }

  /// Stops reading from the client on the connections open now. Later ones
  /// (a cancel request, a reconnect) go through.
  Future<void> stall() => _send('stall');

  /// Reads again; what was held goes to the server.
  Future<void> resume() => _send('resume');

  /// Refuses every later connection; the ones open now keep going.
  Future<void> refuse() => _send('refuse');

  /// Accepts every later connection and never answers it; the ones open now
  /// keep going.
  Future<void> hold() => _send('hold');

  /// Answers later connections again. The held ones stay unanswered.
  Future<void> forward() => _send('forward');

  /// Stops reading the open connections and holds the later ones: nothing
  /// the client sends gets an answer.
  Future<void> mute() async {
    await stall();
    await hold();
  }

  /// Drops the next simple-protocol query that contains [text].
  Future<void> swallow(String text) => _send('swallow', text);

  void close() => _isolate.kill(priority: Isolate.immediate);

  Future<void> _send(String command, [String text = '']) async {
    final done = ReceivePort();
    _commands.send((command, text, done.sendPort));
    await done.first;
  }

  static Future<void> _serve((SendPort, String, int) args) async {
    final (ready, host, port) = args;

    final fromClients = <StreamSubscription<Uint8List>>{};
    final stalled = <StreamSubscription<Uint8List>>{};

    final held = <Socket>[];
    var holding = false;
    String? lose;

    StreamSubscription<Uint8List> pipe(Socket from, Socket to,
        {bool isClient = false}) {
      // Either side may drop the connection at any time; that is what the
      // tests are about, so a write error only ends this pipe.
      to.done.then((_) {}, onError: (_) {});
      // close(), not destroy(): what is still queued must reach the server.
      return from.listen((data) {
        // 'Q' is the simple-protocol Query message.
        final text = lose;
        if (isClient &&
            text != null &&
            data.first == 0x51 &&
            String.fromCharCodes(data).contains(text)) {
          lose = null;
          return;
        }
        to.add(data);
      }, onError: (_) {
        from.destroy();
        to.destroy();
      }, onDone: () => to.close().ignore());
    }

    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    listener.listen((client) async {
      if (holding) {
        held.add(client); // never read, never answered
        return;
      }
      final Socket server;
      try {
        server = await Socket.connect(host, port);
      } on SocketException {
        client.destroy();
        return;
      }
      fromClients.add(pipe(client, server, isClient: true));
      pipe(server, client);
    });

    final commands = ReceivePort();
    commands.listen((message) async {
      final (command, text, done) = message as (String, String, SendPort);
      switch (command) {
        case 'refuse':
          await listener.close();
        case 'stall':
          for (final s in fromClients.difference(stalled)) {
            s.pause();
            stalled.add(s);
          }
        case 'resume':
          for (final s in stalled) {
            s.resume();
          }
          stalled.clear();
        case 'hold':
          holding = true;
        case 'forward':
          holding = false;
        case 'swallow':
          lose = text;
      }
      done.send(null);
    });
    ready.send((listener.port, commands.sendPort));
  }
}

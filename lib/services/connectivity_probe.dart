import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// The network probes behind the Diagnostics page (v1.4.8): the same checks the
/// external diag scripts ran, moved into the app as plain Dart socket tests so
/// no PowerShell is needed. Every probe is short (seconds) and classifies HOW a
/// path is blocked, not just that it is: DROP (silent) vs RESET (active DPI).

class ProbeOutcome {
  final bool ok;
  final String detail;
  final int? ms;

  const ProbeOutcome(this.ok, this.detail, [this.ms]);

  /// A path that answered, but only after rejecting the certificate (the
  /// handshake itself completed, so the network path is open).
  factory ProbeOutcome.certRejected(int ms) =>
      ProbeOutcome(true, 'OPEN (server answered; handshake not completed)', ms);

  factory ProbeOutcome.drop() => const ProbeOutcome(false, 'DROP (silent: no answer)');

  factory ProbeOutcome.reset() =>
      const ProbeOutcome(false, 'RESET (killed mid-handshake = active DPI)');

  factory ProbeOutcome.timeout(String what) => ProbeOutcome(false, 'TIMEOUT ($what)');

  factory ProbeOutcome.fail(String message) => ProbeOutcome(false, 'FAIL: $message');
}

class SpeedOutcome {
  final bool ok;
  final int? ttfbMs;
  final double mbps;
  final int bytes;
  final int? httpStatus;
  final String? error;

  const SpeedOutcome({
    required this.ok,
    this.ttfbMs,
    this.mbps = 0,
    this.bytes = 0,
    this.httpStatus,
    this.error,
  });
}

class ConnectivityProbe {
  /// IPv4 addresses of [host]; empty on failure.
  static Future<List<String>> dnsIps(String host) async {
    try {
      final list = await InternetAddress.lookup(
        host,
        type: InternetAddressType.IPv4,
      ).timeout(const Duration(seconds: 5));
      return list.map((a) => a.address).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Private / link-local / wildcard ranges = the mark of a poisoned answer.
  static bool isBogusIp(String ip) {
    final octets = ip.split('.').map(int.tryParse).toList();
    if (octets.length != 4 || octets.any((o) => o == null)) return false;
    final o = octets.cast<int>().toList();
    return o[0] == 10 ||
        (o[0] == 192 && o[1] == 168) ||
        (o[0] == 172 && o[1] >= 16 && o[1] <= 31) ||
        o[0] == 127 ||
        (o[0] == 169 && o[1] == 254) ||
        o[0] == 0;
  }

  /// Raw download speed straight to Cloudflare's edge (the ISP's baseline).
  static Future<SpeedOutcome> baselineSpeed() => _download(
        Uri.parse('https://speed.cloudflare.com/__down?bytes=10000000'),
        maxSeconds: 6,
      );

  /// End-to-end through the worker's own domain (any HTTP status still proves
  /// the path — a 4xx/5xx is the panel application replying, not the network).
  static Future<SpeedOutcome> workerPage(String host) =>
      _download(Uri.parse('https://$host/'), maxSeconds: 5);

  static Future<SpeedOutcome> _download(Uri uri, {required int maxSeconds}) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..userAgent = 'bpb-diagnostics';
    final watch = Stopwatch()..start();
    try {
      final request = await client.getUrl(uri).timeout(const Duration(seconds: 8));
      final response = await request.close().timeout(const Duration(seconds: 8));
      final ttfb = watch.elapsedMilliseconds;
      final status = response.statusCode;
      final body = Stopwatch()..start();
      var bytes = 0;
      await for (final chunk in response) {
        bytes += chunk.length;
        if (body.elapsedMilliseconds > maxSeconds * 1000) break;
      }
      final secs = body.elapsedMilliseconds / 1000.0;
      final mbps = secs > 0.2 ? (bytes * 8 / 1000000) / secs : 0.0;
      return SpeedOutcome(
        ok: true,
        ttfbMs: ttfb,
        mbps: (mbps * 100).round() / 100.0,
        bytes: bytes,
        httpStatus: status,
      );
    } catch (e) {
      return SpeedOutcome(ok: false, error: '$e');
    } finally {
      client.close(force: true);
    }
  }

  /// TLS handshake to [host] (by name, so DNS picks the IP and the SNI matches
  /// what a real client sends). A completed handshake proves the path; the
  /// certificate is not checked, mirroring the diag scripts.
  static Future<ProbeOutcome> tlsHandshake(String host, {int port = 443}) async {
    final watch = Stopwatch()..start();
    try {
      await SecureSocket.connect(
        host,
        port,
        timeout: const Duration(seconds: 4),
        onBadCertificate: (_) => true,
      );
      return ProbeOutcome(true, 'TLS OK', watch.elapsedMilliseconds);
    } on TimeoutException {
      return ProbeOutcome.drop();
    } on HandshakeException {
      // The server answered and the TLS exchange started but the negotiation
      // failed — the network path itself is open.
      return ProbeOutcome.certRejected(watch.elapsedMilliseconds);
    } on SocketException catch (e) {
      final m = e.message.toLowerCase();
      if (m.contains('timed out')) return ProbeOutcome.drop();
      if (m.contains('refused')) {
        return const ProbeOutcome(false, 'CLOSED (port refused)');
      }
      if (m.contains('reset') || m.contains('closed')) return ProbeOutcome.reset();
      return ProbeOutcome.fail('$e');
    } catch (e) {
      return ProbeOutcome.fail('$e');
    }
  }

  /// One QUIC Version-Negotiation probe: a packet with an unknown version
  /// forces any real QUIC server to answer (RFC 9000). A reply proves the UDP
  /// path to the endpoint is open before the app spends a connect on it.
  static Future<bool> quicVersionNegotiation(String ip, int port) async {
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? sub;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final packet = _quicVnPacket();
      final sent = socket.send(packet, InternetAddress(ip), port);
      if (sent != packet.length) return false;
      final answered = Completer<bool>();
      sub = socket.listen((event) {
        if (event == RawSocketEvent.read && !answered.isCompleted) {
          final datagram = socket?.receive();
          if (datagram != null && datagram.data.isNotEmpty) {
            answered.complete(true);
          }
        }
      });
      return await answered.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => false,
      );
    } catch (_) {
      return false;
    } finally {
      await sub?.cancel();
      socket?.close();
    }
  }

  /// Runs the VN probe [times] times and returns how many answers came back.
  static Future<int> quicVnRepeat(String ip, int port, {int times = 3}) async {
    var answers = 0;
    for (var i = 0; i < times; i++) {
      if (await quicVersionNegotiation(ip, port)) answers++;
    }
    return answers;
  }

  /// The reserved-version Initial: long header, 8-byte DCID, padded to the
  /// QUIC minimum datagram size (1200+ bytes).
  static Uint8List _quicVnPacket() {
    final packet = <int>[
      0xC0, 0x1a, 0x2a, 0x3a, 0x4a, 8, 1, 2, 3, 4, 5, 6, 7, 8, 0,
    ];
    while (packet.length < 1250) {
      packet.add(0);
    }
    return Uint8List.fromList(packet);
  }

  /// ICMP ping through the OS tool (Windows, Android and the other desktops —
  /// Windows wants `-n`, the POSIX `ping` wants `-c`). Null when not supported.
  static Future<ProbeOutcome?> ping(String ip) async {
    final platform = defaultTargetPlatform;
    final List<String> args;
    if (kIsWeb) {
      return null;
    } else if (platform == TargetPlatform.windows) {
      args = ['-n', '1', '-w', '3000', ip];
    } else if (platform == TargetPlatform.android ||
        platform == TargetPlatform.linux ||
        platform == TargetPlatform.macOS) {
      // /system/bin/ping on Android: one packet, 3s deadline.
      args = ['-c', '1', '-W', '3', ip];
    } else {
      return null;
    }
    try {
      final result = await Process.run('ping', args)
          .timeout(const Duration(seconds: 6));
      final out = '${result.stdout}';
      final answered =
          result.exitCode == 0 && (out.contains('TTL=') || out.contains('ttl='));
      if (answered) {
        final match = RegExp(
          r'time[=<]\s*([\d.]+)\s*ms',
          caseSensitive: false,
        ).firstMatch(out);
        final ms = match != null ? double.parse(match.group(1)!).round() : null;
        return ProbeOutcome(true, 'PING OK', ms);
      }
      return const ProbeOutcome(false, 'PING dead (no reply)');
    } catch (e) {
      return ProbeOutcome.fail('$e');
    }
  }
}

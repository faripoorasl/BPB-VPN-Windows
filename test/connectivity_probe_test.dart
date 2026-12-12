import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';

import 'package:bpb/services/connectivity_probe.dart';
import 'package:bpb/services/mitm_ca.dart';

/// The connectivity probes' resolution behavior: the v1.5.3 fix — a name the
/// ISP's DNS refuses to answer must end as UNRESOLVED (not a fake FAIL), and a
/// resolvable name must be dialed by IP with the name as the SNI. The tunnel
/// fetch rides a local proxy like the app's mixed inbound does.
void main() {
  test('tlsHandshake dials the resolved IP with the name as SNI', () async {
    // A real TLS server, keyed by the app's own CA generator (plain Dart, no
    // files in the repo needed): the probe must complete the handshake against
    // it without resolving anything but "localhost".
    final ca = await Isolate.run(MitmCa.generate);
    final dir = await Directory.systemTemp.createTemp('bpb-diag-test');
    final certPath = '${dir.path}${Platform.pathSeparator}cert.pem';
    final keyPath = '${dir.path}${Platform.pathSeparator}key.pem';
    File(certPath).writeAsStringSync(ca.cert);
    File(keyPath).writeAsStringSync(ca.key);
    final server = await SecureServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChain(certPath)
        ..usePrivateKey(keyPath),
    );
    server.listen((socket) {
      socket.write('ok');
      socket.flush().whenComplete(socket.close);
    });
    final outcome = await ConnectivityProbe.tlsHandshake(
      'localhost',
      port: server.port,
    );
    server.close();
    dir.deleteSync(recursive: true);
    expect(outcome.ok, isTrue,
        reason: 'the probe dialed the resolved IP with the SNI: ${outcome.detail}');
    expect(outcome.detail, contains('TLS OK'));
  });

  test('tlsHandshake says UNRESOLVED when no resolver answers', () async {
    final outcome = await ConnectivityProbe.tlsHandshake(
      'no-such-host-bpb-diag.invalid',
    );
    expect(outcome.ok, isFalse);
    expect(outcome.detail, contains('UNRESOLVED'),
        reason: 'an unresolvable name is a DNS verdict, not a blocked path');
  });

  test('tunnelFetch rides a local proxy like the mixed inbound', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.write('hello');
      await request.response.close();
    });
    final outcome = await ConnectivityProbe.tunnelFetch(
      Uri.parse('http://localhost:${server.port}/hello'),
      proxy: 'PROXY 127.0.0.1:${server.port}',
    );
    server.close(force: true);
    expect(outcome.ok, isTrue, reason: outcome.error);
    expect(outcome.httpStatus, 200);
    expect(outcome.ttfbMs, isNotNull);
  });

  test('dnsIpsViaDoH answers real names through 1.1.1.1', () async {
    final ips = await ConnectivityProbe.dnsIpsViaDoH('example.com');
    expect(ips, isNotEmpty, reason: 'the DoH fallback must resolve a real name');
    for (final ip in ips) {
      expect(ConnectivityProbe.isBogusIp(ip), isFalse, reason: ip);
    }
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:bpb/services/mitm_ca.dart';
import 'package:bpb/services/windows/bpbcore_client.dart';
import 'package:bpb/services/xray_config.dart';
import 'package:bpb/models/settings.dart';

/// The bpbcore service, end to end: the tests spawn the host binary (built for this
/// platform), talk to it over its localhost protocol and run a REAL Xray instance in proxy
/// mode — connection states, a delay test through the tunnel and the traffic counters.
///
/// BPBCORE_BIN points at the built binary (see scripts/test_core.sh); without it the suite
/// skips.
void main() {
  final bin = Platform.environment['BPBCORE_BIN'] ?? _defaultBinary();
  if (bin == null || !File(bin).existsSync()) {
    test(
      'bpbcore integration (skipped: build the core first, see scripts/test_core.sh)',
      () {},
      skip: 'BPBCORE_BIN is not built',
    );
    return;
  }

  late Directory sandbox;
  late HttpServer local;
  late int localPort;

  setUpAll(() async {
    sandbox = await Directory.systemTemp.createTemp('bpbcore_test');
    local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    localPort = local.port;
    local.listen((request) async {
      if (request.uri.path == '/204') {
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }
      // ~64 KB of payload, so the traffic counters have something to count.
      request.response.add(List.filled(64 * 1024, 65));
      await request.response.close();
    });
  });

  tearDownAll(() async {
    try {
      await BpbCoreClient.instance.request(
        'shutdown',
        const {},
        const Duration(seconds: 10),
      );
    } catch (_) {}
    await BpbCoreClient.instance.disconnectSocket();
    await local.close(force: true);
    await sandbox.delete(recursive: true);
  });

  test('the service starts, connects through a real Xray, measures delay and counts traffic',
      () async {
    final client = BpbCoreClient.instance;
    final infoFile = File('${sandbox.path}${Platform.pathSeparator}core-info.json');

    // Launch the service with the test's own info file and data dir.
    final process = await Process.start(bin, ['--service'], environment: {
      'BPBVPN_INFO_FILE': infoFile.path,
      'BPBVPN_DATA_DIR': sandbox.path,
    });
    addTearDown(() async {
      process.kill();
    });
    // The service logs to stderr; drain it.
    process.stderr.drain();

    // It writes the info file once it is listening.
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      if (await infoFile.exists() && await infoFile.length() > 2) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await infoFile.exists(), isTrue, reason: 'the service wrote its info file');
    final info = Map<String, dynamic>.from(jsonDecode(await infoFile.readAsString()) as Map);
    expect(info['port'] as int, greaterThan(0));
    expect((info['token'] as String).isNotEmpty, isTrue);

    // Connect with the token from the file.
    await client.connect(infoFile: infoFile.path);
    expect(await client.pingService(), isTrue);
    final host = await client.hostInfo();
    expect(host, isNotNull);
    expect(host!['xray'] as String, isNotEmpty, reason: 'the Xray version is reported');

    // A minimal proxy-mode config, the shape XrayConfigBuilder builds (mixed inbound,
    // freedom/dns/block outbounds, per-outbound traffic counters).
    final config = jsonEncode({
      'log': {'loglevel': 'warning'},
      'inbounds': [
        {
          'tag': 'mixed-in',
          'listen': '127.0.0.1',
          'port': 10808,
          'protocol': 'mixed',
          'settings': {'auth': 'noauth', 'udp': true},
          'sniffing': {'enabled': false},
        },
      ],
      'outbounds': [
        {'protocol': 'freedom', 'tag': 'proxy'},
        {'protocol': 'freedom', 'tag': 'direct'},
        {'protocol': 'blackhole', 'tag': 'block'},
        {'protocol': 'dns', 'tag': 'dns-out'},
      ],
      'routing': {
        'rules': [
          {
            'type': 'field',
            'inboundTag': ['mixed-in'],
            'port': 53,
            'outboundTag': 'dns-out',
          },
          {
            'type': 'field',
            'ip': ['0.0.0.0/0', '::/0'],
            'outboundTag': 'proxy',
          },
        ],
      },
      'dns': {'servers': ['localhost']},
      'policy': {
        'levels': {'0': {'handshake': 4}},
        'system': {
          'statsOutboundUplink': true,
          'statsOutboundDownlink': true,
          'statsInboundUplink': true,
          'statsInboundDownlink': true,
        },
      },
      'stats': <String, dynamic>{},
    });

    final stateEvents = <String>[];
    final subscription = client.states.listen((event) {
      stateEvents.add(event.state);
      // ignore: avoid_print
      print('[integration] state: ${event.state} error: ${event.error} detail: ${event.detail}');
    });

    final startAnswer = await client.request('start', {
      'config': config,
      'remark': 'Test',
      'perAppMode': 'off',
      'apps': <String>[],
      'mtu': 1500,
      'appendHttpProxy': false,
      'proxyOnly': true,
      'exit': null,
      'exitDirect': false,
      'exitRegion': '',
      'torBridge': null,
      'torCustomBridges': <String>[],
      'psiphonConfig': null,
      'sshConfig': null,
      'browserDialer': false,
      'verifyConnection': false,
    });
    expect(startAnswer.error, isNull, reason: 'the core starts in proxy mode');

    // Wait for Connected (the stream, with a state poll as the fallback).
    final connected = await client.states
        .firstWhere((e) => e.state == 'connected')
        .timeout(const Duration(seconds: 30));
    expect(connected.state, 'connected');
    expect(connected.connectedAt, greaterThan(0));

    // The delay test goes through the running instance (to the local 204 page).
    final delay = await client.request(
      'measureDelay',
      {'url': 'http://127.0.0.1:$localPort/204'},
      const Duration(seconds: 15),
    );
    expect(delay.error, isNull, reason: 'the delay test goes through the tunnel');
    expect((delay.result as num).toInt(), greaterThanOrEqualTo(0));

    // Traffic: download through the mixed inbound (HTTP proxy) from the local server.
    final http = HttpClient();
    http.findProxy = (uri) => 'PROXY 127.0.0.1:10808';
    final request = await http.getUrl(Uri.parse('http://127.0.0.1:$localPort/data'));
    final response = await request.close();
    final bytes = await response.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    http.close();
    expect(bytes.length, 64 * 1024, reason: 'the payload came through the tunnel');

    // The counters see it within a second.
    Map<String, dynamic>? traffic;
    final trafficDeadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(trafficDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final answer = await client.request('trafficStats');
      if (answer.result is Map) {
        traffic = Map<String, dynamic>.from(answer.result as Map);
        if ((traffic['proxyDownTotal'] as num? ?? 0).toInt() > 0) break;
      }
    }
    expect(traffic, isNotNull, reason: 'traffic stats are reported while connected');
    expect(
      (traffic!['proxyDownTotal'] as num).toInt(),
      greaterThan(0),
      reason: 'the download is counted on the proxy outbound',
    );

    // The logs exist and grow (attachLogs pointed Xray's logs at the data dir).
    final sizes = await client.request('logSizes');
    expect(sizes.result, isA<Map>(), reason: 'the three logs are reported');

    // While connected, a measureDelay without arguments tests through the default URL.
    final defaultDelay = await client.request(
      'measureDelay',
      const {},
      const Duration(seconds: 30),
    );
    // gstatic may be blocked in a sandbox; only a hard failure of the call is fatal.
    expect(defaultDelay.error, anyOf(isNull, contains('Not connected')));

    // Stop: DISCONNECTING then DISCONNECTED (polled, so a missed event can't hang it).
    await client.request('stop');
    Map<String, dynamic>? finalState;
    final stopDeadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(stopDeadline)) {
      final answer = await client.request('state', const {}, const Duration(seconds: 5));
      if (answer.result is Map) {
        final m = Map<String, dynamic>.from(answer.result as Map);
        if (m['state'] == 'disconnected') {
          finalState = m;
          break;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    expect(finalState, isNotNull, reason: 'stop reaches disconnected; events: $stateEvents');
    expect(finalState!['state'], 'disconnected');
    expect(stateEvents, containsAllInOrder(['connecting', 'connected']));
    expect((await client.request('trafficStats')).result, isNull,
        reason: 'no traffic is reported while disconnected');
    await subscription.cancel();

    // With the core down, methods fail cleanly instead of hanging.
    final failed = await client.request(
      'measureDelay',
      const {},
      const Duration(seconds: 10),
    );
    expect(failed.error, isNotNull, reason: 'measureDelay without a connection fails');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('Domain Fronting end to end: the MITM chain decrypts and the self-test trusts its own CA',
      () async {
    final client = BpbCoreClient.instance;

    // Own service instance (the test runs standalone too, with --plain-name).
    final infoFile = File('${sandbox.path}${Platform.pathSeparator}core-info-fronting.json');
    final process = await Process.start(bin, ['--service'], environment: {
      'BPBVPN_INFO_FILE': infoFile.path,
      'BPBVPN_DATA_DIR': sandbox.path,
    });
    addTearDown(() async {
      process.kill();
      try {
        await client.disconnectSocket();
      } catch (_) {}
    });
    process.stderr.drain();
    final serviceDeadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(serviceDeadline)) {
      if (await infoFile.exists() && await infoFile.length() > 2) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await infoFile.exists(), isTrue, reason: 'the service wrote its info file');
    await client.connect(infoFile: infoFile.path);
    expect(await client.pingService(), isTrue);

    // Xray's geo rules (geosite:google → the MITM decrypt path) need the geo files
    // in the asset dir (the data dir here; CI stages them with fetch_geo.sh).
    final assets = Directory('android${Platform.pathSeparator}app'
        '${Platform.pathSeparator}src${Platform.pathSeparator}main'
        '${Platform.pathSeparator}assets');
    for (final name in ['geoip.dat', 'geosite.dat']) {
      final source = File('${assets.path}${Platform.pathSeparator}$name');
      if (!source.existsSync()) {
        fail('geo fixtures missing ($name): run scripts/fetch_geo.sh');
      }
      await source.copy('${sandbox.path}${Platform.pathSeparator}$name');
    }

    // The MITM CA, saved the way the app does before a Domain Fronting connect:
    // into the data dir, which is Xray's certificate location (xray.location.cert).
    final ca = MitmCa.generate();
    final savedCa = await client.request('saveMitmCa', {'cert': ca.cert, 'key': ca.key});
    expect(savedCa.error, isNull, reason: 'the CA lands in the data dir');

    // The Domain Fronting config, proxy mode (no TUN inbound), default settings.
    final built = await XrayConfigBuilder(
      const Profile(),
      DeviceSettings.fromJson(const {
        'appMode': 'proxy',
        'connection': {'serverlessMode': 'domainFronting'},
      }),
    ).build(ConnectionMode.serverless);

    // The browser reaches the tunnel with an IP destination: the OS resolves the
    // name through the tun's DNS, then dials the IP, and only the ClientHello's
    // SNI names the site. Emulate those tun semantics with an extra inbound whose
    // sniffing is routeOnly (the domain routes, the IP destination is preserved),
    // then ride it with a CONNECT by IP + SNI below.
    final browserConfig =
        jsonDecode(jsonEncode(built.config)) as Map<String, dynamic>;
    (browserConfig['inbounds'] as List).add({
      'tag': 'test-routonly',
      'listen': '127.0.0.1',
      'port': 11808,
      'protocol': 'mixed',
      'sniffing': {
        'enabled': true,
        'destOverride': ['tls'],
        'routeOnly': true,
      },
    });

    final startAnswer = await client.request('start', {
      'config': jsonEncode(browserConfig),
      'remark': 'Fronting test',
      'perAppMode': 'off',
      'apps': <String>[],
      'mtu': 1500,
      'appendHttpProxy': false,
      'proxyOnly': true,
      'exit': null,
      'exitDirect': false,
      'exitRegion': '',
      'torBridge': null,
      'torCustomBridges': <String>[],
      'psiphonConfig': null,
      'sshConfig': null,
      'browserDialer': false,
      'verifyConnection': false,
    });
    expect(startAnswer.error, isNull,
        reason: 'the MITM inbounds start: the CA is in Xray\'s certificate location');
    final connected = await client.states
        .firstWhere((e) => e.state == 'connected')
        .timeout(const Duration(seconds: 30));
    expect(connected.state, 'connected');

    // The self-test's own URL: geosite:google → the decrypting MITM → the fronting
    // repack outbound. The TLS handshake sees the CA-issued certificate, so the
    // client must trust the app's own CA (Go on Android cannot see user-installed
    // CAs; Windows gets it via certutil).
    final delay = await client.request(
      'measureDelay',
      {'url': 'https://www.gstatic.com/generate_204'},
      const Duration(seconds: 30),
    );
    // ignore: avoid_print
    print('[fronting] measureDelay error: ${delay.error} result: ${delay.result}');
    expect(delay.error ?? '', isNot(contains('x509')),
        reason: 'the self-test trusts the app\'s own MITM CA');

    // A real browser goes through the mixed inbound (CONNECT), not core.Dial: the
    // MITM'd sites (google/meta/fastly/reddit/cnn/buzzfeed — most of the web) then
    // present the CA-issued certificate to the CLIENT's trust store. A browser that
    // trusts the CA opens the page; one that doesn't (an Android device without the
    // manual certificate install) gets a TLS error on exactly those sites.
    Future<HttpClientResponse> open(
      HttpClient client, {
      bool drain = true,
    }) async {
      client.findProxy = (uri) => 'PROXY 127.0.0.1:10808';
      final request = await client.getUrl(Uri.parse('https://www.google.com/generate_204'));
      final response = await request.close().timeout(const Duration(seconds: 20));
      if (drain) await response.drain<void>();
      return response;
    }

    final trusting = HttpClient(
      context: SecurityContext()..setTrustedCertificatesBytes(utf8.encode(ca.cert)),
    );
    try {
      final response = await open(trusting);
      expect(response.statusCode, 204,
          reason: 'a browser that trusts the CA opens MITM\'d pages end to end');
    } finally {
      trusting.close();
    }

    final plain = HttpClient();
    try {
      final response = await open(plain);
      await response.drain<void>();
      fail('a browser without the CA installed must not open MITM\'d sites '
          '(got status ${response.statusCode})');
    } on HandshakeException {
      // The expected failure: the certificate is signed by the app's own CA.
    } finally {
      plain.close();
    }

    // The browser path end to end: the destination arrives as an IP and only the
    // ClientHello's SNI names the site — exactly what the TUN delivers. With the
    // name as the destination (CONNECT by hostname above) the chain worked even
    // before the IP-based repack rules; this is the case that used to block.
    final lookups = await InternetAddress.lookup('www.google.com');
    expect(lookups, isNotEmpty, reason: 'the test host resolves the site');
    final tunnelSocket =
        await RawSocket.connect(InternetAddress.loopbackIPv4, 11808);
    final received = <int>[];
    Completer<List<int>>? pendingRead;
    Completer<void>? pendingWrite;
    late final StreamSubscription<RawSocketEvent> proxyEvents;
    proxyEvents = tunnelSocket.listen((event) {
      switch (event) {
        case RawSocketEvent.read:
          final chunk = tunnelSocket.read();
          if (chunk != null) received.addAll(chunk);
          // Both SOCKS replies are small single chunks on loopback.
          final r = pendingRead;
          if (r != null && received.length >= 2) {
            pendingRead = null;
            r.complete(received.toList());
          }
        case RawSocketEvent.write:
          final w = pendingWrite;
          if (w != null && !w.isCompleted) {
            pendingWrite = null;
            w.complete();
          }
        default:
          break;
      }
    });

    Future<List<int>> readReply() {
      final r = Completer<List<int>>();
      pendingRead = r;
      return r.future.timeout(const Duration(seconds: 5));
    }

    Future<void> sendAll(List<int> data) async {
      var written = 0;
      while (written < data.length) {
        final n = tunnelSocket.write(data.sublist(written));
        if (n > 0) {
          written += n;
        } else {
          final w = Completer<void>();
          pendingWrite = w;
          await w.future.timeout(const Duration(seconds: 5));
        }
      }
    }

    await sendAll([5, 1, 0]); // SOCKS5, no auth
    final greeting = await readReply();
    expect(greeting.take(2), [5, 0], reason: 'the local proxy speaks SOCKS5');
    final addr = lookups.first.rawAddress;
    await sendAll([
      5, 1, 0, addr.length == 4 ? 1 : 4, ...addr, 443 >> 8 & 0xff, 443 & 0xff,
    ]);
    final reply = await readReply();
    expect(reply[1], 0, reason: 'the proxy CONNECT by IP succeeds');

    // TLS over the tunneled connection: SNI = the site, destination still the IP.
    final tls = await RawSecureSocket.secure(
      tunnelSocket,
      subscription: proxyEvents,
      host: 'www.google.com',
      context: SecurityContext()
        ..setTrustedCertificatesBytes(utf8.encode(ca.cert)),
      supportedProtocols: const ['http/1.1'],
    );
    final request = utf8.encode(
      'GET /generate_204 HTTP/1.1\r\n'
      'Host: www.google.com\r\n'
      'Connection: close\r\n'
      '\r\n',
    );
    var written = 0;
    while (written < request.length) {
      final n = tls.write(request.sublist(written));
      if (n > 0) {
        written += n;
      } else {
        await tls.firstWhere((e) => e == RawSocketEvent.write)
            .timeout(const Duration(seconds: 5));
      }
    }
    final status = Completer<String>();
    late final StreamSubscription<RawSocketEvent> tlsEvents;
    tlsEvents = tls.listen((event) {
      if (event != RawSocketEvent.read || status.isCompleted) return;
      final text = utf8.decode(tls.read()!, allowMalformed: true);
      if (text.startsWith('HTTP/')) {
        status.complete(text.split('\r\n').first);
        tlsEvents.cancel();
      }
    });
    final statusLine = await status.future.timeout(const Duration(seconds: 20));
    expect(
      statusLine,
      contains(' 204'),
      reason: "the browser path (IP destination + SNI) opens MITM'd pages: "
          'the decrypt-stage rules must route by IP, not only by name',
    );
    tls.close();


    // The browser's DNS queries arrive as UDP:53 packets (from the TUN in VPN mode;
    // the same port-53 rule, reached here through a SOCKS5 UDP associate). The core's
    // DNS module must answer them through the fronted DoH, or no page opens at all.
    Uint8List dnsQuery(String name, int id) {
      final header = [id >> 8 & 0xff, id & 0xff, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
      final labels = <int>[];
      for (final part in name.split('.')) {
        labels.add(part.length);
        labels.addAll(part.codeUnits);
      }
      labels.add(0);
      return Uint8List.fromList([...header, ...labels, 0, 1, 0, 1]);
    }

    final socks = await Socket.connect('127.0.0.1', 10808);
    try {
      final received = <int>[];
      socks.listen(received.addAll);
      Future<List<int>> readN(int n, [int seconds = 5]) async {
        final start = received.length;
        final deadline = DateTime.now().add(Duration(seconds: seconds));
        while (DateTime.now().isBefore(deadline)) {
          if (received.length >= start + n) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        return received.sublist(start);
      }

      socks.add([5, 1, 0]); // SOCKS5, no auth
      final greeting = await readN(2);
      expect(greeting.take(2), [5, 0], reason: 'the mixed inbound speaks SOCKS5');
      socks.add([5, 3, 0, 1, 0, 0, 0, 0, 0, 0]); // UDP associate, 0.0.0.0:0
      final associate = await readN(10);
      expect(associate.take(2), [5, 0]);
      final relayPort = (associate[8] << 8) | associate[9];

      final udp = await RawDatagramSocket.bind('127.0.0.1', 0);
      final id = 0x4242;
      final answer = Completer<Datagram>();
      final events = udp.listen((event) {
        final datagram = udp.receive();
        if (datagram != null && !answer.isCompleted) answer.complete(datagram);
      });
      udp.send(
        [0, 0, 0, 1, 8, 8, 8, 8, 0, 53, ...dnsQuery('www.wikipedia.org', id)],
        InternetAddress('127.0.0.1'),
        relayPort,
      );
      final datagram = await answer.future.timeout(const Duration(seconds: 10));
      events.cancel();
      udp.close();
      expect(datagram.data.length, greaterThan(10),
          reason: 'the core answers UDP DNS queries');
      // Strip the SOCKS UDP header (2 RSV + 1 FRAG + 1 ATYP + 4 IP + 2 port).
      final dns = datagram.data.sublist(10);
      expect(dns[0] << 8 | dns[1], id, reason: 'the answer matches the query');
      expect(dns[3] & 0x0f, 0, reason: 'RCODE NOERROR — the DNS loop works');
    } finally {
      socks.destroy();
    }

    await client.request('stop');
    final stopDeadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(stopDeadline)) {
      final answer = await client.request('state', const {}, const Duration(seconds: 5));
      if (answer.result is Map &&
          (answer.result as Map)['state'] == 'disconnected') {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}

String? _defaultBinary() {
  for (final candidate in ['core/bpbcore', 'core${Platform.pathSeparator}bpbcore']) {
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}

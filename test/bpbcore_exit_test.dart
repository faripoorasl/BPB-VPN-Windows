// The exit process end to end: bpbcore runs a REAL Xray whose config mimics the app's
// "connection with a Psiphon exit" shape (a balancer with proxy-1 standing in for the
// connection, Xray's psiphon-in upstream inbound, the exit outbound to Psiphon's SOCKS,
// remote DNS through the balancer, everything else through the exit) and launches the real
// psiphon binary behind it. The traffic through the local proxy must then leave via Psiphon,
// i.e. from an IP that is not this machine's.
//
// BPBCORE_BIN points at the built bpbcore (scripts/test_core.sh builds psiphon too); without
// it the suite skips.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:bpb/services/windows/bpbcore_client.dart';

void main() {
  final bin = Platform.environment['BPBCORE_BIN'] ?? '';
  if (bin.isEmpty || !File(bin).existsSync()) {
    test('bpbcore exit integration (skipped: build the core first)', () {},
        skip: 'BPBCORE_BIN is not built');
    return;
  }
  final psiphon = File('${File(bin).parent.path}/psiphon');
  final psiphonConfig = File(
    '${File(bin).parent.path}/resources/psiphon_config.json',
  );
  if (!psiphon.existsSync() || !psiphonConfig.existsSync()) {
    test('bpbcore exit integration (skipped: psiphon binary/config missing)',
        () {}, skip: 'psiphon binary or psiphon_config.json not next to bpbcore');
    return;
  }

  late Directory sandbox;
  setUpAll(() async {
    sandbox = await Directory.systemTemp.createTemp('bpbcore_exit_test');
  });
  tearDownAll(() async {
    try {
      await BpbCoreClient.instance.request('shutdown', const {}, const Duration(seconds: 5));
    } catch (_) {}
    await BpbCoreClient.instance.disconnectSocket();
    // keep the sandbox for inspection: await sandbox.delete(recursive: true);
  });

  test('the psiphon exit runs behind the connection and traffic leaves through it',
      () async {
    final client = BpbCoreClient.instance;
    final infoFile = File('${sandbox.path}${Platform.pathSeparator}core-info.json');
    final process = await Process.start(bin, ['--service'], environment: {
      'BPBVPN_INFO_FILE': infoFile.path,
      'BPBVPN_DATA_DIR': sandbox.path,
    });
    addTearDown(() => process.kill());
    File('/tmp/bpb-test/service.err').openWrite().addStream(process.stderr);

    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      if (await infoFile.exists() && await infoFile.length() > 2) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await infoFile.exists(), isTrue, reason: 'the service wrote its info file');
    await client.connect(infoFile: infoFile.path);
    expect(await client.pingService(), isTrue);

    // The shape of the app's config with an exit: a balancer over the connection's outbounds
    // (proxy-1: freedom here, standing in for a working MASQUE), Psiphon reaching its servers
    // through psiphon-in, remote DNS through the balancer, and everything else through the
    // exit outbound to Psiphon's SOCKS.
    final config = jsonEncode({
      'log': {'loglevel': 'warning'},
      'dns': {
        'servers': [
          {'address': '1.1.1.1', 'tag': 'remote-dns'},
          {'address': '127.0.0.1', 'port': 10830, 'tag': 'exit-dns'},
        ],
      },
      'inbounds': [
        {
          'tag': 'mixed-in',
          'listen': '127.0.0.1',
          'port': 10808,
          'protocol': 'mixed',
          'settings': {'auth': 'noauth', 'udp': true},
          'sniffing': {
            'enabled': true,
            'destOverride': ['http', 'tls'],
            'routeOnly': true,
          },
        },
        {
          'tag': 'psiphon-in',
          'listen': '127.0.0.1',
          'port': 10828,
          'protocol': 'socks',
          'settings': {'auth': 'noauth', 'udp': true, 'ip': '127.0.0.1'},
        },
      ],
      'outbounds': [
        {'protocol': 'freedom', 'tag': 'proxy-1'},
        {'protocol': 'dns', 'tag': 'dns-out', 'settings': {'rules': [{'action': 'hijack'}]}},
        {
          'protocol': 'socks',
          'tag': 'exit',
          'settings': {'address': '127.0.0.1', 'port': 10829},
        },
        {'protocol': 'freedom', 'tag': 'direct'},
        {
          'protocol': 'blackhole',
          'tag': 'block',
          'settings': {'response': {'type': 'http'}},
        },
      ],
      'routing': {
        'rules': [
          {
            'inboundTag': ['mixed-in'],
            'port': 53,
            'outboundTag': 'dns-out',
          },
          {
            'inboundTag': ['psiphon-in', 'remote-dns'],
            'balancerTag': 'all-proxies',
          },
          {'inboundTag': ['dns'], 'outboundTag': 'direct'},
          {'ip': ['127.0.0.0/8'], 'outboundTag': 'direct'},
          {'network': 'tcp,udp', 'outboundTag': 'exit'},
        ],
        'balancers': [
          {
            'tag': 'all-proxies',
            'selector': ['proxy'],
            'strategy': {'type': 'leastPing'},
            'fallbackTag': 'proxy-1',
          },
        ],
      },
      'burstObservatory': {
        'subjectSelector': ['proxy'],
        'pingConfig': {
          'destination': 'https://www.gstatic.com/generate_204',
          'connectivity': 'http://cp.cloudflare.com/generate_204',
          'interval': '30s',
          'sampling': 3,
          'timeout': '5s',
        },
      },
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

    // The start answers at once (Android semantics); with an exit, Connected arrives only
    // when the exit process's first tunnel is up. Psiphon's server-list fetch and handshake
    // can take a while.
    final up = Completer<void>();
    final subscription = client.states.listen((event) {
      // ignore: avoid_print
      print('[exit-integration] state: ${event.state} error: ${event.error} detail: ${event.detail}');
      if (!up.isCompleted) {
        if (event.state == 'connected') {
          up.complete();
        } else if (event.state == 'disconnected') {
          up.completeError(StateError('service went disconnected: ${event.error}'));
        }
      }
    });

    await client.request(
      'start',
      {
        'config': config,
        'remark': 'Exit test',
        'perAppMode': 'off',
        'apps': <String>[],
        'mtu': 1500,
        'appendHttpProxy': false,
        'proxyOnly': true,
        'exit': 'psiphon',
        'exitDirect': false,
        'exitRegion': '',
        'psiphonConfig': null,
        'verifyConnection': false,
      },
      const Duration(seconds: 10),
    );
    await up.future.timeout(const Duration(minutes: 4));

    // The machine's own public IP, for the comparison.
    final local = await _get(
      HttpClient()
        ..connectionTimeout = const Duration(seconds: 15)
        // The environment may set HTTP_PROXY: always fetch directly here.
        ..findProxy = (_) => 'DIRECT',
      'https://ipv4.geojs.io/v1/ip/geo.json',
    );

    // Traffic through the local proxy must leave via Psiphon: a different public IP. The
    // mixed inbound is an HTTP proxy too, so this goes through the exit like any app. A
    // fresh tunnel may drop the first handshake, so retry briefly before giving up.
    final proxied = await _retry(() => _get(
      HttpClient()
        ..connectionTimeout = const Duration(seconds: 30)
        ..findProxy = (_) => 'PROXY 127.0.0.1:10808',
      'https://ipv4.geojs.io/v1/ip/geo.json',
    ), tries: 3);

    // ignore: avoid_print
    print('[exit-integration] local: ${local['ip']} (${local['country_code']}) '
        'exit: ${proxied['ip']} (${proxied['country_code']})');
    expect(proxied['ip'], isNot(local['ip']),
        reason: 'traffic must leave through the psiphon exit');
    subscription.cancel();
  }, timeout: const Timeout(Duration(minutes: 5)));
}

Future<T> _retry<T>(Future<T> Function() run, {required int tries}) async {
  for (var i = 1;; i++) {
    try {
      return await run();
    } catch (_) {
      if (i >= tries) rethrow;
      await Future<void>.delayed(const Duration(seconds: 5));
    }
  }
}

Future<Map<String, dynamic>> _get(HttpClient client, String url) async {
  final request = await client.getUrl(Uri.parse(url));
  final response = await request.close().timeout(const Duration(seconds: 30));
  final body = await response.transform(utf8.decoder).join();
  client.close();
  return Map<String, dynamic>.from(jsonDecode(body) as Map);
}


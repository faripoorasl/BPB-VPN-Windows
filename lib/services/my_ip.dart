import 'dart:convert';
import 'dart:io';

import 'package:bpb/services/vpn_channel.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'local_proxy.dart';

/// The two exit IPs the BPB panel shows: one for sites behind Cloudflare
/// (reached through the worker's proxy IP) and one for all other sites.
/// When disconnected, [local] holds the phone's real ISP IP/ISP.
class MyIps {
  final ({String ip, String? isp})? cloudflare;
  final ({String ip, String? isp})? other;
  final ({String ip, String? isp})? local;

  /// The ISO code of the general exit IP's country ('IR' means Iran is still visible).
  final String? country;
  const MyIps({this.cloudflare, this.other, this.local, this.country});

  /// True when connected (has tunnel exit IPs).
  bool get isConnected => cloudflare != null || other != null;

  /// True when disconnected but we have a local ISP IP.
  bool get hasLocal => local != null;
}

/// The geo lookup's answer as the IP records show it: the flag-prefixed IP and the ISP.
({String ip, String? isp})? _geoRecord(Map<String, String> geo) {
  final ip = geo['ip'];
  if (ip == null || ip.isEmpty) return null;
  final code = (geo['country_code'] ?? '').toUpperCase();
  return (
    ip: code.isEmpty ? ip : '${countryFlag(code)} $ip',
    isp: geo['organization_name'],
  );
}

/// Geo endpoints with an ISP name, tried in order after the primary lookup: geojs.io
/// alone is filtered from Iran and has had outages, which used to blank the whole card.
final _geoFallbacks = <Uri>[
  Uri.parse('https://ipinfo.io/json'),
  Uri.parse('https://ipwho.is/'),
  Uri.parse('https://ipapi.co/json/'),
  Uri.parse('https://api.ipify.org/?format=json'), // IP only, as a last resort
];

const _attemptTimeout = Duration(seconds: 6);

/// One exit slot's answer: the display record and the exit's country code when known.
typedef _Slot = ({({String ip, String? isp})? record, String? code});

/// Fetches exit IPs through the tunnel when connected, and always fetches the local ISP IP.
///
/// Each slot is looked up independently with provider fallbacks, so one failing
/// endpoint can no longer blank both rows with "Unavailable".
Future<MyIps> fetchMyIps({required bool connected}) async {
  final local = await fetchMyIspIp();

  if (!connected) {
    return MyIps(local: local);
  }

  final nocache = DateTime.now().millisecondsSinceEpoch.toString();
  final uri = Uri.https('ipv4.geojs.io', '/v1/ip/geo.json', {
    'nocache': nocache,
  }).toString();
  final uriCf = Uri.https('ifconfig.io', '/all.json', {'nocache': nocache}).toString();
  final results = await Future.wait([
    // A Cloudflare-hosted endpoint shows what CF sites see (the worker's proxy IP).
    _exitSlot(
      primary: () => VpnChannel.getMyIpGeo(uriCf),
      fallbacks: [Uri.parse('https://www.cloudflare.com/cdn-cgi/trace')],
    ),
    _exitSlot(primary: () => VpnChannel.getMyIpGeo(uri), fallbacks: _geoFallbacks),
  ]);
  return MyIps(
    cloudflare: results[0].record,
    other: results[1].record,
    country: results[1].code,
    local: local,
  );
}

/// One exit slot: the tunnel bridge first (its geojs-shaped map), then the fallback
/// chain through the local proxy. The ip comes back flag-prefixed like the bridge's.
Future<_Slot> _exitSlot({
  required Future<Map<String, String>> Function() primary,
  required List<Uri> fallbacks,
}) async {
  try {
    final geo = await primary();
    final record = geo.isEmpty ? null : _geoRecord(geo);
    if (record != null) {
      final code = (geo['country_code'] ?? '').toUpperCase();
      return (record: record, code: code.isEmpty ? null : code);
    }
  } catch (_) {}
  for (final uri in fallbacks) {
    final geo = await _geoLookup(uri, tunnel: true);
    if (geo == null) continue;
    final flag = geo.code != null && geo.code!.length == 2
        ? '${countryFlag(geo.code!)} '
        : '';
    return (record: (ip: '$flag${geo.ip}', isp: geo.isp), code: geo.code);
  }
  return (record: null, code: null);
}

/// Local ISP IP, tried over several geo services (geojs first, then the fallbacks).
Future<({String ip, String? isp})?> fetchMyIspIp() async {
  final nocache = DateTime.now().millisecondsSinceEpoch.toString();
  final uris = <Uri>[
    Uri.https('ipv4.geojs.io', '/v1/ip/geo.json', {'nocache': nocache}),
    ..._geoFallbacks,
    Uri.parse('https://www.cloudflare.com/cdn-cgi/trace'),
  ];
  for (final uri in uris) {
    final geo = await _geoLookup(uri);
    if (geo != null) return (ip: geo.ip, isp: geo.isp);
  }
  return null;
}

/// One geo lookup: fetch [uri] directly, or through the local proxy when [tunnel], and
/// normalize the known services' replies to (ip, isp, country code). Null on any failure.
Future<({String ip, String? isp, String? code})?> _geoLookup(
  Uri uri, {
  bool tunnel = false,
}) async {
  final client = tunnel ? proxiedClient(LocalProxy.port) : http.Client();
  try {
    final response = await client.get(uri).timeout(_attemptTimeout);
    if (response.statusCode != 200 || response.body.isEmpty) return null;
    if (uri.host == 'www.cloudflare.com') {
      // cdn-cgi/trace answers as key=value lines (ip=..., loc=US, ...).
      final trace = <String, String>{};
      for (final line in response.body.split('\n')) {
        final eq = line.indexOf('=');
        if (eq > 0) trace[line.substring(0, eq)] = line.substring(eq + 1).trim();
      }
      final ip = trace['ip'];
      return ip == null ? null : (ip: ip, isp: null, code: trace['loc']);
    }
    final data = jsonDecode(response.body);
    if (data is! Map<String, dynamic>) return null;
    if (uri.host == 'ipwho.is' && data['success'] != true) return null;
    final conn = data['connection'];
    final geo = switch (uri.host) {
      'ipv4.geojs.io' => (
        ip: data['ip'] as String?,
        isp: data['organization_name'] as String?,
        code: data['country_code'] as String?,
      ),
      'ipinfo.io' => (
        ip: data['ip'] as String?,
        // "AS20473 The Constant Company" → drop the leading ASN.
        isp: (data['org'] as String?)?.replaceFirst(RegExp(r'^AS\d+\s'), ''),
        code: data['country'] as String?,
      ),
      'ipwho.is' => (
        ip: data['ip'] as String?,
        isp: conn is Map ? (conn['isp'] ?? conn['org']) as String? : null,
        code: data['country_code'] as String?,
      ),
      'ipapi.co' => (
        ip: data['ip'] as String?,
        isp: data['org'] as String?,
        code: data['country_code'] as String?,
      ),
      'api.ipify.org' => (ip: data['ip'] as String?, isp: null, code: null),
      _ => null,
    };
    if (geo == null || geo.ip == null) return null;
    return (ip: geo.ip!, isp: geo.isp, code: geo.code);
  } catch (_) {
    return null;
  } finally {
    client.close();
  }
}

/// "DE" → 🇩🇪 (regional indicator symbols).
String countryFlag(String code) => String.fromCharCodes(
  code.toUpperCase().codeUnits.map((c) => 0x1F1E6 + c - 0x41),
);

/// HTTP client that goes through the tunnel when [proxyPort] is set.
http.Client proxiedClient(
  int? proxyPort, {
  Duration connectTimeout = const Duration(seconds: 15),
}) {
  final inner = HttpClient()..connectionTimeout = connectTimeout;
  if (proxyPort != null) LocalProxy.apply(inner, port: proxyPort);
  return IOClient(inner);
}

/// This phone's IPv4 address on a local network (Wi-Fi, hotspot, USB tethering), for
/// devices using its proxy over LAN. Null when it's on none (e.g. mobile data only).
Future<String?> lanIPv4() async {
  int? rank(String name) {
    final n = name.toLowerCase().trim();
    return switch (n) {
      // Android
      _ when n.startsWith('wlan') => 0, // Wi-Fi
      _ when n.startsWith('swlan') || n.startsWith('ap') => 1, // hotspot
      _
          when n.startsWith('rndis') ||
              n.startsWith('usb') ||
              n.startsWith('eth') =>
        2, // tethering / wired
      // Windows (Wi-Fi first, then wired adapters); virtual and VPN adapters don't match.
      _ when n.startsWith('wi-fi') => 0,
      _
          when n.startsWith('ethernet') ||
              n.startsWith('local area connection') =>
        2,
      _ => null,
    };
  }
  try {
    final found = <(int, String)>[
      for (final i in await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      ))
        if (rank(i.name) case final r?)
          for (final a in i.addresses)
            if (!a.isLoopback && !a.isLinkLocal) (r, a.address),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    return found.firstOrNull?.$2;
  } catch (_) {
    return null;
  }
}

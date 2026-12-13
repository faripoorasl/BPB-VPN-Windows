import 'dart:convert';

import 'package:bpb/services/my_ip.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'mitm_ca.dart';
import 'windows/windows_vpn.dart';

enum VpnStatus { disconnected, connecting, connected, disconnecting }

class VpnStateEvent {
  final VpnStatus status;
  final String? error;
  final DateTime? connectedAt;

  /// What the Psiphon / Tor exit is doing ("Tor 45% · Loading relay descriptors",
  /// "Psiphon reconnecting…"); null otherwise.
  final String? detail;
  const VpnStateEvent(this.status, this.error, this.connectedAt, this.detail);
}

class InstalledApp {
  final String packageName;
  final String label;
  final bool isSystem;
  final Uint8List? icon;
  const InstalledApp(this.packageName, this.label, this.isSystem, this.icon);
}

/// Bridge to the platform's VPN service and BPB core: the Android MethodChannel (see
/// MainActivity.kt) or, on Windows, the bpbcore service (see windows/windows_vpn.dart and
/// core/cmd/bpbcore).
class VpnChannel {
  static const _methods = MethodChannel('bpb/core');
  static const _events = EventChannel('bpb/state');
  static Future<bool>? _supportsAppendHttpProxy;

  /// The Windows build talks to the bpbcore service instead of a MethodChannel.
  static bool get _isWindows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  static Future<bool> get supportsAppendHttpProxy {
    if (_isWindows) return WindowsVpnChannel.supportsAppendHttpProxy;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return Future.value(false);
    }
    return _supportsAppendHttpProxy ??= _methods
        .invokeMethod<bool>('supportsAppendHttpProxy')
        .then((supported) => supported ?? false);
  }

  static Stream<VpnStateEvent> get states => _isWindows
      ? WindowsVpnChannel.states
      : _events.receiveBroadcastStream().map((e) {
          final map = Map<String, dynamic>.from(e as Map);
          final at = (map['connectedAt'] as num?)?.toInt() ?? 0;
          return VpnStateEvent(
            VpnStatus.values.byName(map['state'] as String),
            map['error'] as String?,
            at > 0 ? DateTime.fromMillisecondsSinceEpoch(at) : null,
            map['detail'] as String?,
          );
        });

  /// Asks for the VPN permission / admin rights if needed; true when granted.
  /// Asks for notification permission on Android and, when [vpn], the VPN permission.
  static Future<bool> prepare({bool vpn = true}) async {
    if (_isWindows) return WindowsVpnChannel.prepare(vpn: vpn);
    return await _methods.invokeMethod<bool>('prepare', {'vpn': vpn}) ?? false;
  }

  static Future<void> start({
    required Map<String, dynamic> config,
    required String remark,
    required String perAppMode,
    required List<String> apps,
    required int mtu,
    bool appendHttpProxy = false,
    bool proxyOnly = false,
    String? exit,
    bool exitDirect = false,
    String exitRegion = '',
    String? torBridge,
    List<String> torCustomBridges = const [],
    Map<String, dynamic>? psiphonConfig,
    String? dpiArgs,
    String? sshConfig,
    bool browserDialer = false,
    bool verifyConnection = false,
    Map<String, dynamic>? privacy,
  }) async {
    if (_isWindows) {
      return WindowsVpnChannel.start(
        config: config,
        remark: remark,
        perAppMode: perAppMode,
        apps: apps,
        mtu: mtu,
        appendHttpProxy: appendHttpProxy,
        proxyOnly: proxyOnly,
        exit: exit,
        exitDirect: exitDirect,
        exitRegion: exitRegion,
        torBridge: torBridge,
        torCustomBridges: torCustomBridges,
        psiphonConfig: psiphonConfig,
        sshConfig: sshConfig,
        browserDialer: browserDialer,
        verifyConnection: verifyConnection,
        privacy: privacy,
      );
    }
    return _methods.invokeMethod('start', {
      'config': jsonEncode(config),
      'remark': remark,
      'perAppMode': perAppMode,
      'apps': apps,
      'mtu': mtu,
      'appendHttpProxy': appendHttpProxy,
      'proxyOnly': proxyOnly,
      // Starts that exit process ("psiphon" / "tor"); null for none.
      'exit': exit,
      // The Psiphon / Tor type: the exit connects by itself, not through Xray's psiphon-in / tor-in.
      'exitDirect': exitDirect,
      // The exit's region; "" for the fastest.
      'exitRegion': exitRegion,
      // Tor type: direct, a built-in bridge transport, or custom (torCustomBridges).
      'torBridge': torBridge,
      'torCustomBridges': torCustomBridges,
      // Psiphon config fields for the mode, added to the app's psiphon_config.json (see PsiphonExit.kt).
      'psiphonConfig': psiphonConfig == null ? null : jsonEncode(psiphonConfig),
      // The DPI-bypass core's desync args (see DpiExit.kt); null means its default preset.
      'dpiArgs': dpiArgs,
      'sshConfig': sshConfig,
      // Worker's Browser Dialer: Xray's WebSockets are opened by a WebView (see BrowserDialer.kt).
      'browserDialer': browserDialer,
      'verifyConnection': verifyConnection,
      if (privacy != null) 'privacy': jsonEncode(privacy),
    });
  }

  /// Tests a DNS server through the Go networking module. Latency is the DNS lookup time;
  /// null latency means the server failed its DNS lookup or HTTP 204 validation.
  static Future<({bool ok, double? latency})> checkDns(
    Map<String, dynamic> request,
  ) async {
    if (_isWindows) return WindowsVpnChannel.checkDns(request);
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      throw UnsupportedError(
        'DNS server testing is currently available on Android only.',
      );
    }
    final raw = await _methods.invokeMethod<String>(
      'checkDns',
      jsonEncode(request),
    );
    if (raw == null) throw StateError('DNS test returned no result.');
    final response = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    final ok = response['ok'] == true;
    final latency = response['latency'];
    return (ok: ok, latency: ok && latency is num ? latency.toDouble() : null);
  }

  /// The end of Xray's log for the current/last connection.
  static Future<String> readLog({String log = 'xray'}) async {
    if (_isWindows) return WindowsVpnChannel.readLog(log: log);
    return await _methods.invokeMethod<String>('readLog', {'log': log}) ?? '';
  }

  /// Bytes in each log ("xray", "tor", "psiphon") since the last connect.
  static Future<Map<String, int>> logSizes() async {
    if (_isWindows) return WindowsVpnChannel.logSizes();
    return (await _methods.invokeMapMethod<String, int>('logSizes')) ?? const {};
  }

  static Future<void> clearLog() async {
    if (_isWindows) return WindowsVpnChannel.clearLog();
    return _methods.invokeMethod('clearLog');
  }

  /// Saves [content] as [name] and opens the share sheet so the user picks an app.
  static Future<void> shareFile({
    required String name,
    required String content,
    String title = 'Share',
  }) async {
    if (_isWindows) {
      return WindowsVpnChannel.shareFile(name: name, content: content, title: title);
    }
    return _methods.invokeMethod('shareFile', {
      'name': name,
      'content': content,
      'title': title,
    });
  }

  /// Saves [content] as [name] in Downloads (Android 7-9: a Save-as screen). Returns where
  /// it was saved, or null if the user cancelled.
  static Future<String?> saveFile({
    required String name,
    required String content,
  }) async {
    if (_isWindows) return WindowsVpnChannel.saveFile(name: name, content: content);
    return _methods.invokeMethod<String>('saveFile', {
      'name': name,
      'content': content,
    });
  }

  /// Opens the system file picker and returns the chosen file's name and text, or null if cancelled.
  static Future<({String name, String content})?> pickFile() async {
    if (_isWindows) return WindowsVpnChannel.pickFile();
    final file = await _methods.invokeMapMethod<String, String>('pickFile');
    if (file == null) return null;
    return (name: file['name'] ?? '', content: file['content'] ?? '');
  }

  static Future<void> stop() async {
    if (_isWindows) return WindowsVpnChannel.stop();
    return _methods.invokeMethod('stop');
  }

  /// Starts the setup wizard's Tor with [bridges]; returns its HTTP proxy port (SetupTor.kt).
  static Future<int> startSetupTor(List<String> bridges) async {
    if (_isWindows) return WindowsVpnChannel.startSetupTor(bridges);
    return await _methods.invokeMethod<int>('startSetupTor', {'bridges': bridges}) ?? 0;
  }

  /// The setup wizard's Tor: bootstrap progress (0-100), whether it runs, and why it stopped.
  static Future<({int progress, bool running, String? error})>
  setupTorStatus() async {
    if (_isWindows) return WindowsVpnChannel.setupTorStatus();
    final m =
        await _methods.invokeMapMethod<String, dynamic>('setupTorStatus') ??
        const {};
    return (
      progress: (m['progress'] as int?) ?? 0,
      running: m['running'] == true,
      error: m['error'] as String?,
    );
  }

  static Future<void> stopSetupTor() async {
    if (_isWindows) return WindowsVpnChannel.stopSetupTor();
    return _methods.invokeMethod('stopSetupTor');
  }

  /// Starts the local ECH gateway (networking/), used when Cloudflare can't be reached directly.
  static Future<void> startEchGateway() async {
    if (_isWindows) return WindowsVpnChannel.startEchGateway();
    return _methods.invokeMethod('startEchGateway');
  }

  /// Opens [url] in the browser; false if nothing could handle it.
  static Future<bool> openUrl(String url) async {
    if (_isWindows) return WindowsVpnChannel.openUrl(url);
    try {
      return await _methods.invokeMethod<bool>('openUrl', {'url': url}) ?? false;
    } on PlatformException {
      return false;
    }
  }

  /// Domain Fronting's CA files (bpb-cert.crt / .key) are in the app's storage.
  static Future<bool> mitmCaExists() async {
    if (_isWindows) return WindowsVpnChannel.mitmCaExists();
    return await _methods.invokeMethod<bool>('mitmCaExists') ?? false;
  }

  /// Does the device's browser actually trust Domain Fronting's CA? Windows gets it from
  /// certutil at setup, so the file's existence is the sign; Android installs it by hand in
  /// Settings, and only the device's own CA store knows.
  static Future<bool> mitmCaInstalled() async {
    if (_isWindows) return WindowsVpnChannel.mitmCaExists();
    try {
      return await _methods.invokeMethod<bool>('mitmCaInstalled') ?? false;
    } on PlatformException {
      return false;
    }
  }

  /// Domain Fronting's CA certificate (PEM) as stored on the device, or null.
  /// Windows keeps it in the system store already (certutil), so there the
  /// tunnel probe just trusts the system roots.
  static Future<String?> readMitmCa() async {
    if (_isWindows) return null;
    try {
      return await _methods.invokeMethod<String>('readMitmCa');
    } on PlatformException {
      return null;
    }
  }

  /// The device's Private DNS state. A strict hostname dies under Domain
  /// Fronting (its DoT leaves direct) and takes the whole device's resolution
  /// with it — while the app's own probes never touch the device resolver, so
  /// everything stays green. Windows has no such setting.
  static Future<({bool active, String? serverName})> privateDns() async {
    if (_isWindows) return (active: false, serverName: null);
    try {
      final answer =
          await _methods.invokeMethod<Map<Object?, Object?>>('privateDns');
      return (
        active: answer?['active'] == true,
        serverName: answer?['serverName'] as String?,
      );
    } on PlatformException {
      return (active: false, serverName: null);
    }
  }

  static Future<void> saveMitmCa(MitmCa ca) async {
    if (_isWindows) return WindowsVpnChannel.saveMitmCa(ca);
    return _methods.invokeMethod('saveMitmCa', {'cert': ca.cert, 'key': ca.key});
  }

  /// Opens Android's CA install; on Android 11+ after saving bpb-cert.crt to Downloads,
  /// whose path it returns.
  static Future<String?> installMitmCa() async {
    if (_isWindows) return WindowsVpnChannel.installMitmCa();
    return _methods.invokeMethod<String>('installMitmCa');
  }

  /// Replaces Xray's geo files (geoip.dat, geosite.dat) with [files], each checked against its
  /// SHA-256 (hex) first: none is replaced unless all match. Xray uses them from its next start.
  static Future<void> saveGeoAssets(
    Map<String, ({Uint8List data, String sha256})> files,
  ) async {
    if (_isWindows) return WindowsVpnChannel.saveGeoAssets(files);
    return _methods.invokeMethod('saveGeoAssets', {
      'files': {
        for (final e in files.entries)
          e.key: {'data': e.value.data, 'sha256': e.value.sha256},
      },
    });
  }

  /// The cores' versions, from their own reports: Xray (e.g. 26.10.21) and
  /// the Psiphon (its core's module version) and Tor ("Tor version …") binaries; empty if unknown.
  static Future<({String xray, String psiphon, String tor})> versions() async {
    if (_isWindows) return WindowsVpnChannel.versions();
    final m =
        await _methods.invokeMapMethod<String, String>('versions') ?? const {};
    return (
      xray: m['xray'] ?? '',
      psiphon: m['psiphon'] ?? '',
      tor: m['tor'] ?? '',
    );
  }

  /// The installed app's version (from pubspec.yaml) and the device's architectures, preferred first.
  static Future<({String version, List<String> abis})> appInfo() async {
    if (_isWindows) return WindowsVpnChannel.appInfo();
    final m =
        await _methods.invokeMapMethod<String, dynamic>('appInfo') ?? const {};
    return (
      version: '${m['version'] ?? ''}',
      abis: (m['abis'] as List? ?? const []).map((e) => '$e').toList(),
    );
  }

  /// Delay in ms through the running tunnel.
  static Future<int> measureDelay() async {
    if (_isWindows) return WindowsVpnChannel.measureDelay();
    final ms = await _methods.invokeMethod<int>('measureDelay');
    return ms ?? -1;
  }

  /// Get My IP through the running tunnel.
  static Future<({String ip, String? isp})?> getMyIp(String url) async {
    if (_isWindows) return WindowsVpnChannel.getMyIp(url);
    final geo = await _methods.invokeMapMethod<String, String>('getMyIp', {
      'url': url,
    });
    if (geo == null) return null;
    final flag = countryFlag(geo['country_code'] as String);
    final ip = geo['ip'] as String;
    final isp = geo['organization_name'];
    return (ip: '$flag $ip', isp: isp);
  }

  /// Get My IP with the full geo fields (country, city, timezone) for the privacy checks.
  /// On Android the same geo endpoints answer; the map carries what the service gave us.
  static Future<Map<String, String>> getMyIpGeo(String url) async {
    if (_isWindows) return WindowsVpnChannel.getMyIpGeo(url);
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return {};
    final geo = await _methods.invokeMapMethod<String, String>('getMyIp', {
      'url': url,
    });
    return geo ?? {};
  }

  /// The system's location-trace state: the zone Windows reports, whether the mask is on
  /// and the Location Services state (windows/windows_vpn.dart, bpbcore privacyStatus).
  static Future<Map<String, dynamic>?> privacyStatus() async {
    if (_isWindows) return WindowsVpnChannel.privacyStatus();
    return null; // Android masks at the VpnService layer; nothing to report here
  }

  /// The SSH exit's server key (SHA256:…), pinned or learned on its first connection; "" if none.
  static Future<String> sshHostKey() async {
    if (_isWindows) return WindowsVpnChannel.sshHostKey();
    return await _methods.invokeMethod<String>('sshHostKey') ?? '';
  }

  /// Proxied traffic: bytes in the last second and since connecting, sampled by the
  /// VPN service (which also shows proxy and direct rates in its notification).
  static Future<({int up, int down, int totalUp, int totalDown})>
  traffic() async {
    if (_isWindows) return WindowsVpnChannel.traffic();
    final m = await _methods.invokeMapMethod<String, int>('trafficStats');
    return (
      up: m?['proxyUp'] ?? 0,
      down: m?['proxyDown'] ?? 0,
      totalUp: m?['proxyUpTotal'] ?? 0,
      totalDown: m?['proxyDownTotal'] ?? 0,
    );
  }

  /// Bytes other apps' traffic entered the TUN with (the tun inbound's counters), since
  /// connecting. Null when not connected, or on Windows, whose service protocol doesn't
  /// carry the inbound counters (the TUN row is Android evidence).
  static Future<({int upTotal, int downTotal})?> tunTraffic() async {
    if (_isWindows) return null;
    final m = await _methods.invokeMapMethod<String, int>('tunTraffic');
    if (m == null) return null;
    return (upTotal: m['upTotal'] ?? 0, downTotal: m['downTotal'] ?? 0);
  }

  static Future<List<InstalledApp>> installedApps() async {
    if (_isWindows) return WindowsVpnChannel.installedApps();
    final list =
        await _methods.invokeListMethod<Map>('installedApps') ?? const [];
    return list
        .map(
          (m) => InstalledApp(
            m['package'] as String,
            m['label'] as String,
            m['system'] as bool? ?? false,
            m['icon'] as Uint8List?,
          ),
        )
        .toList();
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/cf_account.dart';
import '../models/settings.dart';
import '../models/theme_color.dart';
import '../services/cloudflare_api.dart';
import '../services/diag_report.dart';
import '../services/geo_assets.dart';
import '../services/local_proxy.dart';
import '../services/masque.dart';
import '../services/mitm_ca.dart';
import '../services/cloudflare_client.dart';
import '../services/my_ip.dart';
import '../services/net_errors.dart';
import '../services/scanner_channel.dart';
import '../services/tor_bridges.dart';
import '../services/updates.dart';
import '../services/vpn_channel.dart';
import '../services/warp.dart';
import '../services/xray_config.dart';

/// The app's state. Settings live in three stores (see models/settings.dart): the profile,
/// [device] (this phone only) and secrets (the Cloudflare accounts with their tokens, UUIDs
/// and deployments, encrypted). Each deployment has its own VLESS settings.
class AppState extends ChangeNotifier {
  static const _kProfile = 'profile';
  static const _kDevice = 'device';
  static const _kSecretAccounts = 'cloudflareAccounts';

  /// In the core's error when the SSH server presents a different key than the remembered one.
  static const _sshKeyChanged = 'host key changed';

  late SharedPreferences _prefs;
  final _secrets = const FlutterSecureStorage();

  /// The stored profile, without the VLESS part (that's each deployment's).
  Profile _stored = const Profile();
  Profile? _profile;

  /// How configs are built: the stored profile with the selected deployment's VLESS settings.
  Profile get profile => _profile ??= _stored.updated('vless', vless.toJson());

  DeviceSettings device = const DeviceSettings();

  /// Cloudflare accounts saved on this device, each with the deployments this install made in
  /// it (secret: tokens and UUIDs).
  List<SavedCfAccount> cfAccounts = [];

  /// Every deployment of the accounts in use: those with both Workers and Pages deployed.
  List<({SavedCfAccount account, Deployment deployment})> get deployments => [
    for (final a in cfAccounts.where((a) => a.isComplete))
      for (final d in a.deployments) (account: a, deployment: d),
  ];

  /// How [DeviceSettings.deployment] names a deployment.
  static String deploymentKey(SavedCfAccount a, Deployment d) =>
      '${a.id}/${d.type.name}';

  /// The deployment Worker mode connects to and Settings → VLESS edits (the first by default).
  ({SavedCfAccount account, Deployment deployment})? get selected {
    final all = deployments;
    return all
            .where(
              (e) =>
                  deploymentKey(e.account, e.deployment) == device.deployment,
            )
            .firstOrNull ??
        all.firstOrNull;
  }

  void selectDeployment(SavedCfAccount a, Deployment d) =>
      write('device.deployment', deploymentKey(a, d));

  /// Uses [a], with the same deployment type as now when it has one.
  void selectAccount(SavedCfAccount a) => selectDeployment(
    a,
    a.deployment(selected?.deployment.type ?? WorkerType.workers) ??
        a.deployments.first,
  );

  /// The selected deployment's VLESS settings.
  VlessSettings get vless =>
      selected?.deployment.vless ?? const VlessSettings();

  /// The selected deployment, as configs use it.
  ActiveWorker? get worker {
    final s = selected;
    if (s == null) return null;
    final d = s.deployment;
    return ActiveWorker(
      accountId: s.account.id,
      name: d.name,
      type: d.type,
      host: d.host,
      customDomain: d.customDomain,
    );
  }

  /// The selected deployment's VLESS UUID.
  String? get workerUuid => selected?.account.uuid;

  /// Default private DoH endpoints used before the DNS settings page has saved selections.
  List<String> get defaultPrivateDnsServers {
    if (profile.serverless.dnsSettings.fakeSniServers) return const [];
    final current = selected;
    final id = workerUuid;
    if (current == null || id == null) return const [];
    final customDomain = worker?.customDomain;
    return {
      for (final entry in deployments.where(
        (entry) => entry.account.id == current.account.id,
      ))
        'https://${entry.deployment.host}/$id',
      if (customDomain != null) 'https://$customDomain/$id',
    }.toList();
  }

  /// App theme colour and light/dark mode. Separate notifiers so only the theme rebuilds.
  final themeColor = ValueNotifier(ThemeColor.blue);
  final themeMode = ValueNotifier(ThemeMode.system);

  VpnStatus status = VpnStatus.disconnected;
  String? error;
  DateTime? connectedAt;

  /// Settings changed while connected; reconnect to apply them.
  bool needsReconnect = false;

  /// What the Psiphon / Tor exit is doing (progress while connecting, or reconnecting).
  String? exitDetail;

  /// Set when a MASQUE connect found its H3 transport dead (UDP blocked) and switched the
  /// stored Transport to H2 before connecting: shown on the status card until it changes.
  String? masqueTransportNote;

  /// Domain Fronting: whether the device's browser actually trusts the CA — Android
  /// installs it by hand in Settings, and until it does, the MITM'd sites (Google, Meta,
  /// Fastly-hosted, Reddit, …) stay closed in the browser even though the connection and
  /// its ping work. Checked once per connection; null = not checked / not relevant
  /// (Windows gets the CA from certutil at setup).
  bool? mitmCaTrusted;
  bool get mitmCaUntrusted => mitmCaTrusted == false;

  /// The setup wizard is installing or showing its last page: keep it on screen even
  /// though a worker now exists.
  bool setupInProgress = false;

  /// Whether the app still needs the setup wizard: never finished (installs from before the
  /// flag count as finished when they have a deployment), or showing its last page.
  bool get needsSetup =>
      (!device.setupDone && deployments.isEmpty) || setupInProgress;

  /// Marks the wizard finished and leaves it.
  void finishSetup() {
    setupInProgress = false;
    write('device.setupDone', true);
  }

  void setSetupInProgress(bool value) {
    if (setupInProgress == value) return;
    setupInProgress = value;
    notifyListeners();
  }

  int upSpeed = 0;
  int downSpeed = 0;

  /// Bytes sent/received since the current connection started.
  int totalUp = 0;
  int totalDown = 0;
  int? pingMs;
  bool pinging = false;

  /// Exit IPs seen by Cloudflare-hosted and other sites (while connected).
  MyIps? myIps;
  bool loadingIps = false;

  /// The exit's country as the world sees it for the general traffic ('IR' = Iran visible).
  String? exitCountry;

  /// True when Iran stayed visible after the shield's self-check and its fix attempts.
  bool shieldAlarm = false;

  /// The connectedAt of the session whose self-check already ran (one per session).
  DateTime? _shieldCheckedSession;

  /// One fix attempt (shield on / fresh exit) per connect episode; reset on disconnect and
  /// on a healthy check, so a stubborn exit can't cause reconnect after reconnect.
  bool _shieldFixTried = false;

  /// This phone's address on Wi-Fi / hotspot / USB tethering (null on mobile data only).
  String? lanIp;

  /// Workers requests in the last 24 hours for the active worker's account.
  ({int total, int worker})? usage;
  bool loadingUsage = false;
  String? usageError;

  StreamSubscription<VpnStateEvent>? _stateSub;
  Timer? _trafficTimer;
  Timer? _lanTimer;

  bool get isConnected => status == VpnStatus.connected;
  bool get isBusy =>
      status == VpnStatus.connecting || status == VpnStatus.disconnecting;

  // region connection type

  /// The connection types that can be used: Worker with an account that has both deployments,
  /// WARP / MASQUE once registered, SSH when configured; Psiphon, Tor and Serverless always.
  List<ConnectionMode> get availableModes => [
    for (final m in const [
      ConnectionMode.worker,
      ConnectionMode.masque,
      ConnectionMode.warp,
      ConnectionMode.psiphon,
      ConnectionMode.tor,
      ConnectionMode.ssh,
      ConnectionMode.serverless,
    ])
      if (switch (m) {
        ConnectionMode.worker => deployments.isNotEmpty,
        ConnectionMode.warp => profile.warp.account != null,
        ConnectionMode.masque => profile.masque.account != null,
        ConnectionMode.ssh => profile.ssh.isConfigured,
        _ => true,
      })
        m,
  ];

  /// The chosen type, or the first available one when it can't be used (yet).
  ConnectionMode get mode {
    final chosen =
        ConnectionMode.values.asNameMap()[device.connectionType] ??
        ConnectionMode.worker;
    final available = availableModes;
    return available.contains(chosen) ? chosen : available.first;
  }

  /// Types with a Mode row on the home page: Worker's and WARP's variant, Serverless's mode or
  /// Tor's bridge.
  bool get hasModeOption =>
      mode.hasVariants ||
      mode == ConnectionMode.masque ||
      mode == ConnectionMode.serverless ||
      mode == ConnectionMode.tor;

  /// The current type's variant (Worker and WARP; [ConnectionVariant.normal] for the others).
  ConnectionVariant get variant {
    final name = switch (mode) {
      ConnectionMode.worker => device.workerVariant,
      ConnectionMode.warp => device.warpVariant,
      _ => null,
    };
    return ConnectionVariant.values.asNameMap()[name] ??
        ConnectionVariant.normal;
  }

  /// Proxy mode: only the local SOCKS/HTTP proxy, no VPN.
  bool get proxyMode => device.appMode == AppMode.proxy;

  void setMode(ConnectionMode value) =>
      write('device.connection.type', value.name);

  /// Switches the current type's (Worker / WARP) variant.
  void setVariant(ConnectionVariant value) {
    if (!mode.hasVariants) return;
    write('device.connection.${mode.name}Variant', value.name);
  }

  MasqueVariant get masqueVariant => XrayConfigBuilder.masqueVariantOf(device);

  void setMasqueVariant(MasqueVariant value) =>
      write('device.connection.masqueVariant', value.name);

  ServerlessMode get serverlessMode =>
      XrayConfigBuilder.serverlessModeOf(device);

  void setServerlessMode(ServerlessMode value) =>
      write('device.connection.serverlessMode', value.name);

  /// Domain Fronting's CA files (bpb-cert.crt / .key) are on this device.
  Future<bool> hasMitmCa() => VpnChannel.mitmCaExists();

  /// Creates Domain Fronting's CA on first use, then opens Android's CA install. Returns where
  /// bpb-cert.crt was saved (Android 11+), or null.
  Future<String?> installMitmCa() async {
    if (!await VpnChannel.mitmCaExists()) {
      await VpnChannel.saveMitmCa(await Isolate.run(MitmCa.generate));
    }
    return VpnChannel.installMitmCa();
  }

  void setAppMode(AppMode value) => write('device.appMode', value.name);

  /// Windows' "Start with Windows" switch: stores the choice and maintains the
  /// HKCU Run entry, which launches the app with --background (hidden in the tray,
  /// nothing connects). Plain reg.exe writes; no admin rights, per-user only.
  Future<void> setAutoStart(bool value) async {
    if (!Platform.isWindows || device.autoStart == value) return;
    _setDevice(device.updated('autoStart', value), reconnect: false);
    const runKey = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
    try {
      if (value) {
        await Process.run('reg', [
          'add',
          runKey,
          '/v',
          'BPB-VPN',
          '/t',
          'REG_SZ',
          '/d',
          '"${Platform.resolvedExecutable}" --background',
          '/f',
        ]);
      } else {
        await Process.run('reg', [
          'delete',
          runKey,
          '/v',
          'BPB-VPN',
          '/f',
        ]);
      }
    } catch (_) {
      // The registry write failed (policy, antivirus): don't store a lie.
      _setDevice(device.updated('autoStart', !value), reconnect: false);
    }
  }


  /// The exit node in use with the current type (chosen per type; Serverless has no chain proxy).
  ExitNode get exitNode =>
      XrayConfigBuilder.exitFor(mode, device, profile.chains);

  void setExitNode(ExitNode value) =>
      write('device.exit.nodes.${mode.name}', value.name);

  /// The chain proxies the current type can carry, and the one it exits through.
  List<ChainProxy> get usableChains =>
      XrayConfigBuilder.chainsFor(mode, profile.chains);
  ChainProxy? get exitChain =>
      XrayConfigBuilder.chainFor(mode, device, profile.chains);

  void setExitChain(ChainProxy chain) =>
      write('device.exit.chains.${mode.name}', chain.id);

  /// Adds chain proxies (Settings → Chain proxies).
  void addChains(List<ChainProxy> chains) => write('chains', [
    for (final c in [...profile.chains, ...chains]) c.toJson(),
  ]);

  void deleteChain(ChainProxy chain) => write('chains', [
    for (final c in profile.chains)
      if (c.id != chain.id) c.toJson(),
  ]);

  /// [region]: an exitRegions code, or empty for the fastest (any region).
  void setExitRegion(String region) => write('device.exit.region', region);

  /// Tor type: a torBridges name.
  void setTorBridge(String bridge) =>
      write('device.connection.torBridge', bridge);

  void setThemeColor(ThemeColor value) =>
      write('device.theme.color', value.name);

  void setThemeMode(ThemeMode value) => write('device.theme.mode', value.name);

  // endregion

  // region configs

  XrayConfigBuilder get builder => XrayConfigBuilder(
    profile,
    device,
    worker: worker,
    uuid: workerUuid,
    defaultPrivateDnsServers: defaultPrivateDnsServers,
  );

  /// Builds the config used for both display and connection startup.
  Future<XrayBuild> buildConfig() => builder.build(mode, variant: variant);

  // endregion

  // region init

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    _stored = Profile.fromJson(_decodeMap(_prefs.getString(_kProfile)))
        .updated('vless', null);
    device = DeviceSettings.fromJson(_decodeMap(_prefs.getString(_kDevice)));
    if (_prefs.containsKey('configOverrides')) {
      await _prefs.remove('configOverrides');
    }

    try {
      final accounts = await _secrets.read(key: _kSecretAccounts);
      if (accounts != null) {
        cfAccounts = (jsonDecode(accounts) as List)
            .whereType<Map>()
            .map((e) => SavedCfAccount.fromJson(Map<String, dynamic>.from(e)))
            .whereType<SavedCfAccount>()
            .toList();
      }
    } catch (_) {
      // Unreadable secrets (e.g. restored from another device): set up again.
    }
    _applyDeviceSideEffects();

    _stateSub = VpnChannel.states.listen(_onVpnState);
    CloudflareClient.tunnelPort = () => isConnected ? LocalProxy.port : null;
    notifyListeners();
    _redeployDue();
    unawaited(refreshUsage());
    unawaited(refreshLocalIps());
    _lanTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => refreshLocalIps(),
    );
  }

  static Map<String, dynamic> _decodeMap(String? raw) {
    if (raw == null) return {};
    try {
      final v = jsonDecode(raw);
      return v is Map ? Map<String, dynamic>.from(v) : {};
    } catch (_) {
      return {};
    }
  }

  @override
  void dispose() {
    _stateSub?.cancel();
    _trafficTimer?.cancel();
    _lanTimer?.cancel();
    super.dispose();
  }

  // endregion

  // region reading and writing settings

  /// A setting by path: "device.…" reads [device], anything else [profile]
  /// (e.g. "vless.ech.enabled", the selected deployment's).
  Object? read(String path) => path.startsWith('device.')
      ? readPath(device.toJson(), path.substring(7))
      : readPath(profile.toJson(), path);

  String readString(String path) => '${read(path) ?? ''}';

  bool readBool(String path) => read(path) == true;

  int readInt(String path) => (read(path) as num?)?.toInt() ?? 0;

  List<String> readList(String path) =>
      (read(path) as List? ?? const []).map((e) => '$e').toList();

  /// Sets a setting by path (see [read]). Empty strings mean "not set".
  void write(String path, Object? value) {
    if (value is String && value.trim().isEmpty) value = null;
    if (path.startsWith('device.')) {
      _setDevice(
        device.updated(path.substring(7), value),
        reconnect: !path.startsWith('device.theme.'),
      );
    } else if (path.startsWith('vless.')) {
      _setVless(
        VlessSettings.parse(
          writePath(vless.toJson(), path.substring(6), value),
        ),
      );
    } else {
      _setProfile(profile.updated(path, value));
    }
  }

  /// Stores [value]; its VLESS part goes to the selected deployment.
  void _setProfile(Profile value) {
    _stored = value.updated('vless', null);
    _profile = null;
    _prefs.setString(_kProfile, jsonEncode(_stored.toSparseJson()));
    _markChangedWhileConnected();
    if (jsonEncode(value.vless.toJson()) != jsonEncode(vless.toJson())) {
      _setVless(value.vless);
    }
    notifyListeners();
  }

  /// Saves the selected deployment's VLESS settings. A new proxy IPs list or fallback website
  /// (its ENV) is deployed right away.
  void _setVless(VlessSettings value) {
    final s = selected;
    if (s == null) return;
    final old = s.deployment.vless;
    final envChanged =
        jsonEncode(old.proxyIps) != jsonEncode(value.proxyIps) ||
        old.fallbackUrl != value.fallbackUrl;
    _putDeployment(
      s.account,
      s.deployment.copyWith(vless: value, pending: envChanged ? true : null),
    );
    _markChangedWhileConnected();
    notifyListeners();
    if (envChanged) unawaited(redeploy(s.account, s.deployment.type));
  }

  void _setDevice(DeviceSettings value, {bool reconnect = true}) {
    device = value;
    _profile = null;
    _prefs.setString(_kDevice, jsonEncode(device.toSparseJson()));
    _applyDeviceSideEffects();
    if (reconnect) _markChangedWhileConnected();
    notifyListeners();
  }

  void _applyDeviceSideEffects() {
    LocalProxy.credentials = device.lanAuth;
    themeColor.value =
        ThemeColor.values.asNameMap()[device.themeColor] ?? ThemeColor.blue;
    themeMode.value =
        ThemeMode.values.asNameMap()[device.themeMode] ?? ThemeMode.system;
  }

  /// Defaults everywhere except the private parts and the configured clean IPs and endpoints.
  void resetSettings() {
    final current = profile;
    _setProfile(
      current
          .keepingPrivate(const Profile())
          .updated('vless.cleanIps', current.vless.cleanIps)
          .updated('warp.endpoints', current.warp.endpoints)
          .updated('masque.endpoints', current.masque.endpoints),
    );
  }

  /// Clears everything the setup wizard created and brings the first-run wizard back from its
  /// first step: the Cloudflare accounts (their workers and Pages projects are deleted from
  /// Cloudflare too — best effort, so it also works offline), the registered WARP and MASQUE
  /// accounts and the finished-setup marks. The learned endpoints stay (like [resetSettings]);
  /// with [resetAllSettings] every other setting returns to its defaults as well.
  Future<void> runSetupAgain({bool resetAllSettings = false}) async {
    for (final account in [...cfAccounts]) {
      try {
        await removeCfAccount(account);
      } catch (_) {
        // Cloudflare unreachable or refusing: the workers stay there, the device forgets them.
        await removeCfAccount(account, cleanUp: false).catchError((_) {});
      }
    }
    final current = profile;
    var next = current
        .updated('warp.account', null)
        .updated('masque.account', null);
    if (resetAllSettings) {
      next = next
          .keepingPrivate(const Profile())
          .updated('vless.cleanIps', current.vless.cleanIps)
          .updated('warp.endpoints', current.warp.endpoints)
          .updated('masque.endpoints', current.masque.endpoints);
    }
    _setProfile(next);
    write('device.setupDone', false);
    setSetupInProgress(true);
  }

  void _markChangedWhileConnected() {
    if (status != VpnStatus.disconnected) needsReconnect = true;
  }

  // endregion

  // region settings file

  static const _settingsFileFormat = 'bpb-settings';

  /// A settings file to share: the profile (VLESS: the selected deployment's) without the
  /// private parts.
  String exportSettingsFile() => const JsonEncoder.withIndent('  ').convert({
    'format': _settingsFileFormat,
    'exportedAt': DateTime.now().toUtc().toIso8601String(),
    'profile': profile.toExportJson(),
  });

  /// Applies a file from [exportSettingsFile] (its VLESS settings to the selected deployment);
  /// the private parts and device settings stay. Throws [FormatException] if [text] isn't a
  /// settings file.
  void importSettingsFile(String text) {
    final Object? data;
    try {
      data = jsonDecode(text);
    } on FormatException {
      throw const FormatException("This file isn't valid JSON.");
    }
    if (data is! Map ||
        data['format'] != _settingsFileFormat ||
        data['profile'] is! Map) {
      throw const FormatException("This isn't a BPB settings file.");
    }
    final imported = Profile.fromJson(
      Map<String, dynamic>.from(data['profile'] as Map),
    );
    _setProfile(profile.keepingPrivate(imported));
  }

  // endregion

  // region VPN

  void _onVpnState(VpnStateEvent event) {
    final wasConnected = status == VpnStatus.connected;
    final sameSession = connectedAt != null && connectedAt == event.connectedAt;
    status = event.status;
    error = event.error;
    connectedAt = event.connectedAt;
    exitDetail = event.detail;
    if (error != null && error!.contains(_sshKeyChanged) && profile.ssh.hostKey.isNotEmpty) {
      // The server presented another key (rebuilt or replaced): forget the old one, so the next
      // connection trusts the new key.
      _storeSshHostKey(null);
      error = "The SSH server's key changed. Connect again to trust the new key.";
    }
    if (status == VpnStatus.connected) {
      _startTrafficTimer();
      if (!wasConnected && !sameSession) {
        needsReconnect = false;
        totalUp = totalDown = 0;
        if (mode == ConnectionMode.ssh) unawaited(_rememberSshHostKey());
        unawaited(refreshMyIps());
        unawaited(_shieldSelfCheck());
        unawaited(refreshUsage());
        unawaited(_checkMitmCaTrust());
        _redeployDue(); // The API may only be reachable through the tunnel.
      }
    } else {
      _trafficTimer?.cancel();
      upSpeed = downSpeed = 0;
      if (status == VpnStatus.disconnected) {
        pingMs = null;
        needsReconnect = false;
        _shieldFixTried = false;
        mitmCaTrusted = null;
        unawaited(refreshMyIps()); // Fetch local ISP IP when disconnected
      }
    }
    notifyListeners();
  }

  /// Whether the device's browser trusts Domain Fronting's CA: Android installs it by
  /// hand in Settings, and until it does the MITM'd sites stay closed in the browser
  /// (the connection itself, and its ping, work regardless — the core trusts its own CA).
  Future<void> _checkMitmCaTrust() async {
    if (mode != ConnectionMode.serverless ||
        serverlessMode != ServerlessMode.domainFronting) {
      mitmCaTrusted = null;
      notifyListeners();
      return;
    }
    mitmCaTrusted = await VpnChannel.mitmCaInstalled();
    notifyListeners();
  }

  /// Re-checks after the user installs the CA (the status card's button).
  Future<void> refreshMitmCaTrust() => _checkMitmCaTrust();

  /// Stores the SSH server's key, or forgets it with null. Not a setting the user changed, so it
  /// doesn't flag "reconnect needed" like [write] does.
  void _storeSshHostKey(String? key) {
    _stored = _stored.updated('ssh.hostKey', key);
    _profile = null;
    _prefs.setString(_kProfile, jsonEncode(_stored.toSparseJson()));
  }

  /// After connecting through SSH: remembers the server's key if none is remembered yet, so later
  /// connections only trust that server. The user never sees or edits it.
  Future<void> _rememberSshHostKey() async {
    if (profile.ssh.hostKey.isNotEmpty) return;
    try {
      final key = await VpnChannel.sshHostKey();
      if (key.isNotEmpty && profile.ssh.hostKey.isEmpty) _storeSshHostKey(key);
    } catch (_) {
      // The core is stopping; the next connection remembers it.
    }
  }

  void _startTrafficTimer() {
    _trafficTimer?.cancel();
    _trafficTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      try {
        final t = await VpnChannel.traffic();
        upSpeed = t.up;
        downSpeed = t.down;
        totalUp = t.totalUp;
        totalDown = t.totalDown;
        notifyListeners();
      } catch (_) {
        // Core stopping; ignore.
      }
    });
  }

  Future<void> toggle() =>
      status == VpnStatus.disconnected ? connect() : disconnect();

  Future<void> connect() async {
    if (isBusy) return;
    error = null;
    masqueTransportNote = null;
    status = VpnStatus.connecting;
    notifyListeners();
    try {
      if (!await VpnChannel.prepare(vpn: !proxyMode)) {
        throw StateError('VPN permission denied');
      }
      // First WARP / MASQUE connection: register the account, which also gives its endpoints.
      final warp = profile.warp, masque = profile.masque;
      if (mode.isWarp && (warp.account == null || warp.endpoints.isEmpty)) {
        await renewWarpAccount();
      }
      if (mode == ConnectionMode.masque &&
          (masque.account == null || masque.endpoints.isEmpty)) {
        await renewMasqueAccount();
      }
      // H3 rides on QUIC/UDP, which many networks drop whole: probe an endpoint through the
      // scanner's real MASQUE H3 handshake first, and fall back to H2 (TCP + TLS) when it
      // gets no answer, so the connect attempt is never spent on a transport that is blocked.
      if (mode == ConnectionMode.masque && profile.masque.transport == 'h3') {
        final h3Answers = await probeMasqueH3();
        if (h3Answers == false) {
          write('masque.transport', 'h2');
          // The write marks the profile changed-while-connected, but the connect that is
          // starting right now already builds with the new transport.
          needsReconnect = false;
          masqueTransportNote =
              'H3 (QUIC) got no answer on this network — Transport switched to H2 (TCP).';
          notifyListeners();
        }
      }
      if (mode == ConnectionMode.serverless &&
          serverlessMode == ServerlessMode.domainFronting &&
          !await VpnChannel.mitmCaExists()) {
        throw StateError(
          'Install the MITM certificate first: Settings → Serverless.',
        );
      }
      final current = selected;
      if (mode == ConnectionMode.worker &&
          current != null &&
          current.deployment.version < CloudflareApi.minWorkerVersion) {
        if (isDeploying(current.account, current.deployment)) {
          throw StateError(
            'Worker is updating. Wait for the update to finish.',
          );
        }
        final err = deployErrors[deploymentKey(current.account, current.deployment)];
        throw StateError(
          err != null
              ? 'Worker update failed ($err). Update it first: Settings → Cloudflare accounts.'
              : 'Update the worker first: Settings → Cloudflare accounts.',
        );
      }
      await _start();
    } catch (e) {
      status = VpnStatus.disconnected;
      error = e is StateError ? e.message : '$e';
      notifyListeners();
    }
  }

  Future<void> disconnect() => VpnChannel.stop();

  Future<void> reconnect() async {
    if (status == VpnStatus.disconnected) return connect();
    // Starting again replaces the running session in the service.
    needsReconnect = false;
    // Switching from Proxy to VPN mode needs the VPN permission.
    if (!await VpnChannel.prepare(vpn: !proxyMode)) {
      error = 'VPN permission denied';
      notifyListeners();
      return;
    }
    try {
      await _start();
    } catch (e) {
      error = e is StateError ? e.message : '$e';
      notifyListeners();
    }
  }

  Future<void> _start() async {
    final build = await buildConfig();
    // The Psiphon / Tor types connect directly. As an exit, Psiphon / Tor run only when the
    // config has their upstream inbound.
    final exitType = switch (mode) {
      ConnectionMode.psiphon => ExitNode.psiphon,
      ConnectionMode.tor => ExitNode.tor,
      _ => null,
    };
    final inbounds = (build.config['inbounds'] as List?) ?? const [];
    bool hasInbound(String tag) =>
        inbounds.any((i) => i is Map && i['tag'] == tag);
    final dnsMode =
        mode == ConnectionMode.serverless &&
        serverlessMode == ServerlessMode.dns;
    // The DPI core is the connection's engine: its process must start with Xray (no exit
    // inbound involved), and its args come from the serverless settings. Android only: the
    // core ships in the Android build.
    final dpiMode =
        mode == ConnectionMode.serverless &&
        serverlessMode == ServerlessMode.dpi &&
        Platform.isAndroid;
    // SSH is the connection; a selected Tor / Psiphon exit runs through its Xray inbound.
    final exit = dnsMode
        ? null
        : dpiMode
        ? 'byedpi'
        : exitType?.name ??
              const [
                'psiphon',
                'tor',
              ].where((name) => hasInbound('$name-in')).firstOrNull;
    // The Psiphon / Tor types are already named after their exit.
    final exitInRemark = exit != null && exitType == null && exit != 'byedpi';
    await VpnChannel.start(
      config: build.config,
      // Shown after the app name in the notification header: "BPB · Fragment · Psiphon".
      remark: [
        mode.label,
        if (exitInRemark)
          XrayConfigBuilder.exitLabel(ExitNode.values.byName(exit)),
        if (proxyMode) 'Proxy',
      ].join(' · '),
      perAppMode: device.perAppMode.name,
      apps: device.perAppApps,
      mtu: device.mtu,
      appendHttpProxy: device.appendHttpProxy,
      proxyOnly: proxyMode,
      exit: exit,
      exitDirect: exitType != null,
      exitRegion: dnsMode ? '' : device.exitRegion,
      torBridge: mode == ConnectionMode.tor ? device.torBridge : null,
      torCustomBridges: profile.tor.bridges,
      psiphonConfig: exit == 'psiphon'
          ? XrayConfigBuilder.psiphonConfigFor(mode, device)
          : null,
      dpiArgs: dpiMode
          ? (profile.serverless.dpiArgs.trim().isEmpty
                ? XrayConfigBuilder.dpiDefaultArgs
                : profile.serverless.dpiArgs.trim())
          : null,
      sshConfig: mode == ConnectionMode.ssh
          ? jsonEncode(profile.ssh.toJson())
          : null,
      browserDialer:
          mode == ConnectionMode.worker &&
          variant == ConnectionVariant.browserDialer,
      verifyConnection: mode.verifiesConnection,
      // The location-trace mask (bpbcore privacy.go): VPN mode only, Proxy mode never
      // elevates and only covers proxy-aware apps anyway.
      privacy: proxyMode
          ? null
          : {
              'timezone': device.privacyTimezone,
              'timezoneZone': device.privacyTimezoneZone,
              'location': device.privacyLocation,
            },
    );
  }

  bool renewingWarp = false;

  /// Registers a fresh WARP account.
  Future<void> renewWarpAccount() async {
    if (renewingWarp) return;
    renewingWarp = true;
    notifyListeners();
    try {
      final reg = await const WarpRegistrar().register();
      write('warp.account', reg.account.toJson());
      // Its endpoints: the v4 / v6 addresses Cloudflare offered, on each port (Best Ping picks).
      write('warp.endpoints', reg.endpoints);
    } on WarpException catch (e) {
      throw e.network
          ? NetworkStateError(
              'Cloudflare WARP is not reachable from this network. Connect in another mode '
              '(e.g. Psiphon) and try again, or retry through Tor.',
            )
          : StateError(e.message);
    } finally {
      renewingWarp = false;
      notifyListeners();
    }
  }

  bool renewingMasque = false;

  /// Registers a fresh WARP account enrolled for MASQUE, like [renewWarpAccount].
  Future<void> renewMasqueAccount() async {
    if (renewingMasque) return;
    renewingMasque = true;
    notifyListeners();
    try {
      final reg = await const MasqueRegistrar().register();
      write('masque.account', reg.account.toJson());
      write('masque.endpoints', reg.endpoints);
    } on MasqueException catch (e) {
      throw e.network
          ? NetworkStateError(
              'Cloudflare WARP is not reachable from this network. Connect in another mode '
              '(e.g. Psiphon) and try again, or retry through Tor.',
            )
          : StateError(e.message);
    } finally {
      renewingMasque = false;
      notifyListeners();
    }
  }

  /// One scanner probe of a stored endpoint with the real MASQUE H3 handshake: true when it
  /// answered, false when it finished with no working endpoint, null when the scanner could
  /// not run (unsupported, busy, no account) — "unknown", so the caller keeps the configured
  /// transport.
  Future<bool?> probeMasqueH3() async {
    if (!ScannerChannel.isSupported) return null;
    final endpoints = profile.masque.endpoints;
    // Prefer an IPv4 endpoint: IPv6 rarely exists on the networks where QUIC is blocked.
    final endpoint = endpoints.firstWhere(
      (e) => !Uri.http(e).host.contains(':'),
      orElse: () => endpoints.firstOrNull ?? '',
    );
    if (endpoint.isEmpty) return null;
    try {
      final uri = Uri.http(endpoint);
      final host = uri.host;
      final port = uri.port == 0 ? 443 : uri.port;
      final v6 = host.contains(':');
      final sni = builder.scannerDomain(masque: true);
      final outbound = builder.scannerOutbound(
        protocol: 'masque-h3',
        mode: 'normal',
        domain: sni,
        port: port,
      );
      return await ScannerChannel.probe(options: {
        'protocol': 'masque-h3',
        'mode': 'normal',
        'sni': sni,
        'port': port,
        'cidrs': ['$host/${v6 ? 128 : 32}'],
        'enableIpv6': false,
        'probeCount': 1,
        'outputCount': 1,
        'attemptCount': 2,
        'attemptInterval': 50,
        'probeInterval': 200,
        'outbound': outbound,
        'probeUrl': XrayConfigBuilder.probeUrl,
      });
    } catch (_) {
      return null; // the scanner is a pre-flight, never a reason to fail the connect
    }
  }

  // region connection auto-test (Settings → Diagnostics, v1.4.8)

  bool autoTestRunning = false;
  final List<AutoTestStep> autoTestSteps = [];
  String? autoTestSummary;

  /// Tries every plausible MASQUE / WARP configuration in turn — the steps the
  /// diagnostics pointed at (H3 first since UDP passes where TLS is dropped, H2
  /// + Fragment to hide the SNI, the rarely-blocked zt-masque name, WARP) —
  /// keeps the first one that connects, and restores the original settings when
  /// none does. The user watches each attempt live on the Diagnostics page.
  Future<void> runConnectionAutoTest() async {
    if (autoTestRunning || planConnectRunning || isBusy) return;
    final candidates = _autoTestCandidates();
    if (candidates.isEmpty) {
      autoTestSummary =
          'Nothing to test: no MASQUE or WARP account is registered yet.';
      notifyListeners();
      return;
    }
    final original = _snapshot();
    autoTestRunning = true;
    autoTestSteps
      ..clear()
      ..addAll([for (final c in candidates) AutoTestStep(c.label)]);
    autoTestSummary = null;
    notifyListeners();
    var winner = -1;
    try {
      for (var i = 0; i < candidates.length; i++) {
        final step = autoTestSteps[i]..state = AutoTestStepState.running;
        notifyListeners();
        await _ensureDisconnected();
        _applyConnectPlan(candidates[i]);
        await connect();
        final ok = await _awaitConnectOutcome(const Duration(seconds: 45));
        if (ok) {
          step.state = AutoTestStepState.ok;
          needsReconnect = false; // the winning config is the connected one
          winner = i;
          notifyListeners();
          break;
        }
        step
          ..state = AutoTestStepState.fail
          ..error = error ?? 'no connection within the timeout';
        notifyListeners();
      }
      if (winner >= 0) {
        autoTestSummary =
            'Connected with "${candidates[winner].label}" — this combination is kept.';
      } else {
        await _ensureDisconnected();
        _restoreAutoTestConfig(original);
        autoTestSummary = 'No combination connected. Original settings restored — '
            'keep the mode that works (e.g. Worker / Serverless).';
      }
    } finally {
      autoTestRunning = false;
      notifyListeners();
    }
  }

  List<ConnectPlan> _autoTestCandidates() {
    const zt = 'zt-masque.cloudflareclient.com';
    final sni = profile.masque.sni;
    return [
      if (profile.masque.account != null)
        ConnectPlan(
          'MASQUE · H3 (QUIC over UDP)',
          ConnectionMode.masque,
          transport: 'h3',
          variant: MasqueVariant.normal,
        ),
      if (profile.masque.account != null)
        ConnectPlan(
          'MASQUE · H2 + Fragment',
          ConnectionMode.masque,
          transport: 'h2',
          variant: MasqueVariant.obfuscated,
        ),
      if (profile.masque.account != null && sni != zt)
        ConnectPlan(
          'MASQUE · H3 + zt-masque SNI',
          ConnectionMode.masque,
          transport: 'h3',
          variant: MasqueVariant.normal,
          sni: zt,
        ),
      if (profile.masque.account != null && sni != zt)
        ConnectPlan(
          'MASQUE · H2 + Fragment + zt-masque SNI',
          ConnectionMode.masque,
          transport: 'h2',
          variant: MasqueVariant.obfuscated,
          sni: zt,
        ),
      if (profile.warp.account != null)
        ConnectPlan('WARP · WireGuard', ConnectionMode.warp),
    ];
  }

  ({ConnectionMode mode, String transport, String sni, MasqueVariant variant})
      _snapshot() => (
        mode: mode,
        transport: profile.masque.transport,
        sni: profile.masque.sni,
        variant: masqueVariant,
      );

  /// Connects with a plan picked on the Diagnostics page (a green probe row's
  /// connect icon): applies the plan's settings, connects and keeps them when
  /// it works; restores the previous settings when it doesn't. Returns whether
  /// the connection came up (v1.4.9).
  bool planConnectRunning = false;
  String? planConnectLabel;

  Future<bool> connectWithPlan(ConnectPlan plan) async {
    if (autoTestRunning || planConnectRunning || isBusy) return false;
    final original = _snapshot();
    planConnectRunning = true;
    planConnectLabel = plan.label;
    notifyListeners();
    try {
      await _ensureDisconnected();
      _applyConnectPlan(plan);
      await connect();
      final ok = await _awaitConnectOutcome(const Duration(seconds: 45));
      if (ok) {
        needsReconnect = false; // the applied plan is the connected one
      } else {
        await _ensureDisconnected();
        _restoreAutoTestConfig(original);
      }
      return ok;
    } finally {
      planConnectRunning = false;
      notifyListeners();
    }
  }

  void _applyConnectPlan(ConnectPlan c) {
    setMode(c.mode);
    if (c.transport != null) write('masque.transport', c.transport);
    if (c.sni != null) write('masque.sni', c.sni);
    if (c.variant != null) setMasqueVariant(c.variant!);
  }

  void _restoreAutoTestConfig(
    ({ConnectionMode mode, String transport, String sni, MasqueVariant variant})
    snapshot,
  ) {
    setMode(snapshot.mode);
    write('masque.transport', snapshot.transport);
    write('masque.sni', snapshot.sni);
    setMasqueVariant(snapshot.variant);
  }

  /// Waits for the connect attempt to actually finish: connected, or failed
  /// (disconnected again with the error set), or the timeout passes.
  Future<bool> _awaitConnectOutcome(Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (isConnected) return true;
      if (status == VpnStatus.disconnected && error != null) return false;
    }
    return false;
  }

  Future<void> _ensureDisconnected() async {
    if (status == VpnStatus.disconnected) return;
    await disconnect();
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (status != VpnStatus.disconnected && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  // endregion

  /// Checks GitHub for a newer release: through the tunnel when connected (release downloads
  /// may be slow or blocked otherwise). Null when this is the latest.
  Future<AppUpdate?> checkForUpdate() async {
    final info = await VpnChannel.appInfo();
    final client = proxiedClient(isConnected ? LocalProxy.port : null);
    try {
      return await UpdateChecker(client)
          .check(installed: info.version, abis: info.abis);
    } on UpdateException catch (e) {
      throw StateError(e.message);
    } finally {
      client.close();
    }
  }

  /// Replaces Xray's geo files with the latest Iran-v2ray-rules release's, through the tunnel
  /// when connected (like [checkForUpdate]). A running connection uses them once it reconnects.
  Future<void> updateGeoAssets() async {
    final client = proxiedClient(isConnected ? LocalProxy.port : null);
    try {
      await VpnChannel.saveGeoAssets(
        await GeoAssetsDownloader(client).download(),
      );
    } on GeoAssetsException catch (e) {
      throw StateError(e.message);
    } on PlatformException catch (e) {
      throw StateError(e.message ?? "Couldn't save the geo assets");
    } finally {
      client.close();
    }
  }

  /// Gets bridges of [transports] from Tor Project (Moat). Goes through the tunnel when
  /// connected, since bridges.torproject.org is often filtered.
  Future<List<String>> fetchTorBridges(List<String> transports) async {
    try {
      return await TorBridgeFetcher(
        proxyPort: isConnected ? LocalProxy.port : null,
      ).fetch(transports);
    } on TorBridgesException catch (e) {
      throw StateError(
        isConnected
            ? e.message
            : '${e.message}. Connect first, then try again.',
      );
    }
  }

  /// Adds [lines] to the custom bridges, skipping ones already there; returns how many were added.
  int installTorBridges(List<String> lines) {
    final current = profile.tor.bridges;
    final added = lines.where((l) => !current.contains(l)).toSet().toList();
    if (added.isNotEmpty) write('tor.bridges', [...current, ...added]);
    return added.length;
  }

  /// Adds scan results to the selected protocol's existing endpoint setting.
  int installScannedIPs(List<String> ips, {required String protocol, required int port}) {
    final path = switch (protocol) {
      'vless' => 'vless.cleanIps',
      'warp' => 'warp.endpoints',
      'masque' => 'masque.endpoints',
      _ => throw ArgumentError.value(protocol, 'protocol'),
    };
    final current = readList(path);
    final values = ips.map((ip) {
      if (protocol == 'vless') return ip;
      return ip.contains(':') ? '[$ip]:$port' : '$ip:$port';
    });
    final added = values.where((value) => !current.contains(value)).toSet().toList();
    if (added.isNotEmpty) write(path, [...current, ...added]);
    return added.length;
  }

  Future<void> testPing() async {
    if (!isConnected || pinging) return;
    pinging = true;
    notifyListeners();
    try {
      pingMs = await VpnChannel.measureDelay();
    } catch (_) {
      pingMs = -1;
    }
    pinging = false;
    notifyListeners();
  }

  /// Looks up the exit IPs (tunnel when connected, local ISP when disconnected).
  Future<void> refreshMyIps() async {
    if (loadingIps) return;
    loadingIps = true;
    notifyListeners();
    try {
      myIps = await fetchMyIps(connected: isConnected);
      exitCountry = myIps?.country;
      if (exitCountry != 'IR') shieldAlarm = false;
    } finally {
      loadingIps = false;
      notifyListeners();
    }
  }

  /// An exit behind the connection, where the shield applies: Psiphon / Tor as the type are
  /// the tunnel itself (the remote DNS already leaves through them).
  bool get _hasChainedExit =>
      mode != ConnectionMode.psiphon &&
      mode != ConnectionMode.tor &&
      exitNode != ExitNode.worker;

  /// The location shield's self-check, one per session: what country the general traffic's
  /// exit reports. Still Iran? The location isn't hidden — the shield is off or the exit
  /// didn't engage. Turn the shield on and reconnect; with the shield already on, reconnect
  /// once for a fresh exit process. Still Iran after that? Raise the alarm for the UI.
  Future<void> _shieldSelfCheck() async {
    final session = connectedAt;
    if (session == null ||
        _shieldCheckedSession == session ||
        proxyMode ||
        exitNode == ExitNode.worker) {
      return;
    }
    _shieldCheckedSession = session;
    await Future<void>.delayed(const Duration(seconds: 5)); // let the tunnel settle
    if (!isConnected || connectedAt != session) return;
    try {
      final geo = await VpnChannel.getMyIpGeo(
        'https://ipv4.geojs.io/v1/ip/geo.json',
      );
      final code = (geo['country_code'] ?? '').toUpperCase();
      exitCountry = code.isEmpty ? null : code;
    } catch (_) {
      exitCountry = null;
    }
    notifyListeners();
    if (exitCountry != 'IR') {
      shieldAlarm = false;
      _shieldFixTried = false;
      notifyListeners();
      return;
    }
    if (_hasChainedExit && !device.privacyShield) {
      // The shield routes the leaks through the exit: enable it (it reconnects).
      write('device.privacy.shield', true);
      _shieldFixTried = true;
      unawaited(reconnect());
      return;
    }
    if (!_shieldFixTried) {
      // The shield is on (or has nothing to fix): a fresh exit process may engage it.
      _shieldFixTried = true;
      unawaited(reconnect());
      return;
    }
    shieldAlarm = true;
    notifyListeners();
  }

  /// The LAN and local ISP address can change (Wi-Fi switch, hotspot on/off), so it's re-checked often.
  Future<void> refreshLocalIps() async {
    final ip = await lanIPv4();
    if (ip != lanIp) {
      lanIp = ip;
      notifyListeners();
      if (!isConnected) unawaited(refreshMyIps()); // Refresh local IP on network change
    }
  }

  // endregion

  // region Cloudflare API access

  /// Runs [action] with the API (routing and fallbacks are [CloudflareClient]'s).
  Future<T> _withApi<T>(
    String token,
    Future<T> Function(CloudflareApi api) action,
  ) async {
    final api = CloudflareApi(token);
    try {
      return await action(api);
    } finally {
      api.close();
    }
  }

  /// [_withApi], with Cloudflare's errors as [StateError]s for the UI.
  Future<T> _cf<T>(
    String token,
    Future<T> Function(CloudflareApi api) action,
  ) async {
    try {
      return await _withApi(token, action);
    } on CloudflareException catch (e) {
      throw StateError(e.message);
    }
  }

  // endregion

  // region deployments

  final _deploying = <String>{};
  final _deployAgain = <String>{};

  /// Why a deployment's last redeploy failed, by [deploymentKey].
  final deployErrors = <String, String>{};

  bool isDeploying(SavedCfAccount a, Deployment d) =>
      _deploying.contains(deploymentKey(a, d));

  /// A newer worker script than [d]'s is bundled.
  static bool updateAvailable(Deployment d) =>
      d.version < CloudflareApi.workerVersion;

  ({SavedCfAccount account, Deployment deployment})? _find(
    String accountId,
    WorkerType type,
  ) {
    final a = cfAccounts.where((a) => a.id == accountId).firstOrNull;
    final d = a?.deployment(type);
    return a == null || d == null ? null : (account: a, deployment: d);
  }

  /// Replaces [d] (by type) in [account] and saves.
  void _putDeployment(SavedCfAccount account, Deployment d) {
    final current = cfAccounts.where((a) => a.id == account.id).firstOrNull;
    if (current == null) return;
    unawaited(
      _saveAccounts([
        for (final a in cfAccounts)
          a.id == account.id ? current.withDeployment(d) : a,
      ]),
    );
  }

  /// Deploys the bundled script with the deployment's current ENV (also the script update).
  /// One at a time per deployment: a change while one runs deploys again after it.
  Future<void> redeploy(SavedCfAccount account, WorkerType type) async {
    final key = '${account.id}/${type.name}';
    if (!_deploying.add(key)) {
      _deployAgain.add(key);
      return;
    }
    deployErrors.remove(key);
    notifyListeners();
    try {
      do {
        _deployAgain.remove(key);
        final e = _find(account.id, type);
        if (e == null) break;
        final d = e.deployment;
        final env = CloudflareApi.encodeEnv(
          uuid: e.account.uuid,
          proxyIps: d.vless.proxyIps,
          fallbackUrl: d.vless.fallbackUrl ?? '',
        );
        final host = await _withApi(
          e.account.token,
          (api) => type == WorkerType.pages
              ? api.deployPages(e.account.id, d.name, env, create: false)
              : api.deployWorker(e.account.id, d.name, env),
        );
        final now = _find(account.id, type);
        if (now != null) {
          _putDeployment(
            now.account,
            now.deployment.copyWith(
              host: host,
              version: CloudflareApi.workerVersion,
              pending: _deployAgain.contains(key),
            ),
          );
        }
      } while (_deployAgain.contains(key));
    } catch (e) {
      _deployAgain.remove(key);
      deployErrors[key] = e is CloudflareException
          ? e.message
          : isNetworkError(e)
          ? "Can't reach Cloudflare."
          : '$e';
    } finally {
      _deploying.remove(key);
      notifyListeners();
    }
  }

  /// Redeploys what's due: changes that didn't deploy, and scripts older than
  /// [CloudflareApi.minWorkerVersion] (e.g. the app installed again after a long while).
  void _redeployDue() {
    for (final e in deployments) {
      final d = e.deployment;
      if (d.pending || d.version < CloudflareApi.minWorkerVersion) {
        unawaited(redeploy(e.account, d.type));
      }
    }
  }

  // endregion

  // region usage

  /// Refreshes the 24-hour Workers request usage for the selected deployment's account.
  Future<void> refreshUsage() async {
    final s = selected, w = worker;
    if (s == null || w == null || loadingUsage) return;
    loadingUsage = true;
    usageError = null;
    notifyListeners();
    try {
      // Pages Functions are reported under the project name, like Workers scripts.
      usage = await _withApi(
        s.account.token,
        (api) => api.workerUsage(w.accountId, w.name),
      );
    } catch (e) {
      usageError = e is CloudflareException
          ? e.message
          : 'Could not load usage';
    } finally {
      loadingUsage = false;
      notifyListeners();
    }
  }

  // endregion

  // region worker

  /// Waits for the selected deployment to come online: a WebSocket handshake, as a VPN client
  /// would start one. New workers.dev / pages.dev hosts take a little while to go live.
  /// Returns false if it's still unreachable (~2 minutes).
  Future<bool> waitForWorkerOnline() async {
    final w = worker;
    if (w == null) return false;
    for (var i = 0; i < 40; i++) {
      try {
        final socket = await WebSocket.connect('wss://${w.host}/')
            .timeout(const Duration(seconds: 10));
        await socket.close();
        return true;
      } catch (_) {
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
    return false;
  }

  ({SavedCfAccount account, Deployment deployment}) _manageable() =>
      selected ??
      (throw StateError('No VPN worker yet. Add a Cloudflare account first.'));

  /// Routes [hostname] to the selected deployment in Cloudflare (replacing its previous one).
  Future<void> setCustomDomain(String hostname) async {
    final s = _manageable();
    final w = worker!;
    if (hostname == w.customDomain) return;
    await _cf(s.account.token, (api) async {
      if (w.customDomain != null) {
        await api.detachCustomDomain(w, w.customDomain!);
      }
      await api.attachCustomDomain(w, hostname);
    });
    _putDeployment(
      s.account,
      s.deployment.copyWith(customDomain: () => hostname),
    );
    _markChangedWhileConnected();
  }

  /// Detaches the selected deployment's custom domain in Cloudflare.
  Future<void> removeCustomDomain() async {
    final s = _manageable();
    final w = worker!;
    final domain = w.customDomain;
    if (domain == null) return;
    await _cf(s.account.token, (api) => api.detachCustomDomain(w, domain));
    _putDeployment(s.account, s.deployment.copyWith(customDomain: () => null));
    _markChangedWhileConnected();
  }

  // endregion

  // region Cloudflare accounts

  Future<void> _saveAccounts(List<SavedCfAccount> accounts) async {
    cfAccounts = accounts;
    _profile = null;
    notifyListeners();
    await _secrets.write(
      key: _kSecretAccounts,
      value: jsonEncode(cfAccounts.map((a) => a.toJson()).toList()),
    );
  }

  /// Checks [token]; returns it cleaned up, its user's email and the accounts it can access.
  Future<({String token, String email, List<CfAccount> accounts})> checkCfToken(
    String token,
  ) async {
    final CloudflareApi api;
    try {
      api = CloudflareApi(token);
    } on CloudflareException catch (e) {
      throw StateError(e.message);
    }
    try {
      final accounts = await api.accounts();
      if (accounts.isEmpty) {
        throw StateError('This token has no account access');
      }
      return (
        token: api.token,
        email: await api.userEmail(),
        accounts: accounts,
      );
    } on CloudflareException catch (e) {
      throw StateError(e.message);
    } finally {
      api.close();
    }
  }

  /// Deploys a fresh [type] worker in [accountId] with [uuid] in its ENV; nothing is saved (see
  /// [addCfAccount]). Through Network failures throw [NetworkStateError].
  Future<Deployment> deployFresh({
    required String token,
    required String accountId,
    required WorkerType type,
    required String uuid,
  }) async {
    final env = CloudflareApi.encodeEnv(
      uuid: uuid,
      proxyIps: const [],
      fallbackUrl: '',
    );
    final api = CloudflareApi(token);
    try {
      final name = await api.freeName(accountId, type);
      final host = type == WorkerType.pages
          ? await api.deployPages(accountId, name, env, create: true)
          : await api.deployWorker(accountId, name, env);
      return Deployment(
        type: type,
        name: name,
        host: host,
        version: CloudflareApi.workerVersion,
      );
    } on CloudflareException catch (e) {
      throw StateError(e.message);
    } catch (e) {
      if (isNetworkError(e)) {
        throw NetworkStateError("Can't reach Cloudflare: $e");
      }
      rethrow;
    } finally {
      api.close();
    }
  }

  /// Saves [account] once its Workers and Pages are both deployed, and selects it unless a usable
  /// deployment already is. Adding an account again replaces it: its earlier workers are deleted
  /// from Cloudflare (best effort).
  Future<void> addCfAccount({
    required String token,
    required String email,
    required CfAccount account,
    required String uuid,
    required List<Deployment> deployments,
  }) async {
    final earlier = cfAccounts.where((a) => a.id == account.id).firstOrNull;
    if (earlier != null) {
      await _deleteDeployments(earlier).catchError((_) {});
    }
    final saved = SavedCfAccount(
      id: account.id,
      name: account.name,
      token: token,
      email: email,
      uuid: uuid,
      deployments: [...deployments]
        ..sort((a, b) => a.type.index.compareTo(b.type.index)),
    );
    final wasUsable = selected != null && selected!.account.id != account.id;
    await _saveAccounts([
      ...cfAccounts.where((a) => a.id != account.id),
      saved,
    ]);
    if (!wasUsable) selectDeployment(saved, saved.deployments.first);
  }

  /// Deletes [deployments] of [accountId] from Cloudflare, custom domains first (see
  /// CloudflareApi.deleteDeployment). The setup wizard uses it for a half-deployed account it
  /// skips.
  Future<void> deleteFresh({
    required String token,
    required String accountId,
    required List<Deployment> deployments,
  }) async {
    final api = CloudflareApi(token);
    try {
      for (final d in deployments) {
        await api.deleteDeployment(
          ActiveWorker(
            accountId: accountId,
            name: d.name,
            type: d.type,
            host: d.host,
            customDomain: d.customDomain,
          ),
        );
      }
    } finally {
      api.close();
    }
  }

  Future<void> _deleteDeployments(SavedCfAccount account) =>
      _cf(account.token, (api) async {
        for (final d in account.deployments) {
          await api.deleteDeployment(
            ActiveWorker(
              accountId: account.id,
              name: d.name,
              type: d.type,
              host: d.host,
              customDomain: d.customDomain,
            ),
          );
        }
      });

  /// Removes the account: its custom domains and workers from Cloudflare, then the account from
  /// this device. With [cleanUp] false (Cloudflare couldn't be reached or refused), only the
  /// latter. Network failures throw [NetworkStateError].
  Future<void> removeCfAccount(
    SavedCfAccount account, {
    bool cleanUp = true,
  }) async {
    if (selected?.account.id == account.id &&
        status != VpnStatus.disconnected) {
      await disconnect();
    }
    if (cleanUp) {
      try {
        await _deleteDeployments(account);
      } on StateError {
        rethrow;
      } catch (e) {
        if (isNetworkError(e)) {
          throw NetworkStateError("Can't reach Cloudflare: $e");
        }
        rethrow;
      }
    }
    await _saveAccounts(cfAccounts.where((a) => a.id != account.id).toList());
  }

  // endregion
}

/// Makes [AppState] available to the widget tree.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child})
    : super(notifier: state);

  static AppState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;

  /// Access without subscribing to rebuilds (for callbacks).
  static AppState read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}

enum AutoTestStepState { running, ok, fail }

/// One row of the auto-test report shown on the Diagnostics page.
class AutoTestStep {
  final String label;
  AutoTestStepState state = AutoTestStepState.running;
  String? error;

  AutoTestStep(this.label);
}

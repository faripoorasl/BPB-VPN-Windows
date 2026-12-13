import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_symbols_icons/symbols.dart';

import '../services/connectivity_probe.dart';
import '../services/diag_report.dart';
import '../services/vpn_channel.dart';
import '../services/windows/windows_vpn.dart';
import '../services/xray_config.dart';
import '../models/settings.dart';
import '../state/app_state.dart';
import 'prefs.dart';

/// Settings → Diagnostics: the connectivity tests the external diag scripts
/// ran, moved into the app. It probes the network path of every connection
/// method (DNS, ISP baseline, the worker, MASQUE's UDP/TLS endpoints, WARP),
/// classifies each failure (DROP / RESET / CLOSED / OPEN), then — v1.4.9 —
/// builds the full report and lets the user connect with any passing probe:
/// pressing the connect icon applies that configuration and connects.
class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({super.key});

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<DiagnosticsPage> {
  bool _running = false;
  final Map<String, List<DiagRecord>> _sections = {};

  void _add(String section, DiagRecord record) {
    if (!mounted) return; // probes finish after awaits; the page may be closed
    setState(() {
      _sections.putIfAbsent(section, () => []).add(record);
    });
  }

  Future<void> _runAll() async {
    if (_running) return;
    setState(() {
      _running = true;
      _sections.clear();
    });
    try {
      await _probeDns();
      await _probePrivateDns();
      await _probeCa();
      await _probeBaseline();
      await _probeWorker();
      await _probeMasque();
      await _probeWarp();
      await _probeTunnel();
      await _probeTun();
    } finally {
      if (mounted) {
        setState(() => _running = false);
        await _showReport(); // the full report lands as soon as testing ends
      }
    }
  }

  Future<void> _connectWith(DiagRecord record) async {
    final plan = record.plan;
    if (plan == null) return;
    final state = AppScope.read(context);
    final messenger = ScaffoldMessenger.of(context);
    final ok = await state.connectWithPlan(plan);
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Connected with "${plan.label}" — these settings are kept.'
              : '"${plan.label}" did not connect — your previous settings were '
                  'restored.${state.error == null ? '' : '  Last error: ${state.error}'}',
        ),
      ),
    );
  }

  Future<void> _showReport() async {
    if (_sections.isEmpty) return;
    final state = AppScope.read(context);
    var version = '';
    try {
      final info = await VpnChannel.appInfo();
      version = info.version;
    } catch (_) {
      // the report is still worth showing without the version line
    }
    final text = DiagReport(
      appVersion: version,
      generatedAt: DateTime.now(),
      sections: _sections,
      autoTestSteps: [
        for (final s in state.autoTestSteps)
          DiagReportStep(
            s.label,
            switch (s.state) {
              AutoTestStepState.running => 'running',
              AutoTestStepState.ok => 'ok',
              AutoTestStepState.fail => 'fail',
            },
            s.error,
          ),
      ],
      autoTestSummary: state.autoTestSummary,
    ).build();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Connectivity report'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640, maxHeight: 480),
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: const TextStyle(
                fontFamily: 'Consolas',
                fontFamilyFallback: ['Courier New', 'monospace'],
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: text));
              ScaffoldMessenger.of(dialogContext).showSnackBar(
                const SnackBar(content: Text('Report copied to the clipboard')),
              );
            },
            child: const Text('Copy'),
          ),
          TextButton(
            onPressed: () async {
              final now = DateTime.now();
              final saved = await WindowsVpnChannel.saveFile(
                name: 'bpb-diagnostics-'
                    '${now.year}-${now.month.toString().padLeft(2, '0')}-'
                    '${now.day.toString().padLeft(2, '0')}.txt',
                content: text,
              );
              if (saved != null && dialogContext.mounted) {
                ScaffoldMessenger.of(dialogContext).showSnackBar(
                  SnackBar(content: Text('Report saved to $saved')),
                );
              }
            },
            child: const Text('Save as .txt'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _probeDns() async {
    final state = AppScope.read(context);
    const checked = ['speed.cloudflare.com', 'psiphon3.com', 'check.torproject.org'];
    final worker = state.deployments
        .map((e) => e.deployment.customDomain ?? e.deployment.host)
        .firstOrNull;
    final hosts = [if (worker != null) worker, ...checked];
    for (final host in hosts) {
      final ips = await ConnectivityProbe.dnsIps(host);
      if (ips.isEmpty) {
        _add('DNS', const DiagRecord(false, 'no answer'));
        continue;
      }
      final bogus = ips.where(ConnectivityProbe.isBogusIp).toList();
      _add(
        'DNS',
        DiagRecord(
          bogus.isEmpty,
          '$host -> ${ips.join(', ')}${bogus.isEmpty ? '' : '  !! POISONED: $bogus'}',
        ),
      );
    }
  }

  Future<void> _probeBaseline() async {
    final r = await ConnectivityProbe.baselineSpeed();
    _add(
      'Baseline (no VPN)',
      r.ok
          ? DiagRecord(
              true,
              'TTFB ${r.ttfbMs} ms, ${(r.bytes / 1024).round()} KB -> ${r.mbps} Mbps',
            )
          : DiagRecord(false, 'FAILED: ${r.error}'),
    );
  }

  Future<void> _probeWorker() async {
    final state = AppScope.read(context);
    final worker = state.deployments
        .map((e) => e.deployment.customDomain ?? e.deployment.host)
        .firstOrNull;
    if (worker == null) {
      _add('Worker (VLESS)', const DiagRecord(false, 'No deployment — Worker mode is not set up.'));
      return;
    }
    final tls = await ConnectivityProbe.tlsHandshake(worker);
    _add('Worker (VLESS)', DiagRecord(tls.ok, '$worker:443 TLS -> ${tls.detail}'));
    final page = await ConnectivityProbe.workerPage(worker);
    // A green worker probe carries the plan that connects with Worker mode:
    // the page status only says the panel app replied; the network path is
    // what matters (v1.4.9 click-to-connect).
    final plan = state.deployments.isEmpty
        ? null
        : const ConnectPlan(
            'Worker / Serverless (VLESS)',
            ConnectionMode.worker,
          );
    _add(
      'Worker (VLESS)',
      page.ok
          ? DiagRecord(
              true,
              'Page: HTTP ${page.httpStatus}, TTFB ${page.ttfbMs} ms, '
              '${(page.bytes / 1024).round()} KB'
              '${page.httpStatus! >= 400 ? '  (status is the panel app replying — network path is fine)' : ''}',
              plan: plan,
            )
          : DiagRecord(false, 'Page FAILED: ${page.error}'),
    );
    if (!page.ok && tls.ok && plan != null) {
      _add(
        'Worker (VLESS)',
        DiagRecord(
          true,
          '$worker:443 TLS answered while the page failed — the TLS path can still carry VLESS',
          plan: plan,
        ),
      );
    }
  }

  Future<void> _probeMasque() async {
    final state = AppScope.read(context);
    final masque = state.profile.masque;
    if (masque.account == null) {
      _add('MASQUE', const DiagRecord(false, 'No MASQUE account — register it first.'));
      return;
    }
    // The first UDP endpoint that answers carries the H3 plan: a Version-
    // Negotiation reply is the hard evidence that QUIC rides this path.
    const h3Plan = ConnectPlan(
      'MASQUE · H3 (QUIC over UDP)',
      ConnectionMode.masque,
      transport: 'h3',
      variant: MasqueVariant.normal,
    );
    var h3Attached = false;
    for (final endpoint in masque.endpoints.take(4)) {
      final uri = Uri.http(endpoint);
      final host = uri.host;
      final port = uri.port == 0 ? 443 : uri.port;
      final answers = await ConnectivityProbe.quicVnRepeat(host, port);
      final verdict = answers == 3
          ? 'STABLE-ALIVE'
          : answers > 0
          ? 'FLAKY (adaptive filter)'
          : 'DEAD (0/3)';
      ConnectPlan? plan;
      if (answers > 0 && !h3Attached) {
        plan = h3Plan;
        h3Attached = true;
      }
      _add('MASQUE', DiagRecord(answers > 0, 'UDP/QUIC $host:$port -> $verdict', plan: plan));
    }
    // A TLS handshake by name proves the TCP path H2 rides; each open name is
    // a Fragment plan with that SNI (v1.4.9 click-to-connect).
    const zt = 'zt-masque.cloudflareclient.com';
    const consumer = 'consumer-masque.cloudflareclient.com';
    for (final name in const [
      'masque.cloudflareclient.com',
      zt,
      consumer,
    ]) {
      final tls = await ConnectivityProbe.tlsHandshake(name);
      // These SNI-only names have no public A record at all (checked against
      // Cloudflare's own DNS) — an unresolvable row informs, it doesn't blame.
      final info = tls.detail.startsWith('UNRESOLVED');
      ConnectPlan? plan;
      if (tls.ok) {
        if (name == 'masque.cloudflareclient.com') {
          plan = const ConnectPlan(
            'MASQUE · H2 + Fragment',
            ConnectionMode.masque,
            transport: 'h2',
            variant: MasqueVariant.obfuscated,
          );
        } else if (name == zt && masque.sni != zt) {
          plan = const ConnectPlan(
            'MASQUE · H2 + Fragment + zt-masque SNI',
            ConnectionMode.masque,
            transport: 'h2',
            variant: MasqueVariant.obfuscated,
            sni: zt,
          );
        } else if (name == consumer && masque.sni != consumer) {
          plan = const ConnectPlan(
            'MASQUE · H2 + Fragment + consumer-masque SNI',
            ConnectionMode.masque,
            transport: 'h2',
            variant: MasqueVariant.obfuscated,
            sni: consumer,
          );
        }
      }
      _add(
        'MASQUE',
        DiagRecord(
          tls.ok,
          'TLS by name $name -> ${tls.detail}',
          plan: plan,
          info: info,
        ),
      );
    }
  }

  Future<void> _probeWarp() async {
    final state = AppScope.read(context);
    if (state.profile.warp.account == null) {
      _add('WARP', const DiagRecord(false, 'No WARP account — register it first.'));
      return;
    }
    for (final ip in const ['162.159.192.1', '162.159.192.2']) {
      final ping = await ConnectivityProbe.ping(ip);
      _add('WARP', DiagRecord(ping?.ok ?? false, '$ip -> ${ping?.detail ?? 'ping unsupported here'}'));
    }
    final tls = await ConnectivityProbe.tlsHandshake('engage.cloudflareclient.com');
    ConnectPlan? plan;
    if (tls.ok) {
      plan = const ConnectPlan('WARP · WireGuard', ConnectionMode.warp);
    }
    _add(
      'WARP',
      DiagRecord(
        tls.ok,
        'TLS engage.cloudflareclient.com:443 -> ${tls.detail}',
        plan: plan,
      ),
    );
  }

  /// The device's Private DNS setting: a strict hostname is invisible to the
  /// app's probes (they never touch the device resolver) yet it decides whether
  /// the BROWSER resolves at all — under Domain Fronting its DoT leaves direct
  /// and dies, taking the device's resolution with it.
  Future<void> _probePrivateDns() async {
    const section = 'DNS';
    final state = AppScope.read(context);
    final dns = await VpnChannel.privateDns();
    final strict = dns.serverName;
    if (strict == null || strict.isEmpty) return; // off or automatic
    final fronted = state.isConnected &&
        state.mode == ConnectionMode.serverless &&
        state.serverlessMode == ServerlessMode.domainFronting;
    _add(
      section,
      DiagRecord(
        false,
        'Private DNS (strict) is set to "$strict" — under Domain Fronting its '
        'DoT leaves the device direct and dies, so the whole device loses '
        'resolution: pages fail while these probes stay green (they never '
        'touch the device resolver). Set Private DNS to Automatic or Off '
        'while using Domain Fronting.',
        info: !fronted,
      ),
    );
  }

  /// The Domain Fronting certificate: the one chain element the browser itself
  /// must accept, and the whole story behind "pings but pages stay closed" —
  /// so it gets its own section, verdicted even while disconnected.
  Future<void> _probeCa() async {
    const section = 'Domain Fronting (CA)';
    final state = AppScope.read(context);
    final exists = await VpnChannel.mitmCaExists();
    if (!exists) {
      _add(
        section,
        const DiagRecord(
          false,
          'No certificate generated yet — it is created on the first Domain '
          'Fronting connection; then install it (the status card shows how).',
        ),
      );
    } else {
      final installed = await VpnChannel.mitmCaInstalled();
      _add(
        section,
        installed
            ? const DiagRecord(
                true,
                "Certificate trusted by Android — pages through the MITM'd "
                'sites (Google, Meta, Fastly-hosted) can decrypt.',
              )
            : const DiagRecord(
                false,
                "Certificate NOT in the device's trust store — until it is "
                "installed, every MITM'd page fails TLS while the tunnel is "
                "up, exactly the 'pings but pages stay closed' sign. Install "
                'it from the status card, then re-run these tests.',
              ),
      );
    }
    await _probeApps(section, state);
  }

  /// The certificate wins the browser over but not the apps: Instagram,
  /// Facebook and the YouTube app pin certificates, and Android apps never
  /// trust a user-installed CA anyway — a MITM'd handshake fails in them no
  /// matter what is installed. The Psiphon exit is the one exit the fronting
  /// can carry, and the certificate stops mattering the moment nothing is
  /// decrypted: every app rides it as plain traffic through the exit.
  Future<void> _probeApps(String section, AppState state) async {
    if (!Platform.isAndroid) return;
    if (XrayConfigBuilder.serverlessModeOf(state.device) !=
        ServerlessMode.domainFronting) {
      return;
    }
    if (XrayConfigBuilder.exitFor(
          ConnectionMode.serverless,
          state.device,
          const [],
        ) ==
        ExitNode.psiphon) {
      _add(
        section,
        const DiagRecord(
          true,
          "Apps ride it too: with the Psiphon exit nothing is decrypted — the "
          "certificate only fronts Psiphon's own connections — so Instagram, "
          'Facebook and the YouTube app work without it.',
        ),
      );
    } else {
      _add(
        section,
        const DiagRecord(
          false,
          "Apps can't ride the MITM: Instagram, Facebook and the YouTube app "
          'pin certificates and Android apps never trust the installed CA, so '
          'their HTTPS fails while browser pages open. Two ways out: '
          'Settings → Exit node → Psiphon (the one exit the fronting can '
          'carry) — from then on nothing is decrypted, the certificate stops '
          'mattering, and the apps work; or leave the fronting to the browser '
          'and connect as Serverless → DPI core, the bundled byedpi engine '
          'that desyncs every connection itself (nothing decrypted either).',
        ),
      );
    }
  }

  /// While connected: rides the app's own local proxy — the exact chain the
  /// browser rides — so "pings but pages stay closed" gets a verdict on-device.
  /// The plain URL tests the general forwarding; the MITM'd URL with the app's
  /// CA as the client's trust tests what Google/Meta/Fastly-hosted pages need.
  Future<void> _probeTunnel() async {
    final state = AppScope.read(context);
    const section = 'Tunnel (while connected)';
    if (!state.isConnected) {
      _add(
        section,
        const DiagRecord(
          false,
          'Connect first — these tests ride the app\'s local proxy: the same '
          'chain the browser rides, certificate included.',
          info: true,
        ),
      );
      return;
    }
    // Per-app rules decide whether an app even enters the tunnel: an app that
    // is excluded (or missing from an include list) bypasses it and rides the
    // direct network, failing exactly while the probes — which ride the local
    // proxy — stay green. Browsers and the big messengers are watched by name
    // because they are what "no app works" reports are about.
    final perApp = state.device.perAppMode;
    final apps = state.device.perAppApps;
    if (perApp != PerAppMode.off) {
      const watched = {
        'Browsers': [
          'com.android.chrome',
          'com.chrome.beta',
          'com.chrome.dev',
          'org.mozilla.firefox',
          'com.opera.browser',
          'com.opera.mini.native',
          'com.microsoft.emmx',
          'com.sec.android.app.sbrowser',
          'com.brave.browser',
          'com.vivaldi.browser',
        ],
        'Messengers & media (YouTube, Instagram, WhatsApp, Telegram)': [
          'com.google.android.youtube',
          'com.instagram.android',
          'com.whatsapp',
          'com.whatsapp.w4b',
          'org.telegram.messenger',
          'org.telegram.plus',
          'org.thunderdog.duelle',
        ],
      };
      watched.forEach((group, packages) {
        // Exclude mode: listed apps bypass the tunnel; include mode: only the
        // listed apps enter it, so unlisted ones bypass.
        final cutOff = perApp == PerAppMode.exclude
            ? packages.where(apps.contains).toList()
            : packages.where((p) => !apps.contains(p)).toList();
        _add(
          'Tunnel (while connected)',
          DiagRecord(
            cutOff.isEmpty,
            perApp == PerAppMode.exclude
                ? (cutOff.isEmpty
                    ? '$group: none of them is on the exclude list — they ride '
                        'the tunnel.'
                    : '$group EXCLUDED by the per-app rules: ${cutOff.join(", ")} '
                        '— they bypass the tunnel and ride the direct network, '
                        'so they fail while these probes stay green. Remove '
                        'them from the list or turn the rules off.')
                : (cutOff.isEmpty
                    ? '$group: all of them are in the include list — they ride '
                        'the tunnel.'
                    : '$group NOT in the include list: ${cutOff.join(", ")} — '
                        'they bypass the tunnel and ride the direct network, '
                        'so they fail while these probes stay green. Add them '
                        'to the list or turn the rules off.'),
          ),
        );
      });
    }
    if (state.device.lanAuth != null) {
      _add(
        section,
        const DiagRecord(
          false,
          'Skipped: LAN sharing auth is on — the local proxy needs those '
          'credentials for these tests.',
        ),
      );
      return;
    }
    final proxy = 'PROXY 127.0.0.1:${XrayConfigBuilder.localProxyPort}';
    final plain = await ConnectivityProbe.tunnelFetch(
      Uri.parse('https://speed.cloudflare.com/__down?bytes=1000'),
      proxy: proxy,
    );
    _add(
      section,
      plain.ok
          ? DiagRecord(
              true,
              'Plain HTTPS through the tunnel -> HTTP ${plain.httpStatus} '
              '(TTFB ${plain.ttfbMs} ms) — the general path forwards',
            )
          : DiagRecord(false, 'Plain HTTPS through the tunnel FAILED: ${plain.error}'),
    );
    final ca = await VpnChannel.readMitmCa();
    final mitm = await ConnectivityProbe.tunnelFetch(
      Uri.parse('https://www.gstatic.com/generate_204'),
      proxy: proxy,
      caCertPem: ca,
    );
    if (mitm.ok && mitm.httpStatus == 204) {
      // The probe trusts the CA in-process; the DEVICE's trust store is what
      // the browser consults. A green 204 with an uninstalled CA is exactly
      // the "pings but pages stay closed" state — say so loudly.
      final trusted = await VpnChannel.mitmCaInstalled();
      _add(
        section,
        DiagRecord(
          trusted,
          trusted
              ? "MITM'd HTTPS through the tunnel -> HTTP 204 with the app's CA "
                  'trusted — the chain a browser rides works end to end. If '
                  "pages still don't open, the browser itself (e.g. Firefox) "
                  'or its secure DNS is the remaining suspect.'
              : "MITM'd HTTPS through the tunnel -> HTTP 204 — but the DEVICE "
                  'does not trust the certificate: this probe trusts it '
                  'in-process, your browser does not. Every MITM\'d page '
                  '(Google, Meta, Fastly-hosted) fails TLS in the browser '
                  'exactly like the pages you see failing. Install the CA '
                  'from the status card (Android Settings → install as a CA '
                  'certificate), then re-run these tests.',
        ),
      );
    } else if (mitm.error != null && mitm.error!.contains('Handshake')) {
      _add(
        section,
        const DiagRecord(
          false,
          "MITM'd HTTPS through the tunnel -> handshake rejected — the MITM "
          "chain is up but the CA didn't validate. Re-install it: Settings → "
          'Serverless → Install certificate, then re-run these tests.',
        ),
      );
    } else {
      _add(
        section,
        DiagRecord(
          false,
          "MITM'd HTTPS through the tunnel FAILED: ${mitm.error ?? 'no answer'} "
          '— with the plain row green, this is the Domain Fronting chain; send '
          'the report.',
        ),
      );
    }
  }

  /// While connected: the tun inbound's counters are the only on-device
  /// evidence that other apps' traffic actually enters the tunnel — every
  /// probe above rides the app's own local proxy and never touches the TUN.
  /// The system itself keeps the counter moving (its connectivity checks and
  /// DNS go through the VPN), so a counter that doesn't move over the window
  /// means the TUN side is dead: apps fail while every probe stays green.
  Future<void> _probeTun() async {
    const section = 'TUN (while connected)';
    final state = AppScope.read(context);
    if (!state.isConnected) {
      _add(
        section,
        const DiagRecord(
          false,
          'Connect first — this row reads the tun inbound\'s traffic counters '
          "over a few seconds: the proof that other apps' traffic enters the "
          'tunnel at all.',
          info: true,
        ),
      );
      return;
    }
    if (state.proxyMode) {
      _add(
        section,
        const DiagRecord(
          false,
          'Proxy mode has no VPN device — there is no tun inbound to watch.',
          info: true,
        ),
      );
      return;
    }
    final first = await VpnChannel.tunTraffic();
    if (first == null) {
      _add(
        section,
        const DiagRecord(
          false,
          'The tun counters are not available here (they are Android '
          'evidence; on Windows the service protocol doesn\'t carry them).',
          info: true,
        ),
      );
      return;
    }
    await Future<void>.delayed(const Duration(seconds: 5));
    final second = await VpnChannel.tunTraffic();
    if (second == null) return; // disconnected mid-probe
    final delta = second.upTotal + second.downTotal - first.upTotal - first.downTotal;
    if (delta > 0) {
      _add(
        section,
        DiagRecord(
          true,
          "Apps' traffic entered the tunnel (${(delta / 1024).round()} KB in "
          '5 s) — the TUN side works, so a page failure is not the tunnel.',
        ),
      );
    } else {
      _add(
        section,
        const DiagRecord(
          false,
          'NO traffic from apps entered the tunnel in 5 s — the TUN side is '
          'dead (the core did not take the VPN device) or the per-app rules '
          'keep every app out. Apps fail while every probe above stays green. '
          'Check the per-app rows above and the core log; send the report.',
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final scheme = Theme.of(context).colorScheme;
    final planRunning = state.planConnectRunning;
    return Scaffold(
      appBar: AppBar(title: const Text('Diagnostics')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
        children: [
          Text(
            'Probes the network path of every connection method, then hands you '
            'the full report. On any green row with a connect icon, press it to '
            'apply that configuration and connect. Run it while disconnected so '
            'the probes see the raw ISP path; while connected a Tunnel section '
            "checks the exact chain the browser rides (certificate included), so "
            '"pings but pages stay closed" gets a verdict.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _running || planRunning ? null : _runAll,
                  icon: _running
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Symbols.network_check_rounded),
                  label: Text(_running ? 'Probing…' : 'Run network tests'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: _sections.isEmpty || _running ? null : _showReport,
                  icon: const Icon(Symbols.description_rounded),
                  label: const Text('Full report'),
                ),
              ),
            ],
          ),
          if (planRunning) ...[
            const SizedBox(height: 12),
            SettingsCard(
              children: [
                ListTile(
                  dense: true,
                  leading: const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  title: Text(
                    'Connecting with "${state.planConnectLabel}"…',
                    style: const TextStyle(fontSize: 13),
                  ),
                  subtitle: const Text(
                    'This configuration is kept if it connects; your previous '
                    'settings come back if it does not.',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ],
          for (final entry in _sections.entries) ...[
            SectionHeader(entry.key),
            SettingsCard(
              children: [
                for (final record in entry.value)
                  ListTile(
                    leading: Icon(
                      record.info
                          ? Symbols.info_rounded
                          : record.ok
                          ? Symbols.check_circle_rounded
                          : Symbols.cancel_rounded,
                      color: record.info
                          ? scheme.onSurfaceVariant
                          : record.ok
                          ? Colors.green.shade600
                          : scheme.error,
                      size: 22,
                    ),
                    title: Text(record.text, style: const TextStyle(fontSize: 13)),
                    dense: true,
                    trailing: record.plan != null && record.ok && !planRunning
                        ? IconButton(
                            tooltip:
                                'Apply "${record.plan!.label}" and connect',
                            icon: const Icon(Symbols.power_rounded),
                            color: scheme.primary,
                            onPressed: () => _connectWith(record),
                          )
                        : null,
                  ),
              ],
            ),
          ],
          const SectionHeader('Connection auto-test'),
          SettingsCard(
            children: [
              ListTile(
                leading: const Icon(Symbols.instant_mix_rounded),
                title: const Text('Try the fix steps automatically'),
                subtitle: const Text(
                  'H3 (QUIC) → H2 + Fragment → zt-masque SNI → WARP; keeps the first '
                  'combination that connects, restores your settings when none does',
                ),
                trailing: const Icon(Symbols.chevron_right_rounded),
                onTap: state.autoTestRunning || planRunning || state.isBusy
                    ? null
                    : state.runConnectionAutoTest,
              ),
              for (final step in state.autoTestSteps)
                ListTile(
                  dense: true,
                  leading: Icon(
                    switch (step.state) {
                      AutoTestStepState.running => Symbols.autorenew_rounded,
                      AutoTestStepState.ok => Symbols.check_circle_rounded,
                      AutoTestStepState.fail => Symbols.cancel_rounded,
                    },
                    color: switch (step.state) {
                      AutoTestStepState.running => scheme.primary,
                      AutoTestStepState.ok => Colors.green.shade600,
                      AutoTestStepState.fail => scheme.error,
                    },
                    size: 22,
                  ),
                  title: Text(step.label, style: const TextStyle(fontSize: 13)),
                  subtitle: step.error == null ? null : Text(step.error!, style: const TextStyle(fontSize: 12)),
                ),
              if (state.autoTestSummary != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: Text(
                    state.autoTestSummary!,
                    style: TextStyle(color: scheme.primary, fontSize: 13),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

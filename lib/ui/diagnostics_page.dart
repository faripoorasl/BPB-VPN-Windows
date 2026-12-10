import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../services/connectivity_probe.dart';
import '../state/app_state.dart';
import 'prefs.dart';

/// Settings → Diagnostics: the connectivity tests the external diag scripts
/// ran, moved into the app. It probes the network path of every connection
/// method (DNS, ISP baseline, the worker, MASQUE's UDP/TLS endpoints, WARP),
/// and then the auto-test button walks the fix steps automatically — the first
/// combination that connects is kept.
class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({super.key});

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _Line {
  final bool ok;
  final String text;

  const _Line(this.ok, this.text);
}

class _DiagnosticsPageState extends State<DiagnosticsPage> {
  bool _running = false;
  final Map<String, List<_Line>> _sections = {};

  void _add(String section, _Line line) {
    if (!mounted) return; // probes finish after awaits; the page may be closed
    setState(() {
      _sections.putIfAbsent(section, () => []).add(line);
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
      await _probeBaseline();
      await _probeWorker();
      await _probeMasque();
      await _probeWarp();
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _probeDns() async {
    final state = context.readState();
    const checked = ['speed.cloudflare.com', 'psiphon3.com', 'check.torproject.org'];
    final worker = state.deployments
        .map((e) => e.deployment.customDomain ?? e.deployment.host)
        .firstOrNull;
    final hosts = [if (worker != null) worker, ...checked];
    for (final host in hosts) {
      final ips = await ConnectivityProbe.dnsIps(host);
      if (ips.isEmpty) {
        _add('DNS', _Line(false, '$host: no answer'));
        continue;
      }
      final bogus = ips.where(ConnectivityProbe.isBogusIp).toList();
      _add(
        'DNS',
        _Line(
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
          ? _Line(
              true,
              'TTFB ${r.ttfbMs} ms, ${(r.bytes / 1024).round()} KB -> ${r.mbps} Mbps',
            )
          : _Line(false, 'FAILED: ${r.error}'),
    );
  }

  Future<void> _probeWorker() async {
    final state = context.readState();
    final worker = state.deployments
        .map((e) => e.deployment.customDomain ?? e.deployment.host)
        .firstOrNull;
    if (worker == null) {
      _add('Worker (VLESS)', const _Line(false, 'No deployment — Worker mode is not set up.'));
      return;
    }
    final tls = await ConnectivityProbe.tlsHandshake(worker);
    _add('Worker (VLESS)', _Line(tls.ok, '$worker:443 TLS -> ${tls.detail}'));
    final page = await ConnectivityProbe.workerPage(worker);
    _add(
      'Worker (VLESS)',
      page.ok
          ? _Line(
              true,
              'Page: HTTP ${page.httpStatus}, TTFB ${page.ttfbMs} ms, ${(page.bytes / 1024).round()} KB'
              '${page.httpStatus! >= 400 ? '  (status is the panel app replying — network path is fine)' : ''}',
            )
          : _Line(false, 'Page FAILED: ${page.error}'),
    );
  }

  Future<void> _probeMasque() async {
    final state = context.readState();
    final masque = state.profile.masque;
    if (masque.account == null) {
      _add('MASQUE', const _Line(false, 'No MASQUE account — register it first.'));
      return;
    }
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
      _add('MASQUE', _Line(answers > 0, 'UDP/QUIC $host:$port -> $verdict'));
    }
    for (final sni in [
      'masque.cloudflareclient.com',
      'zt-masque.cloudflareclient.com',
      'consumer-masque.cloudflareclient.com',
    ]) {
      final tls = await ConnectivityProbe.tlsHandshake(sni);
      _add('MASQUE', _Line(tls.ok, 'TLS by name $sni -> ${tls.detail}'));
    }
  }

  Future<void> _probeWarp() async {
    final state = context.readState();
    if (state.profile.warp.account == null) {
      _add('WARP', const _Line(false, 'No WARP account — register it first.'));
      return;
    }
    for (final ip in const ['162.159.192.1', '162.159.192.2']) {
      final ping = await ConnectivityProbe.ping(ip);
      _add('WARP', _Line(ping?.ok ?? false, '$ip -> ${ping?.detail ?? 'ping unsupported here'}'));
    }
    final tls = await ConnectivityProbe.tlsHandshake('engage.cloudflareclient.com');
    _add('WARP', _Line(tls.ok, 'TLS engage.cloudflareclient.com:443 -> ${tls.detail}'));
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Diagnostics')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
        children: [
          Text(
            'Probes the network path of every connection method, then tries the fix steps '
            'automatically. Run it while disconnected so the probes see the raw ISP path.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _running ? null : _runAll,
            icon: _running
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Symbols.network_check_rounded),
            label: Text(_running ? 'Probing…' : 'Run network tests'),
          ),
          for (final entry in _sections.entries) ...[
            SectionHeader(entry.key),
            SettingsCard(
              children: [
                for (final line in entry.value)
                  ListTile(
                    leading: Icon(
                      line.ok
                          ? Symbols.check_circle_rounded
                          : Symbols.cancel_rounded,
                      color: line.ok ? Colors.green.shade600 : scheme.error,
                      size: 22,
                    ),
                    title: Text(line.text, style: const TextStyle(fontSize: 13)),
                    dense: true,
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
                onTap: state.autoTestRunning || state.isBusy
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

extension on BuildContext {
  /// The app state without subscribing (probes don't need rebuilds mid-run).
  AppState readState() => AppScope.read(this);
}

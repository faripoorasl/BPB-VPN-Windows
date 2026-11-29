import 'dart:io';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../services/vpn_channel.dart';
import '../state/app_state.dart';

/// A privacy check's answer: what the tunnel shows the world and what this machine tells
/// about itself.
class _PrivacyReport {
  final Map<String, String> ipv4;
  final Map<String, String> any;
  final Map<String, dynamic>? status;
  final String? error;
  const _PrivacyReport(this.ipv4, this.any, this.status, this.error);
}

/// The "Location traces" page (Settings → Privacy): what the exit IP looks like to the
/// services, and what this machine itself reports — the time zone Windows gives away, the
/// Location Services state and the system language.
class PrivacyCheckPage extends StatefulWidget {
  const PrivacyCheckPage({super.key});

  @override
  State<PrivacyCheckPage> createState() => _PrivacyCheckPageState();
}

class _PrivacyCheckPageState extends State<PrivacyCheckPage> {
  _PrivacyReport? _report;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    setState(() => _loading = true);
    final ipv4 =
        await VpnChannel.getMyIpGeo('https://ipv4.geojs.io/v1/ip/geo.json');
    final any =
        await VpnChannel.getMyIpGeo('https://api64.geojs.io/v1/ip/geo.json');
    final status = await VpnChannel.privacyStatus();
    setState(() {
      _report = _PrivacyReport(ipv4, any, status, null);
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final connected = AppScope.of(context).isConnected;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Location traces'),
        actions: [
          IconButton(
            icon: _loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Symbols.refresh_rounded),
            onPressed: _loading ? null : _check,
          ),
        ],
      ),
      body: _loading && _report == null
          ? const Center(child: CircularProgressIndicator())
          : _report == null
          ? const Center(child: Text('Not checked yet'))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (!connected)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Card(
                      margin: EdgeInsets.zero,
                      color: Theme.of(context).colorScheme.secondaryContainer,
                      child: ListTile(
                        leading: const Icon(Symbols.info_rounded),
                        title: const Text('Not connected'),
                        subtitle: const Text(
                          'The IP below is your ISP\'s. Connect first, then check again — '
                          'while connected, this is what the services see.',
                        ),
                      ),
                    ),
                  ),
                _card('What the IP says', [
                  _geoRow('Exit IP (IPv4)', _report!.ipv4),
                  _geoRow('Exit IP (IPv4/6)', _report!.any),
                ]),
                const SizedBox(height: 12),
                _card('What this machine says', [
                  _statusRow(
                    context,
                    Symbols.schedule_rounded,
                    'Time zone',
                    _timezoneSummary(),
                    _maskedTimezoneHint,
                  ),
                  _statusRow(
                    context,
                    Symbols.location_off_rounded,
                    'Windows Location',
                    _locationSummary(),
                    _maskedLocation
                        ? 'Off for every app while connected; the previous state returns on disconnect.'
                        : 'Apps may locate this machine by Wi-Fi/GPS. The mask turns this off while connected.',
                  ),
                  _statusRow(
                    context,
                    Symbols.translate_rounded,
                    'System language',
                    Platform.localeName,
                    'Apps can also guess from the language list and regional format; '
                    'Google sites may still offer Persian content from the account settings.',
                  ),
                  if (_maskNotes.isNotEmpty)
                    _statusRow(context, Symbols.warning_rounded, 'Mask notes', _maskNotes, null),
                ]),
                const SizedBox(height: 12),
                Card(
                  margin: EdgeInsets.zero,
                  child: ListTile(
                    leading: const Icon(Symbols.help_rounded),
                    title: const Text('WebRTC, browser geolocation'),
                    subtitle: const Text(
                      'Browsers can expose the location on their own (WebRTC, the geolocation '
                      'permission, the account\'s region). The VPN hides the IP; the browser '
                      'settings and the Google account stay yours.',
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _card(String title, List<Widget> rows) => Card(
    margin: EdgeInsets.zero,
    clipBehavior: Clip.antiAlias,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            title,
            style: Theme.of(
              context,
            ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
        ...rows,
      ],
    ),
  );

  Widget _geoRow(String title, Map<String, String> geo) {
    final ip = geo['ip'] ?? '';
    final parts = [
      if ((geo['country'] ?? '').isNotEmpty) geo['country']!,
      if ((geo['city'] ?? '').isNotEmpty) geo['city']!,
    ];
    final timezone = geo['timezone'] ?? '';
    final geoText =
        '${parts.isEmpty ? '' : ' · ${parts.join(', ')}'}'
        '${timezone.isEmpty ? '' : ' · $timezone'}';
    return ListTile(
      dense: true,
      title: Text(title),
      subtitle: Text(ip.isEmpty ? 'not available' : '$ip$geoText'),
    );
  }

  Widget _statusRow(
    BuildContext context,
    IconData icon,
    String title,
    String value,
    String? hint,
  ) => ListTile(
    dense: true,
    leading: Icon(icon),
    title: Text(title),
    subtitle: Text(value + (hint == null || hint.isEmpty ? '' : '\n$hint')),
    isThreeLine: hint != null && hint.isNotEmpty,
  );

  Map<String, dynamic>? get _status => _report?.status;

  bool get _maskedTimezone => _status?['maskedTimezone'] == true;

  bool get _maskedLocation => _status?['maskedLocation'] == true;

  String get _maskNotes {
    final notes = _status?['notes'];
    if (notes is List && notes.isNotEmpty) return notes.join('\n');
    return '';
  }

  String _timezoneSummary() {
    final tz = _status;
    if (tz == null) return 'unknown (the core service is not running)';
    final zone = '${tz['tz.zone'] ?? ''}';
    final offset = (tz['tz.offset'] as num?)?.toInt();
    String offsetText;
    if (offset == null) {
      offsetText = '';
    } else if (offset == 0) {
      offsetText = ' (UTC)';
    } else {
      final sign = offset < 0 ? '-' : '+';
      final h = (offset.abs() ~/ 60).toString().padLeft(2, '0');
      final m = (offset.abs() % 60).toString().padLeft(2, '0');
      offsetText = ' (UTC$sign$h:$m)';
    }
    return _maskedTimezone
        ? '$zone$offsetText — masked while connected'
        : '$zone$offsetText';
  }

  String get _maskedTimezoneHint {
    final ipTimezone = _report?.any['timezone'] ?? _report?.ipv4['timezone'] ?? '';
    if (_maskedTimezone) {
      return ipTimezone.isEmpty
          ? ''
          : 'The exit IP sits in $ipTimezone — keep the mask zone in the same region.';
    }
    if (ipTimezone.isEmpty || !AppScope.of(context).isConnected) return '';
    return 'The exit IP sits in $ipTimezone. If the system zone above disagrees, '
        'services notice — mask the time zone in Settings → Privacy.';
  }

  String _locationSummary() {
    final loc = _status?['location.consent'];
    final policy = _status?['location.policy'] == true;
    final running = _status?['location.serviceRunning'] == true;
    if (_maskedLocation) return 'Off (masked while connected)';
    if (policy || (loc == 'Deny')) return 'Off';
    if (running) return 'On';
    return loc == null ? 'unknown (the core service is not running)' : 'On';
  }
}

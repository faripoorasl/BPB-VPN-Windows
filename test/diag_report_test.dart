import 'package:bpb/services/diag_report.dart';
import 'package:bpb/services/xray_config.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const h3 = ConnectPlan(
    'MASQUE · H3 (QUIC over UDP)',
    ConnectionMode.masque,
    transport: 'h3',
    variant: MasqueVariant.normal,
  );
  const h2Frag = ConnectPlan(
    'MASQUE · H2 + Fragment',
    ConnectionMode.masque,
    transport: 'h2',
    variant: MasqueVariant.obfuscated,
  );
  const warp = ConnectPlan('WARP · WireGuard', ConnectionMode.warp);

  DiagReport report(Map<String, List<DiagRecord>> sections) => DiagReport(
        appVersion: '1.4.9+22',
        generatedAt: DateTime.utc(2026, 12, 11, 10, 5),
        sections: sections,
        autoTestSteps: const [
          DiagReportStep('MASQUE · H3 (QUIC over UDP)', 'fail', 'no connection'),
          DiagReportStep('MASQUE · H2 + Fragment', 'ok'),
        ],
        autoTestSummary: 'Connected with "MASQUE · H2 + Fragment"',
      );

  test('the report lists every probe with an ok / blocked marker', () {
    final text = report({
      'Baseline (no VPN)': const [
        DiagRecord(true, 'TTFB 516 ms, 9765 KB -> 7.09 Mbps'),
      ],
      'MASQUE': const [
        DiagRecord(true, 'UDP/QUIC 162.159.198.2:443 -> STABLE-ALIVE', plan: h3),
        DiagRecord(false, 'TLS by name zt-masque -> DROP (silent: no answer)'),
      ],
    }).build();

    expect(text, contains('BPB VPN — connectivity diagnostics'));
    expect(text, contains('App: 1.4.9+22'));
    expect(text, contains('Generated: 2026-12-11'));
    expect(text, contains('== Baseline (no VPN) =='));
    expect(text, contains('  [ok] TTFB 516 ms, 9765 KB -> 7.09 Mbps'));
    expect(text, contains('== MASQUE =='));
    expect(text, contains('  [ok] UDP/QUIC 162.159.198.2:443 -> STABLE-ALIVE'));
    expect(text, contains('  [!!] TLS by name zt-masque -> DROP'));
    expect(text, isNot(contains('null')));
  });

  test('the report includes the auto-test walk and its summary', () {
    final text = report({
      'MASQUE': const [
        DiagRecord(true, 'UDP/QUIC 162.159.198.2:443 -> STABLE-ALIVE', plan: h3),
      ],
    }).build();

    expect(text, contains('== Connection auto-test =='));
    expect(text, contains('  [fail] MASQUE · H3 (QUIC over UDP) — no connection'));
    expect(text, contains('  [ok] MASQUE · H2 + Fragment'));
    expect(text, contains('Summary: Connected with "MASQUE · H2 + Fragment"'));
  });

  test('open methods are the green rows that carry a plan, deduped', () {
    final r = report({
      'MASQUE': const [
        DiagRecord(true, 'UDP/QUIC 162.159.198.2:443 -> STABLE-ALIVE', plan: h3),
        DiagRecord(true, 'UDP/QUIC 162.159.198.3:443 -> FLAKY', plan: h3),
        DiagRecord(false, 'TLS by name zt-masque -> DROP', plan: h2Frag),
      ],
      'WARP': const [
        DiagRecord(true, 'TLS engage -> TLS OK', plan: warp),
      ],
    });

    expect(r.openPlans.map((p) => p.label), ['MASQUE · H3 (QUIC over UDP)', 'WARP · WireGuard']);
    expect(r.blockedPlans.map((p) => p.label), ['MASQUE · H2 + Fragment']);

    final text = r.build();
    expect(text, contains('== Open methods (the probe proved the network path) =='));
    expect(text, contains('  - MASQUE · H3 (QUIC over UDP)'));
    expect(text, contains('  - WARP · WireGuard'));
    expect(text, contains('== Tested methods whose path is blocked or silent =='));
    expect(text, contains('  - MASQUE · H2 + Fragment'));
  });

  test('a run with nothing open says so instead of printing an empty list', () {
    final text = report({
      'MASQUE': const [
        DiagRecord(false, 'UDP/QUIC 162.159.198.2:443 -> DEAD (0/3)', plan: h3),
        DiagRecord(false, 'TLS by name masque -> DROP (silent: no answer)', plan: h2Frag),
      ],
    }).build();

    expect(text, contains('(none — the path of every tested method was blocked or silent)'));
    expect(text, contains('  - MASQUE · H3 (QUIC over UDP)'));
    expect(text, contains('  - MASQUE · H2 + Fragment'));
  });

  test('rows without a plan never leak into the method lists', () {
    final r = report({
      'DNS': const [
        DiagRecord(true, 'speed.cloudflare.com -> 104.16.124.96'),
      ],
      'Baseline (no VPN)': const [
        DiagRecord(false, 'FAILED: timeout'),
      ],
    });

    expect(r.openPlans, isEmpty);
    expect(r.blockedPlans, isEmpty);
  });

  test('info rows carry [i ] instead of blaming the path', () {
    final text = report({
      'MASQUE': const [
        DiagRecord(true, 'UDP/QUIC 162.159.198.2:443 -> STABLE-ALIVE', plan: h3),
        DiagRecord(
          false,
          'TLS by name masque -> UNRESOLVED — no DNS answer for the name',
          info: true,
        ),
      ],
      'Tunnel (while connected)': const [
        DiagRecord(
          false,
          "Connect first — these tests ride the app's local proxy",
          info: true,
        ),
      ],
    }).build();

    expect(text, contains('  [i ] TLS by name masque -> UNRESOLVED'));
    expect(text, contains('  [i ] Connect first'));
    expect(text, isNot(contains('[!!] TLS by name masque')));
    // The informative rows never count a method as blocked: H3 stays open and
    // the blocked list stays empty.
    expect(text, contains('  - MASQUE · H3 (QUIC over UDP)'));
    expect(
      text,
      contains('== Tested methods whose path is blocked or silent ==\n  (none)'),
    );
  });
}

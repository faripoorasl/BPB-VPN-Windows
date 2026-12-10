import 'xray_config.dart';

/// A configuration the Diagnostics page can apply and connect with: one
/// connection type plus, for MASQUE, the transport (H3/H2), the ClientHello
/// fragment variant and the SNI. The connection auto-test walks a list of
/// these; a green probe row can also carry one so the user can connect with
/// exactly that path (v1.4.9).
class ConnectPlan {
  final String label;
  final ConnectionMode mode;
  final String? transport;
  final String? sni;
  final MasqueVariant? variant;

  const ConnectPlan(
    this.label,
    this.mode, {
    this.transport,
    this.sni,
    this.variant,
  });
}

/// One probe result row: what was tested, whether the path answered, and —
/// when the path belongs to a connection method — the plan that uses it.
class DiagRecord {
  final bool ok;
  final String text;
  final ConnectPlan? plan;

  const DiagRecord(this.ok, this.text, {this.plan});
}

/// One line of the connection auto-test as the report shows it.
class DiagReportStep {
  final String label;
  final String state; // running | ok | fail
  final String? error;

  const DiagReportStep(this.label, this.state, [this.error]);
}

/// The full connectivity report: every probe, the auto-test walk, and a
/// summary of which methods are open (path proven) and which are blocked.
/// Pure text assembly, no widgets — unit-testable.
class DiagReport {
  final String appVersion;
  final DateTime generatedAt;
  final Map<String, List<DiagRecord>> sections;
  final List<DiagReportStep> autoTestSteps;
  final String? autoTestSummary;

  const DiagReport({
    required this.appVersion,
    required this.generatedAt,
    required this.sections,
    this.autoTestSteps = const [],
    this.autoTestSummary,
  });

  /// Methods with a proven-open path: green probe rows that carry a plan.
  List<ConnectPlan> get openPlans => [
    for (final records in sections.values)
      for (final r in records)
        if (r.ok && r.plan != null) r.plan!,
  ]..dedupeByLabel();

  /// Tested methods whose path is blocked, reset or silent.
  List<ConnectPlan> get blockedPlans => [
    for (final records in sections.values)
      for (final r in records)
        if (!r.ok && r.plan != null) r.plan!,
  ]..dedupeByLabel();

  String build() {
    final b = StringBuffer();
    b.writeln('BPB VPN — connectivity diagnostics');
    final local = generatedAt.toLocal();
    b.writeln(
      'Generated: ${local.year}-${_two(local.month)}-${_two(local.day)} '
      '${_two(local.hour)}:${_two(local.minute)}',
    );
    if (appVersion.isNotEmpty) b.writeln('App: $appVersion');

    for (final entry in sections.entries) {
      b.writeln();
      b.writeln('== ${entry.key} ==');
      for (final r in entry.value) {
        b.writeln('  ${r.ok ? '[ok]' : '[!!]'} ${r.text}');
      }
    }

    if (autoTestSteps.isNotEmpty || autoTestSummary != null) {
      b.writeln();
      b.writeln('== Connection auto-test ==');
      for (final s in autoTestSteps) {
        b.writeln(
          '  [${s.state}] ${s.label}'
          '${s.error == null ? '' : ' — ${s.error}'}',
        );
      }
      if (autoTestSummary != null) b.writeln('  Summary: $autoTestSummary');
    }

    final open = openPlans;
    final blocked = blockedPlans;
    b.writeln();
    b.writeln('== Open methods (the probe proved the network path) ==');
    if (open.isEmpty) {
      b.writeln('  (none — the path of every tested method was blocked or silent)');
    } else {
      for (final p in open) {
        b.writeln('  - ${p.label}');
      }
      b.writeln('  On the Diagnostics page, press the connect icon on a green '
          'row to apply that configuration and connect.');
    }

    b.writeln();
    b.writeln('== Tested methods whose path is blocked or silent ==');
    if (blocked.isEmpty) {
      b.writeln('  (none)');
    } else {
      for (final p in blocked) {
        b.writeln('  - ${p.label}');
      }
    }
    return '${b.toString().trimRight()}\n';
  }

  static String _two(int n) => n.toString().padLeft(2, '0');
}

extension _PlanDedupe on List<ConnectPlan> {
  void dedupeByLabel() {
    final seen = <String>{};
    removeWhere((p) => !seen.add(p.label));
  }
}

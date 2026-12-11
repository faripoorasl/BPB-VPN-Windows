import 'dart:convert';

import 'package:http/http.dart' as http;

/// A newer release on GitHub (see [UpdateChecker]).
class AppUpdate {
  final String version;

  /// The release notes (Markdown, shown as text).
  final String notes;

  /// The release page.
  final String pageUrl;

  /// The APK for this phone's ABI, or null if the release has none (then [pageUrl]).
  final String? apkUrl;

  const AppUpdate({required this.version, required this.notes, required this.pageUrl, this.apkUrl});
}

class UpdateException implements Exception {
  final String message;
  const UpdateException(this.message);

  @override
  String toString() => message;
}

/// Checks this project's releases against the installed version. Windows builds live in
/// `vX.Y.Z` releases (`bpb-X.Y.Z-windows-x64.zip` / `BPB-VPN-Setup-X.Y.Z-windows-x64.exe`,
/// see .github/workflows/windows.yml) and Android builds in `android-vX.Y.Z` releases
/// (`bpb-X.Y.Z-<abi>.apk`, see .github/workflows/android.yml). Both platforms publish
/// separately, so instead of the single "latest" release the checker walks the recent ones
/// and offers the newest one that carries a build for this platform. Drafts and
/// pre-releases are never offered.
class UpdateChecker {
  /// This project's repository — every release, Windows or Android, is published here.
  static const repository = 'faripoorasl/BPB-VPN-Windows';

  final http.Client client;
  const UpdateChecker(this.client);

  /// The newer release, or null when [installed] is the latest. [abis]: the platform's,
  /// preferred first; a `windows` ABI selects the `-windows-x64` zip/setup assets.
  Future<AppUpdate?> check({required String installed, required List<String> abis}) async {
    final isWindows = abis.any((a) => a.startsWith('windows'));
    final releasesUrl = 'https://api.github.com/repos/$repository/releases?per_page=20';
    final http.Response res;
    try {
      res = await client
          .get(Uri.parse(releasesUrl), headers: {'Accept': 'application/vnd.github+json'})
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      throw UpdateException("Can't reach GitHub: $e");
    }
    if (res.statusCode == 404) {
      throw const UpdateException(
        'GitHub returned 404. The repository may be private or have no published release; update status is unknown.',
      );
    }
    if (res.statusCode != 200) {
      throw UpdateException('GitHub answered HTTP ${res.statusCode}');
    }
    final List<dynamic> releases;
    try {
      releases = jsonDecode(res.body) as List<dynamic>;
    } catch (_) {
      throw const UpdateException('Unexpected answer from GitHub');
    }
    // Newest first: the first published release newer than [installed] that has this
    // platform's asset wins.
    for (final release in releases.whereType<Map>()) {
      if (release['draft'] == true || release['prerelease'] == true) continue;
      final version =
          '${release['tag_name'] ?? ''}'.replaceFirst(RegExp('^(android-)?v'), '');
      if (compareVersions(version, installed) <= 0) break;
      final assets = (release['assets'] as List? ?? const []).whereType<Map>();
      for (final abi in abis) {
        for (final asset in assets) {
          final name = '${asset['name']}';
          final matches = isWindows
              ? name.endsWith('-$abi.zip') || name.endsWith('-$abi.exe')
              : name.endsWith('-$abi.apk');
          if (matches) {
            return AppUpdate(
              version: version,
              notes: '${release['body'] ?? ''}'.trim(),
              pageUrl: '${release['html_url'] ?? 'https://github.com/$repository/releases'}',
              apkUrl: '${asset['browser_download_url']}',
            );
          }
        }
      }
    }
    return null;
  }
}

/// Compares "X.Y.Z" versions numerically (missing or non-numeric parts count as 0); anything
/// after a "+" or "-" (build number, pre-release) is ignored.
int compareVersions(String a, String b) {
  List<int> parts(String v) => v.split(RegExp(r'[+-]')).first.split('.').map((p) => int.tryParse(p) ?? 0).toList();
  final pa = parts(a), pb = parts(b);
  for (var i = 0; i < 3; i++) {
    final x = i < pa.length ? pa[i] : 0, y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}

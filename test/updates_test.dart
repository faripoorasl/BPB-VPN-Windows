import 'dart:convert';

import 'package:bpb/services/updates.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response release(
  String tag, {
  bool prerelease = false,
  bool draft = false,
  List<String> extraAssetNames = const [],
}) =>
    http.Response(
      jsonEncode([
        {
          'tag_name': tag,
          'body': 'Fixes for $tag',
          'prerelease': prerelease,
          'draft': draft,
          'html_url': 'https://github.com/faripoorasl/BPB-VPN-Windows/releases/tag/$tag',
          'assets': [
            for (final abi in ['arm64-v8a', 'armeabi-v7a', 'x86_64'])
              {
                'name': 'bpb-${tag.substring(1)}-$abi.apk',
                'browser_download_url': 'https://github.com/x/releases/download/$tag/bpb-${tag.substring(1)}-$abi.apk',
              },
            for (final name in extraAssetNames)
              {'name': name, 'browser_download_url': 'https://github.com/x/$name'},
            {'name': 'SHA256SUMS', 'browser_download_url': 'https://github.com/x/SHA256SUMS'},
          ],
        },
      ]),
      200,
    );

/// A response with several releases, newest first (GitHub's order).
http.Response releases(List<Map<String, dynamic>> list) => http.Response(jsonEncode(list), 200);

Map<String, dynamic> entry(
  String tag, {
  bool prerelease = false,
  bool draft = false,
  List<String> assets = const [],
}) =>
    {
      'tag_name': tag,
      'body': 'Notes for $tag',
      'prerelease': prerelease,
      'draft': draft,
      'html_url': 'https://github.com/faripoorasl/BPB-VPN-Windows/releases/tag/$tag',
      'assets': [
        for (final name in assets) {'name': name, 'browser_download_url': 'https://github.com/x/$name'},
      ],
    };

void main() {
  test('versions compare numerically; build numbers and pre-release tags are ignored', () {
    expect(compareVersions('1.0.10', '1.0.9'), greaterThan(0));
    expect(compareVersions('1.2.0', '1.10.0'), lessThan(0));
    expect(compareVersions('1.0.0+5', '1.0.0'), 0);
    expect(compareVersions('1.0', '1.0.0'), 0);
  });

  test('a newer release: its notes, and the APK for the first ABI it has', () async {
    final client = MockClient((req) async {
      expect(req.url.toString(), 'https://api.github.com/repos/faripoorasl/BPB-VPN-Windows/releases?per_page=20');
      return release('v1.1.0');
    });
    final update = await UpdateChecker(client).check(installed: '1.0.0', abis: ['riscv64', 'armeabi-v7a']);
    expect(update!.version, '1.1.0');
    expect(update.notes, 'Fixes for v1.1.0');
    expect(update.apkUrl, endsWith('/bpb-1.1.0-armeabi-v7a.apk'));
  });

  test('no update when the newest release is this version (or older)', () async {
    expect(
      await UpdateChecker(MockClient((_) async => release('v1.0.0'))).check(installed: '1.0.0', abis: ['arm64-v8a']),
      isNull,
    );
  });

  test('a newer release without this platform\'s build is skipped for the older one that has it', () async {
    // The Windows v1.4.0 release carries no APKs; the android-v1.3.5 one does.
    final client = MockClient((_) async => releases([
          entry('v1.4.0', assets: ['bpb-1.4.0-windows-x64.zip', 'BPB-VPN-Setup-1.4.0-windows-x64.exe']),
          entry('android-v1.3.5', assets: ['bpb-1.3.5-arm64-v8a.apk', 'bpb-1.3.5-armeabi-v7a.apk']),
        ]));
    final update = await UpdateChecker(client).check(installed: '1.3.0', abis: ['arm64-v8a']);
    expect(update!.version, '1.3.5');
    expect(update.apkUrl, endsWith('bpb-1.3.5-arm64-v8a.apk'));
  });

  test('the mirror: a Windows ABI skips an Android-only newer release', () async {
    final client = MockClient((_) async => releases([
          entry('android-v1.4.0', assets: ['bpb-1.4.0-arm64-v8a.apk']),
          entry('v1.3.9', assets: ['bpb-1.3.9-windows-x64.zip']),
        ]));
    final update = await UpdateChecker(client).check(installed: '1.3.0', abis: ['windows-x64']);
    expect(update!.version, '1.3.9');
    expect(update.apkUrl, endsWith('bpb-1.3.9-windows-x64.zip'));
  });

  test('a Windows ABI checks the same repository and takes the zip/setup asset', () async {
    final client = MockClient((_) async => releases([
          entry(
            'v1.4.0',
            assets: ['bpb-1.4.0-windows-x64.zip', 'BPB-VPN-Setup-1.4.0-windows-x64.exe'],
          ),
        ]));
    final update = await UpdateChecker(client).check(installed: '1.3.5', abis: ['windows-x64']);
    expect(update!.version, '1.4.0');
    expect(update.apkUrl, endsWith('bpb-1.4.0-windows-x64.zip'));
  });

  test('drafts and pre-releases are never offered', () async {
    final client = MockClient((_) async => releases([
          entry('v1.5.0', draft: true, assets: ['bpb-1.5.0-arm64-v8a.apk']),
          entry('android-v1.4.0', prerelease: true, assets: ['bpb-1.4.0-arm64-v8a.apk']),
        ]));
    expect(
      await UpdateChecker(client).check(installed: '1.0.0', abis: ['arm64-v8a']),
      isNull,
    );
  });

  test('a 404 is not reported as up to date', () async {
    expect(
      UpdateChecker(MockClient((_) async => http.Response('{}', 404)))
          .check(installed: '1.0.0', abis: []),
      throwsA(
        isA<UpdateException>().having(
          (e) => e.message,
          'message',
          contains('update status is unknown'),
        ),
      ),
    );
  });
}

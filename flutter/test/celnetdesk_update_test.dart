import 'package:flutter_hbb/macremote/celnetdesk_update.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _manifest({
  String version = '1.5.4',
  int build = 72,
  String? url,
  String? sha256,
  bool signed = false,
  Object? notes = '测试更新',
}) {
  return {
    'schema': 1,
    'channel': 'beta',
    'releases': {
      'macos-arm64': {
        'version': version,
        'build': build,
        'url':
            url ??
            'https://yunshu.celnet.com.cn/downloads/celnetdesk-$version-macos-arm64.dmg',
        'size': 31519149,
        'sha256': sha256 ?? List.filled(64, 'a').join(),
        'signed': signed,
        'notes': notes,
      },
    },
  };
}

void main() {
  test('semantic version and build comparison', () {
    expect(compareCelnetDeskVersions('1.5.4', '1.5.3'), greaterThan(0));
    expect(compareCelnetDeskVersions('1.5.3', '1.5.3'), 0);
    expect(compareCelnetDeskVersions('1.5.3', '1.6.0'), lessThan(0));
    expect(compareCelnetDeskVersions('1.5', '1.5.0'), 0);
    expect(compareCelnetDeskVersions('1.5.3', '1.5.3.1'), lessThan(0));
    expect(
      () => compareCelnetDeskVersions('1.5.x', '1.5.3'),
      throwsFormatException,
    );
  });

  test('parses manifest v1.1 fields and safe official URL', () {
    final info = parseCelnetDeskUpdateManifest(_manifest(), 'macos-arm64');
    expect(info.version, '1.5.4');
    expect(info.build, 72);
    expect(info.signed, isFalse);
    expect(info.notes, '测试更新');
    expect(info.size, 31519149);
    expect(
      info.url,
      'https://yunshu.celnet.com.cn/downloads/celnetdesk-1.5.4-macos-arm64.dmg',
    );
  });

  test('missing build and signed default to 0/false, notes list joins', () {
    final m = _manifest(notes: ['a', 'b']);
    final rel = m['releases']['macos-arm64'] as Map<String, dynamic>;
    rel.remove('build');
    rel.remove('signed');
    final info = parseCelnetDeskUpdateManifest(m, 'macos-arm64');
    expect(info.build, 0);
    expect(info.signed, isFalse);
    expect(info.notes, 'a\nb');
  });

  test('rejects URL outside exact official origin/path and wrong filename', () {
    expect(
      () => parseCelnetDeskUpdateManifest(
        _manifest(
          url:
              'https://evil.example/downloads/celnetdesk-1.5.4-macos-arm64.dmg',
        ),
        'macos-arm64',
      ),
      throwsFormatException,
    );
    expect(
      () => parseCelnetDeskUpdateManifest(
        _manifest(url: 'https://yunshu.celnet.com.cn/downloads/other.dmg'),
        'macos-arm64',
      ),
      throwsFormatException,
    );
  });

  test('rejects invalid manifest fields', () {
    expect(
      () => parseCelnetDeskUpdateManifest(
        _manifest(version: '1.5.x'),
        'macos-arm64',
      ),
      throwsFormatException,
    );
    expect(
      () => parseCelnetDeskUpdateManifest(
        _manifest(sha256: 'bad'),
        'macos-arm64',
      ),
      throwsFormatException,
    );
    expect(
      () => parseCelnetDeskUpdateManifest(
        _manifest(version: '1.5.4'),
        'windows-x64',
      ),
      throwsFormatException,
    );
  });
}

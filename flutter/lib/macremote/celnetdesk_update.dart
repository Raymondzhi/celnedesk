import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

const String kCelnetDeskUpdateManifestUrl =
    'https://yunshu.celnet.com.cn/downloads/celnetdesk/latest.json';
const String kCelnetDeskUpdateSignatureUrl =
    'https://yunshu.celnet.com.cn/downloads/celnetdesk/latest.json.sig';
const String _kCelnetDeskUpdateLastCheck = 'celnetdesk_update_last_check_ms';
const String _kCelnetDeskVerifyPrefix = 'celnetdesk-verify-update-manifest:';

class CelnetDeskUpdateException implements Exception {
  CelnetDeskUpdateException(this.message);
  final String message;

  @override
  String toString() => message;
}

class CelnetDeskUpdateInfo {
  CelnetDeskUpdateInfo({
    required this.version,
    required this.build,
    required this.url,
    required this.size,
    required this.sha256,
    required this.signed,
    required this.notes,
  });

  final String version;
  final int build;
  final String url;
  final int size;
  final String sha256;
  final bool signed;
  final String notes;
}

List<int> celnetDeskVersionParts(String value) {
  final parts = value.split('.');
  if (parts.length < 2 || parts.length > 4) {
    throw FormatException('无效版本号：$value');
  }
  final out = <int>[];
  for (final part in parts) {
    final n = int.tryParse(part);
    if (n == null || n < 0) {
      throw FormatException('无效版本号：$value');
    }
    out.add(n);
  }
  return out;
}

/// Returns negative/zero/positive like compareTo.
int compareCelnetDeskVersions(String a, String b) {
  final pa = celnetDeskVersionParts(a);
  final pb = celnetDeskVersionParts(b);
  final n = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < n; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x < y ? -1 : 1;
  }
  return 0;
}

String _requiredString(Map<dynamic, dynamic> obj, String key) {
  final v = obj[key];
  if (v is! String || v.trim().isEmpty) {
    throw FormatException('更新清单缺少 $key');
  }
  return v;
}

int _optionalNonNegativeInt(Map<dynamic, dynamic> obj, String key) {
  final v = obj[key];
  if (v == null) return 0;
  if (v is! int || v < 0) {
    throw FormatException('更新清单 $key 非法');
  }
  return v;
}

String _platformSuffix(String platformKey) {
  switch (platformKey) {
    case 'macos-arm64':
      return 'macos-arm64.dmg';
    case 'windows-x64':
      return 'windows-x64-portable.zip';
    case 'android-arm64':
      return 'android-arm64.apk';
  }
  throw FormatException('不支持的更新平台：$platformKey');
}

CelnetDeskUpdateInfo parseCelnetDeskUpdateManifest(
  Map<String, dynamic> manifest,
  String platformKey,
) {
  if (manifest['schema'] != 1) {
    throw FormatException('更新清单 schema 不受支持');
  }
  final releases = manifest['releases'];
  if (releases is! Map) {
    throw FormatException('更新清单缺少 releases');
  }
  final raw = releases[platformKey];
  if (raw is! Map) {
    throw FormatException('更新清单缺少平台 $platformKey');
  }
  final rel = raw.cast<String, dynamic>();
  final version = _requiredString(rel, 'version');
  celnetDeskVersionParts(version);
  final build = _optionalNonNegativeInt(rel, 'build');
  final size = _optionalNonNegativeInt(rel, 'size');
  if (size <= 0) throw FormatException('更新清单 size 非法');
  final sha256Value = _requiredString(rel, 'sha256');
  if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(sha256Value)) {
    throw FormatException('更新清单 sha256 非法');
  }
  final url = _requiredString(rel, 'url');
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host != 'yunshu.celnet.com.cn' ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      !uri.path.startsWith('/downloads/')) {
    throw FormatException('更新清单地址不在允许的官方下载白名单内');
  }
  final expectedFile = 'celnetdesk-$version-${_platformSuffix(platformKey)}';
  if (uri.pathSegments.isEmpty || uri.pathSegments.last != expectedFile) {
    throw FormatException('更新清单文件名不符合预期：$url');
  }
  String notes = '';
  final rawNotes = rel['notes'];
  if (rawNotes is String) {
    notes = rawNotes;
  } else if (rawNotes is List) {
    notes = rawNotes.whereType<String>().join('\n');
  }
  return CelnetDeskUpdateInfo(
    version: version,
    build: build,
    url: url,
    size: size,
    sha256: sha256Value.toLowerCase(),
    signed: rel['signed'] == true,
    notes: notes,
  );
}

class CelnetDeskUpdateService extends ChangeNotifier {
  CelnetDeskUpdateService._();
  static final CelnetDeskUpdateService instance = CelnetDeskUpdateService._();

  static const Duration _startupInterval = Duration(hours: 24);

  String currentVersion = '';
  int currentBuild = 0;
  CelnetDeskUpdateInfo? available;
  bool upToDate = false;
  bool checking = false;
  String? lastError;
  DateTime? lastCheckedAt;
  bool downloading = false;
  double downloadProgress = 0;
  String? downloadError;
  String? downloadedPath;

  Future<void>? _currentVersionFuture;

  bool get supported => !isWeb && (isMacOS || isWindows || isAndroid);

  String get platformKey {
    if (isMacOS) return 'macos-arm64';
    if (isWindows) return 'windows-x64';
    if (isAndroid) return 'android-arm64';
    throw StateError('当前平台不支持 CelnetDesk 更新检查');
  }

  Future<void> ensureCurrentInfo() {
    if (currentVersion.isNotEmpty) return Future.value();
    return _currentVersionFuture ??= _loadCurrentInfo();
  }

  Future<void> _loadCurrentInfo() async {
    try {
      final info = await PackageInfo.fromPlatform();
      currentVersion = info.version;
      currentBuild = int.tryParse(info.buildNumber) ?? 0;
    } catch (_) {
      try {
        currentVersion = await bind.mainGetVersion();
      } catch (_) {
        currentVersion = '';
      }
      currentBuild = 0;
    }
    notifyListeners();
  }

  Future<void> checkOnStartup() async {
    if (!supported) return;
    try {
      await ensureCurrentInfo();
      final stored = await bind.mainGetLocalOption(
        key: _kCelnetDeskUpdateLastCheck,
      );
      final previous = int.tryParse(stored) ?? 0;
      if (DateTime.now().millisecondsSinceEpoch - previous <
          _startupInterval.inMilliseconds) {
        return;
      }
      await checkForUpdate();
    } catch (_) {
      // A failed startup check is silent and never blocks the app.
    }
  }

  Future<void> checkForUpdate() async {
    if (!supported || checking) return;
    checking = true;
    lastError = null;
    notifyListeners();
    try {
      await ensureCurrentInfo();
      final manifestBytes = await _httpGetBytes(
        Uri.parse(kCelnetDeskUpdateManifestUrl),
      );
      final signatureBytes = await _httpGetBytes(
        Uri.parse(kCelnetDeskUpdateSignatureUrl),
      );
      final payload =
          '${base64Encode(manifestBytes)}.${base64Encode(signatureBytes)}';
      final verified = bind.mainGetCommonSync(
        key: '$_kCelnetDeskVerifyPrefix$payload',
      );
      if (verified != 'ok') {
        throw CelnetDeskUpdateException('更新清单签名校验失败（$verified）');
      }
      final decoded = jsonDecode(utf8.decode(manifestBytes));
      if (decoded is! Map<String, dynamic>) {
        throw FormatException('更新清单不是 JSON 对象');
      }
      final info = parseCelnetDeskUpdateManifest(decoded, platformKey);
      final cmp = compareCelnetDeskVersions(info.version, currentVersion);
      final isNew = cmp > 0 || (cmp == 0 && info.build > currentBuild);
      available = isNew ? info : null;
      upToDate = !isNew;
      downloadedPath = null;
      downloadError = null;
      downloadProgress = 0;
      final now = DateTime.now();
      lastCheckedAt = now;
      try {
        await bind.mainSetLocalOption(
          key: _kCelnetDeskUpdateLastCheck,
          value: '${now.millisecondsSinceEpoch}',
        );
      } catch (_) {}
    } catch (e) {
      lastError = e.toString();
    } finally {
      checking = false;
      notifyListeners();
    }
  }

  Future<List<int>> _httpGetBytes(Uri uri) async {
    final client = http.Client();
    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['Cache-Control'] = 'no-cache'
        ..headers['Pragma'] = 'no-cache';
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw CelnetDeskUpdateException('HTTP ${response.statusCode}');
      }
      final bytes = await response.stream.toBytes().timeout(
        const Duration(seconds: 20),
      );
      if (bytes.length > 2 * 1024 * 1024) {
        throw CelnetDeskUpdateException('更新清单过大');
      }
      return bytes;
    } finally {
      client.close();
    }
  }

  Future<void> downloadUpdate() async {
    final info = available;
    if (info == null || downloading) return;
    downloading = true;
    downloadProgress = 0;
    downloadError = null;
    downloadedPath = null;
    notifyListeners();
    http.Client? client;
    File? partial;
    try {
      final dir = await getTemporaryDirectory();
      final updateDir = Directory(p.join(dir.path, 'celnetdesk-update'));
      await updateDir.create(recursive: true);
      final filename = Uri.parse(info.url).pathSegments.last;
      final target = File(p.join(updateDir.path, filename));
      partial = File('${target.path}.part');
      if (await partial.exists()) await partial.delete();
      client = http.Client();
      final request = http.Request('GET', Uri.parse(info.url))
        ..followRedirects = false
        ..headers['Cache-Control'] = 'no-cache'
        ..headers['Pragma'] = 'no-cache';
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        throw CelnetDeskUpdateException('HTTP ${response.statusCode}');
      }
      final sink = partial.openWrite();
      var received = 0;
      try {
        await for (final chunk in response.stream) {
          received += chunk.length;
          if (received > info.size) {
            throw CelnetDeskUpdateException('下载大小超过清单值');
          }
          sink.add(chunk);
          downloadProgress = info.size > 0 ? received / info.size : 0;
          notifyListeners();
        }
      } finally {
        await sink.close();
      }
      if (received != info.size) {
        throw CelnetDeskUpdateException('大小不符：期望 ${info.size}，实际 $received');
      }
      final digest = sha256.convert(await partial.readAsBytes()).toString();
      if (digest.toLowerCase() != info.sha256.toLowerCase()) {
        throw CelnetDeskUpdateException('SHA256 不匹配：$digest');
      }
      if (await target.exists()) await target.delete();
      await partial.rename(target.path);
      downloadedPath = target.path;
      downloadProgress = 1;
      partial = null;
    } catch (e) {
      downloadError = e.toString();
      try {
        if (partial != null && await partial.exists()) {
          await partial.delete();
        }
      } catch (_) {}
    } finally {
      client?.close();
      downloading = false;
      notifyListeners();
    }
  }

  Future<void> openDownloadPage() async {
    final info = available;
    if (info == null) return;
    await launchUrl(Uri.parse(info.url), mode: LaunchMode.externalApplication);
  }
}

class CelnetDeskUpdateBanner extends StatelessWidget {
  const CelnetDeskUpdateBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final service = CelnetDeskUpdateService.instance;
    return AnimatedBuilder(
      animation: service,
      builder: (context, _) {
        final info = service.available;
        if (info == null) return const SizedBox.shrink();
        final colors = Theme.of(context).colorScheme;
        return Container(
          margin: const EdgeInsets.fromLTRB(8, 6, 8, 8),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: colors.primaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '发现新版本 ${info.version}',
                style: TextStyle(
                  color: colors.onPrimaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '当前 ${service.currentVersion} (${service.currentBuild})',
                style: TextStyle(
                  color: colors.onPrimaryContainer,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 4),
              TextButton(
                onPressed: () => showCelnetDeskUpdateDialog(context),
                child: const Text('查看更新'),
              ),
            ],
          ),
        );
      },
    );
  }
}

Future<void> showCelnetDeskUpdateDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const CelnetDeskUpdateDialog(),
  );
}

class CelnetDeskUpdateDialog extends StatefulWidget {
  const CelnetDeskUpdateDialog({super.key});

  @override
  State<CelnetDeskUpdateDialog> createState() => _CelnetDeskUpdateDialogState();
}

class _CelnetDeskUpdateDialogState extends State<CelnetDeskUpdateDialog> {
  @override
  void initState() {
    super.initState();
    CelnetDeskUpdateService.instance.ensureCurrentInfo();
  }

  void _startDownload() {
    CelnetDeskUpdateService.instance.downloadUpdate();
  }

  @override
  Widget build(BuildContext context) {
    final service = CelnetDeskUpdateService.instance;
    return AnimatedBuilder(
      animation: service,
      builder: (context, _) {
        final info = service.available;
        if (info == null) {
          return AlertDialog(
            title: const Text('检查更新'),
            content: const Text('目前没有可用更新。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('关闭'),
              ),
            ],
          );
        }
        return AlertDialog(
          title: Text('发现新版本 ${info.version}'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当前 ${service.currentVersion} (build ${service.currentBuild}) → '
                    '${info.version} (build ${info.build})',
                  ),
                  const SizedBox(height: 8),
                  Text('大小：${info.size} bytes'),
                  Text('SHA256：${info.sha256}'),
                  if (info.notes.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(info.notes),
                  ],
                  const SizedBox(height: 8),
                  if (!info.signed)
                    const Text('当前是内部未签名包：只下载并校验 SHA256，不会自动安装。'),
                  if (service.downloading) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: service.downloadProgress),
                    Text(
                      '下载中：${(service.downloadProgress * 100).toStringAsFixed(0)}%',
                    ),
                  ],
                  if (service.downloadError != null) ...[
                    const SizedBox(height: 8),
                    Text('下载/校验失败：${service.downloadError}'),
                  ],
                  if (service.downloadedPath != null) ...[
                    const SizedBox(height: 8),
                    const Text('已下载并通过 SHA256 校验（尚未安装）：'),
                    SelectableText(service.downloadedPath!),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: service.downloading
                  ? null
                  : () => Navigator.pop(context),
              child: const Text('稍后'),
            ),
            TextButton(
              onPressed: service.downloading ? null : service.openDownloadPage,
              child: const Text('打开下载页'),
            ),
            FilledButton(
              onPressed: service.downloading ? null : _startDownload,
              child: Text(service.downloading ? '下载中…' : '下载并校验 SHA256'),
            ),
          ],
        );
      },
    );
  }
}

class CelnetDeskUpdatePanel extends StatefulWidget {
  const CelnetDeskUpdatePanel({super.key});

  @override
  State<CelnetDeskUpdatePanel> createState() => _CelnetDeskUpdatePanelState();
}

class _CelnetDeskUpdatePanelState extends State<CelnetDeskUpdatePanel> {
  @override
  void initState() {
    super.initState();
    CelnetDeskUpdateService.instance.ensureCurrentInfo();
    unawaited(CelnetDeskUpdateService.instance.checkOnStartup());
  }

  @override
  Widget build(BuildContext context) {
    final service = CelnetDeskUpdateService.instance;
    return AnimatedBuilder(
      animation: service,
      builder: (context, _) {
        final info = service.available;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 8),
            Text(
              '当前版本：${service.currentVersion}'
              '${service.currentBuild > 0 ? ' (build ${service.currentBuild})' : ''}',
            ),
            const SizedBox(height: 4),
            if (service.lastError != null)
              Text(
                '检查失败：${service.lastError}',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (info != null)
              Text(
                '有新版本：${info.version}'
                '${info.build > 0 ? ' (build ${info.build})' : ''}',
              )
            else if (service.upToDate)
              const Text('已是最新版本'),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton.icon(
                  onPressed: service.checking ? null : service.checkForUpdate,
                  icon: const Icon(Icons.refresh),
                  label: Text(service.checking ? '检查中…' : '检查更新'),
                ),
                if (info != null)
                  FilledButton.icon(
                    onPressed: () => showCelnetDeskUpdateDialog(context),
                    icon: const Icon(Icons.system_update_alt),
                    label: const Text('查看/下载'),
                  ),
              ],
            ),
            if (service.lastCheckedAt != null)
              Text(
                '上次检查：${service.lastCheckedAt!.toLocal().toString().substring(0, 19)}',
                style: const TextStyle(fontSize: 12),
              ),
          ],
        );
      },
    );
  }
}

// CelnetDesk: MacRemote 账号登录、平台设备列表、点击取临时密码并连接。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher_string.dart';

import '../common.dart' show connect;
import '../models/platform_model.dart';
import 'celnetdesk_update.dart';

const _macRemoteDefaultBase = 'https://macremote.daanplus.cn';
// 仅用于本地/测试构建：--dart-define=MACREMOTE_API_BASE=http://127.0.0.1:18080
const _macRemoteBaseOverride = String.fromEnvironment('MACREMOTE_API_BASE');
String get _macRemoteBase =>
    _macRemoteBaseOverride.isEmpty ? _macRemoteDefaultBase : _macRemoteBaseOverride;

class MacRemoteSession {
  static String? token;
  static String? displayName;
  static const _secure = FlutterSecureStorage();
  static final Map<String, Map<String, dynamic>> _byRustdeskId = {};
  static bool _restored = false;
  static bool _devicesLoaded = false;
  static bool _startupRefreshTried = false;
  static final Map<String, Timer> _sessionTimers = {};
  static final Map<String, String> _peerSessions = {};
  static final Map<String, List<int>> _inputCounters = {};
  static Timer? _inputFlushTimer;
  // 同一设备只允许一个 open 在途；双击/重复点击复用同一 Future，禁止重复
  // 轮换临时密码。与平台 open_session single-flight 互补（旧网关也安全）。
  static final Map<String, Future<Map<String, dynamic>>> _openInFlight = {};
  // 同一 rustdesk_id 只允许一个连接启动流程，防止双击在 open 返回后
  // 同时调用两次 connect()。
  static final Set<String> _connectStarting = {};

  static bool get loggedIn => token != null && token!.isNotEmpty;

  static bool isManagedRustdeskId(String rid) => _byRustdeskId.containsKey(rid);

  static bool beginConnect(String rid) {
    if (_connectStarting.contains(rid)) return false;
    _connectStarting.add(rid);
    return true;
  }

  static void endConnect(String rid) {
    _connectStarting.remove(rid);
  }

  /// 恢复 token：优先 OS 安全存储（Keychain / Credential Manager / Keystore），
  /// 读取失败时兼容旧版 local option。
  static Future<void> restore() async {
    if (_restored) return;
    _restored = true;
    String? t;
    String? n;
    try {
      t = await _secure.read(key: 'macremote_token');
      n = await _secure.read(key: 'macremote_display_name');
    } catch (_) {}
    if (t == null || t.isEmpty) {
      t = bind.mainGetLocalOption(key: 'macremote_token');
    }
    if (n == null || n.isEmpty) {
      n = bind.mainGetLocalOption(key: 'macremote_display_name');
    }
    if (t != null && t.isNotEmpty) token = t;
    if (n != null && n.isNotEmpty) displayName = n;
  }

  static Future<void> persist() async {
    try {
      await _secure.write(
          key: 'macremote_token',
          value: (token == null || token!.isEmpty) ? null : token);
      await _secure.write(
          key: 'macremote_display_name',
          value: (displayName == null || displayName!.isEmpty) ? null : displayName);
      // 安全存储可用时清掉旧 POC 的 local option 明文副本。
      await bind.mainSetLocalOption(key: 'macremote_token', value: '');
      await bind.mainSetLocalOption(key: 'macremote_display_name', value: '');
    } catch (_) {
      await bind.mainSetLocalOption(key: 'macremote_token', value: token ?? '');
      await bind.mainSetLocalOption(
          key: 'macremote_display_name', value: displayName ?? '');
    }
  }

  static void setDevices(List<Map<String, dynamic>> devices) {
    _byRustdeskId.clear();
    for (final d in devices) {
      final rid = (d['rustdesk_id'] ?? '').toString().trim();
      if (rid.isNotEmpty) _byRustdeskId[rid] = d;
    }
    _devicesLoaded = true;
  }

  static Future<void> syncAliases(List<Map<String, dynamic>> devices) async {
    for (final d in devices) {
      final rid = (d['rustdesk_id'] ?? '').toString().trim();
      final name = (d['name'] ?? '').toString().trim();
      if (rid.isEmpty || name.isEmpty) continue;
      try {
        await bind.mainSetPeerAlias(id: rid, alias: name);
      } catch (_) {}
    }
  }

  /// 打开软件后首次进入连接页：已登录则拉一次设备列表（审计 reason=startup）。
  static Future<void> refreshOnStartup() async {
    if (_startupRefreshTried) return;
    _startupRefreshTried = true;
    unawaited(CelnetDeskUpdateService.instance.checkOnStartup());
    await restore();
    if (!loggedIn) return;
    try {
      await refreshDevices(reason: 'startup');
    } catch (_) {}
  }

  static Future<List<Map<String, dynamic>>> refreshDevices({String reason = 'open'}) async {
    final r = await _get('/v1/app/devices?reason=${Uri.encodeQueryComponent(reason)}');
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    final list = (j['devices'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    setDevices(list);
    await syncAliases(list);
    return list;
  }

  /// 最近记录列表点击连接时，用 rustdesk_id 找平台 device_id 并换取临时密码。
  static Future<Map<String, dynamic>?> openForRustdeskId(String rid) async {
    if (!_byRustdeskId.containsKey(rid) && !_devicesLoaded) {
      await refreshDevices(reason: 'auto');
    }
    final d = _byRustdeskId[rid];
    if (d == null) return null;
    return openForDeviceId('${d['id']}');
  }

  /// 平台先完成 open/轮换并返回新密码；调用方必须 await 本方法成功后才
  /// 能调用 connect(...)，并用返回的 password 作为首次登录凭据。
  /// 不在日志/命令行/本地配置记录密码；同设备并发请求复用同一 Future。
  static Future<Map<String, dynamic>> openForDeviceId(String deviceId) {
    final existing = _openInFlight[deviceId];
    if (existing != null) return existing;
    final future = _openForDeviceIdOnce(deviceId);
    _openInFlight[deviceId] = future;
    return future.whenComplete(() {
      if (identical(_openInFlight[deviceId], future)) {
        _openInFlight.remove(deviceId);
      }
    });
  }

  static Future<Map<String, dynamic>> _openForDeviceIdOnce(String deviceId) async {
    final r = await _post('/v1/devices/$deviceId/rustdesk/open', const {}, auth: true);
    final credential = jsonDecode(r.body) as Map<String, dynamic>;
    final rid = (credential['rustdesk_id'] ?? '').toString().trim();
    final password = (credential['password'] ?? '').toString();
    if (rid.isEmpty || password.isEmpty) {
      throw Exception('平台未返回有效的 RustDesk 临时会话');
    }
    await startSessionWatch(deviceId, rid, sessionId: credential['session_id'] as String?);
    return credential;
  }

  static String _activeKey(String rustdeskId) => 'macremote_active_session_$rustdeskId';

  /// 记录本次 MacRemote 远程会话。macOS/Windows 的远程桌面是独立 Flutter
  /// 引擎（独立 Dart isolate），静态变量不共享；把映射写入 local option，
  /// 由实际 RemotePage 所在 isolate 启动/停止心跳。
  static Future<void> startSessionWatch(String deviceId, String rustdeskId,
      {String? sessionId}) async {
    if (deviceId.isEmpty || rustdeskId.isEmpty) return;
    if (sessionId != null && sessionId.isNotEmpty) {
      _peerSessions[rustdeskId] = sessionId;
    }
    await bind.mainSetLocalOption(
        key: _activeKey(rustdeskId),
        value: jsonEncode({'device_id': deviceId, 'session_id': sessionId ?? ''}));
  }

  /// RemotePage 所在 isolate 初始化时调用：读映射、恢复 token 并启动 30s 心跳。
  static Future<void> onRemotePageOpened(String rustdeskId) async {
    if (rustdeskId.isEmpty || _sessionTimers.containsKey(rustdeskId)) return;
    final raw = bind.mainGetLocalOption(key: _activeKey(rustdeskId));
    if (raw.isEmpty) return;
    Map<String, dynamic> info;
    try {
      info = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final deviceId = (info['device_id'] ?? '').toString();
    final sessionId = (info['session_id'] ?? '').toString();
    if (deviceId.isEmpty) return;
    await restore();
    if (token == null || token!.isEmpty) return;
    if (bind.mainGetLocalOption(key: _activeKey(rustdeskId)).isEmpty) return;
    if (sessionId.isNotEmpty) _peerSessions[rustdeskId] = sessionId;
    _sessionTimers[rustdeskId] =
        Timer.periodic(const Duration(seconds: 30), (_) async {
      try {
        await _post('/v1/devices/$deviceId/rustdesk/heartbeat', const {}, auth: true);
      } catch (_) {
        // 网络偶发失败不立刻关闭；服务端 150 秒无心跳会清理。
      }
    });
    try {
      await _post('/v1/devices/$deviceId/rustdesk/heartbeat', const {}, auth: true);
    } catch (_) {}
  }

  /// RemotePage dispose 时调用：停心跳、rustdesk.close、清理会话映射。
  static void stopSessionWatchForPeer(String rustdeskId) {
    _sessionTimers.remove(rustdeskId)?.cancel();
    _inputCounters.remove(rustdeskId);
    final raw = bind.mainGetLocalOption(key: _activeKey(rustdeskId));
    if (raw.isEmpty) return;
    String deviceId = '';
    try {
      final info = jsonDecode(raw) as Map<String, dynamic>;
      deviceId = (info['device_id'] ?? '').toString();
    } catch (_) {}
    unawaited(bind.mainSetLocalOption(key: _activeKey(rustdeskId), value: ''));
    _peerSessions.remove(rustdeskId);
    if (deviceId.isEmpty) return;
    unawaited(_post('/v1/devices/$deviceId/rustdesk/close', const {}, auth: true)
        .then((_) {}, onError: (_) {}));
  }

  /// 单条操作事件上报（连接/断开由服务端自动记录，其余由客户端埋点）。
  static void reportSessionEvent(String kind, Map<String, dynamic> detail,
      {String? rustdeskId, String? sessionId}) {
    final sid = sessionId ?? (rustdeskId == null ? null : _peerSessions[rustdeskId]);
    if (sid == null || sid.isEmpty) return;
    unawaited(_post('/v1/app/session-events',
        {'session_id': sid, 'events': [{'kind': kind, 'detail': detail}]},
        auth: true).then((_) {}, onError: (_) {}));
  }

  /// 只记输入活动计数（不记按键内容）；每 30 秒聚合上报一次。
  static void noteInputActivity(String rustdeskId, {bool key = false, bool mouse = false}) {
    if (!_peerSessions.containsKey(rustdeskId)) return;
    final c = _inputCounters.putIfAbsent(rustdeskId, () => [0, 0]);
    if (key) c[0]++;
    if (mouse) c[1]++;
    _inputFlushTimer ??= Timer.periodic(const Duration(seconds: 30), (_) {
      final snap = Map<String, List<int>>.fromEntries(
          _inputCounters.entries.map((e) => MapEntry(e.key, List<int>.from(e.value))));
      _inputCounters.clear();
      for (final e in snap.entries) {
        if (e.value[0] + e.value[1] == 0) continue;
        reportSessionEvent('input_activity',
            {'keys': e.value[0], 'mouse': e.value[1], 'window_seconds': 30},
            rustdeskId: e.key);
      }
      if (_inputCounters.isEmpty) {
        _inputFlushTimer?.cancel();
        _inputFlushTimer = null;
      }
    });
  }

  static void clear() {
    for (final timer in _sessionTimers.values) {
      timer.cancel();
    }
    _sessionTimers.clear();
    _peerSessions.clear();
    _inputCounters.clear();
    _inputFlushTimer?.cancel();
    _inputFlushTimer = null;
    _openInFlight.clear();
    _connectStarting.clear();
    token = null;
    displayName = null;
    _byRustdeskId.clear();
    _devicesLoaded = false;
  }
}

http.Client? _macRemoteTestHttpClient;

/// 仅测试注入 HTTP client；生产保持为 null，使用 package:http 默认 client。
@visibleForTesting
void debugSetMacRemoteHttpClient(http.Client? client) {
  _macRemoteTestHttpClient = client;
}

Map<String, String> _headers({bool auth = false}) => {
      'Content-Type': 'application/json',
      if (auth && MacRemoteSession.token != null)
        'Authorization': 'Bearer ${MacRemoteSession.token}',
    };

String _serverMessage(http.Response r) {
  try {
    final json = jsonDecode(r.body);
    if (json is Map && json['detail'] != null) {
      final d = json['detail'];
      return d is String ? d : jsonEncode(d);
    }
  } catch (_) {}
  return 'HTTP ${r.statusCode}';
}

Future<http.Response> _post(String path, Map<String, dynamic> body,
    {bool auth = false}) async {
  final uri = Uri.parse('$_macRemoteBase$path');
  final headers = _headers(auth: auth);
  final payload = jsonEncode(body);
  final client = _macRemoteTestHttpClient;
  final pending = client == null
      ? http.post(uri, headers: headers, body: payload)
      : client.post(uri, headers: headers, body: payload);
  final r = await pending.timeout(const Duration(seconds: 20));
  if (r.statusCode < 200 || r.statusCode >= 300) {
    throw Exception(_serverMessage(r));
  }
  return r;
}

Future<http.Response> _get(String path) async {
  final uri = Uri.parse('$_macRemoteBase$path');
  final headers = _headers(auth: true);
  final client = _macRemoteTestHttpClient;
  final pending = client == null
      ? http.get(uri, headers: headers)
      : client.get(uri, headers: headers);
  final r = await pending.timeout(const Duration(seconds: 20));
  if (r.statusCode < 200 || r.statusCode >= 300) {
    throw Exception(_serverMessage(r));
  }
  return r;
}

Future<void> showMacRemoteDevices(BuildContext pageContext) async {
  await showDialog<void>(
    context: pageContext,
    builder: (dialogContext) => _MacRemoteDialog(pageContext: pageContext),
  );
}

class _MacRemoteDialog extends StatefulWidget {
  const _MacRemoteDialog({required this.pageContext});
  final BuildContext pageContext;

  @override
  State<_MacRemoteDialog> createState() => _MacRemoteDialogState();
}

class _MacRemoteDialogState extends State<_MacRemoteDialog> {
  List<Map<String, dynamic>> _devices = [];
  bool _loading = false;
  bool _polling = false;
  bool _connecting = false;
  bool _fetchInFlight = false;
  bool _passwordLoggingIn = false;
  String? _error;
  String? _userCode;
  final TextEditingController _usernameCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _restoreThenLoad();
  }

  @override
  void dispose() {
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _restoreThenLoad() async {
    await MacRemoteSession.restore();
    if (!mounted) return;
    if (MacRemoteSession.loggedIn) {
      await _loadDevices();
    } else {
      setState(() {});
    }
  }

  Future<void> _loadDevices({String reason = 'open', bool showLoading = true}) async {
    if (_fetchInFlight) return;
    _fetchInFlight = true;
    if (showLoading) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final list = await MacRemoteSession.refreshDevices(reason: reason);
      if (!mounted) return;
      setState(() {
        _devices = list;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    } finally {
      _fetchInFlight = false;
      if (mounted && showLoading) setState(() => _loading = false);
    }
  }

  Future<void> _passwordLogin() async {
    if (_passwordLoggingIn || _polling) return;
    final username = _usernameCtrl.text.trim();
    final password = _passwordCtrl.text;
    if (username.isEmpty || password.isEmpty) {
      setState(() => _error = '请输入云枢账号和密码');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _passwordLoggingIn = true;
      _error = null;
    });
    try {
      final r = await _post('/v1/app/auth/password',
          {'username': username, 'password': password});
      final j = jsonDecode(r.body) as Map<String, dynamic>;
      MacRemoteSession.token = j['access_token'] as String;
      MacRemoteSession.displayName =
          (j['user'] as Map?)?['display_name'] as String?;
      await MacRemoteSession.persist();
      _passwordCtrl.clear(); // 不持久化密码；成功后立即清掉输入框内容
      if (!mounted) return;
      setState(() => _passwordLoggingIn = false);
      await _loadDevices();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _passwordLoggingIn = false;
        _error = '$e';
      });
    }
  }

  Future<void> _login() async {
    if (_polling) return;
    setState(() {
      _polling = true;
      _error = null;
      _userCode = null;
    });
    try {
      final start = await _post('/v1/app/auth/start', {'client_name': 'CelnetDesk'});
      final sj = jsonDecode(start.body) as Map<String, dynamic>;
      final deviceCode = sj['device_code'] as String;
      final url = sj['verification_url'] as String;
      if (!mounted) return;
      setState(() => _userCode = sj['user_code'] as String?);
      final opened = await launchUrlString(url);
      if (!opened) {
        throw Exception('无法打开系统浏览器，请手动访问：$url');
      }
      for (var i = 0; i < 300; i++) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!mounted) return;
        final r = await _post('/v1/app/auth/token', {'device_code': deviceCode});
        final tj = jsonDecode(r.body) as Map<String, dynamic>;
        if (tj['status'] == 'approved' && tj['access_token'] != null) {
          MacRemoteSession.token = tj['access_token'] as String;
          MacRemoteSession.displayName =
              (tj['user'] as Map?)?['display_name'] as String?;
          await MacRemoteSession.persist();
          if (!mounted) return;
          setState(() {
            _polling = false;
            _userCode = null;
          });
          await _loadDevices();
          return;
        }
        // status == pending → 继续轮询
      }
      throw Exception('授权已超时，请重新点击登录。');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _polling = false;
        _error = '$e';
      });
    }
  }

  Future<void> _connect(Map<String, dynamic> device) async {
    if (_connecting) return;
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      final id = device['id'] as String;
      // 必须等平台 open 完成（轮换后的新密码）后才创建连接；openForDeviceId
      // 内部做设备级 single-flight，session watch 也只启动一次。
      final j = await MacRemoteSession.openForDeviceId(id);
      final rid = (j['rustdesk_id'] ?? '').toString().trim();
      final password = (j['password'] ?? '').toString();
      if (rid.isEmpty || password.isEmpty) {
        throw Exception('平台未返回有效的 RustDesk 临时会话');
      }
      if (!mounted) return;
      final pageContext = widget.pageContext;
      if (!mounted) return;
      Navigator.of(context).pop();
      await connect(pageContext, rid, password: password);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connecting = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final loggedIn = MacRemoteSession.loggedIn;
    final screen = MediaQuery.of(context).size;
    final dialogWidth = screen.width < 620 ? screen.width - 40 : 560.0;
    final dialogHeight = screen.height < 720 ? screen.height - 80 : 620.0;
    return Dialog(
      child: SizedBox(
        width: dialogWidth,
        height: dialogHeight,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.cloud_outlined),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text('雨花石远程 · MacRemote 设备',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (!loggedIn)
                Expanded(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text('使用你的云枢账号登录 MacRemote；连接时会自动获取本次临时密码，操作会记入平台审计。'),
                        const SizedBox(height: 12),
                        if (_polling) ...[
                          Row(children: [
                            const SizedBox(width: 18, height: 18,
                                child: CircularProgressIndicator(strokeWidth: 2)),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(_userCode == null
                                  ? '正在打开浏览器...'
                                  : '请在浏览器中确认授权（授权码 $_userCode）'),
                            ),
                          ]),
                          const SizedBox(height: 8),
                          const Text('同意授权后回到本窗口即可，无需再点其他按钮。',
                              style: TextStyle(color: Colors.grey)),
                        ] else ...[
                          TextField(
                            controller: _usernameCtrl,
                            enabled: !_passwordLoggingIn,
                            autocorrect: false,
                            keyboardType: TextInputType.emailAddress,
                            textInputAction: TextInputAction.next,
                            decoration: const InputDecoration(
                              labelText: '云枢账号',
                              isDense: true,
                              border: OutlineInputBorder(),
                            ),
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: _passwordCtrl,
                            enabled: !_passwordLoggingIn,
                            obscureText: true,
                            autocorrect: false,
                            enableSuggestions: false,
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => _passwordLogin(),
                            decoration: const InputDecoration(
                              labelText: '密码',
                              isDense: true,
                              border: OutlineInputBorder(),
                            ),
                          ),
                          const SizedBox(height: 10),
                          FilledButton.icon(
                            onPressed: _passwordLoggingIn ? null : _passwordLogin,
                            icon: const Icon(Icons.login),
                            label: Text(_passwordLoggingIn ? '登录中...' : '账号密码登录'),
                          ),
                          const SizedBox(height: 10),
                          Row(children: [
                            const Expanded(child: Divider()),
                            const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 8),
                              child: Text('或', style: TextStyle(color: Colors.grey)),
                            ),
                            const Expanded(child: Divider()),
                          ]),
                          const SizedBox(height: 10),
                          OutlinedButton.icon(
                            onPressed: _passwordLoggingIn ? null : _login,
                            icon: const Icon(Icons.open_in_browser),
                            label: const Text('浏览器设备码授权（备用）'),
                          ),
                        ],
                      ],
                    ),
                  ),
                )
              else ...[
                Row(children: [
                  const Icon(Icons.person_outline, size: 18),
                  const SizedBox(width: 6),
                  Expanded(child: Text('已登录：${MacRemoteSession.displayName ?? 'MacRemote 账号'}')),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: _loading ? null : () => _loadDevices(reason: 'manual'),
                    icon: const Icon(Icons.refresh),
                  ),
                  TextButton(
                    onPressed: () async {
                      MacRemoteSession.clear();
                      await MacRemoteSession.persist();
                      if (!mounted) return;
                      setState(() {
                        _devices = [];
                        _error = null;
                        _searchCtrl.clear();
                      });
                    },
                    child: const Text('退出'),
                  ),
                ]),
                const SizedBox(height: 8),
                TextField(
                  controller: _searchCtrl,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search, size: 20),
                    hintText: '搜索设备名称 / 备注 / 设备号 / 负责人',
                    isDense: true,
                    border: const OutlineInputBorder(),
                    suffixIcon: _searchCtrl.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清除搜索',
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() {});
                            },
                          ),
                  ),
                ),
                const SizedBox(height: 8),
                const Divider(),
                Expanded(child: _buildDeviceList()),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!, style: const TextStyle(color: Colors.redAccent)),
              ],
            ],
          ),
        ),
      ),
    );
  }

  List<Map<String, dynamic>> _filteredDevices() {
    final query = _searchCtrl.text.trim().toLowerCase();
    if (query.isEmpty) return _devices;
    final terms = query.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
    return _devices.where((d) {
      final hay = [
        d['name'], d['remote_note'], d['rustdesk_id'], d['id'], d['owner'],
        d['purpose'], d['location'], d['model'], d['os_version'],
      ].map((v) => (v ?? '').toString().toLowerCase()).join(' ');
      return terms.every(hay.contains);
    }).toList();
  }

  Widget _buildDeviceList() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final shown = _filteredDevices();
    if (shown.isEmpty) {
      final query = _searchCtrl.text.trim();
      return RefreshIndicator(
        onRefresh: () => _loadDevices(reason: 'manual', showLoading: false),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            const SizedBox(height: 160),
            Center(
              child: Text(query.isEmpty ? '当前账号没有可见设备' : '没有匹配“$query”的设备'),
            ),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: () => _loadDevices(reason: 'manual', showLoading: false),
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        itemCount: shown.length,
        separatorBuilder: (_, __) => const Divider(height: 1),
        itemBuilder: (context, i) {
          final d = shown[i];
          final online = d['online'] == true;
          final rid = (d['rustdesk_id'] ?? '').toString();
          return ListTile(
            dense: true,
            leading: Icon(Icons.circle, size: 12,
                color: online ? Colors.green : Colors.grey),
            title: Text((d['name'] ?? rid).toString()),
            subtitle: Text(
                '${online ? '在线' : '离线'}${rid.isEmpty ? '' : ' · ID $rid'}${d['owner'] == null ? '' : ' · ${d['owner']}'}'),
            trailing: FilledButton.tonal(
              onPressed: _connecting ? null : () => _connect(d),
              child: const Text('连接'),
            ),
          );
        },
      ),
    );
  }
}

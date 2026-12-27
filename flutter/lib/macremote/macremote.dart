// CelnetDesk: MacRemote 账号登录、平台设备列表、点击取临时密码并连接。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher_string.dart';

import '../common.dart' show connect;
import '../common/shared_state.dart';
import '../models/platform_model.dart';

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

  static bool get loggedIn => token != null && token!.isNotEmpty;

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
    final r = await _post('/v1/devices/${d['id']}/rustdesk/open', const {}, auth: true);
    final credential = jsonDecode(r.body) as Map<String, dynamic>;
    startSessionWatch('${d['id']}', '${credential['rustdesk_id'] ?? rid}',
        sessionId: credential['session_id'] as String?);
    return credential;
  }

  /// 会话期间每 30 秒向平台报一次心跳；远端会话页退出后自动调 close。
  /// 用 RustDesk 的 ConnectionTypeState 判断当前是否还有该 peer 的远程页。
  static void startSessionWatch(String deviceId, String rustdeskId,
      {String? sessionId}) {
    if (deviceId.isEmpty || rustdeskId.isEmpty) return;
    if (sessionId != null && sessionId.isNotEmpty) {
      _peerSessions[rustdeskId] = sessionId;
    }
    final key = '$deviceId|$rustdeskId';
    _sessionTimers.remove(key)?.cancel();
    _sessionTimers[key] = Timer.periodic(const Duration(seconds: 30), (timer) async {
      if (!Get.isRegistered<ConnectionType>(tag: ConnectionTypeState.tag(rustdeskId))) {
        timer.cancel();
        _sessionTimers.remove(key);
        _peerSessions.remove(rustdeskId);
        _inputCounters.remove(rustdeskId);
        try {
          await _post('/v1/devices/$deviceId/rustdesk/close', const {}, auth: true);
        } catch (_) {}
        return;
      }
      try {
        await _post('/v1/devices/$deviceId/rustdesk/heartbeat', const {}, auth: true);
      } catch (_) {
        // 网络偶发失败不立刻关闭；服务端 150 秒无心跳会清理。
      }
    });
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
        if (!Get.isRegistered<ConnectionType>(tag: ConnectionTypeState.tag(e.key))) continue;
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
    token = null;
    displayName = null;
    _byRustdeskId.clear();
    _devicesLoaded = false;
  }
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
  final r = await http
      .post(Uri.parse('$_macRemoteBase$path'),
          headers: _headers(auth: auth), body: jsonEncode(body))
      .timeout(const Duration(seconds: 20));
  if (r.statusCode < 200 || r.statusCode >= 300) {
    throw Exception(_serverMessage(r));
  }
  return r;
}

Future<http.Response> _get(String path) async {
  final r = await http
      .get(Uri.parse('$_macRemoteBase$path'), headers: _headers(auth: true))
      .timeout(const Duration(seconds: 20));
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

  @override
  void initState() {
    super.initState();
    _restoreThenLoad();
  }

  @override
  void dispose() {
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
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
      final r = await _post('/v1/devices/$id/rustdesk/open', const {}, auth: true);
      final j = jsonDecode(r.body) as Map<String, dynamic>;
      final rid = j['rustdesk_id'] as String;
      final password = j['password'] as String;
      if (!mounted) return;
      final pageContext = widget.pageContext;
      MacRemoteSession.startSessionWatch(id, rid,
          sessionId: j['session_id'] as String?);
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
                      });
                    },
                    child: const Text('退出'),
                  ),
                ]),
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

  Widget _buildDeviceList() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_devices.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _loadDevices(reason: 'manual', showLoading: false),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: const [
            SizedBox(height: 160),
            Center(child: Text('当前账号没有可见设备')),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: () => _loadDevices(reason: 'manual', showLoading: false),
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        itemCount: _devices.length,
        separatorBuilder: (_, __) => const Divider(height: 1),
        itemBuilder: (context, i) {
          final d = _devices[i];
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

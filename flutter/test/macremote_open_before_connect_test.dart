import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/macremote/macremote.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Binding extends Fake implements RustdeskImpl {
  final List<Map<String, String>> localOptions = [];

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    localOptions.add({'key': key, 'value': value});
  }

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';
}

String _credential({
  String rid = '442027705',
  String password = 'new-secret',
  String sessionId = 'rs_test',
}) =>
    jsonEncode({
      'rustdesk_id': rid,
      'password': password,
      'session_id': sessionId,
      'expires_at': '2026-12-31T13:00:00+08:00',
    });

String? _header(http.BaseRequest request, String name) {
  for (final entry in request.headers.entries) {
    if (entry.key.toLowerCase() == name.toLowerCase()) return entry.value;
  }
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Binding binding;

  setUpAll(() {
    binding = _Binding();
    platformFFI.setBindingForTesting(binding);
  });

  setUp(() {
    binding.localOptions.clear();
    debugSetMacRemoteHttpClient(null);
    MacRemoteSession.clear();
    MacRemoteSession.token = 'test-token';
  });

  tearDown(() {
    debugSetMacRemoteHttpClient(null);
    MacRemoteSession.clear();
  });

  test('3s mock open: double click sends one request and starts watch once',
      () async {
    var posts = 0;
    final client = MockClient((request) async {
      expect(request.method, 'POST');
      expect(request.url.path, '/v1/devices/dev-1/rustdesk/open');
      expect(_header(request, 'authorization'), 'Bearer test-token');
      expect(_header(request, 'content-type'), startsWith('application/json'));
      expect(request.body, '{}');
      posts++;
      await Future<void>.delayed(const Duration(seconds: 3));
      return http.Response(_credential(), 200);
    });
    debugSetMacRemoteHttpClient(client);
    addTearDown(client.close);
    MacRemoteSession.setDevices([
      {'id': 'dev-1', 'rustdesk_id': '442027705', 'name': '乐惠-客户'},
    ]);

    final stopwatch = Stopwatch()..start();
    final futures = [
      MacRemoteSession.openForRustdeskId('442027705'),
      MacRemoteSession.openForRustdeskId('442027705'),
    ];
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(posts, 1, reason: '重复点击必须复用同一个 open Future');
    expect(binding.localOptions, isEmpty,
        reason: 'open 返回前不得开始 session watch / 连接交接');

    final results = await Future.wait(futures);
    stopwatch.stop();
    expect(posts, 1);
    expect(results, everyElement(isNotNull));
    expect(results[0]?['rustdesk_id'], '442027705');
    expect(results[0]?['password'], 'new-secret');
    expect(results[1]?['password'], 'new-secret');
    expect(stopwatch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 3)));

    final saved = binding.localOptions.single;
    expect(saved['key'], 'macremote_active_session_442027705');
    final savedValue = jsonDecode(saved['value']!) as Map<String, dynamic>;
    expect(savedValue['device_id'], 'dev-1');
    expect(savedValue['session_id'], 'rs_test');
    expect(saved['value'], isNot(contains('new-secret')));
  });

  test('8s mock open: different devices open in parallel and stay independent',
      () async {
    var posts = 0;
    final client = MockClient((request) async {
      expect(request.method, 'POST');
      final deviceId = request.url.pathSegments[2];
      posts++;
      await Future<void>.delayed(const Duration(seconds: 8));
      final rid = deviceId == 'dev-a' ? '100001' : '100002';
      return http.Response(
          _credential(rid: rid, password: 'pw-$deviceId'), 200);
    });
    debugSetMacRemoteHttpClient(client);
    addTearDown(client.close);

    final stopwatch = Stopwatch()..start();
    final first = MacRemoteSession.openForDeviceId('dev-a');
    final second = MacRemoteSession.openForDeviceId('dev-b');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(posts, 2,
        reason: '不同设备不得被同一设备级 single-flight 串行化');
    expect(binding.localOptions, isEmpty,
        reason: '两个 open 都返回前不得开始 session watch');

    final results = await Future.wait([first, second]);
    stopwatch.stop();
    expect(results[0]['password'], 'pw-dev-a');
    expect(results[1]['password'], 'pw-dev-b');
    expect(binding.localOptions, hasLength(2));
    expect(binding.localOptions.map((e) => e['key']).toSet(), {
      'macremote_active_session_100001',
      'macremote_active_session_100002',
    });
    expect(stopwatch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 8)));
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 15)),
        reason: '8s 延迟应并行完成，而不是串行约 16s');
  });

  test('failed or invalid open clears in-flight state and can retry', () async {
    var posts = 0;
    final client = MockClient((request) async {
      posts++;
      if (posts == 1) {
        return http.Response('{"detail":"temporarily busy"}', 409);
      }
      if (posts == 2) {
        return http.Response(_credential(password: ''), 200);
      }
      if (posts == 3) {
        return http.Response(_credential(rid: ''), 200);
      }
      return http.Response(_credential(password: 'pw-final'), 200);
    });
    debugSetMacRemoteHttpClient(client);
    addTearDown(client.close);

    await expectLater(
        MacRemoteSession.openForDeviceId('dev-1'), throwsA(isA<Exception>()));
    await expectLater(
        MacRemoteSession.openForDeviceId('dev-1'), throwsA(isA<Exception>()));
    await expectLater(
        MacRemoteSession.openForDeviceId('dev-1'), throwsA(isA<Exception>()));
    expect(binding.localOptions, isEmpty,
        reason: 'HTTP 错误、空密码、空 rid 都不得启动 session watch / connect');

    final ok = await MacRemoteSession.openForDeviceId('dev-1');
    expect(ok['password'], 'pw-final');
    expect(posts, 4, reason: '失败后必须清除 in-flight，允许下一次重试');
    expect(binding.localOptions, hasLength(1));
  });

  test('unknown rustdesk id returns null without sending open', () async {
    MacRemoteSession.setDevices([
      {'id': 'dev-1', 'rustdesk_id': '442027705'},
    ]);
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      return http.Response('{}', 500);
    });
    debugSetMacRemoteHttpClient(client);
    addTearDown(client.close);

    expect(await MacRemoteSession.openForRustdeskId('999999'), isNull);
    expect(requests, 0);
  });

  test('connect guard is per rustdesk id and releases via endConnect', () {
    expect(MacRemoteSession.beginConnect('442027705'), isTrue);
    expect(MacRemoteSession.beginConnect('442027705'), isFalse,
        reason: '同一 peer 双击只允许一个连接启动流程');
    expect(MacRemoteSession.beginConnect('535446440'), isTrue);

    MacRemoteSession.setDevices([
      {'id': 'dev-1', 'rustdesk_id': '442027705'},
    ]);
    expect(MacRemoteSession.isManagedRustdeskId('442027705'), isTrue);
    expect(MacRemoteSession.isManagedRustdeskId('535446440'), isFalse);

    MacRemoteSession.endConnect('442027705');
    expect(MacRemoteSession.beginConnect('442027705'), isTrue);
    MacRemoteSession.endConnect('442027705');
    MacRemoteSession.endConnect('535446440');
  });

  test('peer card contract: await open + validate credential before connect',
      () {
    final source =
        File('lib/common/widgets/peer_card.dart').readAsStringSync();
    int at(String needle, [int start = 0]) {
      final index = source.indexOf(needle, start);
      expect(index, greaterThanOrEqualTo(0), reason: 'missing "$needle"');
      return index;
    }

    final begin = at('MacRemoteSession.beginConnect(peer.id)');
    final open =
        at('await MacRemoteSession.openForRustdeskId(peer.id)', begin);
    final validate = at('rid != peer.id || password.isEmpty', open);
    final connect = at('await connect(context, rid', validate);
    final managed = at('if (MacRemoteSession.isManagedRustdeskId(peer.id))',
        connect);
    final end = at('MacRemoteSession.endConnect(peer.id)', managed);
    expect(end, greaterThan(connect));
    expect(source.substring(connect, managed),
        isNot(contains('connect(context, peer.id')));
  });
}

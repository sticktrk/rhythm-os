import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final overrides = HttpOverrides.current;
  setUpAll(() => HttpOverrides.global = null);
  tearDownAll(() => HttpOverrides.global = overrides);

  test(
      'local first use issues once, saved access travels, and only an explicit local reconnect replaces revoked access',
      () async {
    FlutterSecureStorage.setMockInitialValues({});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var issued = 0;
    final revoked = <String>{};
    server.listen((req) async {
      final bearer = req.headers.value('authorization');
      final res = req.response;
      res.headers.contentType = ContentType.json;
      // A hub that predates the owner operation route.
      if (req.uri.path == '/api/auth/status') {
        res.write(jsonEncode({'authenticated_role': 'owner'}));
        await res.close();
        return;
      }
      if (req.uri.path == '/api/assistant/contract') {
        res.statusCode = 404;
        await res.close();
        return;
      }
      final payload = jsonDecode(await utf8.decoder.bind(req).join());
      if (req.uri.path == '/api/auth/agent-tokens') {
        expect(bearer, 'Bearer fixture-owner');
        expect(payload, {'unattended_changes': false});
        ++issued;
        res.write(
            jsonEncode({'token_id': 'id-$issued', 'token': 'fixture-$issued'}));
      } else {
        expect(req.uri.path, '/api/assistant/mcp');
        if (revoked.contains(bearer)) {
          res.statusCode = 401;
        } else if (payload['method'] == 'notifications/initialized') {
          res.statusCode = 202;
        } else {
          final result = switch (payload['method']) {
            'initialize' => {'protocolVersion': '2025-06-18'},
            'tools/list' => {
                'tools': [
                  {'name': 'explain_room_output'}
                ]
              },
            _ => {
                'content': [
                  {
                    'type': 'text',
                    'text': '{"server_instance_id":"instance","nodes":[]}'
                  }
                ]
              },
          };
          res.write(jsonEncode(
              {'id': payload['id'], 'jsonrpc': '2.0', 'result': result}));
        }
      }
      await res.close();
    });
    LightingChatConnection connection(
            {bool local = true,
            String? owner = 'fixture-owner',
            String account = 'resident'}) =>
        LightingChatConnection(
            baseUrl: 'http://127.0.0.1:${server.port}',
            ownerToken: owner,
            local: local,
            accountId: account,
            instance: 'instance',
            current: () => true);
    await expectLater(connection(local: false).open(),
        throwsA(LightingChatAccessIssue.localNetwork));
    await expectLater(
        connection(owner: null).open(), throwsA(LightingChatAccessIssue.owner));
    expect(issued, 0);
    final clients =
        await Future.wait([connection().open(), connection().open()]);
    for (final client in clients) {
      client.close();
    }
    expect(issued, 1);
    (await connection(local: false, owner: null).open()).close();
    await expectLater(connection(local: false, account: 'different').open(),
        throwsA(LightingChatAccessIssue.localNetwork));
    revoked.add('Bearer fixture-1');
    await expectLater(
        connection().open(), throwsA(LightingChatAccessIssue.revoked));
    await expectLater(
        connection().open(), throwsA(LightingChatAccessIssue.revoked));
    await expectLater(connection(local: false).open(reconnect: true),
        throwsA(LightingChatAccessIssue.revoked));
    expect(issued, 1);
    (await connection().open(reconnect: true)).close();
    (await connection().open()).close();
    expect(issued, 2);
  });

  test(
      'agent access exposes only matching light preferences and respects revocation',
      () async {
    FlutterSecureStorage.setMockInitialValues({
      'lighting-chat/resident/instance':
          '{"id":"issued","token":"fixture-agent"}'
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const plan = 'plan_node_preferences_edit';
    const apply = 'apply_node_preferences_edit';
    var hash = 'current', tier = 'persistent_change';
    var revoked = false;
    server.listen((req) async {
      expect(req.headers.value('authorization'), 'Bearer fixture-agent');
      final msg = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      final method = msg['method'];
      final res = req.response;
      if (method == 'notifications/initialized') {
        res.statusCode = 202;
      } else if (method == 'resources/read' && revoked) {
        res.statusCode = 401;
      } else {
        final result = switch (method) {
          'initialize' => {
              'protocolVersion': '2025-06-18',
              'capabilities': {'resources': {}}
            },
          'tools/list' => {
              'tools': [
                for (final name in [
                  'explain_room_output',
                  plan,
                  apply,
                  'plan_scene_edit'
                ])
                  {'name': name}
              ]
            },
          'tools/call' => {
              'content': [
                {
                  'type': 'text',
                  'text':
                      '{"server_instance_id":"instance","contract_sha256":"current","nodes":[]}'
                }
              ]
            },
          'resources/read' => {
              'contents': [
                {
                  'uri': msg['params']['uri'],
                  'mimeType': 'application/json',
                  'text': jsonEncode({
                    'contract_sha256': hash,
                    'operations': [
                      {
                        'id': plan,
                        'tier': 'read',
                        'input_schema': {
                          'required': ['node_id']
                        }
                      },
                      {'id': apply, 'tier': tier},
                      {'id': 'plan_scene_edit', 'tier': 'read'}
                    ]
                  })
                }
              ]
            },
          _ => throw StateError('Unexpected request'),
        };
        res.headers.contentType = ContentType.json;
        res.write(
            jsonEncode({'id': msg['id'], 'jsonrpc': '2.0', 'result': result}));
      }
      await res.close();
    });
    final connection = LightingChatConnection(
        baseUrl: 'http://127.0.0.1:${server.port}',
        ownerToken: null,
        local: false,
        accountId: 'resident',
        instance: 'instance',
        current: () => true);
    Future<LightingChatHub> open() async {
      final hub = await connection.open();
      addTearDown(hub.close);
      return hub;
    }

    final hub = await open();
    expect(hub.contract?.operations.map((op) => op.id), [plan, apply]);
    expect(hub.contract?.operation(plan)?.inputSchema['required'], ['node_id']);
    hash = 'stale';
    expect((await open()).contract, isNull);
    hash = 'current';
    tier = 'owner_only';
    expect((await open()).contract, isNull);
    revoked = true;
    await expectLater(open(), throwsA(LightingChatAccessIssue.revoked));
  });

  test(
      'a verified owner discovers and applies through the operation route, and a non-owner falls back to agent access',
      () async {
    FlutterSecureStorage.setMockInitialValues({});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var role = 'owner';
    final requests = <String>[];
    Map<String, dynamic> op(String id, String tier) => {
          'id': id,
          'location': 'hub',
          'tier': tier,
          'invocation_path': '/api/assistant/operations/$id'
        };
    server.listen((req) async {
      final bearer = req.headers.value('authorization');
      final res = req.response;
      res.headers.contentType = ContentType.json;
      requests.add('${req.method} ${req.uri.path}');
      final body = await utf8.decoder.bind(req).join();
      if (req.uri.path == '/api/auth/status') {
        res.write(jsonEncode({
          'authenticated_role': bearer == 'Bearer fixture-owner' ? role : null
        }));
      } else if (req.uri.path == '/api/assistant/contract') {
        expect(bearer, 'Bearer fixture-owner');
        res.write(jsonEncode({
          'operations': [
            op('get_topology_snapshot', 'read'),
            op('explain_room_output', 'read'),
            op('adjust_room_brightness', 'temporary_light_output'),
            op('apply_room_tuning_plan', 'persistent_change'),
            op('plan_hub_handoff', 'owner_only'),
          ]
        }));
      } else if (req.uri.path.startsWith('/api/assistant/operations/')) {
        expect(bearer, 'Bearer fixture-owner');
        final args = jsonDecode(body) as Map;
        switch (req.uri.pathSegments.last) {
          case 'get_topology_snapshot':
            res.write(jsonEncode({
              'server_instance_id': 'instance',
              'nodes': [
                {'id': 'r', 'name': 'Kitchen', 'kind': 'room'}
              ]
            }));
          case 'apply_room_tuning_plan':
            res.statusCode = 409;
            res.write(jsonEncode({
              'error': {
                'code': 'transfer_not_verified',
                'mutation_may_have_applied': args['plan_id'] == 'uncertain'
              }
            }));
          default:
            res.write(jsonEncode({'room_id': args['room_id']}));
        }
      } else {
        // The fallback path issues agent access only for a non-owner token.
        res.statusCode = 403;
      }
      await res.close();
    });
    LightingChatConnection connection({String? owner = 'fixture-owner'}) =>
        LightingChatConnection(
            baseUrl: 'http://127.0.0.1:${server.port}',
            ownerToken: owner,
            local: false,
            accountId: 'resident',
            instance: 'instance',
            current: () => true);

    // Away from home, without Remote MCP or an agent credential.
    final hub = await connection().open();
    addTearDown(hub.close);
    expect(hub.rooms.map((r) => r.id), ['r']);
    expect(hub.tools, {'adjust_room_brightness'});
    expect(hub.catalog, {
      'get_topology_snapshot',
      'explain_room_output',
      'adjust_room_brightness',
      'apply_room_tuning_plan'
    });
    expect(await hub.call('adjust_room_brightness', {'room_id': 'r'}),
        {'room_id': 'r'});
    await expectLater(
        hub.call('apply_room_tuning_plan',
            {'plan_id': 'uncertain', 'confirmed': true}),
        throwsA(isA<StateError>()));
    await expectLater(
        hub.call('apply_room_tuning_plan',
            {'plan_id': 'rejected', 'confirmed': true}),
        throwsA(isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 409)));
    expect(requests.where((r) => r.contains('/mcp') || r.contains('agent')),
        isEmpty);

    requests.clear();
    role = 'support';
    await expectLater(
        connection().open(), throwsA(LightingChatAccessIssue.localNetwork));
    expect(requests, ['GET /api/auth/status']);
  });
}

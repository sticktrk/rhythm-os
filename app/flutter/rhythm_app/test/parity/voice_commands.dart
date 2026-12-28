// Run with tools/plan-lights. This file stays out of the offline test suite.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_app/services/home_agent_catalog.dart';
import 'package:rhythm_app/services/home_agent_client.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';
import 'package:rhythm_app/services/voice_assistant.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';
import 'package:uuid/uuid.dart';

final _contract = RhythmAssistantContract.fromJson({
  'schema_version': 1,
  'operations': [
    for (final op in HomeAgentCatalog.voiceTools)
      {
        'id': op,
        'method': 'POST',
        'tier': 'temporary_light_output',
        'effect': 'temporary_light_output',
        'confirmation': 'session_probe_permission',
        'invocation_path': '/api/assistant/operations/$op',
        if (HomeAgentCatalog.previewTools.contains(op))
          'input_schema': {
            'properties': {
              'duration_seconds': {
                'type': 'integer',
                'minimum': 1,
                'maximum': HomeAgentCatalog.maxPreviewSeconds
              }
            }
          },
        'requires_owner_approval': false,
      }
  ],
});

const _names = [
  'Kitchen',
  'Living room',
  'Dining room',
  'Office',
  'Bedroom',
  'Hallway',
  'Bathroom',
  'Entry',
  'Guest room',
  'Study',
  'Laundry',
  'Garage',
  'Nursery',
  'Patio',
  'Basement',
  'Porch'
];
final _root = Platform.environment['RHYTHM_PLANNER_ROOT']!;
final _config =
    jsonDecode(Platform.environment['RHYTHM_PLANNER_CONFIG']!) as Map;
final _rooms = [
  for (final (i, name) in _names.indexed)
    RhythmTopologyNode(id: 'room-$i', name: name, kind: RhythmNodeKind.room)
];

// Capture the validated decision before VoiceAssistant can prepare a plan.
// A room lookup still gets its normal second, grounded turn.
class _Planner extends HomeAgentClient {
  _Planner()
      : super(Uri.https('fixture.invalid'), 'home', 'instance', () => null,
            () => true) {
    session = const Uuid().v4();
    supportsRoomLookup = true;
    supportsWholeHomeAdjustments = true;
    supportsTimedPreviews = true;
  }

  final turns = <CustomerAction>[];
  String? failure;

  @override
  Future<CustomerAction> call(String method,
      [CustomerAction body = const {}, Uint8List? photo]) async {
    if (method != 'turn' || photo != null) {
      throw StateError('Only text turns are supported');
    }
    final node = await Process.start(
        'node', ['--import', 'tsx', 'eval/plan.ts'],
        workingDirectory: _root);
    final output = node.stdout.transform(utf8.decoder).join();
    final errors = node.stderr.drain<void>();
    node.stdin.writeln(jsonEncode(body));
    await node.stdin.close();
    final code = await node.exitCode;
    await errors;
    if (code != 0) {
      failure =
          'Could not run the lighting planner. Check the Node setup and turn schema.';
      throw StateError(failure!);
    }
    final result = jsonDecode(await output) as Map;
    failure = result['error'];
    if (failure != null) throw StateError(failure!);
    final decision = result['decision'] as Map;
    turns.add({'turn': body, 'decision': decision});
    return {
      'proposed': false,
      if (decision['select_home'] == true) 'select_home': true,
      'text': decision['text'],
      if (decision.containsKey('room_query'))
        'room_query': decision['room_query']
    };
  }
}

Future<CustomerAction> _plan(String command, int active) async {
  final watch = Stopwatch()..start();
  final client = _Planner();
  final hub =
      LightingChatHub(_rooms, LightingProposal.supported, (op, args) async {
    if (op != 'explain_room_output') throw StateError('Preview is read-only');
    final id = args['room_id'] as String;
    final i = _rooms.indexWhere((r) => r.id == id);
    return {
      'room_id': id,
      'canonical_power': i < active,
      'canonical_brightness': i < active ? 48 : 0,
      'canonical_kelvin': 3200,
      'state': i < active ? 'active' : 'standby',
      'adaptation_enabled': true,
      'light_readback': [
        {'light_id': 'lamp-$i', 'control_scope': 'ha_selected'}
      ],
    };
  }, () {}, contract: _contract);
  try {
    final reply = await VoiceAssistant(client, () => true)
        .ask(command, const Uuid().v4(), hub: hub);
    final decision = client.turns.lastOrNull?['decision'];
    return {
      'command': command,
      'model': _config['model'],
      'active': active,
      'ms': watch.elapsedMilliseconds,
      if (client.failure != null) 'error': client.failure,
      'text': reply.outcome.name == 'clarification' || decision == null
          ? reply.text
          : decision['text'],
      'rooms': {for (final r in _rooms) client.reference('r', r.id): r.name},
      'turns': client.turns,
    };
  } finally {
    client.close();
  }
}

Future<void> _serve(HttpRequest request, String origin) async {
  final response = request.response;
  final headers = request.headers;
  response.headers
    ..set('cache-control', 'no-store')
    ..set('content-security-policy',
        "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
    ..set('x-content-type-options', 'nosniff');
  try {
    final path = request.uri.path;
    if (headers.value('host') != Uri.parse(origin).authority ||
        (headers.value('origin') ?? origin) != origin) {
      response.statusCode = 403;
    } else if (request.method == 'GET' &&
        const {'/', '/app.js', '/style.css'}.contains(path)) {
      final name = path == '/' ? 'index.html' : path.substring(1);
      response.headers.contentType = ContentType(
          'text',
          path == '/'
              ? 'html'
              : path == '/app.js'
                  ? 'javascript'
                  : 'css',
          charset: 'utf-8');
      response.add(await File('$_root/eval/playground/$name').readAsBytes());
    } else if (request.method == 'GET' && path == '/config') {
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode({'model': _config['model'], 'rooms': _names}));
    } else if (request.method == 'POST' &&
        path == '/plan' &&
        headers.contentType?.mimeType == 'application/json' &&
        headers.value('x-rhythm-preview') == '1' &&
        request.contentLength > 0 &&
        request.contentLength <= 16384) {
      response.headers.contentType = ContentType.json;
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      if (body is! Map || body['command'] is! String) {
        throw const FormatException();
      }
      final command = (body['command'] as String).trim();
      final active = body['active'] ?? _names.length;
      if (command.isEmpty ||
          command.length > 3200 ||
          active is! int ||
          active < 0 ||
          active > _names.length) {
        throw const FormatException();
      }
      final result = await _plan(command, active);
      if (result.containsKey('error')) response.statusCode = 502;
      response.write(jsonEncode(result));
    } else {
      response.statusCode = 404;
    }
  } on FormatException {
    response.statusCode = 400;
  } catch (_) {
    response.statusCode = 500;
  } finally {
    await response.close();
  }
}

void main() {
  test('lighting planner', () async {
    final commands = _config['commands'] as List;
    if (commands.isNotEmpty) {
      for (final command in commands) {
        final result = await _plan(command, _names.length);
        final turns = result['turns'] as List;
        final steps = turns.lastOrNull?['decision']['steps'] as List? ?? [];
        final rooms = result['rooms'] as Map;
        final summary = <String, List<String>>{};
        for (final step in steps) {
          final label = "${step['operation']} ${jsonEncode(step['arguments'])}";
          summary.putIfAbsent(label, () => []).add(rooms[step['target']]);
        }
        stdout.writeln("${result['model']} · $command · ${result['ms']} ms");
        for (final item in summary.entries) {
          stdout.writeln(
              "${item.key} → ${item.value.length} ${item.value.length == 1 ? 'room' : 'rooms'} · ${item.value.join(', ')}");
        }
        stdout.writeln(result['error'] ?? result['text']);
        expect(result['error'], isNull);
      }
      return;
    }
    final port = int.parse(Platform.environment['PORT'] ?? '4717');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    final origin = 'http://127.0.0.1:${server.port}';
    stdout.writeln(
        'Lighting planner at $origin   •   ${_config['model']}   •   No device access');
    await for (final request in server) {
      await _serve(request, origin);
    }
  }, timeout: Timeout.none);
}

import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/services/analytics_service.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_app/services/home_agent_catalog.dart';
import 'package:rhythm_app/services/home_agent_client.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';
import 'package:rhythm_app/services/voice_assistant.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';

class _Agent extends HomeAgentClient {
  _Agent()
      : super(Uri.https('fixture.invalid'), 'home', 'instance', () => 'fixture',
            () => true) {
    session = 'session';
    supportsRoomLookup = true;
  }

  static const planId = 'aa234567-8901-4234-9234-567890abcdef';
  final events = <String>[];
  final turns = <CustomerAction>[];
  final receipts = <String>[];
  String? query;
  bool selectHome = false;
  bool claim = true;
  bool propose = true;
  bool expired = false;
  bool loseReceipt = false;
  void Function()? onClaim;
  final steps = <CustomerAction>[];

  void add(String id, String op, CustomerAction args) {
    steps.add({
      'target': reference('r', id),
      'operation': op,
      'arguments': args,
      'status': 'review'
    });
  }

  @override
  Future<CustomerAction> call(String method,
      [CustomerAction body = const {}, Uint8List? photo]) async {
    events.add(method);
    if (method == 'receipt' && loseReceipt) throw StateError('Receipt lost');
    if (body['batch'] case final List batch) {
      expect(batch, hasLength(steps.length));
      if (method == 'receipt') {
        for (final (i, entry) in batch.indexed) {
          expect(entry['claim'], 'claim-$i');
          receipts.add(entry['outcome']);
        }
        return {};
      }
      for (final entry in batch) {
        expect(entry['digest'], hasLength(64));
      }
      if (method == 'claim') {
        onClaim?.call();
        return {
          if (claim) 'claims': [for (final (i, _) in batch.indexed) 'claim-$i']
        };
      }
      expect(method, 'prepare');
      return {};
    }
    switch (method) {
      case 'cancel':
        expect(body['plan'], planId);
        return {};
      case 'turn':
        turns.add(body);
        if (body['room_lookup'] == true && selectHome) {
          return {'proposed': false, 'select_home': true};
        }
        if (body['room_lookup'] == true && query != null) {
          return {'proposed': false, 'room_query': query};
        }
        return {
          'proposed': propose,
          'text': 'The room follows its evening curve.',
          'plan': {
            'id': planId,
            'steps': steps,
            'expires': expired
                ? 0
                : DateTime.now()
                    .add(const Duration(minutes: 2))
                    .millisecondsSinceEpoch
          }
        };
      case 'prepare':
        expect(body['digest'], hasLength(64));
        return {};
      case 'claim':
        onClaim?.call();
        return claim ? {'claim': 'once'} : {};
      case 'receipt':
        expect(body['claim'], 'once');
        receipts.add(body['outcome']);
        return {};
      default:
        throw StateError(method);
    }
  }

  bool connected = true;
  bool pending = false;
  bool anotherTurn = false;
  bool running = false;
  bool loseSubmission = false;
  RemoteHomeAgentState state({bool sent = false, bool busy = false}) =>
      RemoteHomeAgentState.fromJson({
        'remote_available': true,
        if (connected) 'credential_id': 'chat',
        'running': busy,
        'pending': [
          if (sent && pending) {'id': 'approval'}
        ],
        'messages': [
          {'id': 'previous', 'role': 'assistant', 'text': 'Old answer'},
          if (sent) {'id': 'turn', 'role': 'user', 'text': 'Adjust lights'},
          if (sent && !busy)
            {'id': 'r', 'role': 'assistant', 'text': 'Hub accepted.'},
          if (sent && !busy)
            {
              'id': 'hub-receipt-old',
              'role': 'assistant',
              'text': 'Older receipt'
            },
          if (anotherTurn)
            {'id': 'other', 'role': 'user', 'text': 'A different turn'},
        ]
      });
  @override
  Future<RemoteHomeAgentState> openRemote() async => state();
  @override
  Future<RemoteHomeAgentState> sendRemote(
      String id, String text, Uint8List? photo) async {
    events.add('send');
    expect(id, 'turn');
    if (loseSubmission) throw StateError('Unknown delivery');
    return state(sent: true, busy: true);
  }

  @override
  Future<RemoteHomeAgentState> remoteStatus() async =>
      state(sent: true, busy: running);
}

void main() {
  const kitchen =
      RhythmTopologyNode(id: 'a', name: 'Kitchen', kind: RhythmNodeKind.room);
  const office =
      RhythmTopologyNode(id: 'b', name: 'Office', kind: RhythmNodeKind.room);
  late _Agent agent;
  late List<CustomerAction> writes;
  late bool active;
  late int reads;
  late bool changeScope;
  late bool loseReply;
  late bool loseSecond;

  setUp(() {
    agent = _Agent();
    writes = [];
    active = true;
    reads = 0;
    changeScope = false;
    loseReply = false;
    loseSecond = false;
  });
  LightingChatHub hub(
          {bool requireApproval = false,
          bool legacy = false,
          bool timed = false,
          bool unknown = false,
          Set<String> outside = const {},
          Set<String> inactive = const {},
          Set<String> rejected = const {},
          Set<String> unresolved = const {},
          Set<String> observed = const {},
          List<RhythmTopologyNode> rooms = const [kitchen, office]}) =>
      LightingChatHub(rooms, LightingProposal.supported, (op, args) async {
        if (op == 'explain_room_output') {
          reads++;
          return {
            'room_id': args['room_id'],
            'state': inactive.contains(args['room_id']) ? 'standby' : 'active',
            'canonical_brightness': 42,
            'light_readback': [
              {
                'light_id': changeScope && reads > 2 ? 'replacement' : 'lamp',
                'control_scope': outside.contains(args['room_id'])
                    ? 'outside_ha_selection'
                    : 'ha_selected'
              }
            ]
          };
        }
        agent.events.add('hub');
        writes.add({'op': op, ...args});
        if (rejected.contains(args['room_id'])) {
          throw DioException(
              requestOptions: RequestOptions(),
              response:
                  Response(requestOptions: RequestOptions(), statusCode: 409));
        }
        if (loseReply || (loseSecond && writes.length == 2)) {
          throw StateError('No receipt');
        }
        return {
          'room_id': args['room_id'],
          'server_acknowledged': true,
          if (observed.contains(args['room_id']))
            'light_readback': [
              {
                'verification': 'fresh_device_readback',
                'observed': {'power': true}
              }
            ],
          if (unresolved.contains(args['room_id']))
            'unresolved_node_ids': ['lamp'],
        };
      }, () {},
          contract: legacy
              ? null
              : RhythmAssistantContract.fromJson({
                  'schema_version': 1,
                  'operations': [
                    for (final op in HomeAgentCatalog.voiceTools)
                      {
                        'id': op,
                        'method': 'POST',
                        'tier': unknown ? 'future' : 'temporary_light_output',
                        'effect': 'temporary_light_output',
                        'confirmation': 'session_probe_permission',
                        'invocation_path': '/api/assistant/operations/$op',
                        if (timed && HomeAgentCatalog.previewTools.contains(op))
                          'input_schema': {
                            'properties': {
                              'duration_seconds': {
                                'type': 'integer',
                                'minimum': 1,
                                'maximum': 86400
                              }
                            }
                          },
                        'requires_owner_approval': requireApproval
                      }
                  ]
                }));
  Future<VoiceReply> ask(String text,
          {String? room, LightingChatHub? source}) =>
      VoiceAssistant(agent, () => active, pollInterval: Duration.zero)
          .ask(text, 'turn', hub: source ?? hub(), roomRef: room);

  for (final entry in <String, CustomerAction>{
    'adjust_room_brightness': {'delta_percent': 5},
    'adjust_room_warmth': {'kelvin': 2700},
    'control_room_power': {'power': 'off'},
    'set_room_color': {'red': 40, 'green': 100, 'blue': 50},
    'try_room_offset': {'offset_minutes': -60},
  }.entries) {
    test('a scoped temporary ${entry.key} runs once without confirmation',
        () async {
      agent.add('a', entry.key, entry.value);
      final result = await ask('Adjust the Kitchen');
      expect(result.outcome, VoiceOutcome.acknowledged);
      expect(result.text, 'Done.');
      expect(agent.events, ['turn', 'prepare', 'claim', 'hub', 'receipt']);
      expect(agent.turns.single['messages'].toString(),
          isNot(contains('Kitchen')));
      expect(writes, [
        {'op': entry.key, 'room_id': 'a', ...entry.value}
      ]);
      expect(agent.receipts, ['acknowledged']);
    });
  }
  final house = List.generate(
      16,
      (i) => RhythmTopologyNode(
          id: 'room-$i', name: 'Room $i', kind: RhythmNodeKind.room));

  test('a whole-home request cannot acknowledge an eight-room subset',
      () async {
    for (final room in house.take(8)) {
      agent.add(room.id, 'control_room_power', {'power': 'off'});
    }
    final reply = await ask('Turn off the lights in the entire house',
        source: hub(rooms: house));
    expect(reply.outcome, isNot(VoiceOutcome.acknowledged));
    expect(writes, isEmpty);
    expect(agent.events, ['turn', 'cancel']);
    expect(agent.turns.single.containsKey('whole_home_adjustments'), false);
  });

  test('older planners still run complete whole-home plans', () async {
    for (final id in ['a', 'b']) {
      agent.add(id, 'control_room_power', {'power': 'on'});
    }
    final reply = await ask('Turn on all lights');
    expect(reply.outcome, VoiceOutcome.acknowledged);
    expect(reply.text, 'Done.');
    expect(agent.receipts, ['acknowledged', 'acknowledged']);
  });

  test('Siri gives one short reply and preserves each type of hub evidence',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    for (final id in ['a', 'b']) {
      agent.add(id, 'control_room_power', {'power': 'on'});
    }
    final reply = await ask('Turn on all lights', source: hub(observed: {'a'}));
    expect(reply.text, 'Done.');
    expect(agent.receipts, ['observed', 'acknowledged']);
  });

  for (final whole in [false, true]) {
    test(
        'a lost cloud receipt after hub acceptance keeps the reply for '
        '${whole ? 'the home' : 'one room'}', () async {
      agent.supportsWholeHomeAdjustments = true;
      agent.loseReceipt = true;
      agent.add('a', 'control_room_power', {'power': 'on'});
      if (whole) agent.add('b', 'control_room_power', {'power': 'on'});
      final reply = await ask(whole ? 'Turn on all lights' : 'Turn on Kitchen');
      expect(reply.text, 'Done.');
      expect(reply.outcome, VoiceOutcome.acknowledged);
      expect(writes, hasLength(whole ? 2 : 1));
      expect(agent.events.last, 'receipt');
    });
  }

  test('losing an intermediate receipt cannot acknowledge an unfinished plan',
      () async {
    agent.loseReceipt = true;
    for (final id in ['a', 'b']) {
      agent.add(id, 'control_room_power', {'power': 'on'});
    }
    final reply = await ask('Turn on all lights');
    expect(reply.outcome, VoiceOutcome.uncertain);
    expect(reply.text, isNot('Done.'));
    expect(writes, hasLength(1));
  });

  test('the planner can choose the entire home in a scope lookup', () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.selectHome = true;
    for (final r in house) {
      agent.add(r.id, 'control_room_power', {'power': 'off'});
    }
    final result =
        await ask('Switch everything off', source: hub(rooms: house));
    expect(result.outcome, VoiceOutcome.acknowledged);
    expect(agent.turns, hasLength(2));
    expect(agent.turns.first['room_lookup'], true);
    expect(agent.turns.first['whole_home_adjustments'], true);
    expect(agent.turns.last['room_lookup'], isNull);
    expect(writes, hasLength(house.length));
  });

  test('room lookup can stay narrow or ask instead of selecting the home',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.query = '';
    expect((await ask('Make it brighter')).outcome, VoiceOutcome.clarification);
    expect(writes, isEmpty);
    agent.query = 'Kitchen';
    agent.add('a', 'control_room_power', {'power': 'on'});
    await ask('Turn on the lights where I cook');
    expect(agent.turns.last['whole_home_adjustments'], isNull);
    expect(writes.single['room_id'], 'a');
  });

  test('named rooms have no fixed eight-step ceiling', () async {
    agent.supportsWholeHomeAdjustments = true;
    final named = house.take(12);
    for (final r in named) {
      agent.add(r.id, 'control_room_power', {'power': 'on'});
    }
    final result = await ask('Turn on ${named.map((r) => r.name).join(', ')}',
        source: hub(rooms: house));
    expect(result.outcome, VoiceOutcome.acknowledged);
    expect(agent.turns.single['whole_home_adjustments'], isNull);
    expect(writes.map((w) => w['room_id']), named.map((r) => r.id));
  });

  test('large homes keep every room when generating targets', () async {
    final many = List.generate(
        65,
        (i) => RhythmTopologyNode(
            id: 'room-$i', name: 'Room $i', kind: RhythmNodeKind.room));
    agent.supportsWholeHomeAdjustments = true;
    for (final r in many) {
      agent.add(r.id, 'control_room_power', {'power': 'on'});
    }
    final result = await ask('Turn on every light', source: hub(rooms: many));
    expect(result.outcome, VoiceOutcome.acknowledged);
    expect(writes, hasLength(many.length));
  });

  test('a partially identified exclusion cannot expand the scope', () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.add('b', 'control_room_power', {'power': 'on'});
    for (final text in [
      'Turn on all lights except Kitchen and the nursery',
      'Turn on the whole home except the nursery',
    ]) {
      expect((await ask(text)).text, contains('leave out'));
    }
    expect(agent.events, isEmpty);
    expect(writes, isEmpty);
    final reply = await ask('Turn on all lights except Kitchen');
    expect(reply.outcome, VoiceOutcome.acknowledged);
    expect(writes.single['room_id'], 'b');
  });

  test('a contradictory whole-home plan cannot run', () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.add('a', 'control_room_power', {'power': 'on'});
    agent.add('b', 'control_room_power', {'power': 'off'});
    await ask('Turn on all lights');
    expect(agent.events, ['turn', 'cancel']);
    expect(writes, isEmpty);
  });

  test('unresolved lights in an accepted preview count as partial', () async {
    agent.supportsWholeHomeAdjustments = true;
    for (final id in ['a', 'b']) {
      agent.add(id, 'set_room_color', {'red': 255, 'green': 0, 'blue': 0});
    }
    final reply =
        await ask('Make every room red', source: hub(unresolved: {'b'}));
    expect(reply.outcome, VoiceOutcome.partial);
    expect(reply.text, contains('1 of 2'));
    expect(agent.receipts, ['acknowledged', 'partial']);
  });

  for (final (phrase, operation, args) in [
    ('Turn off all the lights', 'control_room_power', {'power': 'off'}),
    ('Switch every light on', 'control_room_power', {'power': 'on'}),
    (
      'Brighten the entire house',
      'adjust_room_brightness',
      {'delta_percent': 5}
    ),
    ('Warm up the whole home', 'adjust_room_warmth', {'kelvin': 2700}),
    (
      'Make all rooms red',
      'set_room_color',
      {'red': 255, 'green': 0, 'blue': 0}
    ),
    (
      'Try an hour earlier everywhere',
      'try_room_offset',
      {'offset_minutes': -60}
    ),
  ]) {
    test('one complete temporary plan for "$phrase"', () async {
      agent.supportsWholeHomeAdjustments = true;
      agent.supportsOutcomeControls = true;
      for (final room in house) {
        agent.add(room.id, operation, args);
      }
      final result = await ask(phrase, source: hub(rooms: house));
      expect(result.outcome, VoiceOutcome.acknowledged);
      expect(result.text, 'Done.');
      expect(agent.turns.single['whole_home_adjustments'], true);
      expect(agent.turns.single.containsKey('outcomes'), false);
      expect(agent.events.where((e) => e != 'hub'),
          ['turn', 'prepare', 'claim', 'receipt']);
      expect(writes, [
        for (final r in house) {'op': operation, 'room_id': r.id, ...args}
      ]);
      expect(reads, 32);
      expect(agent.receipts, List.filled(16, 'acknowledged'));
    });
  }

  test('exclusions, HA delegation and inactive rooms constrain brightness',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    for (final room in house.skip(3)) {
      agent.add(room.id, 'adjust_room_brightness', {'delta_percent': 10});
    }
    final reply = await ask('Brighten the whole home except Room 0',
        source: hub(rooms: house, outside: {'room-1'}, inactive: {'room-2'}));
    expect(reply.outcome, VoiceOutcome.partial);
    expect(reply.text, 'Done.');
    expect(writes.map((w) => w['room_id']), house.skip(3).map((r) => r.id));
    final targets = agent.turns.single['targets'] as List;
    for (final room in house.take(3)) {
      expect(
          targets.singleWhere(
              (t) => t['ref'] == agent.reference('r', room.id))['tools'],
          isNot(contains('adjust_room_brightness')));
    }
  });

  test('a scoped all-lights phrase never becomes a house command', () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.add('a', 'control_room_power', {'power': 'on'});
    await ask('Turn on all the lights in Kitchen');
    expect(agent.turns.single.containsKey('whole_home_adjustments'), false);
    expect(writes.single['room_id'], 'a');
  });

  test(
      'lost and rejected room replies are isolated, reported and never retried',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    loseSecond = true;
    for (final room in house) {
      agent.add(room.id, 'control_room_power', {'power': 'on'});
    }
    final reply = await ask('Turn on the lights everywhere',
        source: hub(rooms: house, rejected: {'room-0'}));
    expect(reply.outcome, VoiceOutcome.partial);
    expect(reply.text, contains('14 of 16'));
    expect(reply.text, isNot(contains('verify')));
    expect(agent.receipts,
        ['rejected', 'uncertain', ...List.filled(14, 'acknowledged')]);
    expect(writes.map((w) => w['room_id']), house.map((r) => r.id));
  });

  test('a changed group or lost execution permission cannot dispatch',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    for (final id in ['a', 'b']) {
      agent.add(id, 'control_room_power', {'power': 'on'});
    }
    changeScope = true;
    await ask('Turn on the lights everywhere');
    expect(agent.events, ['turn', 'prepare', 'cancel']);
    changeScope = false;
    agent.claim = false;
    await ask('Turn on all lights');
    agent.claim = true;
    agent.onClaim = () => active = false;
    await ask('Turn on all lights');
    expect(agent.events.where((e) => e == 'claim'), hasLength(2));
    expect(writes, isEmpty);
  });

  test('a voice theme dispatches rotating temporary palettes without saving',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    for (final id in ['a', 'b']) {
      agent.add(id, HomeAgentCatalog.scenePreview, {
        'color_1': id == 'a' ? '#FF5500' : '#008833',
        'color_2': id == 'a' ? '#008833' : '#FF5500',
        'brightness_percent': 45
      });
    }
    final reply = await ask('Make every room feel like autumn');
    expect(reply.outcome, VoiceOutcome.acknowledged);
    expect(reply.text, 'Done.');
    expect(agent.turns.single['voice_request'], true);
    expect(writes, hasLength(2));
    for (final (i, write) in writes.indexed) {
      expect(write.keys, unorderedEquals(['op', 'room_id', 'scene']));
      expect(write['op'], HomeAgentCatalog.scenePreview);
      final scene = write['scene'] as Map;
      expect(scene.containsKey('extensions'), isFalse);
      final layer = scene['light'] as Map;
      expect(layer['palette_mode'], 'cycle');
      final palette = layer['palette'] as List;
      expect(palette.map((entry) => entry['brightness']), [45, 45]);
      expect(palette.map((entry) => entry['color']['rgb']['r']),
          i == 0 ? [255, 0] : [0, 255]);
    }
    expect(agent.receipts, ['acknowledged', 'acknowledged']);
  });

  test('duration goes to every room and stays outside the scene definition',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.supportsTimedPreviews = true;
    for (final id in ['a', 'b']) {
      agent.add(id, HomeAgentCatalog.scenePreview, {
        'color_1': '#FF5500',
        'color_2': '#008833',
        'brightness_percent': 45,
        'duration_seconds': 2700
      });
    }
    final reply = await ask('Give the whole house a dinner scene',
        source: hub(timed: true));
    expect(reply.text, 'Done.');
    expect(agent.turns.single['timed_previews'], isTrue);
    expect(writes, hasLength(2));
    for (final write in writes) {
      expect(write['duration_seconds'], 2700);
      expect(write['scene'].toString(), isNot(contains('duration_seconds')));
    }
    writes.clear();
    agent.steps.last['arguments']['duration_seconds'] = 30;
    await ask('Give the whole house a dinner scene', source: hub(timed: true));
    expect(writes, isEmpty);
    expect(agent.events.last, 'cancel');
  });

  test('color and time shift keep their own duration and validation', () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.supportsTimedPreviews = true;
    agent.add('a', 'set_room_color',
        {'red': 40, 'green': 100, 'blue': 50, 'duration_seconds': 45});
    await ask('Make the kitchen green for 45 seconds',
        source: hub(timed: true));
    expect(writes.single['duration_seconds'], 45);
    agent.steps.clear();
    agent.add('a', 'try_room_offset',
        {'offset_minutes': -60, 'duration_seconds': 720});
    await ask('Show the Kitchen one hour earlier for 12 minutes',
        source: hub(timed: true));
    expect(writes.last['offset_minutes'], -60);
    expect(writes.last['duration_seconds'], 720);
    writes.clear();
    for (final value in [0, 1.5, 86401, null, '60']) {
      agent.steps.last['arguments']['duration_seconds'] = value;
      await ask('Adjust the Kitchen', source: hub(timed: true));
    }
    expect(writes, isEmpty);
  });

  test('a timer requires both a supporting planner and a supporting hub',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.add('a', 'set_room_color',
        {'red': 20, 'green': 0, 'blue': 50, 'duration_seconds': 500});
    await ask('Make Kitchen purple', source: hub(timed: true));
    agent.supportsTimedPreviews = true;
    await ask('Make Kitchen purple');
    expect(writes, isEmpty);
    agent.steps.last['arguments'].remove('duration_seconds');
    await ask('Make Kitchen purple');
    expect(agent.turns.first.containsKey('timed_previews'), isFalse);
    expect(
        agent.turns.skip(1).every((t) => t['timed_previews'] == false), isTrue);
    expect(writes.single.containsKey('duration_seconds'), isFalse);
  });

  test('chat can review pending Siri timers without offering voice scenes',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.supportsTimedPreviews = true;
    final source = hub(timed: true);
    final voice = await HomeAgentCatalog.load(source, agent, voice: true);
    final chat = await HomeAgentCatalog.load(source, agent);
    final room = agent.reference('r', 'a');
    final scope = await chat.context(room, room);
    expect(scope.singleWhere((r) => r['ref'] == room)['tools'],
        isNot(contains(HomeAgentCatalog.scenePreview)));
    final turn =
        chat.turn(id: 'chat', messages: [], context: scope, selected: room);
    expect(turn.containsKey('timed_previews'), isFalse);
    for (final entry in <String, CustomerAction>{
      'set_room_color': {'red': 20, 'green': 0, 'blue': 50},
      'try_room_offset': {'offset_minutes': -60},
      HomeAgentCatalog.scenePreview: {
        'color_1': '#FF5500',
        'color_2': '#008833',
        'brightness_percent': 45
      },
    }.entries) {
      agent.add('a', entry.key, {...entry.value, 'duration_seconds': 2700});
      final step = agent.steps.last;
      final spoken = await voice.review(step, agent.instance, _Agent.planId);
      final pending = await chat.review(step, agent.instance, _Agent.planId);
      expect(pending.digest, spoken.digest);
      expect(pending.arguments, spoken.arguments);
      expect(pending.detail, contains('45 minutes'));
    }
    final scene = agent.steps.last;
    final older = await HomeAgentCatalog.load(hub(), agent);
    await expectLater(older.review(scene, agent.instance, _Agent.planId),
        throwsFormatException);
    final restricted = await HomeAgentCatalog.load(
        hub(timed: true, requireApproval: true), agent);
    await expectLater(restricted.review(scene, agent.instance, _Agent.planId),
        throwsStateError);
    expect(writes, isEmpty);
  });

  test('scene durations use the units residents requested', () {
    expect(HomeAgentCatalog.previewDurationLabel(1), '1 second');
    expect(HomeAgentCatalog.previewDurationLabel(1020), '17 minutes');
    expect(HomeAgentCatalog.previewDurationLabel(3600), '1 hour');
    expect(HomeAgentCatalog.previewDurationLabel(5415),
        '1 hour 30 minutes 15 seconds');
  });

  test('an invalid draft cannot supply its own scene or target', () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.add('a', HomeAgentCatalog.scenePreview, {
      'color_1': '#FF5500',
      'color_2': '#008833',
      'brightness_percent': 45,
      'scene': {'id': 'saved'}
    });
    await ask('Give Kitchen an autumn glow');
    expect(agent.events, ['turn']);
    expect(writes, isEmpty);
  });

  test('a whole-home scene still goes to review without a temporary write',
      () async {
    agent.supportsWholeHomeAdjustments = true;
    agent.add('a', 'plan_home_scene_edit', {'target_mode': 'rooms'});
    final reply = await ask('Use my saved scene across the house');
    expect(reply.outcome, VoiceOutcome.review);
    expect(agent.events, ['turn']);
    expect(writes, isEmpty);
  });

  test('review a lasting or mixed plan without executing any of it', () async {
    agent.add('a', 'adjust_room_brightness', {'delta_percent': 5});
    agent.add('b', 'plan_room_tuning',
        {'setting': 'minimum_brightness', 'value': 30});
    expect(
        (await ask('Adjust Kitchen and Office')).outcome, VoiceOutcome.review);
    expect(agent.events, ['turn']);
    expect(writes, isEmpty);
  });
  test('a persistent request stays pending for explicit in-app approval',
      () async {
    agent.add('a', 'plan_room_tuning',
        {'setting': 'minimum_brightness', 'value': 30});
    expect((await ask('Keep Kitchen brighter every evening')).outcome,
        VoiceOutcome.review);
    expect(agent.events, ['turn']);
    expect(writes, isEmpty);
  });
  test('never dispatch a previous plan attached to advice', () async {
    agent.propose = false;
    agent.add('a', 'control_room_power', {'power': 'off'});
    expect((await ask('Why is Kitchen dim?')).outcome, VoiceOutcome.answered);
    expect(writes, isEmpty);
  });
  test('require a supported contract, tier, permission and offered target',
      () async {
    agent.add('a', 'control_room_power', {'power': 'on'});
    await ask('Turn on Office');
    await ask('Turn on Kitchen', source: hub(requireApproval: true));
    await ask('Turn on Kitchen', source: hub(unknown: true));
    await ask('Turn on Kitchen', source: hub(legacy: true));
    expect(agent.events, isNot(contains('claim')));
    expect(writes, isEmpty);
  });
  test(
      'room clarification is scoped and a session change invalidates the choice',
      () async {
    agent.query = '';
    agent.add('a', 'adjust_room_brightness', {'delta_percent': 5});
    final first = await ask('Make it brighter');
    expect(first.outcome, VoiceOutcome.clarification);
    expect(writes, isEmpty);
    final answer = first.rooms['Kitchen']!;
    expect((await ask('Make it brighter', room: answer)).outcome,
        VoiceOutcome.acknowledged);
    expect(agent.turns.last['selected'], answer);
    agent.session = 'other';
    await ask('Make it brighter', room: answer);
    expect(writes, hasLength(1));
  });
  test('duplicate room name requires disambiguation before sending a turn',
      () async {
    final rooms = hub(rooms: const [
      kitchen,
      RhythmTopologyNode(id: 'c', name: 'Kitchen', kind: RhythmNodeKind.room)
    ]);
    final first = await ask('Dim Kitchen', source: rooms);
    expect(first.rooms, hasLength(2));
    expect(agent.events, isEmpty);
    agent.add('c', 'adjust_room_brightness', {'delta_percent': -5});
    await ask('Dim Kitchen', room: first.rooms['Kitchen (2)'], source: rooms);
    expect(writes.single['room_id'], 'c');
  });
  test('scope change between prepare and claim stops dispatch', () async {
    agent.add('a', 'control_room_power', {'power': 'off'});
    changeScope = true;
    await ask('Turn off Kitchen');
    expect(agent.events, ['turn', 'prepare']);
    expect(writes, isEmpty);
  });
  test('an expired plan never reaches prepare or the hub', () async {
    agent.expired = true;
    agent.add('a', 'control_room_power', {'power': 'off'});
    expect((await ask('Turn off Kitchen')).outcome, VoiceOutcome.unavailable);
    expect(agent.events, ['turn']);
    expect(writes, isEmpty);
  });
  test('an invalid second adjustment prevents all dispatches', () async {
    agent.add('a', 'control_room_power', {'power': 'off'});
    agent.add('b', 'adjust_room_brightness', {'delta_percent': 500});
    expect((await ask('Adjust Kitchen and Office')).outcome,
        VoiceOutcome.unavailable);
    expect(agent.events, ['turn']);
    expect(writes, isEmpty);
  });
  test('lost evidence for the second room reports partial success', () async {
    loseSecond = true;
    for (final id in ['a', 'b']) {
      agent.add(id, 'control_room_power', {'power': 'off'});
    }
    final result = await ask('Turn off Kitchen and Office');
    expect(result.outcome, VoiceOutcome.partial);
    expect(writes.map((w) => w['room_id']), ['a', 'b']);
    expect(agent.receipts, ['acknowledged', 'uncertain']);
  });
  test('lost claim and cancellation cannot authorize a write', () async {
    agent.add('a', 'control_room_power', {'power': 'off'});
    agent.claim = false;
    await ask('Turn off Kitchen');
    agent.claim = true;
    agent.onClaim = () {
      active = false;
    };
    await ask('Turn off Kitchen');
    expect(writes, isEmpty);
  });
  test('a lost write is reported as uncertain and never repeated', () async {
    agent.add('a', 'control_room_power', {'power': 'off'});
    loseReply = true;
    expect((await ask('Turn off Kitchen')).outcome, VoiceOutcome.uncertain);
    expect(writes, hasLength(1));
    expect(agent.receipts, ['uncertain']);
  });
  test('hosted requests use the chat credential and never approve plans',
      () async {
    agent.supportsRemoteChat = true;
    expect((await ask('Adjust lights')).text, 'Hub accepted.');
    agent.pending = true;
    expect((await ask('Keep it this way')).outcome, VoiceOutcome.review);
    agent.connected = false;
    expect((await ask('Adjust lights')).outcome, VoiceOutcome.unavailable);
    expect(agent.events, ['send', 'send']);
    expect(writes, isEmpty);
  });
  test('hosted polling never resends or reads another turn aloud', () async {
    agent.supportsRemoteChat = true;
    agent.anotherTurn = true;
    expect((await ask('Adjust lights')).outcome, VoiceOutcome.uncertain);
    agent.anotherTurn = false;
    agent.running = true;
    expect((await ask('Adjust lights')).outcome, VoiceOutcome.processing);
    expect(agent.events, ['send', 'send']);
  });
  test('lost delivery of a hosted request does not imply acceptance', () async {
    agent.supportsRemoteChat = true;
    agent.loseSubmission = true;
    expect((await ask('Adjust lights')).outcome, VoiceOutcome.uncertain);
    expect(agent.events, ['send']);
  });
}

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/services/analytics_service.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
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

  final events = <String>[];
  final turns = <CustomerAction>[];
  final receipts = <String>[];
  String? query;
  bool claim = true;
  bool propose = true;
  bool expired = false;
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
    switch (method) {
      case 'turn':
        turns.add(body);
        if (body['room_lookup'] == true && query != null) {
          return {'proposed': false, 'room_query': query};
        }
        return {
          'proposed': propose,
          'text': 'The room follows its evening curve.',
          'plan': {
            'id': 'plan',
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
          bool unknown = false,
          List<RhythmTopologyNode> rooms = const [kitchen, office]}) =>
      LightingChatHub(rooms, LightingProposal.supported, (op, args) async {
        if (op == 'explain_room_output') {
          reads++;
          return {
            'room_id': args['room_id'],
            'canonical_brightness': 42,
            'light_readback': [
              {
                'light_id': changeScope && reads > 2 ? 'replacement' : 'lamp',
                'control_scope': 'room'
              }
            ]
          };
        }
        agent.events.add('hub');
        writes.add({'op': op, ...args});
        if (loseReply || (loseSecond && writes.length == 2)) {
          throw StateError('No receipt');
        }
        return {'room_id': args['room_id'], 'server_acknowledged': true};
      }, () {},
          contract: legacy
              ? null
              : RhythmAssistantContract.fromJson({
                  'schema_version': 1,
                  'operations': [
                    for (final op in LightingProposal.supported)
                      {
                        'id': op,
                        'method': 'POST',
                        'tier': unknown ? 'future' : 'temporary_light_output',
                        'effect': 'temporary_light_output',
                        'confirmation': 'session_probe_permission',
                        'invocation_path': '/api/assistant/operations/$op',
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
      expect(result.text, contains('Kitchen'));
      expect(agent.events, ['turn', 'prepare', 'claim', 'hub', 'receipt']);
      expect(agent.turns.single['messages'].toString(),
          isNot(contains('Kitchen')));
      expect(writes, [
        {'op': entry.key, 'room_id': 'a', ...entry.value}
      ]);
      expect(agent.receipts, ['acknowledged']);
    });
  }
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

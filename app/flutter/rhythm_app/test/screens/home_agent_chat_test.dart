import 'dart:typed_data';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:image_picker/image_picker.dart';
import 'package:rhythm_app/screens/hubs/home_agent_chat.dart';
import 'package:rhythm_app/genui/room_tuning.dart'
    show loadAssistantControlCatalog, daySamples;
import 'package:rhythm_app/screens/hubs/lighting_chat_screen.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_app/services/home_agent_catalog.dart';
import 'package:rhythm_app/services/home_agent_client.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';
import 'package:rhythm_app/services/siri_request_log.dart';
import 'package:rhythm_app/widgets/assistant_chat_widgets.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';

class TestAgent extends HomeAgentClient {
  TestAgent({String? account})
      : super(Uri.https('fixture.invalid'), 'home', 'fixture', () => 'fixture',
            () => true,
            accountId: account) {
    session = 'session';
  }
  final calls = <(String, CustomerAction, Uint8List?)>[];
  final history = <CustomerAction>[];
  CustomerAction? plan;
  String? roomQuery;
  CustomerAction Function(CustomerAction)? proposalForTurn;
  String answer =
      'The two lamps have different shades. A photo of both could help.';
  Object? a2ui, outcome;
  final fixedRefs = <String, String>{};
  @override
  String reference(String kind, String id) =>
      fixedRefs['$kind/$id'] ?? super.reference(kind, id);
  @override
  Future<CustomerAction> call(String method,
      [CustomerAction body = const {}, Uint8List? photo]) async {
    calls.add((method, body, photo));
    if (method == 'turn' || method == 'photo') {
      if (body['room_lookup'] == true && roomQuery != null) {
        return {
          'text': '',
          'proposed': false,
          'room_query': roomQuery,
          'plan': plan,
          'history': history
        };
      }
      if (proposalForTurn != null) {
        if (plan != null) history.add(plan!);
        plan = proposalForTurn!(body);
      }
      return {
        'text': answer,
        'plan': plan,
        'history': history,
        'proposed': plan != null,
        if (outcome != null) 'outcome': outcome,
        if (a2ui != null) 'a2ui': a2ui
      };
    }
    if (method == 'propose') {
      if (plan != null) history.add(plan!);
      plan = {
        'id': body['id'],
        'expires': DateTime.now()
            .add(const Duration(minutes: 5))
            .millisecondsSinceEpoch,
        'steps': [
          {...body['step'], 'status': 'review'}
        ]
      };
      return {'plan': plan, 'history': history, 'proposed': true};
    }
    if (method == 'claim') {
      plan!['steps'][body['index']]['status'] = 'claimed';
      return {'claim': 'once', 'plan': plan, 'history': history};
    }
    if (method == 'receipt') {
      final target = [if (plan != null) plan!, ...history]
          .singleWhere((p) => p['id'] == body['plan']);
      final step = target['steps'][body['index']];
      step['status'] = body['outcome'];
      if (body.containsKey('receipt')) step['receipt'] = body['receipt'];
    }
    return {'plan': plan, 'history': history};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadAssistantControlCatalog);
  const rooms = [
    RhythmTopologyNode(id: 'a', name: 'Kitchen', kind: RhythmNodeKind.room),
    RhythmTopologyNode(id: 'b', name: 'Dining', kind: RhythmNodeKind.room),
    RhythmTopologyNode(id: 'c', name: 'Hall', kind: RhythmNodeKind.room)
  ];
  late TestAgent client;
  late LightingChatHub hub;
  late List<(String, CustomerAction)> calls;
  late Uint8List pixels;
  setUp(() {
    client = TestAgent();
    calls = [];
    pixels = image.encodeJpg(image.Image(width: 8, height: 8));
    hub = LightingChatHub(rooms, {'adjust_room_brightness'}, (op, args) async {
      calls.add((op, args));
      return {
        'room_id': args['room_id'],
        'server_acknowledged': true,
        'canonical_brightness': 42,
        'light_readback': [
          {
            'light_id': args['room_id'],
            'control_scope': 'managed',
            'verification': 'fresh_device_readback',
            'observed': {'power': true}
          }
        ]
      };
    }, () {});
  });
  Future<void> open(WidgetTester t,
      {String? initialRoomId,
      Future<Uint8List?> Function(ImageSource)? picker}) async {
    await t.pumpWidget(MaterialApp(
        home: HomeAgentChat(
            client: client,
            hub: hub,
            current: () => true,
            initialRoomId: initialRoomId,
            pickPhoto: picker ?? ((_) async => pixels))));
    await t.pumpAndSettle();
  }

  Future<void> send(WidgetTester t, String text) async {
    if (text.isNotEmpty) await t.enterText(find.byType(TextField), text);
    await t.pump();
    await t.tap(find.byTooltip('Send message'));
    await t.pumpAndSettle();
  }

  Future<void> pick(WidgetTester t, String label) async {
    await t.tap(find.byTooltip('Add a photo'));
    await t.pumpAndSettle();
    await t.tap(find.text(label));
    await t.pumpAndSettle();
  }

  Future<void> reopen(WidgetTester t, TestAgent next) async {
    await t.pumpWidget(const SizedBox.shrink());
    client = next;
    await open(t);
  }

  testWidgets('reopening restores scoped text and privacy without resending',
      (t) async {
    client = TestAgent(account: 'resident')..supportsFullConfiguration = true;
    await open(t);
    await send(t, 'Tell me about the Hall');
    await t.tap(find.byTooltip('More options'));
    await t.pumpAndSettle();
    await t.tap(find.text('Stop sharing lighting settings'));
    await t.pumpAndSettle();

    await reopen(
        t, TestAgent(account: 'resident')..supportsFullConfiguration = true);
    expect(find.text('Tell me about the Hall'), findsOneWidget);
    expect(find.text(client.answer), findsOneWidget);
    expect(client.calls.map((call) => call.$1), ['status']);
    await send(t, 'And there?');
    final next = client.calls.singleWhere((call) => call.$1 == 'turn').$2;
    expect(next['selected'], client.reference('r', 'c'));
    expect(next['messages'], [
      {'role': 'user', 'text': 'And there?'}
    ]);
    expect(next['targets'].toString(), isNot(contains('Hall')));

    await reopen(t, TestAgent(account: 'someone else'));
    expect(find.text('And there?'), findsNothing);
    await send(t, 'What is the light like?');
    await reopen(t, TestAgent(account: 'someone else')..session = 'rotated');
    expect(find.text('What is the light like?'), findsNothing);
  });

  testWidgets('only complete resolved exchanges enter a follow-up', (t) async {
    client.supportsRoomLookup = true;
    client.roomQuery = '';
    await open(t);
    await send(t, 'How bright is it?');
    await send(t, 'The first one');
    client.roomQuery = null;
    await send(t, 'And how warm?');
    final messages = client.calls.last.$2['messages'] as List;
    expect(messages, [
      {
        'role': 'user',
        'text': 'How bright is it? (${client.reference('r', 'b')})'
      },
      {'role': 'assistant', 'text': client.answer},
      {'role': 'user', 'text': 'And how warm?'},
    ]);

    for (var i = 0; i < 5; i++) {
      await send(t, 'Question $i');
    }
    final recent = client.calls.last.$2['messages'] as List;
    expect(recent, hasLength(7));
    expect(recent.first, {'role': 'user', 'text': 'Question 1'});
    expect(recent.last, {'role': 'user', 'text': 'Question 4'});
    expect(find.text('Question 4').hitTestable(), findsOneWidget);
  });

  testWidgets('the iOS Siri log clears on back and never joins the conversation',
      (t) async {
    await open(t);
    await t.tap(find.byTooltip('More options'));
    await t.pumpAndSettle();
    await t.tap(find.text('Siri request log'));
    await t.pumpAndSettle();
    await t.tap(find.text('Start logging'));
    SiriRequestLog.received('Set the lights to', roomSelection: false)!
        .finish('answered');
    await t.pumpAndSettle();
    expect(find.text('"Set the lights to"'), findsOneWidget);
    await t.tap(find.byIcon(Icons.chevron_left_rounded));
    await t.pumpAndSettle();
    expect(find.text('AI Assistant'), findsOneWidget);
    expect(find.textContaining('Set the lights to'), findsNothing);
    expect(SiriRequestLog.received('after', roomSelection: false), isNull);
    expect(client.calls.where((call) => call.$1 == 'turn'), isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('resuming chat surfaces an external review without claiming it', (t) async {
    await open(t);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    client.plan = {
      'id': '1b9af27c-a109-4e92-94ed-bd6a7c6cc6b5',
      'expires': DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch,
      'steps': [
        {
          'target': client.reference('r', 'a'),
          'operation': 'adjust_room_brightness',
          'arguments': {'delta_percent': 5},
          'status': 'review'
        }
      ]
    };
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(find.text('Apply reviewed steps'), findsOneWidget);
    expect(client.calls.where((c) => c.$1 == 'claim'), isEmpty);
    expect(calls.every((c) => c.$1 == 'explain_room_output'), isTrue);
  });

  testWidgets(
      'the app opens the home agent and sends the first turn through it',
      (t) async {
    final changes = ValueNotifier<bool>(true);
    addTearDown(changes.dispose);
    await t.pumpWidget(MaterialApp(
        home: LightingChatScreen(
      openHub: ({bool reconnect = false}) async => hub,
      openAgent: () async => client,
      account: CustomerAssistantService(
          (_) async => throw StateError('Unexpected legacy request'),
          () => true),
      current: () => true,
      changes: changes,
      local: true,
    )));
    await t.pumpAndSettle();
    expect(find.byTooltip('Add a photo'), findsOneWidget);
    expect(find.textContaining('OpenAI processes'), findsOneWidget);
    await send(t, 'Why are my lights different?');
    expect(client.calls.where((call) => call.$1 == 'turn'), hasLength(1));
  });
  testWidgets(
      'a starter prompt opens the conversation and the plan arrives as one review card',
      (t) async {
    await open(t);
    expect(find.text('How should the light feel?'), findsOneWidget);
    client.plan = {
      'id': '1b9af27c-a109-4e92-94ed-bd6a7c6cc6b5',
      'expires':
          DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch,
      'steps': [
        {
          'target': client.reference('r', 'a'),
          'operation': 'adjust_room_brightness',
          'arguments': {'delta_percent': -10},
          'status': 'review'
        }
      ]
    };
    await t.tap(find.text('A little brighter'));
    await t.pumpAndSettle();
    final turn = client.calls.singleWhere((c) => c.$1 == 'turn').$2;
    expect(turn['messages'].last['text'], 'Make the lights a little brighter.');
    expect(find.text('How should the light feel?'), findsNothing);
    final card = find.byType(AssistantReviewCard);
    expect(card, findsOneWidget);
    for (final text in [
      'Kitchen',
      '-10 brightness points',
      'Awaiting review',
      'Apply reviewed steps'
    ]) {
      expect(
          find.descendant(of: card, matching: find.text(text)), findsOneWidget);
    }
    expect(find.byType(ListTile), findsNothing);
  });
  testWidgets(
      'voluntary still can be discarded or sent alone; camera denial and skipping a suggestion keep chat usable',
      (t) async {
    await open(t,
        picker: (src) async => src == ImageSource.camera
            ? throw PlatformException(code: 'camera_access_denied')
            : pixels);
    await pick(t, 'Take photo');
    expect(find.byTooltip('Remove photo'), findsNothing);
    await send(t, 'Why do these lamps look different?');
    await send(t, 'I would rather describe them.');
    await pick(t, 'Choose photo');
    expect(find.text('Photo ready to send to OpenAI'), findsOneWidget);
    await t.tap(find.byTooltip('Remove photo'));
    await t.pumpAndSettle();
    expect(client.calls.where((c) => c.$1 == 'photo'), isEmpty);
    await pick(t, 'Choose photo');
    await send(t, '');
    final photo = client.calls.singleWhere((c) => c.$1 == 'photo');
    expect(photo.$3, pixels);
    expect(photo.$2['messages'].last['text'], '');
    expect(photo.$2['messages'].first['text'],
        'Why do these lamps look different?');
    expect(calls, isEmpty);
  });
  testWidgets(
      'two rooms are redacted and reviewed before one write per included room',
      (t) async {
    await open(t);
    client.plan = {
      'id': '1b9af27c-a109-4e92-94ed-bd6a7c6cc6b5',
      'expires':
          DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch,
      'steps': [
        for (final id in ['a', 'b'])
          {
            'target': client.reference('r', id),
            'operation': 'adjust_room_brightness',
            'arguments': {'delta_percent': -10},
            'status': 'review'
          }
      ]
    };
    await send(t, 'Dim Kitchen and Dining except Hall');
    final turn = client.calls.singleWhere((c) => c.$1 == 'turn').$2;
    expect(turn['messages'].toString(), isNot(contains('Kitchen')));
    expect(
        (turn['targets'] as List).singleWhere(
            (v) => v['ref'] == client.reference('r', 'c'))['tools'],
        isEmpty);
    expect(calls.every((c) => c.$1 == 'explain_room_output'), isTrue);
    final button = find.text('Apply reviewed steps');
    await t.ensureVisible(button);
    await t.tap(button);
    await t.pumpAndSettle();
    expect(
        calls
            .where((c) => c.$1 == 'adjust_room_brightness')
            .map((c) => c.$2['room_id']),
        ['a', 'b']);
    expect(
        client.calls
            .where((c) => c.$1 == 'receipt')
            .map((c) => c.$2['outcome']),
        ['observed', 'observed']);
    await send(t, 'What time is sunset?');
    expect(find.byType(AssistantReviewCard), findsNothing);
    expect(find.text('What time is sunset?'), findsOneWidget);
    expect(client.calls.where((call) => call.$1 == 'claim'), hasLength(2));
  });
  group('conversational room detection', () {
    List<CustomerAction> turns() =>
        client.calls.where((c) => c.$1 == 'turn').map((c) => c.$2).toList();
    List<String> offered(CustomerAction turn) => [
          for (final target in turn['targets'])
            if ((target['tools'] as List).isNotEmpty) target['ref'] as String
        ];

    void enableLookup({String? query}) {
      client.supportsRoomLookup = true;
      client.roomQuery = query;
    }

    void proposeBrightness() {
      client.proposalForTurn = (turn) => {
            'id': 'd553eca1-eaf4-4c99-aa93-5c705343d245',
            'expires': DateTime.now()
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
            'steps': [
              {
                'target': offered(turn).single,
                'operation': 'adjust_room_brightness',
                'arguments': {'delta_percent': -10},
                'status': 'review',
              }
            ],
          };
    }

    testWidgets(
        'an indirect description resolves to one local room before review',
        (t) async {
      enableLookup(query: 'kitchen');
      proposeBrightness();
      await open(t);
      expect(find.byType(ChoiceChip), findsNothing);
      const prompt = 'Dim the lights where I cook.';
      await send(t, prompt);
      final requests = turns();
      expect(requests, hasLength(2));
      expect(requests.first['room_lookup'], true);
      expect(requests.first['sole_room'], isNot(true));
      expect(requests.first['selected'], isNull);
      expect(offered(requests.first), isEmpty);
      expect(requests.last['turn'], isNot(requests.first['turn']));
      expect(requests.last['room_lookup'], false);
      expect(requests.last['selected'], client.reference('r', 'a'));
      expect(offered(requests.last), [client.reference('r', 'a')]);
      expect(requests.last['messages'], [
        {'role': 'user', 'text': prompt}
      ]);
      expect(requests.toString(), isNot(contains('Kitchen')));
      expect(calls, isNotEmpty);
      expect(
          calls.every(
              (c) => c.$1 == 'explain_room_output' && c.$2['room_id'] == 'a'),
          isTrue);
      final review = find.byType(AssistantReviewCard);
      expect(find.descendant(of: review, matching: find.text('Kitchen')),
          findsOneWidget);
      expect(find.byType(ChoiceChip), findsNothing);
      final apply = find.text('Apply reviewed steps');
      await t.ensureVisible(apply);
      await t.tap(apply);
      await t.pumpAndSettle();
      final writes =
          calls.where((c) => c.$1 == 'adjust_room_brightness').toList();
      expect(writes.single.$2, {'room_id': 'a', 'delta_percent': -10});
    });

    testWidgets('a one-room home flags its sole room only during lookup',
        (t) async {
      hub = LightingChatHub([rooms.first], hub.tools, hub.call, () {});
      enableLookup(query: 'kitchen');
      proposeBrightness();
      await open(t);
      await send(t, 'Dim the lights where I cook.');
      final requests = turns();
      expect(requests, hasLength(2));
      expect(requests.first['room_lookup'], true);
      expect(requests.first['sole_room'], true);
      expect(requests.last['room_lookup'], false);
      expect(requests.last.containsKey('sole_room'), isFalse);
      expect(offered(requests.last), [client.reference('r', 'a')]);
    });

    testWidgets(
        'the room picker also accepts a typed answer for the original request',
        (t) async {
      enableLookup(query: '');
      proposeBrightness();
      await open(t);
      const prompt = 'Dim the lights by ten percent.';
      await send(t, prompt);
      expect(turns(), hasLength(1));
      expect(calls, isEmpty);
      expect(find.textContaining('Which room'), findsOneWidget);
      expect(find.textContaining('1. Dining'), findsNothing);
      expect(find.widgetWithText(ActionChip, 'Dining'), findsOneWidget);
      client.roomQuery = 'unmapped place';
      await send(t, 'The loft');
      expect(turns().last['messages'], [
        {'role': 'user', 'text': prompt},
        {'role': 'assistant', 'text': 'Which room did you mean?'},
        {'role': 'user', 'text': 'The loft'}
      ]);
      expect(calls, isEmpty);
      await send(t, 'The first one');
      final resolved = turns().last;
      expect(resolved['room_lookup'], false);
      expect(offered(resolved), [client.reference('r', 'b')]);
      expect(resolved['messages'], [
        {'role': 'user', 'text': prompt}
      ]);
      expect(
          calls.every(
              (c) => c.$1 == 'explain_room_output' && c.$2['room_id'] == 'b'),
          isTrue);
      expect(
          find.descendant(
              of: find.byType(AssistantReviewCard),
              matching: find.text('Dining')),
          findsOneWidget);
    });

    testWidgets(
        'a duplicate room name needs a typed answer even with a previous room',
        (t) async {
      final original = hub;
      const duplicate = RhythmTopologyNode(
          id: 'z', name: 'Kitchen', kind: RhythmNodeKind.room);
      hub = LightingChatHub(
          [...rooms, duplicate], original.tools, original.call, () {});
      enableLookup();
      proposeBrightness();
      await open(t, initialRoomId: 'a');
      await send(t, 'Dim the Kitchen.');
      expect(turns(), isEmpty);
      expect(calls, isEmpty);
      expect(find.textContaining('Kitchen (2)'), findsOneWidget);
      expect(find.byType(ChoiceChip), findsNothing);
      await send(t, 'In the Kitchen, please');
      expect(turns(), isEmpty);
      expect(calls, isEmpty);
      await send(t, 'Kitchen (2)');
      final resolved = turns().single;
      final kitchen = client.reference('r', duplicate.id);
      expect(resolved['room_lookup'], false);
      expect(offered(resolved), [kitchen]);
      expect(resolved['messages'], [
        {'role': 'user', 'text': 'Dim the $kitchen.'}
      ]);
      expect(
          calls.every((c) =>
              c.$1 == 'explain_room_output' && c.$2['room_id'] == duplicate.id),
          isTrue);
      expect(
          find.descendant(
              of: find.byType(AssistantReviewCard),
              matching: find.text('Kitchen (2)')),
          findsOneWidget);
    });

    testWidgets(
        'a named room carries through a follow-up and a whole-home request clears it',
        (t) async {
      enableLookup();
      await open(t, initialRoomId: 'a');
      await send(t, 'How bright is the Hall?');
      final hall = client.reference('r', 'c');
      expect(turns().last['selected'], hall);
      expect(offered(turns().last), [hall]);
      await send(t, 'A little brighter there, please.');
      expect(turns().last['selected'], hall);
      expect(turns().last['room_lookup'], true);
      expect(offered(turns().last), [hall]);
      await send(t, 'Check all rooms.');
      expect(turns().last['selected'], isNull);
      expect(offered(turns().last), hasLength(3));
      await send(t, 'Make it warmer.');
      expect(turns().last['room_lookup'], true);
      expect(offered(turns().last), isEmpty);
    });
  });

  test(
      'duplicate names require a selected target, exclusions and schedule previews stay scoped',
      () async {
    final dup = LightingChatHub([
      rooms.first,
      const RhythmTopologyNode(
          id: 'd', name: 'Kitchen', kind: RhythmNodeKind.room),
      ...rooms.skip(1)
    ], hub.tools, hub.call, () {});
    final catalog = await HomeAgentCatalog.load(dup, client);
    expect(catalog.redact('Dim Kitchen'), contains('[ambiguous target]'));
    expect(catalog.redact('Dim Kitchen', client.reference('r', 'd')),
        contains(client.reference('r', 'd')));
    final context = await catalog.context(
        catalog.redact('All rooms except Hall and Dining'), null);
    expect(context.where((r) => (r['tools'] as List).isNotEmpty).length, 2);
    final def = {
      'transitions': [
        {
          'trigger': {'kind': 'scheduled', 'time': '00:10'}
        },
        {
          'trigger': {'kind': 'solar', 'offset_minutes': 5}
        },
        {
          'trigger_enabled': false,
          'trigger': {'kind': 'scheduled', 'time': '08:00'}
        }
      ]
    };
    final changed = shiftSchedule(def, -20)['transitions'];
    expect(changed[0]['trigger']['time'], '23:50');
    expect(changed[1]['trigger']['offset_minutes'], -15);
    expect(changed[2]['trigger']['time'], '08:00');
    expect(def.toString(), contains('00:10'));
  });
  test(
      'saved scene, schedule and motion repairs dispatch only the reviewed hub plan',
      () async {
    const sensor = RhythmTopologyNode(
        id: 'door-sensor',
        name: 'Door sensor',
        kind: RhythmNodeKind.motionSensor);
    final ops = {
      'read_automation_settings',
      'plan_home_scene_edit',
      'apply_home_scene_edit',
      'plan_light_schedule_edit',
      'apply_light_schedule_edit',
      'start_motion_walk',
      'plan_motion_target',
      'apply_motion_target'
    };
    final seen = <(String, CustomerAction)>[];
    final live = LightingChatHub(rooms, hub.tools, (op, args) async {
      seen.add((op, args));
      if (op == 'read_automation_settings') {
        return {
          'scenes': [
            {'id': 'evening', 'name': 'Evening'}
          ],
          'schedules': [
            {
              'id': 'work',
              'name': 'Work',
              'transitions': [
                {
                  'to_mode': 'day',
                  'trigger': {'kind': 'scheduled', 'time': '07:00'}
                },
                {
                  'to_mode': 'sleep',
                  'trigger': {'kind': 'solar', 'offset_minutes': 10}
                }
              ]
            }
          ]
        };
      }
      return {
        'plan_id': 'hub-plan',
        'server_instance_id': 'fixture',
        'before': {'value': 1},
        'affected_rooms': ['a', 'b']
      };
    }, () {}, catalog: ops, nodes: [sensor]);
    final catalog = await HomeAgentCatalog.load(live, client);
    final scene = await catalog.review({
      'target': client.reference('c', 'evening'),
      'operation': 'plan_home_scene_edit',
      'arguments': {}
    }, 'fixture', 'journey');
    expect(scene.description, contains('Kitchen, Dining'));
    expect(scene.arguments, {'plan_id': 'hub-plan', 'confirmed': true});
    final sched = await catalog.review({
      'target': client.reference('s', 'work'),
      'operation': 'plan_light_schedule_edit',
      'arguments': {'delta_minutes': -20, 'transition': 'sleep'}
    }, 'fixture', 'journey');
    expect(sched.operation, 'apply_light_schedule_edit');
    final times = seen.last.$2['definition']['transitions'];
    expect(times[0]['trigger']['time'], '07:00');
    expect(times[1]['trigger']['offset_minutes'], -10);
    final repair = await catalog.review({
      'target': client.reference('m', 'door-sensor'),
      'operation': 'plan_motion_target',
      'arguments': {'room': client.reference('r', 'c')}
    }, 'fixture', 'journey');
    expect(seen.last.$2, {
      'sensor_id': 'door-sensor',
      'room_id': 'c',
      'correlation_id': 'journey'
    });
    expect(repair.arguments, {
      'confirmed': true,
      'plan_id': 'hub-plan',
      'server_instance_id': 'fixture'
    });
    expect(seen.any((entry) => entry.$1.startsWith('apply_')), isFalse);
  });
  group('whole-home scene design', () {
    const creation = 'plan_generated_home_scene';
    const draftPlan = '1b9af27c-a109-4e92-94ed-bd6a7c6cc6b5';
    const sceneId = 'chat-$draftPlan';
    const applyPlan = '26028af8-83e4-42bf-b518-d76190e540cb';
    const saveHandle = '1c809342-aaad-4f41-8623-9c3d0fdae01a';
    const homeHandle = '7c2baa7f-16f1-4af2-b369-013e9f62c304';
    const ops = {
      'read_automation_settings',
      'plan_scene_edit',
      'apply_scene_edit',
      'plan_home_scene_edit',
      'apply_home_scene_edit',
      'read_plan_outcome',
    };
    const xmas = 'Set a whole home Xmas scene!';
    const holidayColors = ['#cf193a', '#11804c', '#f1b94e'];
    const aurora = 'Create a whole-home Northern Lights scene.';
    const auroraColors = ['#0b8457', '#5f4b8b'];
    late CustomerAction draft;
    CustomerAction? saved;
    bool ownerApproved = false;

    String? homeDecision;
    void sceneHub(
        {Set<String> catalog = ops,
        bool loseReply = false,
        bool reviewHome = false}) {
      saved = null;
      ownerApproved = false;
      homeDecision = null;
      hub =
          LightingChatHub(rooms, {'adjust_room_brightness'}, (op, args) async {
        calls.add((op, args));
        switch (op) {
          case 'explain_room_output':
            return {'room_id': args['room_id'], 'canonical_brightness': 50};
          case 'read_automation_settings':
            return {
              'scenes': [if (saved != null) saved],
              'schedules': [],
            };
          case 'plan_scene_edit':
            draft = CustomerAction.from(args['definition']);
            return {
              'plan_id': saveHandle,
              'operation': 'apply_scene_edit',
              'server_instance_id': 'fixture',
              'before': {
                'current': null,
                'room_ids': ['a', 'b'],
                'bound_nodes': {}
              },
              'proposal': {
                'scene': {'id': sceneId, 'definition': draft}
              },
              'affected_rooms': ['a', 'b'],
            };
          case 'apply_scene_edit':
            if (loseReply) {
              saved = draft;
              throw StateError('Connection lost after saving the scene');
            }
            return {'status': 'awaiting_owner_approval', 'plan_id': saveHandle};
          case 'read_plan_outcome':
            if (args['plan_id'] == homeHandle) {
              if (homeDecision == null || homeDecision == 'declined') {
                return {
                  'plan_id': homeHandle,
                  'status': homeDecision ?? 'awaiting_owner_approval'
                };
              }
              return {
                'plan_id': homeHandle,
                'status': homeDecision,
                'server_instance_id': 'fixture',
                'operation': 'apply_home_scene_edit',
                'after': saved,
                'dispatch': {'queued': true},
                'physical_verification': 'not_observed',
              };
            }
            if (!ownerApproved) {
              return {
                'status': 'awaiting_owner_approval',
                'plan_id': saveHandle
              };
            }
            return {
              'status': 'applied',
              'operation': 'apply_scene_edit',
              'plan_id': saveHandle,
              'server_instance_id': 'fixture',
              'after': draft,
              'physical_verification': 'not_observed',
            };
          case 'plan_home_scene_edit':
            return {
              'plan_id': homeHandle,
              'operation': 'apply_home_scene_edit',
              'server_instance_id': 'fixture',
              'before': {
                'current': saved,
                'room_ids': ['a', 'b'],
                'bound_nodes': {}
              },
              'proposal': {
                'home_scene': {'id': sceneId, 'target_mode': 'rooms'}
              },
              'affected_rooms': ['a', 'b'],
            };
          case 'apply_home_scene_edit':
            if (reviewHome) {
              return {
                'status': 'awaiting_owner_approval',
                'plan_id': homeHandle
              };
            }
            return {
              'status': 'queued',
              'operation': 'apply_home_scene_edit',
              'plan_id': homeHandle,
              'server_instance_id': 'fixture',
              'dispatch': {'queued': true},
              'physical_verification': 'not_observed',
            };
          default:
            throw StateError('Unexpected hub call: $op');
        }
      }, () {}, catalog: catalog);
    }

    void agentPalette(List<String> colors) {
      client.supportsSceneDrafts = true;
      client.answer = '';
      client.proposalForTurn = (turn) {
        final target = (turn['targets'] as List)
            .singleWhere((t) => (t['tools'] as List).isNotEmpty);
        final op = (target['tools'] as List).single;
        return {
          'id': op == creation ? draftPlan : applyPlan,
          'expires': DateTime.now()
              .add(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
          'steps': [
            {
              'target': target['ref'],
              'operation': op,
              'arguments': op == creation
                  ? {
                      for (final (i, color) in colors.indexed)
                        'color_${i + 1}': color,
                      'brightness_percent': 65,
                    }
                  : {},
              'status': 'review',
            },
          ],
        };
      };
    }

    Future<void> tap(WidgetTester t, String label) async {
      final button = find.text(label);
      expect(button, findsOneWidget);
      await t.ensureVisible(button);
      await t.tap(button);
      await t.pumpAndSettle();
    }

    Future<void> requestAndSave(
        WidgetTester t, String prompt, List<String> colors,
        {bool loseReply = false,
        bool reviewHome = false,
        bool startFromChip = false}) async {
      sceneHub(loseReply: loseReply, reviewHome: reviewHome);
      agentPalette(colors);
      await open(t, initialRoomId: 'a');
      if (startFromChip) {
        await tap(t, 'Make a scene');
        expect(find.text('What colors or mood would you like for the scene?'),
            findsOneWidget);
      }
      await send(t, prompt);
      final turn = client.calls.singleWhere((c) => c.$1 == 'turn').$2;
      expect(turn['messages'].last['text'], prompt);
      expect(turn['selected'], isNull);
      final offered = turn['targets'] as List;
      expect(offered, hasLength(1));
      expect(offered.single['ref'], client.reference('d', 'new-scene'));
      expect(offered.single['tools'], [creation]);
      expect(calls.where((c) => c.$1 == 'explain_room_output'), isEmpty);
      expect(calls.where((c) => c.$1.startsWith('apply_')), isEmpty);
      final proposal = calls.singleWhere((c) => c.$1 == 'plan_scene_edit').$2;
      expect(proposal['scene_id'], sceneId);
      expect(draft['id'], sceneId);
      expect(draft['extensions']['whole_home'], true);
      final palette = draft['light']['palette'] as List;
      expect(palette, hasLength(colors.length));
      for (final (i, color) in colors.indexed) {
        final rgb = int.parse(color.substring(1), radix: 16);
        expect(palette[i]['color'], {
          'kind': 'rgb',
          'rgb': {'r': rgb >> 16, 'g': (rgb >> 8) & 255, 'b': rgb & 255},
        });
        expect(palette[i]['brightness'], 65);
      }
      expect(find.textContaining('65% brightness'), findsOneWidget);
      await tap(t, 'Save scene');
      expect(calls.singleWhere((c) => c.$1 == 'apply_scene_edit').$2,
          {'confirmed': true, 'plan_id': saveHandle});
      expect(calls.where((c) => c.$1 == 'plan_home_scene_edit'), isEmpty);
      expect(find.text('Use across the home'), findsNothing);
    }

    testWidgets(
        'a whole-home clarification creates a scene for the original mood',
        (t) async {
      sceneHub();
      client.supportsRoomLookup = true;
      client.roomQuery = '';
      agentPalette(holidayColors);
      await open(t);

      await send(t, 'Set a Christmas vibe');
      final first = client.calls.singleWhere((c) => c.$1 == 'turn').$2;
      expect(first['room_lookup'], true);
      expect(find.textContaining('Which room'), findsOneWidget);
      expect(calls.where((c) => c.$1 == 'plan_scene_edit'), isEmpty);

      await send(t, 'the whole home');
      final turns = client.calls.where((c) => c.$1 == 'turn').toList();
      expect(turns, hasLength(2));
      final design = turns.last.$2;
      expect(design['turn'], isNot(first['turn']));
      expect(design['room_lookup'], isNot(true));
      expect(design['selected'], isNull);
      final messages = (design['messages'] as List)
          .where((m) => m['role'] == 'user')
          .map((m) => m['text'])
          .join(' ')
          .toLowerCase();
      expect(messages, contains('christmas vibe'));
      expect(messages, matches(RegExp(r'whole[- ]home')));
      expect(design['targets'], [
        {
          'ref': client.reference('d', 'new-scene'),
          'included': true,
          'tools': [creation]
        }
      ]);
      expect(find.text('Save scene'), findsOneWidget);
      expect(calls.where((c) => c.$1 == 'plan_scene_edit'), hasLength(1));
      expect(
          calls.every((c) =>
              c.$1 == 'read_automation_settings' || c.$1 == 'plan_scene_edit'),
          isTrue);
    });

    for (final (prompt, colors, decision, result, statusLabel) in [
      (xmas, holidayColors, null, 'queued', 'Hub queued the change'),
      (aurora, auroraColors, 'queued', 'queued', 'Hub queued the change'),
      (
        'Soft violet and teal at twilight',
        auroraColors,
        'partially_applied',
        'partial',
        'Configuration changed · some lights unresolved'
      ),
      (
        'Use my firework palette',
        holidayColors,
        'declined',
        'rejected',
        'Hub rejected'
      ),
    ]) {
      testWidgets(
          '$prompt saves the generated palette before a separate home review ($result)',
          (t) async {
        await requestAndSave(t, prompt, colors,
            reviewHome: decision != null,
            startFromChip: prompt != xmas && prompt != aurora);
        await tap(t, 'Check outcome');
        expect(find.text('Use across the home'), findsNothing);
        ownerApproved = true;
        saved = draft;
        await tap(t, 'Check outcome');
        expect(calls.lastWhere((c) => c.$1 == 'read_plan_outcome').$2,
            {'plan_id': saveHandle});
        expect(client.calls.lastWhere((c) => c.$1 == 'receipt').$2, {
          'plan': draftPlan,
          'index': 0,
          'receipt': saveHandle,
          'outcome': 'verified',
        });
        await tap(t, 'Use across the home');
        final turn = client.calls.lastWhere((c) => c.$1 == 'turn').$2;
        final sceneRef = client.reference('c', sceneId);
        expect(turn['messages'].last['text'],
            'Apply $sceneRef to the whole home.');
        expect(calls.singleWhere((c) => c.$1 == 'plan_home_scene_edit').$2,
            {'scene_id': sceneId, 'target_mode': 'rooms'});
        expect(calls.where((c) => c.$1 == 'apply_home_scene_edit'), isEmpty);
        await tap(t, 'Apply reviewed steps');
        expect(calls.singleWhere((c) => c.$1 == 'apply_home_scene_edit').$2,
            {'plan_id': homeHandle, 'confirmed': true});
        if (decision != null) {
          expect(find.text('Awaiting hub owner'), findsOneWidget);
          await tap(t, 'Check outcome');
          expect(find.text('Awaiting hub owner'), findsOneWidget);
          homeDecision = decision;
          await tap(t, 'Check outcome');
          expect(calls.lastWhere((c) => c.$1 == 'read_plan_outcome').$2,
              {'plan_id': homeHandle});
          expect(client.calls.lastWhere((c) => c.$1 == 'receipt').$2, {
            'plan': applyPlan,
            'index': 0,
            'receipt': homeHandle,
            'outcome': result,
          });
          expect(calls.where((c) => c.$1 == 'apply_home_scene_edit'),
              hasLength(1));
        }
        expect(
            client.calls
                .where((c) => c.$1 == 'receipt')
                .map((c) => c.$2['outcome']),
            [
              'awaiting_owner',
              'verified',
              if (decision != null) 'awaiting_owner',
              result
            ]);
        expect(
            find.descendant(
                of: find.byType(AssistantReviewCard),
                matching: find.text(statusLabel)),
            findsOneWidget);
        expect(calls.where((c) => c.$1 == 'adjust_room_brightness'), isEmpty);
      });
    }

    testWidgets(
        'a scene request naming a room keeps the room as its only target',
        (t) async {
      sceneHub();
      client.supportsSceneDrafts = true;
      await open(t, initialRoomId: 'a');
      await send(t, 'Make a sunset scene in Dining');
      final turn = client.calls.singleWhere((c) => c.$1 == 'turn').$2;
      final offered = (turn['targets'] as List)
          .where((t) => (t['tools'] as List).isNotEmpty);
      final dining = client.reference('r', 'b');
      expect(turn['selected'], dining);
      expect(offered.single['ref'], dining);
      expect(offered.single['tools'], ['adjust_room_brightness']);
      expect(calls.where((c) => c.$1 == 'plan_scene_edit'), isEmpty);
    });

    testWidgets(
        'an owner save receipt cannot apply a palette subsequently edited on the hub',
        (t) async {
      await requestAndSave(t, aurora, auroraColors);
      ownerApproved = true;
      saved = {
        ...draft,
        'light': {'palette': []}
      };
      await tap(t, 'Check outcome');
      expect(find.text('Use across the home'), findsNothing);
      expect(calls.where((c) => c.$1 == 'plan_home_scene_edit'), isEmpty);
    });

    testWidgets(
        'a lost save reply recovers the saved scene without repeating the write',
        (t) async {
      await requestAndSave(t, aurora, auroraColors, loseReply: true);
      expect(client.calls.singleWhere((c) => c.$1 == 'receipt').$2['outcome'],
          'uncertain');
      await tap(t, 'Check outcome');
      expect(find.text('Use across the home'), findsOneWidget);
      expect(calls.where((c) => c.$1 == 'apply_scene_edit'), hasLength(1));
      expect(calls.where((c) => c.$1 == 'apply_home_scene_edit'), isEmpty);
    });

    for (final oldHub in [true, false]) {
      testWidgets(
          'a whole-home theme with an older ${oldHub ? 'hub' : 'agent'} keeps the selected room untouched',
          (t) async {
        sceneHub(catalog: oldHub ? ops.difference({'apply_scene_edit'}) : ops);
        client.supportsSceneDrafts = oldHub;
        await open(t, initialRoomId: 'a');
        await send(t, xmas);
        expect(client.calls.where((c) => c.$1 == 'turn'), isEmpty);
        expect(find.textContaining('Scene creation is unavailable'),
            findsOneWidget);
        expect(find.text('Save scene'), findsNothing);
        expect(
            calls.where((c) =>
                c.$1 == 'explain_room_output' || c.$1.startsWith('apply_')),
            isEmpty);
      });
    }
  });

  group('room tuning surface', () {
    const fixtureRef = 'r_0123456789abcdef01234567';
    const surfaceId = 'tuning-11111111-1111-4111-8111-111111111111';
    // The contract's shared fixture, exactly as the Worker expands it.
    List<Map<String, dynamic>> fixture() => [
          {
            'version': '1.0',
            'createSurface': {
              'surfaceId': surfaceId,
              'catalogId': 'https://rhythm.lighting/a2ui/catalog/v1.json'
            }
          },
          {
            'version': '1.0',
            'updateComponents': {
              'surfaceId': surfaceId,
              'components': [
                {
                  'id': 'root',
                  'component': 'RoomTuning',
                  'target': fixtureRef,
                  'setting': 'minimum_brightness',
                  'suggested': 40,
                  'roomName': {'@path': '/household/room_name'},
                  'value': {'@path': '/household/value'},
                  'current': {'@path': '/household/current'},
                  'minimum': {'@path': '/household/minimum'},
                  'maximum': {'@path': '/household/maximum'},
                  'onReview': {
                    'event': {'name': 'review_room_tuning'}
                  }
                }
              ]
            }
          }
        ];
    late CustomerAction explain;
    late CustomerAction applied;
    setUp(() {
      client.fixedRefs['r/a'] = fixtureRef;
      client.supportsSurfaces = true;
      client.a2ui = fixture();
      explain = {
        'room_id': 'a',
        'state': 'active',
        'adaptation_enabled': true,
        'minimum_brightness': 20,
        'maximum_brightness': 100,
        'has_evening_brightness_ramp': true,
        'profile_id': 'rhythm',
        'light_readback': []
      };
      applied = {
        'status': 'applied',
        'operation': 'apply_room_tuning',
        'plan_id': 'hub-plan',
        'server_instance_id': 'fixture',
        'server_acknowledged': true,
        'canonical_readback_verified': true
      };
      hub =
          LightingChatHub(rooms, {'adjust_room_brightness'}, (op, args) async {
        calls.add((op, args));
        return switch (op) {
          'explain_room_output' => explain,
          'plan_room_tuning' => {
              'plan_id': 'hub-plan',
              'operation': 'apply_room_tuning',
              'server_instance_id': 'fixture',
              'room_id': args['room_id'],
              'affected_rooms': [
                {'room_id': 'a', 'name': 'Kitchen'}
              ],
              'samples': [
                {
                  'before': {'hour': 17.5, 'brightness': 35},
                  'after': {'hour': 17.5, 'brightness': 45}
                },
                {
                  'before': {'hour': 19.5, 'brightness': 20},
                  'after': {'hour': 19.5, 'brightness': 41}
                }
              ],
              'requires_confirmation': true,
              'apply_arguments': {'plan_id': 'hub-plan'}
            },
          'apply_room_tuning' => applied,
          'read_plan_outcome' => applied,
          _ => {}
        };
      }, () {}, catalog: {
        'explain_room_output',
        'adjust_room_brightness',
        'plan_room_tuning',
        'apply_room_tuning'
      });
    });
    Finder slider() => find.byType(Slider);
    testWidgets('a new turn retires the old slider and its action', (t) async {
      await open(t, initialRoomId: 'a');
      await send(t, 'Keep the Kitchen brighter after dusk');
      expect(slider(), findsOneWidget);
      client.a2ui = null;
      await send(t, 'How bright is it now?');
      expect(slider(), findsNothing);
      expect(find.text('Review change'), findsNothing);
      expect(find.text('Keep the Kitchen brighter after dusk'), findsOneWidget);
      client.a2ui = fixture();
      await send(t, 'Try a different brightness');
      expect(slider(), findsOneWidget);
      expect(client.calls.where((call) => call.$1 == 'propose'), isEmpty);
    });
    // ListView children are laid out lazily, so ensureVisible stops at the
    // estimated end of a long conversation.
    Future<void> reveal(WidgetTester t, Finder target) async {
      await t.dragUntilVisible(
          target, find.byType(ListView), const Offset(0, -120));
      await t.pumpAndSettle();
    }

    testWidgets('the shared fixture renders with values seeded from the hub',
        (t) async {
      await open(t, initialRoomId: 'a');
      await send(t, 'Keep the Kitchen brighter after dusk');
      final turn = client.calls.singleWhere((c) => c.$1 == 'turn').$2;
      expect(turn['surfaces'], isTrue);
      expect(turn.toString(), isNot(contains('Kitchen')));
      expect(slider(), findsOneWidget);
      expect(find.text('Dimmest brightness'), findsOneWidget);
      expect(find.text('Now 20%'), findsOneWidget);
      expect(find.text('New 40%'), findsOneWidget);
      final s = t.widget<Slider>(slider());
      expect((s.min, s.max, s.value, s.divisions), (1.0, 100.0, 40.0, 99));
      expect(calls.where((c) => c.$1 == 'explain_room_output'), isNotEmpty);
      expect(
          t
              .widget<FilledButton>(
                  find.widgetWithText(FilledButton, 'Review change'))
              .onPressed,
          isNotNull);
    });

    testWidgets(
        'moving the slider and tapping Review change proposes the validated step and shows the native review',
        (t) async {
      await open(t, initialRoomId: 'a');
      await send(t, 'Keep the Kitchen brighter after dusk');
      await t.ensureVisible(slider());
      await t.drag(slider(), const Offset(80, 0));
      await t.pumpAndSettle();
      final chosen = t.widget<Slider>(slider()).value;
      expect(chosen, isNot(40.0));
      final review = find.widgetWithText(FilledButton, 'Review change');
      await t.ensureVisible(review);
      await t.tap(review);
      await t.pumpAndSettle();
      final propose = client.calls.singleWhere((c) => c.$1 == 'propose').$2;
      expect(propose['step'], {
        'target': fixtureRef,
        'operation': 'plan_room_tuning',
        'arguments': {'setting': 'minimum_brightness', 'value': chosen.round()}
      });
      expect(propose['step']['arguments']['value'], isA<int>());
      expect(calls.singleWhere((c) => c.$1 == 'plan_room_tuning').$2, {
        'room_id': 'a',
        'setting': 'minimum_brightness',
        'value': chosen.round()
      });
      final card = find.byType(AssistantReviewCard).last;
      expect(
          find.descendant(
              of: card,
              matching: find.text('Dimmest brightness ${chosen.round()}%')),
          findsOneWidget);
      expect(find.textContaining('At sunset (5:30 pm): 35% now, 45% after'),
          findsOneWidget);
      expect(review, findsNothing);
      expect(slider(), findsNothing);
      final apply = find.text('Apply reviewed steps');
      await reveal(t, apply);
      await t.tap(apply);
      await t.pumpAndSettle();
      expect(review, findsNothing);
      expect(slider(), findsNothing);
      expect(calls.singleWhere((c) => c.$1 == 'apply_room_tuning').$2,
          {'plan_id': 'hub-plan', 'confirmed': true});
      expect(client.calls.singleWhere((c) => c.$1 == 'receipt').$2['outcome'],
          'verified');
    });

    testWidgets(
        'an apply that waits for the owner is recorded and settled by Check outcome',
        (t) async {
      await open(t, initialRoomId: 'a');
      await send(t, 'Keep the Kitchen brighter after dusk');
      final review = find.widgetWithText(FilledButton, 'Review change');
      await t.ensureVisible(review);
      await t.tap(review);
      await t.pumpAndSettle();
      final outcome = applied;
      applied = {
        'status': 'awaiting_owner_approval',
        'plan_id': 'hub-plan',
        'expires_at_epoch_ms': 1
      };
      final apply = find.text('Apply reviewed steps');
      await reveal(t, apply);
      await t.tap(apply);
      await t.pumpAndSettle();
      final receipt = client.calls.lastWhere((c) => c.$1 == 'receipt').$2;
      expect((receipt['outcome'], receipt['receipt']),
          ('awaiting_owner', 'hub-plan'));
      applied = outcome;
      final check = find.text('Check outcome');
      await reveal(t, check);
      await t.tap(check);
      await t.pumpAndSettle();
      expect(calls.last.$1, 'read_plan_outcome');
      expect(client.calls.lastWhere((c) => c.$1 == 'receipt').$2['outcome'],
          'verified');
    });

    for (final (name, payload) in [
      (
        'a setting outside the catalog',
        () => fixture()
          ..[1]['updateComponents']['components'][0]['setting'] =
              'maximum_brightness'
      ),
      (
        'an updateDataModel message',
        () => [
              ...fixture(),
              {
                'version': '1.0',
                'updateDataModel': {
                  'surfaceId': surfaceId,
                  'path': '/household',
                  'value': {'current': 99}
                }
              }
            ]
      ),
      (
        'an unknown room',
        () => fixture()
          ..[1]['updateComponents']['components'][0]['target'] =
              'r_ffffffffffffffffffffffff'
      ),
    ]) {
      testWidgets('$name is rejected with a plain note', (t) async {
        client.a2ui = payload();
        await open(t, initialRoomId: 'a');
        await send(t, 'Keep the Kitchen brighter after dusk');
        expect(slider(), findsNothing);
        expect(find.textContaining('couldn’t be shown'), findsOneWidget);
        expect(calls.where((c) => c.$1 == 'plan_room_tuning'), isEmpty);
      });
    }

    testWidgets('a room that is not adapting gets a note instead of a slider',
        (t) async {
      explain = {...explain, 'state': 'mood'};
      await open(t, initialRoomId: 'a');
      await send(t, 'Keep the Kitchen brighter after dusk');
      expect(slider(), findsNothing);
      expect(find.textContaining('isn’t following its daily lighting'),
          findsOneWidget);
    });

    testWidgets('nothing is requested or rendered without Worker support',
        (t) async {
      client.supportsSurfaces = false;
      await open(t, initialRoomId: 'a');
      await send(t, 'Keep the Kitchen brighter after dusk');
      final turn = client.calls.singleWhere((c) => c.$1 == 'turn').$2;
      expect(turn.containsKey('surfaces'), isFalse);
      expect(slider(), findsNothing);
      expect(find.textContaining('couldn’t be shown'), findsNothing);
    });
  });

  testWidgets(
      'a document proposal binds this room and displays the simulated day before one confirmed apply',
      (t) async {
    const op = 'plan_room_profile_override',
        apply = 'apply_room_profile_override';
    final contract = RhythmAssistantContract.fromJson({
      'operations': [
        {
          'id': op,
          'tier': 'read',
          'description': 'Review one room profile.',
          'guidance_topics': ['day-curve'],
          'input_schema': {
            'type': 'object',
            'required': ['room_id', 'profile_id', 'profile_override'],
            'properties': {
              'room_id': {'type': 'string'},
              'profile_id': {'type': 'string'},
              'profile_override': {'type': 'object'}
            }
          }
        },
        {'id': apply, 'tier': 'persistent_change'},
      ],
      'guidance_topics': [
        {
          'id': 'day-curve',
          'title': 'Day curve',
          'text': 'Compare the same local hours.'
        }
      ],
    });
    final comparison = {
      'samples': [
        for (final hour in [0, 18, 23])
          {
            'hour': hour,
            'before': {'brightness': 20, 'kelvin': 2700},
            'after': {'brightness': 45, 'kelvin': 2700}
          }
      ]
    };
    client.supportsDocumentPlans = true;
    hub = LightingChatHub([rooms.first], {}, (id, args) async {
      calls.add((id, args));
      return switch (id) {
        'explain_room_output' => {
            'room_id': 'a',
            'profile_id': 'private-profile',
            'minimum_brightness': 20
          },
        op => {
            'room_id': 'a',
            'server_instance_id': 'fixture',
            'plan_id': 'this-review',
            'operation': apply,
            'apply_arguments': {'plan_id': 'this-review'},
            'day_comparison': comparison
          },
        apply => {
            'plan_id': 'this-review',
            'server_instance_id': 'fixture',
            'operation': apply,
            'status': 'applied',
            'after': {'min_brightness': 45}
          },
        _ => throw StateError(id)
      };
    }, () {}, contract: contract, catalog: {op, apply});
    client.proposalForTurn = (turn) => {
          'id': 'p',
          'expires': DateTime.now()
              .add(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
          'steps': [
            {
              'target': turn['targets'][0]['ref'],
              'operation': op,
              'arguments': {
                'profile_override': {'min_brightness': 45}
              },
              'status': 'review'
            }
          ],
        };
    await open(t);
    await send(t, 'Keep Kitchen brighter after dusk');
    final turn = client.calls.singleWhere((c) => c.$1 == 'turn').$2;
    expect(turn['contract']['operations'][0]['input_schema']['properties'].keys,
        ['profile_override']);
    expect(turn['contract']['guidance_topics'][0]['id'], 'day-curve');
    expect(turn['targets'][0].containsKey('configuration'), false);
    expect(turn.toString(), isNot(contains('private-profile')));
    expect(calls.where((c) => c.$1 == op).single.$2, {
      'room_id': 'a',
      'profile_id': 'private-profile',
      'profile_override': {'min_brightness': 45}
    });
    expect(calls.any((c) => c.$1 == apply), false);
    expect(find.text('Simulated day'), findsOneWidget);
    final button = find.text('Apply reviewed steps');
    await t.ensureVisible(button);
    await t.tap(button);
    await t.pumpAndSettle();
    expect(calls.where((c) => c.$1 == apply).single.$2,
        {'plan_id': 'this-review', 'confirmed': true});
  });

  testWidgets(
      'a resident can stop sharing saved settings and prior replies in this chat',
      (t) async {
    client.supportsFullConfiguration = true;
    client.answer = 'Your lamp currently uses the Late Movie setting.';
    hub = LightingChatHub([rooms.first], {'adjust_room_warmth'},
        (op, args) async {
      if (op == 'explain_room_output') {
        return {
          'room_id': rooms.first.id,
          'state': 'active',
          'profile_id': 'private-profile-id'
        };
      }
      throw StateError('Optional setting is unavailable on this hub');
    }, () {}, catalog: {
      'adjust_room_warmth',
      'read_profile_curve',
      'read_lighting_state'
    });
    await open(t);
    await send(t, 'Explain Kitchen.');
    final shared = client.calls.lastWhere((c) => c.$1 == 'turn').$2;
    expect(shared['targets'][0]['name'], 'Kitchen');
    expect(shared['targets'][0]['configuration']['documents']['room']['state'],
        'active');
    expect(shared.toString(), isNot(contains('private-profile-id')));
    await t.tap(find.byTooltip('More options'));
    await t.pumpAndSettle();
    await t.tap(find.text('Stop sharing lighting settings'));
    await t.pumpAndSettle();
    await send(t, 'Explain Kitchen again.');
    final limited = client.calls.lastWhere((c) => c.$1 == 'turn').$2;
    expect(limited['targets'][0], isNot(contains('name')));
    expect(limited['targets'][0], isNot(contains('configuration')));
    expect(limited.toString(), isNot(contains('Late Movie')));
    expect(limited.toString(), isNot(contains('Kitchen')));
  });

  testWidgets(
      'room explanation card renders hub reasons locally and an unoffered outcome is ignored',
      (t) async {
    client.supportsOutcomeControls = true;
    final ref = client.reference('r', 'a');
    client.outcome = {'component': 'explain_room', 'target': ref};
    hub = LightingChatHub(
        [rooms.first],
        {'adjust_room_warmth'},
        (id, args) async => {
              'room_id': 'a',
              'state': 'active',
              'light_readback': [
                {
                  'light_id': 'desk',
                  'control_scope': 'ha_selected',
                  'adaptation_enabled': false
                },
                {
                  'light_id': 'floor',
                  'control_scope': 'ha_selected',
                  'adaptation_enabled': true
                },
              ],
              'explanation': {
                'output_rule': 'active_profile',
                'automation_suppressed_by': ['room_disabled']
              },
            },
        () {},
        nodes: const [
          RhythmTopologyNode(
              id: 'desk', name: 'Desk lamp', kind: RhythmNodeKind.lightDevice),
          RhythmTopologyNode(
              id: 'floor',
              name: 'Floor lamp',
              kind: RhythmNodeKind.lightDevice),
        ]);
    await open(t);
    await send(t, 'Why are the kitchen lights off?');
    expect(client.calls.lastWhere((c) => c.$1 == 'turn').$2['outcomes'], true);
    expect(find.text('Automation is paused by room disabled.'), findsOneWidget);
    expect(find.text('Desk lamp · Adaptation paused'), findsOneWidget);
    expect(find.text('Floor lamp · Adapting'), findsOneWidget);
    expect(client.calls.lastWhere((c) => c.$1 == 'turn').$2.toString(),
        isNot(contains('Desk lamp')));
    client.outcome = {
      'component': 'try_now',
      'target': client.reference('r', 'missing')
    };
    await send(t, 'Show another room');
    expect(find.text('One hour earlier'), findsNothing);
    expect(find.text('Desk lamp · Adaptation paused'), findsNothing);
  });

  group('change history', () {
    const apply = 'apply_room_time_offset';
    late CustomerAction review;
    void historyHub(
        {Set<String> catalog = const {
          'read_change_history',
          'plan_revert_change',
          apply
        }}) {
      review = {
        'plan_id': 'undo-plan',
        'reverts_change_id': 'change-1',
        'server_instance_id': 'fixture',
        'operation': apply,
        'apply_arguments': {'plan_id': 'undo-plan'},
        'before_offset_minutes': 45,
        'after_offset_minutes': 0
      };
      hub =
          LightingChatHub(rooms, {'adjust_room_brightness'}, (op, args) async {
        calls.add((op, args));
        return switch (op) {
          'read_change_history' => {
              'changes': [
                {
                  'change_id': 'change-1',
                  'operation': apply,
                  'room_id': 'a',
                  'can_revert': true
                }
              ]
            },
          'plan_revert_change' => review,
          apply => {
              'plan_id': 'undo-plan',
              'server_instance_id': 'fixture',
              'operation': apply,
              'status': 'applied'
            },
          _ => throw StateError(op)
        };
      }, () {}, catalog: catalog);
    }

    Future<void> reviewUndo(WidgetTester t) async {
      await open(t);
      await t.tap(find.byTooltip('More options'));
      await t.pumpAndSettle();
      await t.tap(find.text('Change history'));
      await t.pumpAndSettle();
      expect(find.text('Room time offset'), findsOneWidget);
      await t.tap(find.text('Review undo'));
      await t.pumpAndSettle();
    }

    testWidgets(
        'an undo is reviewed in plain words before one confirmed restoration',
        (t) async {
      historyHub();
      await reviewUndo(t);
      expect(
          find.text(
              'Puts Kitchen back to how it was before “Room time offset”.'),
          findsOneWidget);
      final json = find.byWidgetPredicate((w) =>
          w is SelectableText &&
          (w.data?.contains('"before_offset_minutes": 45') ?? false));
      expect(json, findsNothing);
      // Lift the review above the composer before expanding it.
      await t.drag(find.byType(ListView), const Offset(0, -300));
      await t.pumpAndSettle();
      await t.tap(find.text('Review exact changes'));
      await t.pumpAndSettle();
      expect(json, findsOneWidget);
      await t.drag(find.byType(ListView), const Offset(0, -300));
      await t.pumpAndSettle();
      await t.tap(find.text('Apply restoration'));
      await t.pumpAndSettle();
      expect(calls.where((c) => c.$1 == apply).single.$2,
          {'plan_id': 'undo-plan', 'confirmed': true});
      expect(
          find.text('The hub restored the previous settings.'), findsOneWidget);
    });

    for (final (key, value) in [
      ('reverts_change_id', 'change-2'),
      ('server_instance_id', 'another-hub')
    ]) {
      testWidgets('a revert review with a different $key is rejected',
          (t) async {
        historyHub();
        review[key] = value;
        await reviewUndo(t);
        expect(calls.where((c) => c.$1 == 'plan_revert_change'), hasLength(1));
        expect(find.text('Restore previous settings'), findsNothing);
        expect(find.text('Apply restoration'), findsNothing);
        expect(calls.where((c) => c.$1 == apply), isEmpty);
      });
    }

    testWidgets('change history is not offered without hub support', (t) async {
      historyHub(catalog: {'read_change_history', apply});
      await open(t);
      await t.tap(find.byTooltip('More options'));
      await t.pumpAndSettle();
      expect(find.text('Refresh progress'), findsOneWidget);
      expect(find.text('Change history'), findsNothing);
    });
  });

  test('invalid hour order cannot create a misleading comparison', () async {
    final point = {'brightness': 40, 'kelvin': 2700};
    await expectLater(
        daySamples({
          'samples': [
            for (final hour in [12, 6])
              {'hour': hour, 'before': point, 'after': point}
          ]
        }),
        throwsFormatException);
    await expectLater(
        daySamples({
          'samples': [
            {'hour': 0, 'before': point, 'after': point}
          ]
        }),
        throwsFormatException);
  });
  test(
      'the normalized JPEG contains pixels without source comments or GPS metadata',
      () {
    final source = image.Image(width: 12, height: 8);
    source.exif.imageIfd.imageDescription = 'private fixture label';
    source.exif.gpsIfd[1] = 'N';
    final output = normalizeLightingPhoto(image.encodeJpg(source));
    final result = image.decodeJpg(output)!;
    expect(result.width, 12);
    expect(result.height, 8);
    expect(result.exif.gpsIfd.isEmpty, isTrue);
    expect(
        String.fromCharCodes(output), isNot(contains('private fixture label')));
  });
}

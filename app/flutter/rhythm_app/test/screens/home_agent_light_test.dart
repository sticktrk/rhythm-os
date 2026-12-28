import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rhythm_app/genui/room_tuning.dart';
import 'package:rhythm_app/screens/hubs/home_agent_chat.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';

import 'home_agent_chat_test.dart' show TestAgent;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadAssistantControlCatalog);
  const plan = 'plan_node_preferences_edit',
      apply = 'apply_node_preferences_edit';
  const request =
      'There are three lights in the guest bathroom. Can one of them always stay white?';
  const rooms = [
    RhythmTopologyNode(id: 'other', name: 'Guest', kind: RhythmNodeKind.room),
    RhythmTopologyNode(
        id: 'bath', name: 'Guest Bath', kind: RhythmNodeKind.room)
  ];
  final nodes = [
    ...rooms,
    for (final id in ['c', 'a', 'b'])
      RhythmTopologyNode(
          id: 'fixture-$id',
          name: const {'a': 'Ceiling', 'b': 'Light', 'c': 'Vanity'}[id]!,
          kind: RhythmNodeKind.lightDevice,
          parentId: 'bath'),
    const RhythmTopologyNode(
        id: 'sensor',
        name: 'Sensor',
        kind: RhythmNodeKind.motionSensor,
        parentId: 'bath'),
    const RhythmTopologyNode(
        id: 'unrelated',
        name: 'Light',
        kind: RhythmNodeKind.lightDevice,
        parentId: 'other')
  ];
  final contract = RhythmAssistantContract.fromJson({
    'operations': [
      {
        'id': plan,
        'tier': 'read',
        'input_schema': {
          'type': 'object',
          'required': ['node_id'],
          'properties': {
            'node_id': {'type': 'string'},
            'profile_settings': {'type': 'object'}
          }
        }
      },
      {'id': apply, 'tier': 'persistent_change'}
    ]
  });
  late TestAgent agent;
  late List<(String, CustomerAction)> calls;
  late bool individual, moved;
  late String previewId;
  late int inheritedBrightness;
  const dayCurve = {'type': 'constant', 'brightness': 0.4, 'color_temp': 0.6};

  setUp(() {
    agent = TestAgent()..supportsDocumentPlans = true;
    calls = [];
    individual = true;
    moved = false;
    previewId = 'fixture-c';
    inheritedBrightness = 17;
  });
  tearDown(() => agent.close());

  Future<void> open(WidgetTester t, {bool twins = false}) async {
    final devices = [
      ...nodes,
      if (twins)
        const RhythmTopologyNode(
            id: 'fixture-d',
            name: 'Vanity',
            kind: RhythmNodeKind.lightDevice,
            parentId: 'bath'),
    ];
    final hub = LightingChatHub(rooms, {}, (op, args) async {
      calls.add((op, args));
      switch (op) {
        case 'explain_room_output':
          return {'room_id': args['room_id']};
        case 'identify_device':
          return {
            'server_acknowledged': true,
            'physical_verification': 'ask_resident'
          };
        case 'read_automation_settings':
          return {
            'modes': [
              {'mode': 'day', 'active_profile_id': 'custom-day'},
              {'mode': 'sleep', 'active_profile_id': 'sleep'}
            ]
          };
        case 'read_lighting_state':
          return {
            'nodes': [
              for (final n in devices.where((n) => n.kind.isLightDevice))
                {
                  'id': n.id,
                  'name': n.name,
                  'kind': 'light_device',
                  'parent_id': moved ? 'other' : n.parentId,
                  'light_capabilities': {
                    'individual_profile_overrides': individual,
                    'color_temperature': {
                      'min_kelvin': 2500,
                      'max_kelvin': 5500
                    }
                  },
                  'profile_settings': {
                    'profile_overrides': {
                      'custom-day': {'min_brightness': 17, 'curve': dayCurve}
                    }
                  },
                  'room_profile': {}
                }
            ]
          };
        case 'read_profile_curve':
          return {
            'config': {
              'id': args['profile_id'],
              'curve': args['profile_id'] == 'sleep'
                  ? {
                      'type': 'constant',
                      'brightness': 0.1,
                      'color_temp': 0.0,
                      'direct_color': {
                        'rgb': {'r': 150, 'g': 0, 'b': 0}
                      }
                    }
                  : {'type': 'super-gaussian'}
            }
          };
        case plan:
          return {
            'operation': apply,
            'plan_id': 'review',
            'server_instance_id': 'fixture',
            'apply_arguments': {'plan_id': 'review'},
            'affected_rooms': ['bath'],
            'before': {
              'current': {
                'node_id': previewId,
                'parent_id': 'bath',
                'local_profile_settings': {},
                'effective_profile_settings': {
                  'profile_overrides': {
                    'custom-day': {
                      'min_brightness': inheritedBrightness,
                      'curve': {...dayCurve, 'brightness': 0.4000000059604645}
                    }
                  }
                }
              }
            },
            'after': {
              'node_id': previewId,
              'local_profile_settings': args['profile_settings']
            },
          };
        case apply:
          return {
            'status': 'applied',
            'operation': apply,
            'server_instance_id': 'fixture',
            'plan_id': 'review',
            'after': {
              'node_id': previewId,
              'local_profile_settings':
                  calls.singleWhere((c) => c.$1 == plan).$2['profile_settings']
            }
          };
      }
      throw StateError('Unexpected operation $op');
    }, () {}, contract: contract, nodes: devices, catalog: {
      'identify_device',
      'read_lighting_state',
      'read_profile_curve',
      'read_automation_settings',
      plan,
      apply
    });
    await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        home: HomeAgentChat(client: agent, hub: hub, current: () => true)));
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String text) async {
    final chip = find.widgetWithText(ActionChip, text);
    final target = chip.evaluate().isEmpty ? find.text(text) : chip;
    await t.ensureVisible(target);
    await t.tap(target);
    await t.pumpAndSettle();
  }

  Future<void> send(WidgetTester t, String text) async {
    await t.enterText(find.byType(TextField), text);
    await t.pump();
    await t.tap(find.byTooltip('Send message'));
    await t.pumpAndSettle();
  }

  testWidgets('a numbered reply reviews one light in the longer room name',
      (t) async {
    await open(t);
    await send(t, request);
    expect(find.text('Which light in Guest Bath?'), findsOneWidget);
    expect(find.byType(ActionChip), findsNWidgets(3));
    await send(t, 'Light # 3');
    expect(find.byType(ActionChip), findsNothing);
    expect(find.text('Fixed white · 3500 K'), findsOneWidget);
    expect(calls.where((c) => c.$1 == plan), isEmpty);
    t.widget<Slider>(find.byType(Slider)).onChanged!(4200);
    await t.pumpAndSettle();
    await tap(t, 'Review change');
    expect(find.byType(Slider), findsNothing);
    final proposal = agent.calls.singleWhere((c) => c.$1 == 'propose').$2;
    expect(proposal['step']['target'], agent.reference('l', 'fixture-c'));
    expect(jsonEncode(proposal),
        isNot(matches('fixture-|custom-day|Guest Bath|min_brightness')));
    expect(calls.singleWhere((c) => c.$1 == plan).$2, {
      'node_id': 'fixture-c',
      'profile_settings': {
        'profile_overrides': {
          'custom-day': {
            'min_color_temp': 4200,
            'max_color_temp': 4200,
            'min_brightness': 17,
            'curve': dayCurve
          },
          'sleep': {
            'min_color_temp': 4200,
            'max_color_temp': 4200,
            'curve': {'type': 'constant', 'brightness': 0.1, 'color_temp': 0.0}
          }
        }
      }
    });
    expect(calls.where((c) => c.$1 == apply), isEmpty);
    expect(find.text('Fixed white · 4200 K'), findsOneWidget);
    await tap(t, 'Apply reviewed steps');
    expect(calls.singleWhere((c) => c.$1 == apply).$2,
        {'plan_id': 'review', 'confirmed': true});
    expect(find.text('Configuration verified'), findsOneWidget);
    await send(t, 'Thanks');
    expect(find.text('Fixed white · 4200 K'), findsNothing);
    expect(
        find.textContaining(
            'Vanity · Fixed white · 4200 K · Configuration verified'),
        findsOneWidget);
    expect(find.text('Light # 3'), findsOneWidget);
    final turn = agent.calls.lastWhere((c) => c.$1 == 'turn').$2;
    expect(turn['selected'], agent.reference('l', 'fixture-c'));
    expect(jsonEncode(turn['messages']),
        contains(agent.reference('l', 'fixture-c')));
  });

  testWidgets('the assistant can ask for a light without a local phrase match',
      (t) async {
    agent
      ..supportsLightChoices = true
      ..supportsOutcomeControls = true
      ..outcome = {
        'component': 'choose_light',
        'target': agent.reference('r', 'bath')
      };
    await open(t);
    await send(t, 'Can a fixture in Guest Bath stay white?');
    expect(find.widgetWithText(ActionChip, 'Vanity'), findsOneWidget);
    await tap(t, 'Vanity');
    expect(find.byType(Slider), findsOneWidget);
    expect(calls.where((c) => c.$1 == plan), isEmpty);
  });

  testWidgets('matching names allow a deliberate flash before selection',
      (t) async {
    await open(t, twins: true);
    await send(t, request);
    await send(t, 'Vanity');
    expect(find.byType(Slider), findsNothing);
    expect(calls.where((c) => c.$1 == 'identify_device'), isEmpty);
    await t.tap(find.text('Flash light').last);
    await t.pumpAndSettle();
    expect(calls.singleWhere((c) => c.$1 == 'identify_device').$2,
        {'device_id': 'fixture-d'});
    expect(find.byIcon(Icons.check_circle), findsOneWidget);
    await t.tap(find.widgetWithText(ActionChip, 'Vanity').last);
    await t.pumpAndSettle();
    await tap(t, 'Review change');
    expect(calls.singleWhere((c) => c.$1 == plan).$2['node_id'], 'fixture-d');
    expect(calls.where((c) => c.$1 == apply), isEmpty);
  });

  testWidgets('generated choices contain only real bulbs from the named room',
      (t) async {
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    Future<void> capture(String name) async {
      final directory = Platform.environment['RHYTHM_ASSISTANT_SCREENSHOT_DIR'];
      if (directory == null || directory.isEmpty) return;
      await expectLater(
          find.byType(Overlay), matchesGoldenFile('$directory/$name.png'));
    }

    final room = agent.reference('r', 'bath');
    agent
      ..supportsLightChoices = true
      ..supportsOutcomeControls = true
      ..answer = 'Which light?'
      ..outcome = {'component': 'choose_light', 'target': room};
    await open(t);
    await send(t,
        'I have 3 lights in the guest bathroom and want one of them to always be white light instead of the normal cycle.');
    final turn = agent.calls.singleWhere((c) => c.$1 == 'turn').$2;
    expect(turn['light_choices'], true);
    expect(turn['targets'], [
      {'ref': room, 'included': true, 'tools': []}
    ]);
    expect(jsonEncode(turn), isNot(matches('fixture-|bath|ambiguous target')));
    expect(find.textContaining('Which light'), findsOneWidget);
    expect(find.textContaining('Which room'), findsNothing);
    expect(find.byType(ActionChip), findsNWidgets(3));
    for (final name in ['Ceiling', 'Light', 'Vanity']) {
      expect(find.widgetWithText(ActionChip, name), findsOneWidget);
    }
    await capture('light-picker');
    await tap(t, 'Vanity');
    expect(find.byType(ActionChip), findsNothing);
    expect(find.byType(Slider), findsOneWidget);
    expect(find.textContaining('Light #'), findsNothing);
    await capture('white-temperature');
    await tap(t, 'Review change');
    await capture('light-review');
    expect(calls.singleWhere((c) => c.$1 == plan).$2['node_id'], 'fixture-c');
    expect(calls.where((c) => c.$1 == apply), isEmpty);
  });

  testWidgets('a changed inherited setting stops review', (t) async {
    await open(t);
    await send(t, request);
    await tap(t, 'Vanity');
    inheritedBrightness = 26;
    await tap(t, 'Review change');
    expect(find.textContaining('different light'), findsOneWidget);
    expect(agent.calls.where((c) => c.$1 == 'prepare'), isEmpty);
  });

  testWidgets('a named bulb opens its temperature control directly', (t) async {
    await open(t);
    await send(t, 'Keep Vanity in Guest Bath white at 4100 K');
    expect(find.text('Fixed white · 4100 K'), findsOneWidget);
    expect(find.byType(ActionChip), findsNothing);
    await tap(t, 'Review change');
    expect(calls.singleWhere((c) => c.$1 == plan).$2['node_id'], 'fixture-c');
    expect(calls.where((c) => c.$1 == apply), isEmpty);
  });

  testWidgets('a different bulb in the receipt cannot verify a change',
      (t) async {
    await open(t);
    await send(t, request);
    await tap(t, 'Vanity');
    await tap(t, 'Review change');
    previewId = 'fixture-a';
    await tap(t, 'Apply reviewed steps');
    expect(agent.calls.singleWhere((c) => c.$1 == 'receipt').$2['outcome'],
        'uncertain');
  });

  testWidgets(
      'room and light chips resume the request and reject an invalid index',
      (t) async {
    await open(t);
    await send(t, 'Keep one lamp white');
    await tap(t, 'Guest Bath');
    await send(t, 'Light #4');
    expect(find.byType(ActionChip), findsNWidgets(3));
    await tap(t, 'Vanity');
    expect(find.byType(Slider), findsOneWidget);
    expect(calls.where((c) => c.$1 == plan), isEmpty);
    moved = true;
    await tap(t, 'Review change');
    expect(find.textContaining('lights changed'), findsOneWidget);
    expect(calls.where((c) => c.$1 == plan), isEmpty);
    expect(
        t
            .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Apply reviewed steps'))
            .onPressed,
        isNull);
  });

  testWidgets('a group-only light never falls back to a room change',
      (t) async {
    individual = false;
    await open(t);
    await send(t, request);
    await tap(t, 'Ceiling');
    expect(find.textContaining('separately'), findsOneWidget);
    expect(find.byType(Slider), findsNothing);
    expect(agent.calls.map((c) => c.$1), ['status']);
    expect(calls.where((c) => c.$1 == plan), isEmpty);
  });

  testWidgets('a mismatched hub preview cannot authorize another bulb',
      (t) async {
    previewId = 'fixture-b';
    await open(t);
    await send(t, request);
    await send(t, 'the third one');
    await tap(t, 'Review change');
    expect(find.textContaining('different light'), findsOneWidget);
    expect(agent.calls.where((c) => c.$1 == 'prepare'), isEmpty);
    expect(calls.where((c) => c.$1 == apply), isEmpty);
  });
}

import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';
import 'package:rhythm_app/services/home_agent_catalog.dart';
import 'package:rhythm_app/services/home_agent_client.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final contract = RhythmAssistantContract.fromJson(jsonDecode(
    File(Platform.environment['RHYTHM_ASSISTANT_CONTRACT']!).readAsStringSync(),
  ));
  test(
      'room plans offered to the model have reviewed apply operations and phone-bound targets',
      () {
    final hub = LightingChatHub(
        [], {}, (_, __) async => throw StateError('unexpected call'), () {},
        contract: contract,
        catalog: contract.operations.map((o) => o.id).toSet());
    final plans = HomeAgentCatalog.documentOperations(hub);
    expect(plans, contains('plan_room_profile_override'));
    for (final op in plans.values) {
      expect(op.tier, RhythmAssistantTier.read);
      final schema = HomeAgentCatalog.argumentsSchema(op);
      if (op.id == 'plan_room_profile_override') {
        expect(schema['properties'], isNot(contains('room_id')));
      }
      expect(schema['properties'], isNot(contains('node_id')));
    }
  });
  test('app projects scoped model turns for the served contract', () async {
    final hub = fixtureHub(contract);
    final client = HomeAgentClient(Uri.https('example.invalid'), 'home',
        'fixture', () => null, () => true);
    client.session = 'fixture';
    final cases = <Map<String, dynamic>>[];
    for (final (documents, full) in [
      (false, false),
      (true, false),
      (true, true)
    ]) {
      client.supportsFullConfiguration = full;
      client.supportsDocumentPlans = documents;
      client.supportsOutcomeControls = documents;
      final catalog = await HomeAgentCatalog.load(hub, client);
      expect(catalog.shareConfiguration, full);
      for (final consent in documents ? [true, false] : [false]) {
        catalog.shareConfiguration = consent;
        for (final target in catalog.targets.values) {
          final ref = target.ref;
          final ctx = await catalog.context('Configure $ref', ref);
          final active = ctx.singleWhere((row) => row['ref'] == ref);
          expect(active['included'], isTrue);
          if (!consent) expect(active, isNot(contains('configuration')));
          final named = full && consent;
          expect(active.containsKey('name'), named);
          for (final excluded in ctx.where((t) => t['included'] != true)) {
            expect(excluded, isNot(contains('name')));
            expect(excluded, isNot(contains('configuration')));
          }
          if (named && target.kind == 'r') {
            final docs = active['configuration']['documents'];
            expect(active['name'], 'Kitchen');
            expect(docs['scene']['name'], 'Movie');
            expect(docs['scene']['light']['default_output']['brightness'], 15);
            expect(docs['schedule']['name'], 'Weekends');
            expect(
                docs['schedule']['transitions'][0]['trigger']['time'], '22:30');
            expect(docs['profile']['id'], client.reference('p', 'solar'));
            expect(docs['preferences']['profile_overrides'].keys.toList(),
                [client.reference('p', 'solar')]);
          }
          if (target.kind == 'r' && consent) {
            final cfg = active['configuration'];
            final profile = full ? cfg['documents']['profile'] : cfg['profile'];
            expect(profile['fade_ms'], {'mode': 'fixed', 'value': 700});
            expect(profile['motion_timeout_secs'], {
              'mode': 'scheduled',
              'breakpoints': [
                {'hour': 8, 'value': 60}
              ]
            });
            expect(profile['rhythm_interval_secs'], {'mode': 'auto'});
          }
          cases.add({
            'kind': target.kind,
            'consent': consent,
            'documents': documents,
            'full': full,
            'turn': {
              'turn': '298904c0-7272-456a-a2b6-ef17f37a5c83',
              'messages': [
                {'role': 'user', 'text': 'Configure $ref'}
              ],
              'targets': ctx,
              'selected': ref,
              if (catalog.modelContract(ctx) case final projection?)
                'contract': projection,
              if (ctx.any((t) => t.containsKey('configuration')))
                'share_configuration': true,
              if (client.supportsOutcomeControls) 'outcomes': true
            }
          });
        }
      }
    }
    final previous = cases.where((frame) => frame['documents'] == false);
    final current = cases.where((frame) => frame['documents'] == true);
    expect(
        previous.map((frame) => frame['kind']).toSet(), {'r', 'c', 's', 'm'});
    for (final consent in [false, true]) {
      final kinds = current
          .where((frame) => frame['consent'] == consent)
          .map((frame) => frame['kind'])
          .toSet();
      expect(kinds, {'h', 'p', 'r', 'l', 'm', 'c', 's', 'b'});
    }
    final wire = jsonEncode(cases);
    for (final privateValue in [
      'local-rid',
      'local-lid',
      'local-mid',
      'local-sid',
      'local-bid',
      'local-tid',
      'private-support-secret',
      'local-transition-id'
    ]) {
      expect(wire, isNot(contains(privateValue)));
    }
    final output = Platform.environment['RHYTHM_ASSISTANT_PROJECTIONS'];
    if (output != null) File(output).writeAsStringSync(wire);
  });
}

LightingChatHub fixtureHub(RhythmAssistantContract contract) {
  final rooms = [
    const RhythmTopologyNode(
        id: 'local-rid', name: 'Kitchen', kind: RhythmNodeKind.room)
  ];
  final nodes = [
    ...rooms,
    const RhythmTopologyNode(
        id: 'local-lid', name: 'Lamp', kind: RhythmNodeKind.lightDevice),
    const RhythmTopologyNode(
        id: 'local-mid', name: 'Motion', kind: RhythmNodeKind.motionSensor)
  ];
  return LightingChatHub(
      rooms,
      LightingProposal.supported,
      (op, args) async => switch (op) {
            'read_lighting_state' => {
                'nodes': [
                  {
                    'id': 'local-rid',
                    'profile_settings': {
                      'profile_overrides': {
                        'solar': {'min_brightness': 20}
                      },
                    }
                  }
                ]
              },
            'read_automation_settings' => {
                'modes': [
                  {'active_profile_id': 'solar'}
                ],
                'scenes': [
                  {
                    'id': 'local-sid',
                    'name': 'Movie',
                    'extensions': {'private': 'private-support-secret'},
                    'light': {
                      'default_output': {'power': 'on', 'brightness': 15},
                      'palette_mode': 'spread',
                      'palette': [
                        {
                          'power': 'on',
                          'brightness': 50,
                          'color': {
                            'rgb': {'r': 4, 'g': 4, 'b': 5}
                          }
                        }
                      ]
                    }
                  }
                ],
                'bindings': [
                  {'id': 'local-bid', 'source_node_id': 'local-mid'}
                ],
                'schedules': [
                  {
                    'id': 'local-tid',
                    'name': 'Weekends',
                    'enabled': true,
                    'transitions': [
                      {
                        'id': 'local-transition-id',
                        'from_mode': 'day',
                        'to_mode': 'sleep',
                        'trigger_enabled': true,
                        'trigger': {'kind': 'scheduled', 'time': '22:30'}
                      }
                    ]
                  }
                ]
              },
            'explain_room_output' => {
                'room_id': 'local-rid',
                'profile_id': 'solar',
                'mood_scene_id': 'local-sid',
                'schedule': {'kind': 'named', 'schedule_id': 'local-tid'},
                'minimum_brightness': 10,
                'maximum_brightness': 100,
                'explanation': {
                  'output_rule': 'active_profile',
                  'automation_suppressed_by': ['light_breaker_off']
                },
                'has_evening_brightness_ramp': true,
                'light_breaker_enabled': false,
                'light_readback': [],
                'profile_override': {'min_brightness': 10},
                'state': 'active',
                'mode': 'day',
                'canonical_brightness': 40
              },
            'read_profile_curve' => {
                'config': {
                  'id': 'solar',
                  'name': 'Daytime',
                  'fade_ms': {'mode': 'fixed', 'value': 700, 'name': 'Kitchen'},
                  'motion_timeout_secs': {
                    'mode': 'scheduled',
                    'breakpoints': [
                      {'hour': 8, 'value': 60, 'name': 'Kitchen'}
                    ]
                  },
                  'rhythm_interval_secs': {'mode': 'auto'},
                  'curve': {
                    'type': 'super-gaussian',
                    'width_left_bri': 1.0,
                    'width_right_bri': 0.6,
                    'width_left_cct': 1.0,
                    'width_right_cct': 1.0,
                    'shape_p': 3.0,
                    'direct_color': {
                      'rgb': {'r': 3, 'g': 5, 'b': 4},
                      'xy': {'x': 0.33, 'y': 0.43}
                    }
                  }
                }
              },
            _ => throw StateError(op)
          },
      () {},
      catalog: contract.operations.map((o) => o.id).toSet(),
      contract: contract,
      nodes: nodes);
}

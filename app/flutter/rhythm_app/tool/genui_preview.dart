// Spike preview only: runs the real lighting chat screen against a scripted
// assistant and an in-memory hub, so the generated room-tuning surface can be
// tried on a simulator without an account, a Worker or a hub.
//
//   flutter run -t tool/genui_preview.dart
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:rhythm_app/screens/hubs/home_agent_chat.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_app/services/home_agent_client.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';

/// Stands in for the lighting Worker. It answers the way the Worker does for
/// a surface turn and records a phone-built proposal, with no model.
class ScriptedAgent extends HomeAgentClient {
  ScriptedAgent()
      : super(Uri.https('preview.invalid'), 'home', 'preview', () => 'preview',
            () => true) {
    session = 'session';
    supportsSurfaces = true;
  }
  final history = <CustomerAction>[];
  CustomerAction? plan;

  @override
  Future<CustomerAction> call(String method,
      [CustomerAction body = const {}, Uint8List? photo]) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (method == 'turn') {
      final said = ((body['messages'] as List?)?.lastOrNull as Map?)?['text']
              ?.toString()
              .toLowerCase() ??
          '';
      final targets = (body['targets'] as List? ?? []).whereType<Map>();
      final target = body['selected'] ??
          targets.where((t) => t['included'] == true).firstOrNull?['ref'];
      final width = RegExp(r'how long|longer|later|hold').hasMatch(said);
      final tune = width || RegExp(r'dusk|evening|dim|bright').hasMatch(said);
      if (body['surfaces'] != true || target == null || !tune) {
        return {
          'text': 'This preview only knows room tuning. Try "keep the '
              'kitchen brighter after dusk" or "stay bright later".',
          'plan': plan,
          'history': history,
          'proposed': false
        };
      }
      final surfaceId = 'tuning-${body['turn']}';
      return {
        'text': width
            ? 'You can change how long the evening brightness holds. '
                'Adjust it here, then review the change.'
            : 'You can raise how dim this room gets in the evening. '
                'Adjust it here, then review the change.',
        'plan': plan,
        'history': history,
        'proposed': false,
        'a2ui': [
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
                  'target': target,
                  'setting': width
                      ? 'evening_brightness_width'
                      : 'minimum_brightness',
                  'suggested': width ? 0.6 : 40,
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
        ]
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
          {...body['step'] as Map, 'status': 'review'}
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

/// An in-memory hub that keeps each room's tuning, plans a change and applies
/// it as an owner connection would.
LightingChatHub previewHub() {
  const rooms = [
    RhythmTopologyNode(id: 'a', name: 'Kitchen', kind: RhythmNodeKind.room),
    RhythmTopologyNode(id: 'b', name: 'Living Room', kind: RhythmNodeKind.room),
    RhythmTopologyNode(id: 'c', name: 'Bedroom', kind: RhythmNodeKind.room)
  ];
  final minimum = {'a': 25, 'b': 15, 'c': 5};
  final width = {'a': 0.85, 'b': 0.85, 'c': 0.85};
  CustomerAction? pending;
  return LightingChatHub(rooms, {'adjust_room_brightness'}, (op, args) async {
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final room = args['room_id'];
    switch (op) {
      case 'explain_room_output':
        return {
          'room_id': room,
          'state': 'active',
          'adaptation_enabled': true,
          'minimum_brightness': minimum[room],
          'maximum_brightness': 100,
          'has_evening_brightness_ramp': true,
          'profile_id': 'rhythm',
          'profile_override': {
            'curve': {'type': 'super-gaussian', 'width_right_bri': width[room]}
          },
          'light_readback': []
        };
      case 'plan_room_tuning':
        pending = {...args};
        final value = args['value'] as num;
        final brightness = args['setting'] == 'minimum_brightness';
        final low = minimum[room]!;
        return {
          'plan_id': 'preview-plan',
          'operation': 'apply_room_tuning',
          'server_instance_id': 'preview',
          'room_id': room,
          'affected_rooms': [
            {
              'room_id': room,
              'name': rooms.firstWhere((r) => r.id == room).name
            }
          ],
          'samples': [
            {
              'before': {'hour': 17.5, 'brightness': 58},
              'after': {
                'hour': 17.5,
                'brightness': brightness
                    ? (value > 58 ? value : 58)
                    : (value < width[room]! ? 72 : 46)
              }
            },
            {
              'before': {'hour': 19.5, 'brightness': low},
              'after': {
                'hour': 19.5,
                'brightness': brightness
                    ? value
                    : (value < width[room]! ? low + 18 : low)
              }
            }
          ],
          'requires_confirmation': true,
          'apply_arguments': {'plan_id': 'preview-plan'}
        };
      case 'apply_room_tuning':
      case 'read_plan_outcome':
        final plan = pending;
        if (plan != null && op == 'apply_room_tuning') {
          if (plan['setting'] == 'minimum_brightness') {
            minimum[plan['room_id']] = (plan['value'] as num).round();
          } else {
            width[plan['room_id']] = (plan['value'] as num).toDouble();
          }
        }
        return {
          'status': 'applied',
          'operation': 'apply_room_tuning',
          'plan_id': 'preview-plan',
          'server_instance_id': 'preview',
          'server_acknowledged': true,
          'canonical_readback_verified': true
        };
    }
    return {};
  }, () {},
      catalog: {
        'explain_room_output',
        'adjust_room_brightness',
        'plan_room_tuning',
        'apply_room_tuning',
        'read_plan_outcome'
      });
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(MaterialApp(
      title: 'Rhythm generative UI preview',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFF9A825),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF1A1A2E),
        cardColor: const Color(0xFF16213E),
      ),
      home: HomeAgentChat(
          client: ScriptedAgent(),
          hub: previewHub(),
          current: () => true,
          guided: () {},
          initialRoomId: 'a')));
}

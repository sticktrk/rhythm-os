part of 'home_agent_catalog.dart';

typedef _LightingSettings = ({Map automation, Map<String, Map> nodes});

extension _AgentLightingDocuments on HomeAgentCatalog {
  Future<CustomerAction> _optionalRead(String operation,
      [CustomerAction args = const {}]) async {
    if (!hub.catalog.contains(operation)) return {};
    try {
      return await hub.call(operation, args);
    } catch (_) {
      return {};
    }
  }

  Future<_LightingSettings> _readLightingSettings() async {
    final automation = await _optionalRead('read_automation_settings');
    final live = await _optionalRead('read_lighting_state');
    return (
      automation: automation,
      nodes: {
        for (final node in (live['nodes'] as List? ?? []).whereType<Map>())
          if (node['id'] is String) node['id'] as String: node,
      }
    );
  }

  // These are public lighting fields from the engine DTOs. Source/extension
  // maps, integration metadata, transport receipts and credentials are outside
  // the selected lighting document.
  static final Set<String> _lightingKeys =
      (assistantControlCatalog['x-lighting-document-fields'] as List)
          .cast<String>()
          .toSet();

  String _alias(String id, String? kind) {
    final known = targets.values
        .where((t) => t.id == id && (kind == null || t.kind == kind))
        .firstOrNull;
    if (known != null) return known.ref;
    final alias = _client.reference(kind ?? 'x', id);
    _documentIds[alias] = id;
    return alias;
  }

  // Replacements also cover ID-keyed maps, so an unchanged saved definition
  // can make a round trip through model review without exposing storage IDs.
  dynamic _project(dynamic value,
      {String field = '', String? kind, int depth = 0}) {
    if (depth > 16) return null;
    if (value is List) {
      if (value.length > 128) return null;
      return [
        for (final item in value)
          _project(item,
              field: field.isEmpty ? '' : 'item', kind: kind, depth: depth + 1)
      ];
    }
    if (value is Map) {
      final keyed = switch (field) {
        'profile_overrides' => 'p',
        'light_schedule_overrides' => 's',
        'mood_scene_device_slots' => 'l',
        'transitions' => 'x',
        _ => null
      };
      return {
        for (final e in value.entries)
          if (e.key is String && keyed != null)
            _alias(e.key, keyed): _project(e.value, depth: depth + 1)
          else if (e.key is String &&
              _lightingKeys.contains(e.key) &&
              e.key != 'source' &&
              (e.key != 'name' || field.isEmpty) &&
              (e.key != 'description' || depth == 0))
            e.key: _project(e.value,
                field: e.key,
                kind: e.key == 'id' ? kind : null,
                depth: depth + 1)
          else if (e.key == 'source' &&
              const {'wake_sleep_presets', 'follow_time'}.contains(e.value))
            'source': e.value,
      };
    }
    if (value is String && (field == 'id' || field.endsWith('_id'))) {
      final type = field.contains('profile')
          ? 'p'
          : field.contains('scene')
              ? 'c'
              : field.contains('schedule')
                  ? 's'
                  : field == 'room_id'
                      ? 'r'
                      : field == 'light_id'
                          ? 'l'
                          : kind;
      return _alias(value, type);
    }
    if (value is String) return value.length <= 4096 ? value : null;
    return value;
  }

  CustomerAction _documents(
      AgentTarget t, _LightingSettings settings, Map? room, Map? profile) {
    final automation = settings.automation;
    Iterable<Map> rows(String field) =>
        (automation[field] as List? ?? []).whereType<Map>();
    Map? find(String field, Object? id) =>
        rows(field).where((r) => r['id'] == id).firstOrNull;
    final node = settings.nodes[t.id];
    final prefs = node?['room_profile'] ?? node?['profile_settings'];
    final result = <String, dynamic>{};
    void record(String source, dynamic value, {String? kind}) {
      if (value == null) return;
      final projected = _project(value, kind: kind);
      if (projected != null &&
          utf8.encode(jsonEncode(projected)).length <= 16384) {
        result[source] = projected;
      }
    }

    switch (t.kind) {
      case 'r':
        if (room != null) {
          record('room', {...room, 'name': targetLabel(t)});
          record('profile_override', room['profile_override']);
          final id = room['mood_scene_id'] ??
              (prefs is Map ? prefs['mood_scene_id'] : null);
          if (id != null) record('scene', find('scenes', id), kind: 'c');
          final assignment = room['schedule'] ??
              (prefs is Map ? prefs['light_schedule'] : null);
          if (assignment is Map && assignment['schedule_id'] != null) {
            record('schedule', find('schedules', assignment['schedule_id']),
                kind: 's');
          } else if (assignment is! Map ||
              assignment['kind'] != 'unscheduled') {
            record('transitions', automation['transitions']);
          }
          if (room['light_readback'] case final List reports) {
            record('lights', [
              for (final l in reports.whereType<Map>())
                {
                  ...l,
                  if (settings.nodes[l['light_id']]?['name']
                      case final String n)
                    'name': n,
                }
            ]);
          }
        }
        record('preferences', prefs);
        record('profile', profile, kind: 'p');
        record('mode_defaults', [
          for (final mode in rows('modes'))
            {
              ...mode,
              'room_defaults': [
                for (final d
                    in (mode['room_defaults'] as List? ?? []).whereType<Map>())
                  if (d['room_id'] == t.id) d,
              ]
            }
        ]);
        record(
            'bindings',
            [
              for (final b in rows('bindings'))
                if (settings.nodes[b['source_node_id']]?['parent_id'] == t.id) b
            ],
            kind: 'b');
      case 'h':
        record('modes', automation['modes']);
        record('transitions', automation['transitions']);
      case 's':
        record('schedule', find('schedules', t.id), kind: 's');
      case 'c':
        record('scene', find('scenes', t.id), kind: 'c');
      case 'b':
        record('binding', find('bindings', t.id), kind: 'b');
      case 'p':
        record('profile', profile, kind: 'p');
      case 'l':
      case 'm':
        final topology = hub.nodes.where((n) => n.id == t.id).firstOrNull;
        record(
            'device',
            node ??
                {
                  'id': t.id,
                  'name': t.name,
                  'kind': topology?.kind.name,
                  'parent_id': topology?.parentId
                },
            kind: t.kind);
        record('preferences', prefs);
    }
    return result;
  }
}

import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:json_schema_builder/json_schema_builder.dart';
import 'package:flutter/painting.dart' show Color, HSVColor;
import 'package:rhythm_sdk/rhythm_sdk.dart';
import 'package:uuid/validation.dart';
import 'customer_assistant_service.dart';
import '../genui/room_tuning.dart'
    show daySamples, assistantControlCatalog, loadAssistantControlCatalog;
import 'home_agent_client.dart';
import 'lighting_chat_service.dart';

part 'home_agent_documents.dart';
part 'home_agent_lights.dart';

class AgentTarget {
  AgentTarget(this.ref, this.id, this.name, this.kind, this.tools);
  final String ref, id, name, kind;
  final Set<String> tools;
}

class AgentReview {
  AgentReview(this.target, this.operation, this.arguments, this.description,
      this.proof, this.digest,
      {this.title, this.dayComparison, String? detail})
      : detail = detail ?? description;
  final AgentTarget target;
  final String operation, description, digest;
  final CustomerAction arguments, proof;

  /// The proposed light value, for changes that have one to show.
  final String? title;
  final CustomerAction? dayComparison;

  /// What the change does, without repeating the target or [title].
  final String detail;
}

class HomeAgentCatalog {
  static const scenePreview = 'preview_room_scene_draft';
  static const voiceTools = {...LightingProposal.supported, scenePreview};
  static const previewTools = {
    scenePreview,
    'set_room_color',
    'try_room_offset'
  };
  static const maxPreviewSeconds = 86400;
  static String previewDurationLabel(int seconds) {
    String unit(int n, String label) => '$n $label${n == 1 ? '' : 's'}';
    return [
      if (seconds >= 3600) unit(seconds ~/ 3600, 'hour'),
      if (seconds ~/ 60 % 60 != 0) unit(seconds ~/ 60 % 60, 'minute'),
      if (seconds % 60 != 0) unit(seconds % 60, 'second'),
    ].join(' ');
  }

  final bool _timedPreviews;
  HomeAgentCatalog._(
      this.hub,
      this.targets,
      this.generatedSceneTarget,
      this._savedScenes,
      this._savedSchedules,
      this.documentPlans,
      this._client,
      this._timedPreviews)
      : shareConfiguration = _client.supportsFullConfiguration;
  final HomeAgentClient _client;
  final _documentIds = <String, String>{};
  final LightingChatHub hub;
  final Map<String, RhythmAssistantOperation> documentPlans;
  // Use the live plan/apply pair and its primary target argument. IDs for
  // other targets must resolve to opaque references from this conversation.
  static const _targetKinds = {
    'sensor_id': {'m'},
    'device_id': {'m', 'l'},
    'source_room_id': {'r'},
    'room_id': {'r'},
    'node_id': {'r', 'l', 'm'},
    'binding_id': {'b'},
    'scene_id': {'c'},
    'schedule_id': {'s'},
    'profile_id': {'p'},
  };
  static String? _targetKey(RhythmAssistantOperation op) => _targetKinds.keys
      .where((k) => (op.inputSchema['required'] as List? ?? []).contains(k))
      .firstOrNull;
  static Set<String> _bound(RhythmAssistantOperation op) => {
        if (_targetKey(op) case final key?) key,
        if (_targetKey(op) == 'room_id') 'profile_id',
        'correlation_id',
      };

  static Map<String, RhythmAssistantOperation> documentOperations(
      LightingChatHub hub) {
    final contract = hub.contract;
    if (contract == null) return {};
    return {
      for (final op in contract.operations)
        if (op.id.startsWith('plan_') &&
            op.tier == RhythmAssistantTier.read &&
            hub.catalog.contains(op.id) &&
            !const {'plan_revert_change', 'plan_nearby_hue_lights'}
                .contains(op.id) &&
            op.inputSchema['properties'] is Map &&
            // Secrets, physical pairing, transfers and device-specific handles
            // stay in their established native flows.
            !(op.inputSchema['properties'] as Map).keys.any((k) => {
                  'trial_id',
                  'entry_id',
                  'bridge_id',
                  'runtime_id',
                  'endpoint_id',
                  'bundle',
                  'serial'
                }.contains(k)) &&
            !op.physicalConfirmationRequired)
          op.id: op
    };
  }

  static CustomerAction argumentsSchema(RhythmAssistantOperation op) => {
        ...op.inputSchema,
        'properties':
            Map<String, dynamic>.from(op.inputSchema['properties'] as Map)
              ..removeWhere((k, _) => _bound(op).contains(k)),
        'required': (op.inputSchema['required'] as List? ?? [])
            .where((k) => !_bound(op).contains(k))
            .toList(),
        'additionalProperties': false,
      };

  static final _sessionRef = RegExp(r'^[rscmdhblpx]_[0-9a-f]{24}$');
  String _localReference(String value, {bool required = false}) {
    final id = targets[value]?.id ?? _documentIds[value];
    if (id != null) return id;
    if (required || _sessionRef.hasMatch(value)) {
      throw const FormatException(
          'Choose an item on this hub for each target.');
    }
    return value;
  }

  // Only references already issued for this installation resolve. Never
  // interpret a user/model-supplied household ID as a local target.
  dynamic _resolveReferences(dynamic value, {String field = ''}) {
    if (value is List) {
      return [
        for (final entry in value)
          _resolveReferences(entry,
              field: field.endsWith('_ids')
                  ? field.substring(0, field.length - 1)
                  : field)
      ];
    }
    if (value is Map) {
      return <String, dynamic>{
        for (final entry in value.entries)
          _localReference(entry.key as String):
              _resolveReferences(entry.value, field: entry.key),
      };
    }
    if (value is String) {
      return _localReference(value, required: field.endsWith('_id'));
    }
    return value;
  }

  CustomerAction? modelContract(List<CustomerAction> targets) {
    final names = targets
        .expand((row) => (row['tools'] as List).whereType<String>())
        .toSet();
    final ops =
        documentPlans.values.where((op) => names.contains(op.id)).toList();
    if (ops.isEmpty) return null;
    final topicIds = ops.expand((op) => op.guidanceTopics).toSet();
    return {
      'operations': [
        for (final op in ops)
          {
            'id': op.id,
            'description': op.description,
            'input_schema': argumentsSchema(op),
            'guidance_topics': op.guidanceTopics,
          }
      ],
      'guidance_topics': [
        for (final topic in hub.contract!.guidanceTopics)
          if (topicIds.contains(topic['id']))
            {
              for (final k in ['id', 'title', 'text']) k: topic[k]
            }
      ],
    };
  }

  final Map<String, AgentTarget> targets;
  final AgentTarget? generatedSceneTarget;
  final Map<String, CustomerAction> _savedScenes;
  final Map<String, CustomerAction> _savedSchedules;
  bool get canCreateHomeScene => generatedSceneTarget != null;

  /// Room tuning is reviewed through the hub's own plan and apply pair.
  bool get canTuneRooms =>
      hub.catalog.containsAll({'plan_room_tuning', 'apply_room_tuning'});

  late final Map<String, RhythmTopologyNode> _roomNodes = {
    for (final room in hub.rooms) room.id: room
  };
  late final Map<String, AgentTarget> _roomsById = {
    for (final t in targets.values.where((t) => t.kind == 'r')) t.id: t
  };
  late final List<AgentTarget> rooms =
      List.unmodifiable(_roomsById.values.toList()..sort(_roomOrder));

  List<AgentTarget> roomsMatching(String query) {
    final words = LightingChatHub.words(query);
    if (words.isEmpty) return [];
    final location = words
        .replaceFirst(RegExp(r' please$'), '')
        .replaceFirst(RegExp(r'^in '), '');
    final phrase = location.replaceFirst(RegExp(r'^(?:the|my|our) '), '');
    for (final candidate in {words, location, phrase}) {
      final exact = rooms
          .where((room) =>
              LightingChatHub.words(room.name) == candidate ||
              LightingChatHub.words(targetLabel(room)) == candidate)
          .toList();
      if (exact.isNotEmpty) return exact;
    }
    final aliases =
        rooms.where((room) => _roomAliases(room).contains(phrase)).toList();
    if (aliases.isNotEmpty) return aliases;
    if (const {'room', 'rooms', 'home', 'house', 'lights'}.contains(phrase)) {
      return [];
    }
    return rooms
        .where((room) =>
            ' ${LightingChatHub.words(room.name)} '.contains(' $phrase '))
        .toList();
  }

  int _roomOrder(AgentTarget a, AgentTarget b) =>
      LightingChatHub.roomOrder(_roomNodes[a.id]!, _roomNodes[b.id]!);

  String targetLabel(AgentTarget target) {
    final node = target.kind == 'r' ? _roomNodes[target.id] : null;
    return node == null ? target.name : hub.roomLabel(node);
  }

  AgentTarget? roomAnswer(String text, List<AgentTarget> choices) {
    final match = hub.roomAnswer(text, [
      for (final choice in choices)
        if (_roomNodes[choice.id] case final node?) node
    ]);
    return _roomsById[match?.id];
  }

  static Future<HomeAgentCatalog> load(
      LightingChatHub hub, HomeAgentClient client,
      {bool voice = false}) async {
    final targets = <String, AgentTarget>{};
    final savedScenes = <String, CustomerAction>{};
    final savedSchedules = <String, CustomerAction>{};
    void add(String kind, String id, String name, Set<String> tools) {
      if (id.isEmpty) return;
      final ref = client.reference(kind, id);
      targets[ref] =
          AgentTarget(ref, id, name.isEmpty ? id : name, kind, tools);
    }

    final plans = client.supportsDocumentPlans
        ? documentOperations(hub)
        : <String, RhythmAssistantOperation>{};
    Set<String> available(String kind) => {
          for (final op in plans.values)
            if ((_targetKinds[_targetKey(op)] ?? {'h'}).contains(kind)) op.id
        };
    final homeOps = available('h');
    if (homeOps.isNotEmpty) {
      add('h', client.instance, 'This installation', homeOps);
    }
    for (final r in hub.rooms) {
      add('r', r.id, r.name.trim().isEmpty ? 'Unnamed room' : r.name.trim(), {
        ...hub.tools,
        ...available('r'),
        if (voice &&
            client.supportsWholeHomeAdjustments &&
            hub.contract?.operation(scenePreview)?.tier ==
                RhythmAssistantTier.temporaryLightOutput)
          scenePreview,
      });
    }
    for (final n
        in hub.nodes.where((n) => n.kind == RhythmNodeKind.motionSensor)) {
      add('m', n.id, n.name, {
        ...hub.catalog
            .intersection({'start_motion_walk', 'plan_motion_target'}),
        ...available('m')
      });
    }
    for (final node in hub.nodes
        .where((n) => !n.isRoom && n.kind != RhythmNodeKind.motionSensor)) {
      if (plans.isNotEmpty) add('l', node.id, node.name, available('l'));
    }
    CustomerAction? automationSettings;
    if (hub.catalog.contains('read_automation_settings')) {
      final config =
          automationSettings = await hub.call('read_automation_settings', {});
      for (final (field, kind, op) in [
        ('scenes', 'c', 'plan_home_scene_edit'),
        ('schedules', 's', 'plan_light_schedule_edit')
      ]) {
        for (final row in (config[field] as List? ?? []).whereType<Map>()) {
          if (row['id'] is String &&
              row['name'] is String &&
              hub.catalog.contains(op)) {
            add(kind, row['id'], row['name'], {op, ...available(kind)});
            (kind == 'c' ? savedScenes : savedSchedules)[row['id']] =
                CustomerAction.from(row);
          }
        }
      }
    }
    if (plans.isNotEmpty && hub.catalog.contains('read_automation_settings')) {
      // Modes reference existing profiles; physical binding names come from
      // their button or switch so residents can name them in conversation.
      final config = automationSettings!;
      for (final row in (config['modes'] as List? ?? []).whereType<Map>()) {
        for (final key in [
          'active_profile_id',
          'idle_profile_id',
          'warning_profile_id',
          'wake_profile_id'
        ]) {
          if (row[key] case final String profile) {
            add('p', profile, '$profile profile', available('p'));
          }
        }
      }
      for (final row in (config['bindings'] as List? ?? []).whereType<Map>()) {
        final label = hub.nodes
            .where((n) => n.id == row['source_node_id'])
            .firstOrNull
            ?.name;
        if (label != null && row['id'] is String) {
          add('b', row['id'], '$label button binding', available('b'));
        }
      }
    }
    const sceneTools = {
      'read_automation_settings',
      'plan_scene_edit',
      'apply_scene_edit',
      'plan_home_scene_edit',
      'apply_home_scene_edit'
    };
    final draft = hub.catalog.containsAll(sceneTools)
        ? AgentTarget(client.reference('d', 'new-scene'), 'new-scene',
            'New whole-home scene', 'd', {'plan_generated_home_scene'})
        : null;
    // Neither an old planner nor an old hub understands a custom timer.
    // Chat can reopen a pending voice plan. Only voice turns advertise timers.
    final timed = client.supportsWholeHomeAdjustments &&
        client.supportsTimedPreviews &&
        previewTools.every((op) {
          final properties =
              hub.contract?.operation(op)?.inputSchema['properties'];
          final timer =
              properties is Map ? properties['duration_seconds'] : null;
          return timer is Map &&
              timer['type'] == 'integer' &&
              timer['minimum'] == 1 &&
              timer['maximum'] == maxPreviewSeconds;
        });
    return HomeAgentCatalog._(
        hub, targets, draft, savedScenes, savedSchedules, plans, client, timed);
  }

  static String generatedSceneId(String planId) {
    if (!UuidValidation.isValidUUID(fromString: planId)) {
      throw const FormatException('A fresh scene review is required.');
    }
    return 'chat-${planId.toLowerCase()}';
  }

  /// Resolve the reviewed creation after refreshing the hub's saved settings.
  /// An edited scene with the same ID requires a new resident decision.
  AgentTarget? savedGeneratedScene(String planId, CustomerAction arguments) {
    if (!canCreateHomeScene) return null;
    final scene = _generatedScene(planId, arguments);
    final stored = _savedScenes[scene['id']];
    if (!_sameJson(scene, stored)) return null;
    return targets.values
        .where((t) => t.kind == 'c' && t.id == scene['id'])
        .firstOrNull;
  }

  static bool _sameJson(Object? expected, Object? actual) {
    if (expected is Map && actual is Map) {
      return expected.length == actual.length &&
          expected.keys.every((k) =>
              actual.containsKey(k) && _sameJson(expected[k], actual[k]));
    }
    if (expected is List && actual is List) {
      return expected.length == actual.length &&
          expected.indexed
              .every((entry) => _sameJson(entry.$2, actual[entry.$1]));
    }
    return expected == actual;
  }

  static CustomerAction _generatedScene(String planId, CustomerAction args) {
    final id = generatedSceneId(planId);
    final brightness = args['brightness_percent'];
    final colorCount = args.length - 1;
    if (brightness is! int ||
        brightness < 1 ||
        brightness > 100 ||
        colorCount < 2 ||
        colorCount > 4) {
      throw const FormatException(
          'Choose two to four colors and a brightness from 1 to 100%.');
    }
    final palette = <RhythmLightSceneOutput>[];
    final names = <String>{};
    for (var i = 1; i <= colorCount; i++) {
      final hex = args['color_$i'];
      if (hex is! String || !RegExp(r'^#[a-fA-F0-9]{6}$').hasMatch(hex)) {
        throw const FormatException(
            'Each scene color must be a six-digit hex color.');
      }
      final rgb = int.parse(hex.substring(1), radix: 16);
      names.add(_colorName(HSVColor.fromColor(Color(0xff000000 | rgb))));
      palette.add(RhythmLightSceneOutput.on(
          brightness: brightness,
          color: RhythmLightColor.rgb(RhythmSceneRgbColor(
              r: rgb >> 16, g: rgb >> 8 & 255, b: rgb & 255))));
    }
    final scene = RhythmSceneDefinition(
        id: id,
        name: names.join(' & '),
        light: RhythmLightScene(paletteMode: 'cycle', palette: palette),
        extensions: const {'whole_home': true}).toJson();
    // Match the hub's SceneDefinition and LightSceneLayer serialization for
    // optional fields (the SDK emits null for description and default_output).
    scene.removeWhere((_, value) => value == null);
    (scene['light'] as Map).removeWhere((_, value) => value == null);
    return scene;
  }

  static String _colorName(HSVColor color) {
    if (color.value < 0.1) return 'Black';
    if (color.saturation < 0.12) return color.value < 0.7 ? 'Gray' : 'White';
    return switch (color.hue) {
      < 16 || >= 345 => 'Red',
      < 42 => 'Orange',
      < 68 => 'Gold',
      < 155 => 'Green',
      < 195 => 'Teal',
      < 255 => 'Blue',
      < 300 => 'Purple',
      _ => 'Pink'
    };
  }

  late final Map<String, List<AgentTarget>> _names = _targetNames();

  // A long room description must win over a shorter room at its start.
  // Never let a spelling variant displace a real room with that name.
  Iterable<String> _roomAliases(AgentTarget room) sync* {
    final name = room.name.toLowerCase();
    final alias = name.replaceAllMapped(
        RegExp(r'\bbath(room)?\b'), (m) => m[1] == null ? 'bathroom' : 'bath');
    if (alias != name && !rooms.any((r) => r.name.toLowerCase() == alias)) {
      yield alias;
    }
  }

  Map<String, List<AgentTarget>> _targetNames() {
    final groups = <String, List<AgentTarget>>{};
    for (final target in targets.values) {
      final aliases = {target.name.toLowerCase()};
      if (target.kind == 'r') {
        aliases.add(targetLabel(target).toLowerCase());
        aliases.addAll(_roomAliases(target));
      }
      for (final alias in aliases) {
        groups.putIfAbsent(alias, () => []).add(target);
      }
    }
    return groups;
  }

  // Match the complete name first: "Office (1)" precedes "Office", and
  // "Main Bedroom" precedes "Bedroom".
  late final RegExp _namePattern = RegExp(
      r'(?<![\p{L}\p{N}_])(' +
          (_names.keys.toList()..sort((a, b) => b.length.compareTo(a.length)))
              .map(RegExp.escape)
              .join('|') +
          r')(?![\p{L}\p{N}_])',
      caseSensitive: false,
      unicode: true);

  List<AgentTarget> ambiguousRooms(String prompt) {
    if (_names.isEmpty) return [];
    for (final match in _namePattern.allMatches(prompt)) {
      final group = _names[match[0]!.toLowerCase()]!;
      if (group.length > 1) {
        final rooms = group.where((t) => t.kind == 'r').toList();
        if (rooms.length > 1) return rooms..sort(_roomOrder);
      }
    }
    return [];
  }

  List<AgentTarget> ambiguousTargets(String prompt) {
    if (_names.isEmpty) return [];
    for (final match in _namePattern.allMatches(prompt)) {
      final group = _names[match[0]!.toLowerCase()]!;
      if (group.length > 1) return group;
    }
    return [];
  }

  String choiceLabel(AgentTarget target) {
    final node = hub.nodes.where((n) => n.id == target.id).firstOrNull;
    final kind = switch (target.kind) {
      'r' => 'Room',
      'm' => 'Sensor',
      'l' => node?.kind.isLightDevice == true ? 'Light' : 'Device',
      'c' => 'Scene',
      's' => 'Schedule',
      'b' => 'Binding',
      'p' => 'Profile',
      _ => 'Home'
    };
    final room = _roomsById[node?.parentId];
    return [targetLabel(target), kind, if (room != null) targetLabel(room)]
        .join(' · ');
  }

  String resolveRoomMention(String prompt, AgentTarget chosen) {
    if (_names.isEmpty) return prompt;
    return prompt.replaceAllMapped(_namePattern, (match) {
      final original = match[0]!;
      final group = _names[original.toLowerCase()]!;
      return group.length > 1 && group.any((t) => t.ref == chosen.ref)
          ? chosen.ref
          : original;
    });
  }

  String redact(String text, [String? selected]) {
    if (_names.isEmpty) return text;
    return text.replaceAllMapped(_namePattern, (m) {
      final matches = _names[m[0]!.toLowerCase()]!;
      return matches.length == 1
          ? matches.single.ref
          : matches.where((m) => m.ref == selected).firstOrNull?.ref ??
              '[ambiguous target]';
    });
  }

  /// Both chat and Siri offer only the capabilities in this turn's scope.
  CustomerAction turn({
    required String id,
    required List<CustomerAction> messages,
    required List<CustomerAction> context,
    required String? selected,
    bool? lookup,
    bool surfaces = false,
    bool lightChoices = false,
    bool voice = false,
    bool wholeHome = false,
    CustomerAction? motion,
  }) =>
      {
        'turn': id,
        'messages': messages,
        'targets': context,
        if (context.any((row) => row.containsKey('configuration')))
          'share_configuration': true,
        if (modelContract(context) case final contract?) 'contract': contract,
        if (!voice && _client.supportsOutcomeControls) 'outcomes': true,
        if (!voice && lightChoices) 'light_choices': true,
        if (voice && _client.supportsWholeHomeAdjustments)
          'voice_request': true,
        // Tell the Worker when the hub is known to lack timers. Older phones
        // omit this key and can only forward timing via a draft scene ID.
        if (voice &&
            _client.supportsWholeHomeAdjustments &&
            _client.supportsTimedPreviews)
          'timed_previews': _timedPreviews,
        if (wholeHome && _client.supportsWholeHomeAdjustments)
          'whole_home_adjustments': true,
        if (lookup != null) 'room_lookup': lookup,
        if (lookup == true && rooms.length == 1 && rooms.single.ref == selected)
          'sole_room': true,
        if (motion != null) 'motion': motion,
        'selected': selected,
        if (surfaces) 'surfaces': true,
      };

  String displayText(String answer) {
    for (final target in targets.values) {
      answer = answer.replaceAll(target.ref, targetLabel(target));
    }
    return answer;
  }

  bool shareConfiguration;

  Future<List<CustomerAction>> context(String prompt, String? selected,
      {Map<String, dynamic>? motion, bool voiceWholeHome = false}) async {
    final mentioned =
        targets.values.where((t) => prompt.contains(t.ref)).toList();
    final whole = voiceWholeHome || LightingChatHub.refersToWholeHome(prompt);
    const refPattern = r'[rscmhlbp]_[a-f0-9]{24}';
    final exclusions = RegExp(
        LightingChatHub.exclusionPrefix +
            r'((?:(?:the\s+)?' +
            refPattern +
            r')(?:(?:\s*,\s*(?:and\s+)?|\s+(?:and|or)\s+)(?:the\s+)?' +
            refPattern +
            r')*)',
        caseSensitive: false);
    final groups = exclusions.allMatches(prompt).toList();
    final excluded = {
      for (final group in groups)
        for (final match in RegExp(refPattern).allMatches(group[1]!)) match[0]
    };
    final hasExclusion =
        excluded.isNotEmpty || LightingChatHub.hasExclusion(prompt);
    if (voiceWholeHome &&
        hasExclusion &&
        (groups.length != 1 ||
            !RegExp(r'^(?:\s+(?:alone|unchanged|as is|out|please))?[.!?,\s]*$',
                    caseSensitive: false)
                .hasMatch(prompt.substring(groups.single.end)) ||
            excluded.any((ref) => targets[ref]?.kind != 'r'))) {
      // An unknown second exclusion must never turn into an included room.
      return [];
    }
    final candidates = {
      ...mentioned,
      if (voiceWholeHome) ...rooms,
      ...targets.values.where((t) =>
          t.ref == selected ||
          t.ref == motion?['sensor'] ||
          t.ref == motion?['room']),
      ...targets.values
    }.take(voiceWholeHome && rooms.length > 48 ? rooms.length : 48);
    final result = <CustomerAction>[];
    var remainingBytes = 128 * 1024;
    Future<_LightingSettings>? currentSettings;
    final full = shareConfiguration && _client.supportsFullConfiguration;
    if (full) await loadAssistantControlCatalog();
    for (final t in candidates) {
      final inScope = !excluded.contains(t.ref) &&
          !prompt.contains('[ambiguous target]') &&
          (mentioned.contains(t) ||
              (t.kind == 'h' &&
                  !hasExclusion &&
                  (whole || (mentioned.isEmpty && selected == null))) ||
              (mentioned.isEmpty &&
                  !whole &&
                  !hasExclusion &&
                  t.ref == selected) ||
              (motion != null &&
                  (mentioned.isEmpty ||
                      mentioned.any((m) =>
                          m.ref == motion['room'] ||
                          m.ref == motion['sensor'])) &&
                  (t.ref == motion['room'] || t.ref == motion['sensor'])) ||
              (whole &&
                  (!hasExclusion || excluded.isNotEmpty) &&
                  t.kind == 'r'));
      var tools = inScope ? t.tools.toList() : <String>[];
      if (motion?['missing_target'] != true || motion?['sensor'] != t.ref) {
        tools.remove('plan_motion_target');
      }
      if (!whole || hasExclusion) tools.remove('plan_home_scene_edit');
      CustomerAction? room, profile;
      CustomerAction reading = {};
      CustomerAction configuration = {};
      // Whole-home voice reads all included rooms together before inference.
      if (!voiceWholeHome &&
          t.kind == 'r' &&
          inScope &&
          result.where((r) => r.containsKey('reading')).length < 8) {
        final data = await hub.call('explain_room_output', {'room_id': t.id});
        if (data['room_id'] != t.id) throw StateError('Room changed');
        room = data;
        reading = lightingReading(data);
        if (shareConfiguration && documentPlans.isNotEmpty) {
          configuration = {
            for (final key in [
              'minimum_brightness',
              'maximum_brightness',
              'has_evening_brightness_ramp',
              'light_breaker_enabled'
            ])
              if (data[key] is num || data[key] is bool) key: data[key],
            if (data['explanation'] case final Map explanation)
              'explanation': {
                if (const {
                  'temporary_trial',
                  'whole_home_scene',
                  'active_profile',
                  'mood_scene',
                  'mood_profile',
                  'low_glow',
                  'hard_off',
                  'warning_profile',
                  'wake_profile'
                }.contains(explanation['output_rule']))
                  'output_rule': explanation['output_rule'],
                if (explanation['automation_suppressed_by']
                    case final List reasons)
                  'automation_suppressed_by': reasons
                      .where(const {
                        'light_breaker_off',
                        'integration_ownership',
                        'room_disabled',
                        'adaptation_paused',
                        'whole_home_scene_hold'
                      }.contains)
                      .toList(),
              },
            if (data['profile_override'] case final Map override)
              'profile_override': _profileValues(override),
          };
          if (!full &&
              tools.contains('plan_room_profile_override') &&
              data['profile_id'] is String &&
              hub.catalog.contains('read_profile_curve')) {
            final profile = await hub.call('read_profile_curve', {
              'view': 'day',
              'profile_id': data['profile_id'],
              'samples_per_hour': 1,
              'max_steps': 1
            });
            if (profile['config'] case final Map config) {
              configuration['profile'] = _profileValues(config);
            }
          }
        }
        final lights =
            (data['light_readback'] as List? ?? []).whereType<Map>().toList();
        if (lights.isNotEmpty &&
            lights.every((l) => l['control_scope'] == 'outside_ha_selection')) {
          tools = [];
        }
      }
      if (shareConfiguration && inScope && tools.isNotEmpty) {
        if (_savedSchedules[t.id] case final Map schedule when t.kind == 's') {
          configuration = {'schedule': _scheduleValues(schedule)};
        }
        if (_savedScenes[t.id]?['light'] case final Map light
            when t.kind == 'c') {
          configuration = {'scene': _sceneValues(light)};
        }
      }
      String? modelName;
      if (full && inScope) {
        final settings = await (currentSettings ??= _readLightingSettings());
        final profileId = t.kind == 'p' ? t.id : room?['profile_id'];
        if (profileId is String && hub.catalog.contains('read_profile_curve')) {
          final resolved = await _optionalRead('read_profile_curve', {
            'view': 'day',
            'profile_id': profileId,
            'samples_per_hour': 1,
            'max_steps': 1
          });
          if (resolved['config'] case final Map raw) {
            profile = CustomerAction.from(raw);
          }
        }
        final docs = _documents(t, settings, room, profile);
        // The full records replace the older summary in the new protocol.
        docs.removeWhere((_, doc) {
          final size = utf8.encode(jsonEncode(doc)).length;
          if (size > remainingBytes) return true;
          remainingBytes -= size;
          return false;
        });
        configuration = {if (docs.isNotEmpty) 'documents': docs};
        modelName = switch ((t.kind, profile?['name'])) {
          ('p', final String name) => name,
          ('p', _) => null,
          _ => t.name == t.id ? null : targetLabel(t),
        };
      }
      result.add({
        'ref': t.ref,
        if (modelName != null && modelName.trim().isNotEmpty)
          'name': modelName.trim().length <= 160
              ? modelName.trim()
              : modelName
                  .trim()
                  .substring(0, 160)
                  .replaceFirst(RegExp(r'[\uD800-\uDBFF]$'), ''),
        'included': inScope,
        'tools': tools,
        if (configuration.isNotEmpty && (full || tools.isNotEmpty))
          'configuration': configuration,
        if (reading.isNotEmpty) 'reading': reading
      });
    }
    return result;
  }

  static CustomerAction _scheduleValues(Map schedule) {
    CustomerAction trigger(Map raw) {
      final time = raw['time'];
      final clock = time is String &&
              RegExp(r'^([01]?[0-9]|2[0-3]):[0-5][0-9]$').hasMatch(time)
          ? time.split(':')
          : null;
      return {
        if ({'manual', 'scheduled', 'solar'}.contains(raw['kind']))
          'kind': raw['kind'],
        if ({
          'sunrise',
          'sunset',
          'civil_twilight',
          'nautical_twilight',
          'astronomical_twilight'
        }.contains(raw['event']))
          'event': raw['event'],
        if (raw['offset_minutes'] is int)
          'offset_minutes': raw['offset_minutes'],
        if (clock != null) ...{
          'hour': int.parse(clock[0]),
          'minute': int.parse(clock[1])
        },
      };
    }

    return {
      if (schedule['enabled'] is bool) 'enabled': schedule['enabled'],
      if (schedule['transitions'] case final List transitions
          when transitions.length <= 32)
        'transitions': [
          for (final row in transitions.whereType<Map>())
            {
              if (row['trigger_enabled'] is bool)
                'trigger_enabled': row['trigger_enabled'],
              if ({'day', 'sleep'}.contains(row['to_mode']))
                'target_mode': row['to_mode'],
              if ({'day', 'sleep'}.contains(row['from_mode']))
                'mode': row['from_mode'],
              if (row['trigger'] case final Map raw) 'trigger': trigger(raw),
            }
        ],
    };
  }

  static CustomerAction _sceneValues(Map light) => {
        if ({'spread', 'cycle', 'shuffle'}.contains(light['palette_mode']))
          'palette_mode': light['palette_mode'],
        if (light['palette'] case final List palette when palette.length <= 32)
          'palette': [
            for (final output in palette.whereType<Map>())
              {
                if ({'on', 'off'}.contains(output['power']))
                  'power': output['power'],
                if (output['brightness'] is num)
                  'brightness': output['brightness'],
                if (output['color'] case final Map color) ...{
                  if (color['kelvin'] is num) 'kelvin': color['kelvin'],
                  if (color['rgb'] case final Map rgb)
                    'rgb': {
                      for (final k in ['r', 'g', 'b'])
                        if (rgb[k] is num) k: rgb[k]
                    },
                }
              }
          ],
      };

  static CustomerAction? _timerValues(dynamic timer) {
    if (timer is! Map) return null;
    bool validValue(dynamic value) =>
        value is int && value >= 0 && value <= 0xffffffff;
    switch (timer['mode']) {
      case 'auto':
        return {'mode': 'auto'};
      case 'fixed':
        if (validValue(timer['value'])) {
          return {'mode': 'fixed', 'value': timer['value']};
        }
      case 'scheduled':
        final points = timer['breakpoints'];
        if (points is List &&
            points.length <= 128 &&
            points.every((p) =>
                p is Map &&
                p['hour'] is num &&
                p['hour'] >= 0 &&
                p['hour'] <= 24 &&
                validValue(p['value']))) {
          return {
            'mode': 'scheduled',
            'breakpoints': [
              for (final p in points) {'hour': p['hour'], 'value': p['value']}
            ]
          };
        }
    }
    return null;
  }

  // Only send engine-defined numeric settings. Both stored names and IDs can
  // be household-specific, including keys of arbitrary extension objects.
  static CustomerAction _profileValues(Map profile) {
    const numeric = {
      'min_brightness',
      'max_brightness',
      'min_color_temp',
      'max_color_temp',
      'max_dim_steps',
      'width_left_bri',
      'width_right_bri',
      'width_left_cct',
      'width_right_cct',
      'shape_p',
      'brightness',
      'color_temp',
      'hour',
      'r',
      'g',
      'b',
      'x',
      'y',
    };
    return {
      for (final key in [
        'fade_ms',
        'motion_timeout_secs',
        'rhythm_interval_secs'
      ])
        if (_timerValues(profile[key]) case final timer?) key: timer,
      for (final key in numeric)
        if (profile[key] is num) key: profile[key],
      if ({'super-gaussian', 'constant', 'palette', 'inherit-active'}
          .contains(profile['type']))
        'type': profile['type'],
      for (final key in ['curve', 'direct_color', 'xy', 'rgb'])
        if (profile[key] case final Map child) key: _profileValues(child),
      if (profile['keyframes'] case final List frames when frames.length <= 32)
        'keyframes': [
          for (final frame in frames.whereType<Map>()) _profileValues(frame)
        ],
    };
  }

  /// The hub's current value and bounds for tuning [room], or null when the
  /// hub cannot plan [setting] for it now. `plan_room_tuning` requires an
  /// active, adapting room, and the evening width needs an evening ramp.
  Future<({num current, num minimum, num maximum})?> roomTuning(
      AgentTarget room, String setting) async {
    if (room.kind != 'r' || !canTuneRooms) return null;
    final r = await hub.call('explain_room_output', {'room_id': room.id});
    if (r['room_id'] != room.id) throw StateError('Room changed');
    final lights =
        (r['light_readback'] as List? ?? []).whereType<Map>().toList();
    if (r['state'] != 'active' ||
        r['adaptation_enabled'] != true ||
        (lights.isNotEmpty &&
            lights
                .every((l) => l['control_scope'] == 'outside_ha_selection'))) {
      return null;
    }
    if (setting == 'minimum_brightness') {
      final current = r['minimum_brightness'], top = r['maximum_brightness'];
      if (current is! int || top is! int || top <= 1) return null;
      return (current: current, minimum: 1, maximum: top);
    }
    if (setting != 'evening_brightness_width' ||
        r['has_evening_brightness_ramp'] != true) {
      return null;
    }
    // A room override's curve replaces the profile's; otherwise read the
    // profile itself.
    final override = r['profile_override'];
    var curve = override is Map ? override['curve'] : null;
    if (curve == null) {
      final profile = r['profile_id'];
      if (profile is! String || !hub.catalog.contains('read_profile_curve')) {
        return null;
      }
      final day = await hub.call('read_profile_curve', {
        'view': 'day',
        'profile_id': profile,
        'samples_per_hour': 1,
        'max_steps': 1
      });
      curve = day['config'] is Map ? day['config']['curve'] : null;
    }
    final width = curve is Map && curve['type'] == 'super-gaussian'
        ? curve['width_right_bri']
        : null;
    if (width is! num) return null;
    return (current: width, minimum: 0.2, maximum: 2.0);
  }

  String nameFor(String value) {
    for (final target in targets.values) {
      if (target.id == value) return target.name;
    }
    return value;
  }

  bool canRunTemporary(String id) {
    final op = hub.contract?.operation(id);
    return hub.contract?.schemaVersion == 1 &&
        voiceTools.contains(id) &&
        op != null &&
        op.tier == RhythmAssistantTier.temporaryLightOutput &&
        op.effect == 'temporary_light_output' &&
        op.location == 'hub' &&
        op.method == 'POST' &&
        op.invocationPath == '/api/assistant/operations/$id' &&
        op.confirmation == 'session_probe_permission' &&
        !op.requiresOwnerApproval &&
        !op.physicalConfirmationRequired;
  }

  Future<AgentReview> review(
      CustomerAction step, String instance, String journey,
      {CustomerAction? initialOutput}) async {
    final target = step['target'] == generatedSceneTarget?.ref
        ? generatedSceneTarget
        : targets[step['target']];
    final op = step['operation'] as String;
    final tuning = op == 'plan_room_tuning' && target?.kind == 'r';
    // A pending Siri scene can be reviewed in chat without offering scene
    // previews on regular chat turns. Check the same hub contract as Siri.
    final supported = op == scenePreview
        ? target?.kind == 'r' &&
            _client.supportsWholeHomeAdjustments &&
            canRunTemporary(op)
        : target?.tools.contains(op) == true || (tuning && canTuneRooms);
    if (target == null || !supported) {
      throw StateError('Target or capability changed');
    }
    final args = CustomerAction.from(step['arguments'] as Map);
    final white = op == AgentLights.operation && target.kind == 'l'
        ? AgentLights.whiteTemperature(args)
        : null;
    ({
      AgentTarget room,
      CustomerAction settings,
      CustomerAction inherited
    })? whiteEdit;
    CustomerAction proof = {};
    late CustomerAction dispatch;
    late String description, operation;
    String? title, detail;
    CustomerAction? comparison;
    if (voiceTools.contains(op)) {
      final current = initialOutput ??
          await hub.call('explain_room_output', {'room_id': target.id});
      if (current['room_id'] != target.id) throw StateError('Room changed');
      final lights =
          (current['light_readback'] as List? ?? []).whereType<Map>().toList();
      if (lights.isNotEmpty &&
          lights.every((l) => l['control_scope'] == 'outside_ha_selection')) {
        throw StateError('Room is managed externally');
      }
      operation = op;
      // Keep duration in the original arguments for the review digest. It
      // belongs to the hub request, never inside a reusable scene definition.
      final values = CustomerAction.from(args);
      final seconds = values.remove('duration_seconds');
      if (args.containsKey('duration_seconds') &&
          (!_timedPreviews ||
              !canRunTemporary(op) ||
              !previewTools.contains(op) ||
              seconds is! int ||
              seconds < 1 ||
              seconds > maxPreviewSeconds)) {
        throw const FormatException('Unsupported preview duration');
      }
      if ((op == scenePreview || seconds != null) &&
          !lights.any((l) =>
              l['light_id'] is String &&
              l['control_scope'] != 'outside_ha_selection')) {
        throw const FormatException(
            'No managed lights available for this preview');
      }
      if (op == scenePreview) {
        // Build a temporary definition locally. Never accept scene IDs,
        // target overrides, saved bindings or individual lamp IDs from a model.
        final scene = _generatedScene(journey, values)..remove('extensions');
        dispatch = {'room_id': target.id, 'scene': scene};
        title = 'Preview ${scene['name']}';
        detail =
            'Temporary palette at ${args['brightness_percent']}% for ${previewDurationLabel(seconds as int? ?? 60)}.';
      } else {
        final p = LightingProposal.parse(
            {'operation': op, 'arguments': values}, target.tools);
        dispatch = {'room_id': target.id, ...p.arguments};
        title = p.label;
        detail = seconds == null
            ? p.detail
            : 'Temporary preview for ${previewDurationLabel(seconds as int)}. May turn the lights on.';
      }
      if (seconds != null) dispatch['duration_seconds'] = seconds;
      description = '${target.name} · $title. $detail';
      proof = {
        'targets': [
          for (final light in lights)
            if (light['light_id'] is String)
              jsonEncode([light['light_id'], light['control_scope']])
        ]..sort()
      };
    } else if (op == 'start_motion_walk') {
      final room = targets[args['room']];
      if (room == null || room.kind != 'r') {
        throw StateError('Choose the intended room');
      }
      operation = op;
      dispatch = {'sensor_id': target.id, 'room_id': room.id};
      description =
          'Start a 60-second walk past ${target.name} for ${room.name}.';
    } else {
      final params = <String, dynamic>{};
      final generated = op == 'plan_generated_home_scene';
      final planOperation = generated ? 'plan_scene_edit' : op;
      if (generated) {
        final scene = _generatedScene(journey, args);
        params.addAll({'scene_id': scene['id'], 'definition': scene});
        title = scene['name'] as String;
      } else if (op == 'plan_home_scene_edit' &&
          !args.containsKey('target_mode')) {
        params.addAll({'scene_id': target.id, 'target_mode': 'rooms'});
      } else if (op == 'plan_light_schedule_edit' &&
          args.containsKey('delta_minutes')) {
        final live = await hub.call('read_automation_settings', {});
        final def = (live['schedules'] as List)
            .whereType<Map>()
            .singleWhere((v) => v['id'] == target.id);
        params.addAll({
          'schedule_id': target.id,
          'definition': shiftSchedule(
              CustomerAction.from(def),
              args['delta_minutes'] as int,
              args['transition'] as String? ?? 'only')
        });
      } else if (tuning) {
        params.addAll({
          'room_id': target.id,
          ...roomTuningArguments(args['setting'], args['value'])
        });
      } else if (documentPlans.containsKey(op) &&
          !(op == 'plan_motion_target' && args.containsKey('room'))) {
        final descriptor = documentPlans[op]!;
        if (!(_targetKinds[_targetKey(descriptor)] ?? {'h'})
                .contains(target.kind) ||
            Schema.fromMap(argumentsSchema(descriptor))
                .validateSync(args)
                .isNotEmpty) {
          throw const FormatException(
              'The change no longer matches the hub contract.');
        }
        final props = descriptor.inputSchema['properties'] as Map;
        if (white != null) {
          final resolved = await _whiteSettings(target, args, white);
          whiteEdit = resolved;
          params['profile_settings'] = resolved.settings;
        }
        // Reopening an existing review can precede its first inference turn.
        // Recover aliases in saved lighting documents from current local reads.
        if (_client.supportsFullConfiguration &&
            RegExp(r'(?<![a-z0-9_])[rscmdhblpx]_[0-9a-f]{24}(?![a-z0-9_])')
                .allMatches(jsonEncode(args))
                .any((m) =>
                    !targets.containsKey(m[0]) &&
                    !_documentIds.containsKey(m[0]))) {
          await loadAssistantControlCatalog();
          final settings = await _readLightingSettings();
          final room = target.kind == 'r'
              ? await _optionalRead(
                  'explain_room_output', {'room_id': target.id})
              : null;
          _documents(target, settings, room, null);
        }
        if (white == null) {
          params.addAll(_resolveReferences(args) as CustomerAction);
        }
        if (_targetKey(descriptor) case final field?) params[field] = target.id;
        // A full saved document carries its own ID as well as the route target.
        final def =
            params['definition'] ?? params['profile'] ?? params['binding'];
        if (def is Map && def.containsKey('id')) def['id'] = target.id;
        if (props.containsKey('correlation_id')) {
          params['correlation_id'] = journey;
        }
        if (props.containsKey('profile_id') &&
            _targetKey(descriptor) == 'room_id') {
          final room =
              await hub.call('explain_room_output', {'room_id': target.id});
          if (room['room_id'] != target.id || room['profile_id'] is! String) {
            throw StateError('Room profile changed');
          }
          params['profile_id'] = room['profile_id'];
        }
      } else if (op == 'plan_motion_target') {
        final room = targets[args['room']];
        if (room == null || room.kind != 'r') {
          throw StateError('Choose the intended room');
        }
        params.addAll({
          'sensor_id': target.id,
          'room_id': room.id,
          'correlation_id': journey
        });
      } else {
        throw StateError('Unsupported workflow');
      }
      final preview = await hub.call(planOperation, params);
      final plan = preview['plan_id'];
      if (plan is! String || preview['server_instance_id'] != instance) {
        throw StateError('Fresh preview required');
      }
      operation = documentPlans.containsKey(op)
          ? preview['operation'] as String? ?? ''
          : planOperation.replaceFirst('plan_', 'apply_');
      if (!hub.catalog.contains(operation)) throw StateError('Update the hub');
      if (documentPlans.containsKey(op) &&
          (hub.contract?.operation(operation)?.tier !=
                  RhythmAssistantTier.persistentChange ||
              (target.kind == 'r' &&
                  preview.containsKey('room_id') &&
                  preview['room_id'] != target.id))) {
        throw const FormatException(
            'The hub returned a different change. Request a new review.');
      }
      if (preview['day_comparison'] case final Map raw) {
        await daySamples(raw);
        comparison = CustomerAction.from(raw);
      }
      final before = preview['before'];
      if (white != null && whiteEdit != null) {
        final whiteRoom = whiteEdit.room;
        final current = before?['current'];
        final after = preview['after'];
        final overrides = whiteEdit.settings['profile_overrides'] as Map;
        final effective = current?['effective_profile_settings'];
        if (operation != 'apply_node_preferences_edit' ||
            current?['node_id'] != target.id ||
            current?['parent_id'] != whiteRoom.id ||
            current?['local_profile_settings'] is! Map ||
            effective is! Map ||
            !AgentLights.sameSettings(
                effective['profile_overrides'] ?? {}, whiteEdit.inherited) ||
            after?['node_id'] != target.id ||
            !_sameJson(preview['affected_rooms'], [whiteRoom.id]) ||
            !AgentLights.sameSettings(after?['local_profile_settings'], {
              ...current['local_profile_settings'] as Map,
              'profile_overrides': {
                ...?current['local_profile_settings']['profile_overrides']
                    as Map?,
                ...overrides
              }
            })) {
          throw const FormatException(
              'The hub returned a different light or setting. Request a fresh review.');
        }
        title = 'Fixed white · $white K';
        detail =
            'Only this light in ${targetLabel(whiteRoom)} will use this white during Day and Sleep. Brightness and power keep their current settings.';
      } else if (generated) {
        if (before is! Map ||
            !before.containsKey('current') ||
            before['current'] != null) {
          throw const FormatException(
              'This scene could already exist. Start a new scene review.');
        }
        if (!_sameJson(preview['proposal'], {
          'scene': {
            'id': params['scene_id'],
            'definition': params['definition']
          }
        })) {
          throw const FormatException(
              'The hub returned a different scene. Start a new review.');
        }
      } else if (op == 'plan_home_scene_edit' &&
          target.id.startsWith('chat-') &&
          UuidValidation.isValidUUID(fromString: target.id.substring(5)) &&
          (before is! Map ||
              !_sameJson(_savedScenes[target.id], before['current']))) {
        throw const FormatException(
            'The saved palette changed. Request a fresh review.');
      }
      dispatch = {
        'plan_id': plan,
        'confirmed': true,
        if (op == 'plan_motion_target') 'server_instance_id': instance
      };
      if (documentPlans.containsKey(op)) {
        final apply = preview['apply_arguments'];
        if (apply is! Map || apply['plan_id'] != plan) {
          throw const FormatException('A fresh hub review is required.');
        }
        dispatch = {...CustomerAction.from(apply), 'confirmed': true};
      }
      if (tuning) {
        final apply = preview['apply_arguments'];
        if (preview['operation'] != operation ||
            preview['room_id'] != target.id ||
            (apply is Map && apply['plan_id'] != plan)) {
          throw StateError('Fresh preview required');
        }
        if (apply is Map) dispatch = {...apply, 'confirmed': true};
        final tuned = _describeTuning(params, preview);
        title = tuned.title;
        detail = tuned.detail;
        proof = tuned.proof;
      } else {
        proof = {
          for (final k in [
            'before',
            'proposal',
            'after',
            'review',
            'potentially_affected_rooms',
            'before_profile',
            'after_profile',
            'affected_rooms',
            'before_targets',
            'after_targets',
            'sensor_id',
            'room_id'
          ])
            if (preview.containsKey(k)) k: preview[k]
        };
      }
      final affected = (preview['affected_rooms'] as List? ?? [])
          .whereType<String>()
          .map(nameFor)
          .join(', ');
      description = switch (op) {
        'plan_generated_home_scene' => 'Save ${[
            for (var i = 1; i < args.length; i++) args['color_$i']
          ].join(', ')} at ${args['brightness_percent']}% brightness. You can review applying it to your home after it is saved.',
        'plan_home_scene_edit' =>
          'Apply ${target.name} throughout this installation. Replaces saved Mood bindings. Affected rooms: $affected.',
        'plan_room_tuning' => '${target.name} · ${title!}. ${detail!}',
        'plan_light_schedule_edit' when args.containsKey('delta_minutes') =>
          'Shift ${args['transition'] == 'all' ? 'every enabled timed transition' : 'the selected timed transition'} in ${target.name} by ${args['delta_minutes']} minutes. Affected rooms: $affected.',
        _ when documentPlans.containsKey(op) =>
          preview['curve_notice'] as String? ??
              (comparison != null
                  ? 'Compare the simulated day before applying this change.'
                  : 'Check the proposed settings for ${target.name}.'),
        _ =>
          'Repair ${target.name} motion routing to ${targets[args['room']]!.name}.'
      };
    }
    final digest = sha256
        .convert(utf8.encode(jsonEncode([
          instance,
          target.ref,
          op,
          args,
          proof,
          if (comparison != null) comparison
        ])))
        .toString();
    return AgentReview(target, operation, dispatch, description, proof, digest,
        title: title, detail: detail, dayComparison: comparison);
  }
}

/// The hub's `plan_room_tuning` arguments for a reviewed [setting] and
/// [value]. The hub reads `minimum_brightness` as an integer.
CustomerAction roomTuningArguments(Object? setting, Object? value) {
  if (setting == 'minimum_brightness' &&
      value is num &&
      value == value.roundToDouble() &&
      value >= 1 &&
      value <= 100) {
    return {'setting': setting, 'value': value.toInt()};
  }
  if (setting == 'evening_brightness_width' &&
      value is num &&
      value >= 0.2 &&
      value <= 2.0) {
    return {'setting': setting, 'value': value.toDouble()};
  }
  throw const FormatException('Choose a supported room setting and value.');
}

String _clock(Object? hour) {
  if (hour is! num) return '';
  final minutes = (hour * 60).round() % 1440;
  final h = minutes ~/ 60, m = minutes % 60;
  return '${h % 12 == 0 ? 12 : h % 12}:${m.toString().padLeft(2, '0')} ${h < 12 ? 'am' : 'pm'}';
}

({String title, String detail, CustomerAction proof}) _describeTuning(
    CustomerAction params, CustomerAction preview) {
  final samples = preview['samples'];
  if (samples is! List ||
      samples.length != 2 ||
      samples.any((s) =>
          s is! Map ||
          s['before'] is! Map ||
          s['after'] is! Map ||
          s['before']['brightness'] is! num ||
          s['after']['brightness'] is! num)) {
    throw const FormatException(
        'The hub returned an unexpected preview. Request a new review.');
  }
  final brightness = params['setting'] == 'minimum_brightness';
  final value = params['value'] as num;
  final title = brightness
      ? 'Dimmest brightness $value%'
      : 'Evening brightness width $value';
  final lines = <String, String>{};
  for (final (i, s) in samples.cast<Map>().indexed) {
    final label = i == 0 ? 'At sunset' : 'Two hours later';
    lines['$label (${_clock(s['before']['hour'])})'] =
        '${s['before']['brightness']}% now, ${s['after']['brightness']}% after';
  }
  final notice = preview['curve_notice'];
  final detail = [
    'This room only. Warmth stays the same.',
    for (final e in lines.entries) '${e.key}: ${e.value}.',
    if (notice is String) notice,
  ].join(' ');
  final rooms = (preview['affected_rooms'] as List? ?? [])
      .whereType<Map>()
      .map((r) => r['name'])
      .whereType<String>()
      .toList();
  return (
    title: title,
    detail: detail,
    proof: {
      ...lines,
      if (rooms.isNotEmpty) 'Rooms changed': rooms.join(', '),
      if (notice is String) 'Note': notice,
    }
  );
}

CustomerAction shiftSchedule(CustomerAction definition, int delta,
    [String transition = 'all']) {
  if (delta == 0 || delta.abs() > 720) {
    throw const FormatException('Invalid schedule offset');
  }
  final next = jsonDecode(jsonEncode(definition)) as CustomerAction;
  final timed = (next['transitions'] as List)
      .whereType<Map>()
      .where((tr) =>
          tr['trigger_enabled'] != false &&
          tr['trigger'] is Map &&
          const {'solar', 'scheduled'}.contains(tr['trigger']['kind']) &&
          (transition == 'all' ||
              transition == 'only' ||
              tr['to_mode'] == transition))
      .toList();
  if (transition != 'all' && timed.length != 1) {
    throw const FormatException(
        'Choose the Day or Sleep transition to adjust in this schedule.');
  }
  var changed = false;
  for (final tr in timed) {
    final t = tr['trigger'];
    if (t is! Map || tr['trigger_enabled'] == false) continue;
    if (t['kind'] == 'solar') {
      final minutes = (t['offset_minutes'] as int? ?? 0) + delta;
      if (minutes.abs() > 720) {
        throw const FormatException('Solar offset outside supported range');
      }
      t['offset_minutes'] = minutes;
      changed = true;
    } else if (t['kind'] == 'scheduled') {
      final parts = (t['time'] as String).split(':').map(int.parse).toList();
      final m = (parts[0] * 60 + parts[1] + delta) % 1440;
      t['time'] =
          '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
      changed = true;
    }
  }
  if (!changed) throw const FormatException('No enabled timed transitions');
  return next;
}

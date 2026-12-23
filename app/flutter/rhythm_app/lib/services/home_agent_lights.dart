part of 'home_agent_catalog.dart';

/// Hold the room and the actual displayed lights across a clarification.
typedef AgentLightQuestion = ({
  String request,
  AgentTarget room,
  List<AgentTarget> lights,
});

extension AgentLights on HomeAgentCatalog {
  static const operation = 'plan_node_preferences_edit';

  List<AgentTarget> lightsIn(AgentTarget room) => [
        for (final node in hub.nodes)
          if (node.parentId == room.id && node.kind.isLightDevice)
            if (targets[_client.reference('l', node.id)] case final light?)
              light
      ]..sort((a, b) {
          final order = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          return order == 0 ? a.id.compareTo(b.id) : order;
        });

  String lightLabel(AgentTarget light) =>
      light.name == light.id ? 'Unnamed light' : light.name;

  static int? lightNumber(String text) =>
      LightingChatHub.roomAnswerNumber(text.trim().replaceFirst(
          RegExp(r'^(?:the\s+)?(?:light|lamp|bulb)\s*#?\s*',
              caseSensitive: false),
          ''));

  AgentTarget? lightAnswer(String text, List<AgentTarget> lights) {
    final names = lights.where((t) =>
        LightingChatHub.words(lightLabel(t)) == LightingChatHub.words(text));
    if (names.isNotEmpty) return names.length == 1 ? names.single : null;
    final number = lightNumber(text);
    if (number != null) {
      return number > 0 && number <= lights.length ? lights[number - 1] : null;
    }
    return null;
  }

  bool hasAmbiguousLight(String request) {
    if (LightingChatHub.refersToWholeHome(request) ||
        LightingChatHub.hasExclusion(request)) {
      return false;
    }
    return _namePattern.allMatches(request).any((match) {
      final group = _names[match[0]!.toLowerCase()]!;
      return group.length > 1 &&
          group.every((t) =>
              t.kind == 'l' &&
              hub.nodes.any((n) => n.id == t.id && n.kind.isLightDevice));
    });
  }

  /// Keep a uniquely named bulb scoped to its parent even when the resident
  /// names both. A generic word like "light" is not a specific selection.
  AgentLightQuestion? namedWhiteLight(String text, String redacted) {
    if (!wantsFixedWhite(text) ||
        LightingChatHub.hasExclusion(text) ||
        LightingChatHub.refersToWholeHome(text) ||
        redacted.contains('[ambiguous target]')) {
      return null;
    }
    final mentioned = targets.values.where((t) => redacted.contains(t.ref));
    final devices = mentioned.where((t) => t.kind != 'r');
    if (devices.length != 1 || devices.single.kind != 'l') return null;
    final light = devices.single;
    if (const {'light', 'lamp', 'bulb', 'lights', 'lamps', 'bulbs'}
        .contains(LightingChatHub.words(light.name))) {
      return null;
    }
    final node = hub.nodes
        .where((n) => n.id == light.id && n.kind.isLightDevice)
        .firstOrNull;
    final room = _roomsById[node?.parentId];
    if (room == null || mentioned.any((t) => t != room && t != light)) {
      return null;
    }
    return (request: text, room: room, lights: [light]);
  }

  /// A room and its devices often share words. Resolve the room separately
  /// before considering repeated device names such as "Light".
  List<AgentTarget> roomsIn(String text) => _names.isEmpty
      ? []
      : {
          for (final match in _namePattern.allMatches(text))
            for (final t in _names[match[0]!.toLowerCase()]!)
              if (t.kind == 'r') t
        }.toList()
    ..sort(_roomOrder);

  static bool asksForOneLight(String request) {
    final text = LightingChatHub.words(request);
    return !LightingChatHub.refersToWholeHome(text) &&
        !LightingChatHub.hasExclusion(text) &&
        RegExp(r'\b(?:one (?:of (?:them|these|the|my)|light|lamp|bulb)|(?:light|lamp|bulb) (?:number )?\d+)\b')
            .hasMatch(text) &&
        RegExp(r'\b(?:lights?|lamps?|bulbs?)\b').hasMatch(text);
  }

  static bool wantsFixedWhite(String request) {
    final text = LightingChatHub.words(request);
    return RegExp(r'\bwhite\b').hasMatch(text) &&
        RegExp(r'\b(always|stay|keep|fixed|permanent|permanently|instead of|all day)\b')
            .hasMatch(text) &&
        !RegExp(r'\b(not|never|don t|stop|remove|undo|reset|only at|until|temporarily)\b')
            .hasMatch(text);
  }

  /// Read the actual light. Topology alone cannot prove that the bridge
  /// routes this bulb independently, or that it supports a white point.
  Future<({RhythmRoom node, CustomerAction overrides})> whiteLight(
      AgentTarget light, AgentTarget room) async {
    if (!light.tools.contains(operation) ||
        !hub.catalog.containsAll({
          'apply_node_preferences_edit',
          'read_lighting_state',
          'read_automation_settings',
          'read_profile_curve'
        }) ||
        hub.contract?.operation('apply_node_preferences_edit')?.tier !=
            RhythmAssistantTier.persistentChange) {
      throw const FormatException(
          'This hub doesn’t offer individual light settings in chat.');
    }
    final live = await hub.call('read_lighting_state', {});
    final rows = (live['nodes'] as List? ?? [])
        .whereType<Map>()
        .where((n) => n['id'] == light.id);
    if (rows.length != 1 ||
        rows.single['parent_id'] != room.id ||
        rows.single['kind'] != 'light_device') {
      throw const FormatException(
          'The room’s lights changed. Reopen chat to refresh the list.');
    }
    final node = RhythmRoom.fromJson(CustomerAction.from(rows.single));
    if (node.lightCapabilities?.individualProfileOverrides != true) {
      throw const FormatException(
          'The hub can’t control this light separately from its room.');
    }
    if (node.lightCapabilities?.colorTemperature == null) {
      throw const FormatException(
          'The hub didn’t report a white temperature range for this light.');
    }
    // The editor DTO normalizes parts of a curve to integers. Keep the hub's
    // exact values for inherited fractional brightness, timers and colors.
    final settings = rows.single['profile_settings'];
    if (settings is! Map) {
      throw const FormatException(
          'The hub did not return this light’s settings.');
    }
    return (
      node: node,
      overrides: CustomerAction.from(settings['profile_overrides'] ?? {})
    );
  }

  Future<Set<String>> _activeProfiles(RhythmRoom node) async {
    if (node.profileSettings?.profileId case final String id
        when id.isNotEmpty) {
      return {id};
    }
    final config = await hub.call('read_automation_settings', {});
    final modes = (config['modes'] as List? ?? []).whereType<Map>();
    final ids = <String>{};
    for (final mode in ['day', 'sleep']) {
      final matches = modes.where((row) => row['mode'] == mode);
      if (matches.length != 1 ||
          matches.single['active_profile_id'] is! String) {
        throw const FormatException(
            'I couldn’t verify the Day and Sleep profiles.');
      }
      ids.add(matches.single['active_profile_id'] as String);
    }
    return ids;
  }

  /// Use the same equal endpoints as the bulb editor. Only the selected
  /// temperature and opaque profile references are needed for progress.
  Future<CustomerAction> whiteArguments(RhythmRoom node, int kelvin) async => {
        'profile_settings': {
          'profile_overrides': {
            for (final id in await _activeProfiles(node))
              _alias(id, 'p'): RhythmLightProfileNodeOverride(
                      minColorTemp: kelvin, maxColorTemp: kelvin)
                  .toJson()
          }
        }
      };

  // Recognize only a temperature-only edit. Other preference edits must
  // retain their complete native review and never receive a white-only label.
  static int? whiteTemperature(CustomerAction args) {
    final settings = args['profile_settings'];
    if (args.length != 1 || settings is! Map || settings.length != 1) {
      return null;
    }
    final profiles = settings['profile_overrides'];
    if (profiles is! Map || profiles.isEmpty) return null;
    int? kelvin;
    for (final patch in profiles.values) {
      if (patch is! Map ||
          patch.length != 2 ||
          patch['min_color_temp'] is! int ||
          patch['min_color_temp'] != patch['max_color_temp']) {
        return null;
      }
      kelvin ??= patch['min_color_temp'] as int;
      if (kelvin != patch['min_color_temp']) return null;
    }
    return kelvin;
  }

  /// A child profile entry replaces the parent's entire entry. Keep inherited
  /// bounds, timers and brightness shape locally, including on review reopen.
  Future<
          ({
            AgentTarget room,
            CustomerAction settings,
            CustomerAction inherited
          })>
      _whiteSettings(AgentTarget light, CustomerAction args, int kelvin) async {
    const changed = FormatException(
        'This light or its profiles changed. Request a fresh review.');
    final parent =
        hub.nodes.where((n) => n.id == light.id).firstOrNull?.parentId;
    final room = _roomsById[parent];
    if (room == null) throw changed;
    final (:node, :overrides) = await whiteLight(light, room);
    if (!node.lightCapabilities!.colorTemperature!.supports(kelvin) ||
        !HomeAgentCatalog._sameJson(await whiteArguments(node, kelvin), args)) {
      throw changed;
    }
    final patches = <String, dynamic>{};
    for (final ref
        in (args['profile_settings']['profile_overrides'] as Map).keys) {
      final id = _localReference(ref, required: true);
      final existing = CustomerAction.from(overrides[id] ?? {});
      var curve = existing['curve'];
      if (curve == null) {
        final day = await hub.call('read_profile_curve', {
          'view': 'day',
          'profile_id': id,
          'samples_per_hour': 1,
          'max_steps': 1
        });
        if (day['config']?['id'] != id) throw changed;
        curve = day['config']['curve'];
      }
      if (curve is! Map ||
          !const {'constant', 'super-gaussian'}.contains(curve['type'])) {
        throw const FormatException(
            'This profile doesn’t use a white temperature curve.');
      }
      patches[id] = {
        ...existing,
        if (curve['direct_color'] != null)
          'curve': CustomerAction.from(curve)..remove('direct_color'),
        'min_color_temp': kelvin,
        'max_color_temp': kelvin,
      };
    }
    return (
      room: room,
      inherited: overrides,
      settings: <String, dynamic>{'profile_overrides': patches}
    );
  }

  /// Hub curves are f32. Live state uses their short JSON form while the
  /// preview can carry the corresponding expanded double.
  static bool sameSettings(Object? a, Object? b) {
    if (a is double && b is double) {
      final values = Float32List.fromList([a, b]);
      return values.first == values.last;
    }
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.keys.every((k) => b.containsKey(k) && sameSettings(a[k], b[k]));
    }
    if (a is List && b is List) {
      return a.length == b.length &&
          a.indexed.every((e) => sameSettings(e.$2, b[e.$1]));
    }
    return a == b;
  }

  bool matchesWhiteReceipt(
      CustomerAction step, CustomerAction result, AgentReview? review) {
    if (step['operation'] != operation ||
        step['arguments'] is! Map ||
        whiteTemperature(CustomerAction.from(step['arguments'])) == null) {
      return true;
    }
    final after = result['after'], expected = review?.proof['after'];
    final light = targets[step['target']];
    if (light?.kind != 'l') return light?.kind == 'r';
    if (result['operation'] != 'apply_node_preferences_edit' ||
        after is! Map ||
        after['node_id'] != light!.id ||
        after['local_profile_settings'] is! Map) {
      return false;
    }
    if (expected != null) {
      return sameSettings(
          after['local_profile_settings'], expected['local_profile_settings']);
    }
    // On another phone only the opaque profile references and the reviewed
    // temperature are available. Check every requested endpoint.
    final saved = after['local_profile_settings']['profile_overrides'];
    if (saved is! Map) return false;
    final patches =
        step['arguments']['profile_settings']['profile_overrides'] as Map;
    return patches.entries.every((entry) => saved.entries.any((row) =>
        _client.reference('p', row.key) == entry.key &&
        row.value['min_color_temp'] == entry.value['min_color_temp'] &&
        row.value['max_color_temp'] == entry.value['max_color_temp']));
  }
}

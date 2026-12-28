import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';

import 'customer_assistant_service.dart';

/// A tool call the phone can display completely before dispatch. Room identity
/// always comes from the current hub topology, never from the model.
class LightingProposal {
  LightingProposal._(this.operation, this.arguments, this.label, this.detail);
  final String operation, label, detail;
  final Map<String, dynamic> arguments;

  static const supported = {
    'adjust_room_brightness',
    'adjust_room_warmth',
    'control_room_power',
    'set_room_color',
    'try_room_offset',
  };

  static LightingProposal parse(
      Map<String, dynamic> response, Set<String> tools) {
    final op = response['operation'], args = response['arguments'];
    if (op is! String || !tools.contains(op) || args is! Map<String, dynamic>) {
      throw const FormatException('Unavailable lighting action');
    }
    int number(String key, int min, int max) {
      final v = args[key];
      if (v is! int || v < min || v > max) {
        throw const FormatException('Invalid lighting value');
      }
      return v;
    }

    late String label, detail;
    if (args.length != (op == 'set_room_color' ? 3 : 1)) {
      throw const FormatException('Unexpected arguments');
    }
    switch (op) {
      case 'adjust_room_brightness':
        final delta = number('delta_percent', -100, 100);
        label = '${delta >= 0 ? '+' : ''}$delta brightness points';
        detail = 'Adjusts adaptive brightness and may turn the room on.';
      case 'adjust_room_warmth':
        label = '${number('kelvin', 500, 25000)} K';
        detail =
            'Sets the warmth target while keeping brightness. May turn the room on.';
      case 'control_room_power':
        label = switch (args['power']) {
          'on' => 'Turn lights on',
          'off' => 'Use normal off behavior',
          'hard_off' => 'Turn all managed lights fully off',
          _ => throw const FormatException('Invalid power setting'),
        };
        detail = args['power'] == 'off'
            ? 'Uses Low Glow if the room is configured for it.'
            : 'Applies to the managed lights in this room.';
      case 'set_room_color':
        final hex = ['red', 'green', 'blue']
            .map((k) => number(k, 0, 255).toRadixString(16).padLeft(2, '0'))
            .join()
            .toUpperCase();
        label = 'Try color #$hex';
        detail =
            'A one-minute preview at the current brightness. May turn the lights on.';
      case 'try_room_offset':
        final minutes = number('offset_minutes', -720, 720);
        label =
            'Try ${minutes.abs()} minutes ${minutes < 0 ? 'earlier' : 'later'}';
        detail =
            'Previews that point on the room’s curve for one minute. May turn the lights on.';
      default:
        throw const FormatException('Unsupported lighting action');
    }
    return LightingProposal._(op, Map.unmodifiable(args), label, detail);
  }
}

/// Only fresh observations from managed lights count as device readback.
/// Acknowledging a hub command alone doesn't establish physical output.
({int fresh, int total, String outcome}) lightingEvidence(CustomerAction result) {
  final lights = (result['light_readback'] as List? ?? [])
      .whereType<Map>()
      .where((l) => l['control_scope'] != 'outside_ha_selection')
      .toList();
  final fresh = lights.where((l) => l['verification'] == 'fresh_device_readback' &&
      l['observed'] is Map).length;
  return (
    fresh: fresh,
    total: lights.length,
    outcome: lights.isNotEmpty && fresh == lights.length
        ? 'observed'
        : 'acknowledged'
  );
}

class LightingChatHub {
  LightingChatHub(this.rooms, this.tools, this.call, this.close,
      {this.contract,
      this.canUndo = false,
      this.catalog = const {},
      this.nodes = const []});
  final RhythmAssistantContract? contract;
  final bool canUndo;
  final Set<String> catalog;
  final List<RhythmTopologyNode> nodes;
  final List<RhythmTopologyNode> rooms;
  final Set<String> tools;
  final Future<CustomerAction> Function(String, CustomerAction) call;
  final void Function() close;

  static String words(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .trim();

  /// A scene can be designed without a current room. Explicit room targets
  /// and exclusions stay on the scoped lighting path.
  static bool requestsSceneDesign(String prompt,
      {bool mentionsRoom = false, bool mentionsSavedScene = false}) {
    final text = words(prompt);
    if (mentionsRoom || hasExclusion(text)) return false;
    final theme =
        RegExp(r'\b(scene|vibe|theme|palette|look|mood)\b|\bfeel like\b');
    if (!theme.hasMatch(text)) return false;
    final create = RegExp(
        r'\b(create|design|generate|build|compose|invent)\b|\bmake\b.*\bscene\b');
    return create.hasMatch(text) ||
        (!mentionsSavedScene && refersToWholeHome(text));
  }

  static const _dwelling = r'(?:home|house|apartment|flat)';
  static const _allRooms = r'(?:all (?:the |my |our )?rooms|every room)';
  static const _wholeHome = '(?:(?:whole|entire) $_dwelling'
      '|$_allRooms'
      r'(?! (?:in|on|within)\b)'
      '|$_dwelling ?wide'
      '|(?:throughout|across|(?:everywhere|$_allRooms) in) (?:the |my |our )?$_dwelling'
      r'|everywhere(?! (?:in|on|within|around|inside|else)\b))';
  static final _homeScope = RegExp(r'\b' + _wholeHome + r'\b');
  static final _homeAnswer = RegExp(
      r'^(?:(?:in|for) )?(?:(?:the|our|my) )?' + _wholeHome + r'(?: please)?$');

  static bool refersToWholeHome(String prompt) =>
      _homeScope.hasMatch(words(prompt));

  static bool isWholeHomeAnswer(String text) =>
      _homeAnswer.hasMatch(words(text));

  static const _except =
      '(?:except(?: for)?|exclude|excluding|skip|leave out|but not|other than|apart from|$_wholeHome but)';
  static const exclusionPrefix = r'\b(?:' + _except + r'|leave)\s+';
  static bool hasExclusion(String prompt) => RegExp(
          r'\b' + _except + r'\b|\bleave\b.*\b(?:alone|unchanged|as is|out)\b')
      .hasMatch(words(prompt));

  static String _displayName(RhythmTopologyNode room) =>
      room.name.trim().isEmpty ? 'Unnamed room' : room.name.trim();

  late final Map<String, String> _roomLabels = _buildRoomLabels();

  Map<String, String> _buildRoomLabels() {
    final groups = <String, List<RhythmTopologyNode>>{};
    for (final room in rooms) {
      groups.putIfAbsent(words(_displayName(room)), () => []).add(room);
    }
    final labels = <String, String>{};
    for (final group in groups.entries) {
      final matching = group.value..sort((a, b) => a.id.compareTo(b.id));
      var number = 0;
      for (final room in matching) {
        var label = _displayName(room);
        if (matching.length > 1) {
          do {
            number++;
          } while (groups.containsKey('${group.key} $number'));
          label = '$label ($number)';
        }
        labels[room.id] = label;
      }
    }
    return labels;
  }

  String roomLabel(RhythmTopologyNode room) =>
      _roomLabels[room.id] ?? _displayName(room);

  static int roomOrder(RhythmTopologyNode a, RhythmTopologyNode b) {
    final names = words(_displayName(a)).compareTo(words(_displayName(b)));
    return names == 0 ? a.id.compareTo(b.id) : names;
  }

  /// A number or ordinal refers to the order of the choices shown in this turn.
  static int? roomAnswerNumber(String text) {
    final answer = words(text)
        .replaceFirst(RegExp(r'^the '), '')
        .replaceFirst(RegExp(r' please$'), '');
    const ordinals = [
      'first',
      'second',
      'third',
      'fourth',
      'fifth',
      'sixth',
      'seventh',
      'eighth',
      'ninth',
      'tenth'
    ];
    final ordinal = ordinals.indexOf(answer.replaceFirst(RegExp(r' one$'), ''));
    if (ordinal >= 0) return ordinal + 1;
    final numeric =
        RegExp(r'^(?:(?:number|option) )?(\d+)$').firstMatch(answer);
    if (numeric == null) return null;
    final number = int.tryParse(numeric[1]!);
    if (number == null) return null;
    return RegExp(r'(?:^|\s)[-−]\s*\d').hasMatch(text) ? -number : number;
  }

  RhythmTopologyNode? roomAnswer(
      String text, List<RhythmTopologyNode> choices) {
    final number = roomAnswerNumber(text);
    if (number != null && number > 0 && number <= choices.length) {
      return choices[number - 1];
    }
    final original = words(text).replaceFirst(RegExp(r' please$'), '');
    final location = original.replaceFirst(RegExp(r'^in '), '');
    final answer = location.replaceFirst(RegExp(r'^the '), '');
    if (answer.isEmpty) return null;
    for (final phrase in {original, location, answer}) {
      final named = choices.where((room) =>
          words(roomLabel(room)) == phrase ||
          words(_displayName(room)) == phrase);
      if (named.isNotEmpty) return named.length == 1 ? named.single : null;
    }
    return null;
  }
}

enum LightingChatAccessIssue implements Exception {
  localNetwork,
  owner,
  revoked
}

class LightingChatConnection {
  LightingChatConnection(
      {required this.baseUrl,
      required this.ownerToken,
      required this.local,
      required this.accountId,
      required this.instance,
      required this.current});
  final String baseUrl, accountId, instance;
  final String? ownerToken;
  final bool local;
  final bool Function() current;
  static const _storage = FlutterSecureStorage(
    iOptions:
        IOSOptions(accessibility: KeychainAccessibility.unlocked_this_device),
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  String get _key =>
      'lighting-chat/${Uri.encodeComponent(accountId)}/${Uri.encodeComponent(instance)}';
  void _check() {
    if (!current()) throw StateError('Hub or account changed');
  }

  // A double tap or a second route can open the same room while the hub
  // is issuing access. Share only issuance, never the MCP client or its scope.
  static final _issuing = <String, Future<String>>{};

  Future<String> _issue(String? previous) async {
    _check();
    if (!local) throw LightingChatAccessIssue.localNetwork;
    if (ownerToken?.isNotEmpty != true) throw LightingChatAccessIssue.owner;
    final active = _issuing[_key];
    if (active != null) return active;
    final pending = _issueOnce(previous);
    _issuing[_key] = pending;
    try {
      return await pending;
    } finally {
      _issuing.remove(_key);
    }
  }

  Future<String> _issueOnce(String? previous) async {
    final stored = await _storage.read(key: _key);
    _check();
    if (stored != null && stored != previous) return stored;
    final auth = RhythmAuthApi(baseUrl: baseUrl, authToken: ownerToken);
    try {
      final issued = await auth.createAgentCredential();
      try {
        _check();
        final entry = jsonEncode({'id': issued.id, 'token': issued.token});
        await _storage.write(key: _key, value: entry);
        // Restore the prior revoked entry if the resident left during storage.
        if (!current()) {
          if (stored == null) {
            await _storage.delete(key: _key);
          } else {
            await _storage.write(key: _key, value: stored);
          }
          throw StateError('Hub or account changed');
        }
        return entry;
      } catch (_) {
        await auth.revokeAgentCredential(issued.id);
        rethrow;
      }
    } on DioException catch (error) {
      if ([401, 403].contains(error.response?.statusCode)) {
        throw LightingChatAccessIssue.owner;
      }
      rethrow;
    }
  }

  Future<LightingChatHub> open({bool reconnect = false}) async {
    _check();
    final owned = await openVerifiedOwner();
    if (owned != null) return owned;
    final stored = await _storage.read(key: _key);
    _check();
    final entry = stored ?? await _issue(null);
    try {
      return await _discover(entry);
    } on DioException catch (error) {
      if (error.response?.statusCode != 401) rethrow;
      // Keep a rejected credential until the resident explicitly reconnects.
      // Reopening the screen should respect an owner's revocation.
      if (!reconnect || stored == null || !local) {
        throw LightingChatAccessIssue.revoked;
      }
      return _discover(await _issue(stored));
    }
  }

  /// Plans stay bound to this owner credential. Chat requires a reviewed tap
  /// for saved changes. Voice uses this route only for reads and temporary
  /// adjustments and cannot issue a new credential on failure.
  Future<LightingChatHub?> openVerifiedOwner() async {
    _check();
    final token = ownerToken?.trim();
    if (token == null || token.isEmpty) return null;
    try {
      final status =
          await RhythmAuthApi(baseUrl: baseUrl, authToken: token).getStatus();
      _check();
      if (!status.reportsAuthenticatedRole || !status.hasAuthenticatedOwner) {
        return null;
      }
    } on RhythmApiException catch (error) {
      // Only a hub response can decide authority. Without one, report it.
      if (error.statusCode == null) rethrow;
      return null;
    }
    final dio = Dio(BaseOptions(
      baseUrl: baseUrl.endsWith('/') ? baseUrl : '$baseUrl/',
      connectTimeout: const Duration(seconds: 8),
      sendTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 12),
      followRedirects: false,
      headers: {'Authorization': 'Bearer $token'},
    ));
    final api = RhythmServerApi(dio);
    void close() => dio.close(force: true);
    try {
      final contract = await api.getAssistantContract();
      _check();
      final tools = <String>{
        for (final op in contract?.operations ?? <RhythmAssistantOperation>[])
          if (op.location == 'hub' &&
              op.invocationPath == '/api/assistant/operations/${op.id}' &&
              op.tier != RhythmAssistantTier.ownerOnly &&
              op.tier != RhythmAssistantTier.unknown)
            op.id
      };
      if (contract == null ||
          !tools.contains('explain_room_output') ||
          !tools.contains(RhythmAssistantOperationId.getTopologySnapshot)) {
        close();
        return null;
      }
      Future<CustomerAction> call(String op, CustomerAction args) async {
        _check();
        final CustomerAction result;
        try {
          result = await api.callAssistantOperation(contract, op, args);
        } on DioException catch (error) {
          // MCP reports an operation error as unverified. Keep that meaning
          // when the hub says the change may have applied.
          final body = error.response?.data;
          final detail = body is Map ? body['error'] : null;
          if (detail is Map && detail['mutation_may_have_applied'] == true) {
            throw StateError('The hub could not verify this operation.');
          }
          rethrow;
        }
        _check();
        return result;
      }

      final topology = RhythmAssistantTopologySnapshot.fromJson(
          await call(RhythmAssistantOperationId.getTopologySnapshot, {}));
      if (topology.serverInstanceId != instance) {
        throw const FormatException('Incompatible lighting hub');
      }
      return LightingChatHub(topology.nodes.where((n) => n.isRoom).toList(),
          LightingProposal.supported.intersection(tools), call, close,
          canUndo: tools.contains('undo_room_trial'),
          contract: contract,
          catalog: tools,
          nodes: topology.nodes);
    } catch (_) {
      close();
      rethrow;
    }
  }

  Future<LightingChatHub> _discover(String entry) async {
    _check();
    final token = (jsonDecode(entry) as Map)['token'] as String;
    final mcp = RhythmMcpApi(baseUrl: baseUrl, agentToken: token);
    try {
      final tools = await mcp.discover();
      _check();
      final topology = RhythmAssistantTopologySnapshot.fromJson(
          await mcp.call('get_topology_snapshot', {}));
      _check();
      if (topology.serverInstanceId != instance ||
          !tools.contains('explain_room_output')) {
        throw const FormatException('Incompatible lighting hub');
      }
      final contract =
          await _lightPreferences(mcp, tools, topology.contractSha256);
      _check();
      return LightingChatHub(topology.nodes.where((n) => n.isRoom).toList(),
          LightingProposal.supported.intersection(tools), (op, args) async {
        _check();
        final result = await mcp.call(op, args);
        _check();
        return result;
      }, mcp.close,
          canUndo: tools.contains('undo_room_trial'),
          contract: contract,
          catalog: tools,
          nodes: topology.nodes);
    } catch (_) {
      mcp.close();
      rethrow;
    }
  }

  // A contract can list more operations than this credential can use. Only
  // expose the advertised preference pair to the document planner.
  Future<RhythmAssistantContract?> _lightPreferences(
      RhythmMcpApi mcp, Set<String> tools, String topologyHash) async {
    const plan = 'plan_node_preferences_edit';
    const apply = 'apply_node_preferences_edit';
    if (!tools.containsAll({plan, apply})) return null;
    final RhythmAssistantContract? contract;
    try {
      contract = await mcp.readAssistantContract();
    } on FormatException {
      // An older resource provider can lack this optional contract. Credential
      // errors still propagate through the normal reconnect flow.
      return null;
    }
    if (contract == null ||
        (topologyHash.isNotEmpty && contract.contractSha256 != topologyHash)) {
      return null;
    }
    final preview = contract.operation(plan);
    final commit = contract.operation(apply);
    if (preview == null ||
        commit == null ||
        preview.location != 'hub' ||
        commit.location != 'hub' ||
        preview.tier != RhythmAssistantTier.read ||
        commit.tier != RhythmAssistantTier.persistentChange) {
      return null;
    }
    return RhythmAssistantContract(
        schemaVersion: contract.schemaVersion,
        contractSha256: contract.contractSha256,
        serverVersion: contract.serverVersion,
        topologySnapshotPath: contract.topologySnapshotPath,
        operations: [preview, commit],
        guidanceTopics: contract.guidanceTopics);
  }
}

CustomerAction lightingReading(CustomerAction room) => {
      for (final k in [
        'canonical_power',
        'canonical_brightness',
        'canonical_kelvin',
        'time_offset_minutes',
        'brightness_offset',
        'adaptation_enabled',
        'mode',
        'state'
      ])
        if (room[k] is num ||
            room[k] is bool ||
            const {'day', 'night', 'sleep', 'active', 'off', 'low_glow', 'mood'}
                .contains(room[k]))
          k: room[k],
    };

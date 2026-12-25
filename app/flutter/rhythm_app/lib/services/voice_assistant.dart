import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:rhythm_sdk/rhythm_sdk.dart';
import 'package:uuid/uuid.dart';

import 'analytics_service.dart';
import 'customer_assistant_service.dart';
import 'home_agent_catalog.dart';
import 'home_agent_client.dart';
import 'lighting_chat_service.dart';

class VoiceReply {
  const VoiceReply(this.outcome, this.text, {this.rooms = const {}});
  final VoiceOutcome outcome;
  final String text;
  // The opaque, session-bound reference is returned to Dart only. Never use
  // a spoken label or an ordinal to identify a room after rediscovery.
  final Map<String, String> rooms;

  // The hub accepted every dispatched command. Keep skipped rooms in the
  // outcome without reading a count or a device verification report aloud.
  static VoiceReply done({required bool skippedRooms}) => VoiceReply(
      skippedRooms ? VoiceOutcome.partial : VoiceOutcome.acknowledged, 'Done.');

  static const review = VoiceReply(VoiceOutcome.review,
      'Open AI Assistant in Rhythm to review this change before it’s applied.');
  static const unavailable = VoiceReply(VoiceOutcome.unavailable,
      'Open AI Assistant in Rhythm to check your connection.');
  static const uncertain = VoiceReply(VoiceOutcome.uncertain,
      'I couldn’t verify the result. Check AI Assistant before trying again.');
  static const processing = VoiceReply(VoiceOutcome.processing,
      'Rhythm is still working. Check AI Assistant for the result.');
}

/// One Siri invocation. No inherited local chat focus, saved approvals or
/// retry of a possibly delivered command.
class VoiceAssistant {
  VoiceAssistant(this.client, this.active,
      {this.pollInterval = const Duration(milliseconds: 700)});

  final HomeAgentClient client;
  final bool Function() active;
  final Duration pollInterval;
  bool _submitted = false;
  bool _accepted = false;
  bool _dispatched = false;
  // A timeout while posting the final receipt cannot undo hub acceptance.
  VoiceReply? _hubReply;

  VoiceReply get interrupted {
    if (_hubReply != null) return _hubReply!;
    if (_accepted) return VoiceReply.processing;
    if (_dispatched || _submitted) return VoiceReply.uncertain;
    return VoiceReply.unavailable;
  }

  void _check() {
    if (!active() || !client.current()) throw StateError('Voice request ended');
  }

  Future<VoiceReply> ask(String text, String id,
      {String? roomRef, LightingChatHub? hub}) async {
    try {
      _check();
      if (client.supportsRemoteChat) {
        if (roomRef != null) return VoiceReply.unavailable;
        return await _remote(text, id);
      }
      if (hub == null || hub.contract?.schemaVersion != 1) {
        return VoiceReply.unavailable;
      }
      return await _local(hub, text, id, roomRef);
    } on DioException catch (error) {
      if (_dispatched) return interrupted;
      final response = error.response;
      final data = response?.data;
      if (data is Map && data['reason'] == 'review_pending') {
        return const VoiceReply(VoiceOutcome.review,
            'Review the earlier request in Rhythm’s AI Assistant first.');
      }
      if (response?.statusCode == 429) {
        return const VoiceReply(VoiceOutcome.unavailable,
            'You’ve reached your assistant limit. Try again later.');
      }
      if (response?.statusCode == 409) {
        return const VoiceReply(VoiceOutcome.unavailable,
            'Another request needs attention. Check AI Assistant in Rhythm.');
      }
      if (response?.statusCode == 401 || response?.statusCode == 403) {
        return VoiceReply.unavailable;
      }
      return interrupted;
    } catch (_) {
      return interrupted;
    }
  }

  // The hosted assistant has a dedicated, non-unattended credential. It
  // cannot approve saved changes. Only the owner's app can do that.
  Future<VoiceReply> _remote(String text, String id) async {
    final before = await client.openRemote();
    if (!before.remoteAvailable || before.credentialId == null) {
      return const VoiceReply(VoiceOutcome.unavailable,
          'Connect AI Assistant to your hub in Rhythm first.');
    }
    if (before.running) {
      return const VoiceReply(VoiceOutcome.unavailable,
          'Rhythm is answering another request. Try again shortly.');
    }
    _check();
    _submitted = true;
    var state = await client.sendRemote(id, text, null);
    _accepted = true;
    for (var poll = 0; poll < 20 && state.running; poll++) {
      await Future<void>.delayed(pollInterval);
      _check();
      state = await client.remoteStatus();
    }
    _check();
    if (state.credentialId != before.credentialId) return VoiceReply.uncertain;
    if (state.running) return VoiceReply.processing;
    // Status contains the whole shared conversation. Do not read out another
    // phone's answer, or confuse an old approval with this request.
    final i = state.messages.indexWhere((m) => m.resident && m.id == id);
    if (i < 0) return VoiceReply.uncertain;
    final replies = state.messages.skip(i + 1);
    if (replies.any((m) => m.resident)) return VoiceReply.uncertain;
    if (state.pending.difference(before.pending).isNotEmpty) {
      return VoiceReply.review;
    }
    if (state.error != null) return VoiceReply.uncertain;
    final last = replies
        .where(
            (m) => !m.id.startsWith('hub-receipt-') && m.text.trim().isNotEmpty)
        .lastOrNull;
    return _answer(last?.text);
  }

  VoiceReply _answer(String? text) {
    if (text == null || text.trim().isEmpty) return VoiceReply.uncertain;
    return VoiceReply(
        VoiceOutcome.answered,
        text.length <= 500
            ? text.trim()
            : 'Open AI Assistant in Rhythm to read my reply.');
  }

  Future<VoiceReply> _local(
      LightingChatHub hub, String text, String id, String? roomRef) async {
    final catalog = await HomeAgentCatalog.load(hub, client, voice: true)
      ..shareConfiguration = false;
    VoiceReply clarify(List<AgentTarget> matches) {
      final choices = matches.isEmpty ? catalog.rooms : matches;
      if (roomRef != null || choices.isEmpty) return VoiceReply.unavailable;
      return VoiceReply(VoiceOutcome.clarification, 'Which room?', rooms: {
        for (final room in choices) catalog.targetLabel(room): room.ref
      });
    }

    final selected = catalog.rooms.where((r) => r.ref == roomRef).firstOrNull;
    if (roomRef != null && selected == null) return VoiceReply.unavailable;
    if (RegExp(r'[rscmdhblp]_[0-9a-f]{24}').hasMatch(text)) {
      return VoiceReply.unavailable;
    }
    final prompt = catalog.redact(
        selected == null ? text : catalog.resolveRoomMention(text, selected));
    if (prompt.contains('[ambiguous target]')) {
      return clarify(catalog.ambiguousRooms(text));
    }
    final mentioned =
        catalog.targets.values.where((t) => prompt.contains(t.ref));
    final beforeExclusions = prompt
        .split(RegExp(LightingChatHub.exclusionPrefix, caseSensitive: false))
        .first;
    var whole = LightingChatHub.refersToWholeHome(prompt) ||
        _allLights.hasMatch(LightingChatHub.words(beforeExclusions));
    final outputs = <String, CustomerAction>{};
    final lookup = client.supportsRoomLookup &&
        selected == null &&
        mentioned.isEmpty &&
        !whole &&
        !LightingChatHub.hasExclusion(prompt);
    var focus = selected?.ref ??
        (mentioned.length == 1 && mentioned.first.kind == 'r'
            ? mentioned.first.ref
            : mentioned.isEmpty && !whole && catalog.rooms.length == 1
                ? catalog.rooms.single.ref
                : null);
    final messages = <CustomerAction>[
      {'role': 'user', 'text': prompt}
    ];
    final homeLookup =
        lookup && focus == null && client.supportsWholeHomeAdjustments;
    var scope = await catalog.context(prompt, focus, voiceWholeHome: whole);
    Future<VoiceReply?> prepareHome() async {
      final byRef = {for (final row in scope) row['ref']: row};
      if (scope.isEmpty && LightingChatHub.hasExclusion(prompt)) {
        return const VoiceReply(VoiceOutcome.unavailable,
            'I couldn’t identify every room to leave out. No lights were changed.');
      }
      if (!catalog.rooms.every((r) => byRef.containsKey(r.ref)) ||
          mentioned.any((t) =>
              (t.kind == 'r' || t.kind == 'l') &&
              byRef[t.ref]?['included'] == true)) {
        return _incomplete;
      }
      final included = catalog.rooms
          .where((r) => byRef[r.ref]!['included'] == true)
          .toList();
      if (included.isEmpty) return _incomplete;
      await _eachRoom(included, (room) async {
        final data = await _read(hub, room);
        outputs[room.ref] = data;
        final row = byRef[room.ref]!;
        row['reading'] = lightingReading(data);
        final tools = row['tools'] as List;
        tools.removeWhere((op) =>
            HomeAgentCatalog.voiceTools.contains(op) &&
            (!_temporary(hub, op) || !_eligible(data, op)));
      });
      return null;
    }

    if (whole) {
      final failure = await prepareHome();
      if (failure != null) return failure;
    }
    Future<CustomerAction> turn(String turnId, bool? lookup) {
      _check();
      return client.call(
          'turn',
          catalog.turn(
              id: turnId,
              messages: messages,
              context: scope,
              selected: focus,
              voice: true,
              wholeHome: whole || (homeLookup && lookup == true),
              lookup: lookup));
    }

    var reply = await turn(
        id,
        lookup
            ? true
            : selected != null
                ? false
                : null);
    if (homeLookup &&
        reply['proposed'] == false &&
        reply['select_home'] == true &&
        reply['room_query'] == null) {
      // Let the planner resolve phrases outside the common shortcuts. A
      // lookup cannot execute anything. Collect the actual room set first.
      whole = true;
      scope = await catalog.context(prompt, null, voiceWholeHome: true);
      final failure = await prepareHome();
      if (failure != null) return failure;
      reply = await turn(const Uuid().v4(), null);
    } else if (lookup &&
        reply['proposed'] == false &&
        reply['room_query'] is String) {
      final matches = catalog.roomsMatching(reply['room_query']);
      if (matches.length != 1) return clarify(matches);
      focus = matches.single.ref;
      scope = await catalog.context(focus, focus);
      reply = await turn(const Uuid().v4(), false);
    }
    _check();
    // Advice can include the last plan in the status snapshot.
    if (reply['proposed'] != true) {
      return _answer(catalog.displayText(reply['text'] as String? ?? ''));
    }
    return _apply(catalog, scope, CustomerAction.from(reply['plan']),
        whole ? outputs : null);
  }

  // Keep qualified requests such as "all the lights in the kitchen" local.
  static final _allLights = RegExp(
      r'^(?:please )?(?:(?:turn|switch) (?:on |off )?|dim |brighten |warm |cool |make |set )'
      r'(?:all (?:the |my |our )?lights|every light)'
      r'(?: (?:on|off|up|down|brighter|dimmer|warmer|cooler|red|green|blue|by|to|[0-9]+|percent|please|now))*$');

  static const _incomplete = VoiceReply(VoiceOutcome.unavailable,
      'I couldn’t cover the whole home. No lights were changed. Try a smaller group of rooms.');

  // Bound concurrent LAN requests independently of the size of the home.
  Future<void> _eachRoom<T>(
      List<T> rooms, Future<void> Function(T) visit) async {
    for (var i = 0; i < rooms.length; i += 4) {
      _check();
      await Future.wait(rooms.skip(i).take(4).map(visit));
    }
  }

  Future<CustomerAction> _read(LightingChatHub hub, AgentTarget room) async {
    final output = await hub.call('explain_room_output', {'room_id': room.id});
    if (output['room_id'] != room.id || output['light_readback'] is! List) {
      throw StateError('Room changed');
    }
    return output;
  }

  bool _eligible(CustomerAction output, String op) {
    final lights = (output['light_readback'] as List).whereType<Map>().where(
        (l) =>
            l['light_id'] is String &&
            l['control_scope'] != 'outside_ha_selection');
    if (lights.isEmpty || output['light_breaker_enabled'] == false) {
      return false;
    }
    if (op == 'control_room_power') return true;
    if (output['adaptation_enabled'] == false) return false;
    if (op == 'adjust_room_warmth' &&
        lights.every((l) => l['warmth_capability'] == 'unsupported')) {
      return false;
    }
    return (op != 'adjust_room_brightness' && op != 'adjust_room_warmth') ||
        output['state'] == 'active';
  }

  bool _temporary(LightingChatHub hub, String id) {
    final op = hub.contract?.operation(id);
    return HomeAgentCatalog.voiceTools.contains(id) &&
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

  Future<VoiceReply> _apply(
      HomeAgentCatalog catalog,
      List<CustomerAction> scope,
      CustomerAction plan,
      Map<String, CustomerAction>? outputs) async {
    final planId = plan['id'] as String;
    final expires = plan['expires'] as int;
    final steps =
        (plan['steps'] as List).map((s) => CustomerAction.from(s)).toList();
    final hub = catalog.hub;
    final used = <String>{};
    final reviews = <AgentReview>[];
    // Validate the entire proposal before even preparing its first step.
    bool expired() => expires <= DateTime.now().millisecondsSinceEpoch;
    final batch = client.supportsWholeHomeAdjustments &&
        (outputs != null || steps.length > 1);
    if (steps.isEmpty || steps.length > scope.length || expired()) {
      return VoiceReply.unavailable;
    }
    for (final step in steps) {
      final op = step['operation'] as String;
      final ref = step['target'] as String;
      if (!_temporary(hub, op)) return VoiceReply.review;
      if (step['status'] != 'review' ||
          !used.add(ref) ||
          catalog.targets[ref]?.kind != 'r' ||
          !scope.any((t) =>
              t['ref'] == ref &&
              t['included'] == true &&
              (t['tools'] as List).contains(op))) {
        return VoiceReply.unavailable;
      }
    }
    if (outputs != null) {
      final op = steps.first['operation'];
      final requiredRooms = outputs.keys
          .where((ref) => scope
              .any((t) => t['ref'] == ref && (t['tools'] as List).contains(op)))
          .toSet();
      bool matchesRequest(CustomerAction step) {
        if (step['operation'] != op) return false;
        if (!batch) return true;
        final args = step['arguments'] as Map;
        final first = steps.first['arguments'] as Map;
        // A single scene can start with a different color in each room.
        if (op == HomeAgentCatalog.scenePreview) {
          return args['duration_seconds'] == first['duration_seconds'];
        }
        return mapEquals(args, first);
      }

      if (!steps.every(matchesRequest) ||
          requiredRooms.length != used.length ||
          !used.containsAll(requiredRooms)) {
        // An older planner may propose just the first eight rooms. Discard only
        // this fresh temporary plan so the next request is not blocked.
        await client.call('cancel', {'plan': planId});
        return _incomplete;
      }
    }
    for (final step in steps) {
      final review = await catalog.review(step, client.instance, planId,
          initialOutput: outputs?[step['target']]);
      final lights = review.proof['targets'];
      if (lights is! List || lights.isEmpty) return VoiceReply.unavailable;
      reviews.add(review);
    }
    if (batch) {
      return _applyHome(catalog, steps, reviews, planId, expired,
          outputs?.length ?? steps.length);
    }
    for (final (i, preview) in reviews.indexed) {
      _check();
      if (expired()) return interrupted;
      final key = {'plan': planId, 'index': i, 'digest': preview.digest};
      await client.call('prepare', key);
      final fresh = await catalog.review(steps[i], client.instance, planId);
      _check();
      if (fresh.digest != preview.digest || expired()) return interrupted;
      final claim = await client.call('claim', key);
      final nonce = claim['claim'];
      if (nonce is! String || nonce.isEmpty) return interrupted;
      _check();
      if (expired()) {
        await client.call('receipt', {
          'plan': planId,
          'index': i,
          'claim': nonce,
          'outcome': 'rejected'
        });
        return interrupted;
      }
      final outcome = await _dispatch(hub, fresh);
      final accepted = _hubAccepted(outcome);
      if (accepted && i == reviews.length - 1) {
        // Earlier steps would have stopped this loop on any failed command.
        _hubReply = VoiceReply.done(
            skippedRooms: outputs != null && outputs.length > reviews.length);
      }
      await client.call('receipt',
          {'plan': planId, 'index': i, 'claim': nonce, 'outcome': outcome});
      if (!accepted) {
        if (i > 0 || outcome == 'partial') {
          return const VoiceReply(VoiceOutcome.partial,
              'Only part of the request was verified. Check AI Assistant.');
        }
        return outcome == 'rejected'
            ? const VoiceReply(VoiceOutcome.rejected,
                'The hub rejected that adjustment. Check the room in Rhythm.')
            : VoiceReply.uncertain;
      }
    }
    return _hubReply!;
  }

  static bool _hubAccepted(String outcome) =>
      outcome == 'acknowledged' || outcome == 'observed';

  Future<String> _dispatch(LightingChatHub hub, AgentReview fresh) async {
    _dispatched = true;
    var outcome = 'uncertain';
    try {
      final result = await hub.call(fresh.operation, fresh.arguments);
      if (result['room_id'] == fresh.target.id &&
          result['server_acknowledged'] == true) {
        final unresolved = result['unresolved_node_ids'];
        outcome = unresolved is List && unresolved.isNotEmpty
            ? 'partial'
            : lightingEvidence(result).outcome;
      }
    } on DioException catch (e) {
      if (const [400, 401, 403, 404, 409].contains(e.response?.statusCode)) {
        outcome = 'rejected';
      }
    } catch (_) {
      // A lost response may have changed the lights. Record it once.
    }
    return outcome;
  }

  Future<VoiceReply> _applyHome(
      HomeAgentCatalog catalog,
      List<CustomerAction> steps,
      List<AgentReview> reviews,
      String planId,
      bool Function() expired,
      int requested) async {
    final key = {
      'plan': planId,
      'batch': [
        for (final review in reviews) {'digest': review.digest}
      ]
    };
    _check();
    if (expired()) return interrupted;
    await client.call('prepare', key);
    // Revalidate every room before consuming any execution permission.
    var changed = false;
    await _eachRoom(reviews.indexed.toList(), (entry) async {
      final (i, preview) = entry;
      final output = await _read(catalog.hub, preview.target);
      if (!_eligible(output, preview.operation)) {
        changed = true;
        return;
      }
      final fresh = await catalog.review(steps[i], client.instance, planId,
          initialOutput: output);
      if (fresh.digest != preview.digest) changed = true;
    });
    _check();
    if (changed || expired()) {
      await client.call('cancel', {'plan': planId});
      return _incomplete;
    }
    final claims = (await client.call('claim', key))['claims'];
    if (claims is! List ||
        claims.length != reviews.length ||
        claims.any((c) => c is! String || c.isEmpty) ||
        claims.toSet().length != claims.length) {
      return interrupted;
    }
    final outcomes = List.filled(reviews.length, 'rejected');
    await _eachRoom(reviews.indexed.toList(), (entry) async {
      final (i, preview) = entry;
      if (!expired()) outcomes[i] = await _dispatch(catalog.hub, preview);
    });
    final reply = _homeReply(outcomes, requested);
    _hubReply = reply;
    await client.call('receipt', {
      'plan': planId,
      'batch': [
        for (final (i, outcome) in outcomes.indexed)
          {'claim': claims[i], 'outcome': outcome}
      ]
    });
    return reply;
  }

  VoiceReply _homeReply(List<String> outcomes, int requested) {
    final accepted = outcomes.where(_hubAccepted).length;
    if (accepted == 0) {
      if (outcomes.contains('partial')) {
        return const VoiceReply(VoiceOutcome.partial,
            'The hub couldn’t reach every light. Check the rooms in Rhythm.');
      }
      if (outcomes.contains('uncertain')) return VoiceReply.uncertain;
      return const VoiceReply(
          VoiceOutcome.rejected, 'The hub rejected the whole-home change.');
    }
    if (accepted == outcomes.length) {
      return VoiceReply.done(skippedRooms: accepted < requested);
    }
    return VoiceReply(VoiceOutcome.partial,
        'The hub accepted the change for $accepted of $requested rooms.');
  }
}

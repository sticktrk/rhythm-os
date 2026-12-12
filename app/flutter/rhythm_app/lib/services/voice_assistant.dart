import 'dart:async';

import 'package:dio/dio.dart';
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

  VoiceReply get interrupted {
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
      if (_dispatched) return VoiceReply.uncertain;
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
    final catalog = await HomeAgentCatalog.load(hub, client)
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
    final whole = LightingChatHub.refersToWholeHome(prompt);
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
    var scope = await catalog.context(prompt, focus);
    Future<CustomerAction> turn(String turnId, bool? lookup) {
      _check();
      return client.call(
          'turn',
          catalog.turn(
              id: turnId,
              messages: messages,
              context: scope,
              selected: focus,
              lookup: lookup));
    }

    var reply = await turn(
        id,
        lookup
            ? true
            : selected != null
                ? false
                : null);
    if (lookup && reply['proposed'] == false && reply['room_query'] is String) {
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
    return _apply(catalog, scope, CustomerAction.from(reply['plan']));
  }

  bool _temporary(LightingChatHub hub, String id) {
    final op = hub.contract?.operation(id);
    return LightingProposal.supported.contains(id) &&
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

  Future<VoiceReply> _apply(HomeAgentCatalog catalog,
      List<CustomerAction> scope, CustomerAction plan) async {
    final planId = plan['id'] as String;
    final expires = plan['expires'] as int;
    final steps =
        (plan['steps'] as List).map((s) => CustomerAction.from(s)).toList();
    final hub = catalog.hub;
    final used = <String>{};
    final reviews = <AgentReview>[];
    // Validate the entire proposal before even preparing its first step.
    bool expired() => expires <= DateTime.now().millisecondsSinceEpoch;
    if (steps.isEmpty || steps.length > 8 || expired()) {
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
      final review = await catalog.review(step, client.instance, planId);
      final lights = review.proof['targets'];
      if (lights is! List || lights.isEmpty) return VoiceReply.unavailable;
      reviews.add(review);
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
      _dispatched = true;
      var outcome = 'uncertain';
      try {
        final result = await hub.call(fresh.operation, fresh.arguments);
        if (result['room_id'] == fresh.target.id &&
            result['server_acknowledged'] == true) {
          outcome = lightingEvidence(result).outcome;
        }
      } on DioException catch (e) {
        if (const [400, 401, 403, 404, 409].contains(e.response?.statusCode)) {
          outcome = 'rejected';
        }
      } catch (_) {
        // A lost response may have changed the lights. Record it once.
      }
      await client.call('receipt',
          {'plan': planId, 'index': i, 'claim': nonce, 'outcome': outcome});
      if (outcome != 'acknowledged' && outcome != 'observed') {
        if (i > 0) {
          return const VoiceReply(VoiceOutcome.partial,
              'Only part of the request was verified. Check AI Assistant.');
        }
        return outcome == 'rejected'
            ? const VoiceReply(VoiceOutcome.rejected,
                'The hub rejected that adjustment. Check the room in Rhythm.')
            : VoiceReply.uncertain;
      }
    }
    final rooms = reviews.map((r) => catalog.targetLabel(r.target)).join(', ');
    final first = reviews.first;
    if (reviews.length == 1 && first.operation == 'adjust_room_brightness') {
      final delta = first.arguments['delta_percent'] as int;
      final direction = delta > 0 ? 'increase' : 'decrease';
      return VoiceReply(VoiceOutcome.acknowledged,
          'The hub accepted a ${delta.abs()} point brightness $direction for $rooms.');
    }
    return VoiceReply(VoiceOutcome.acknowledged,
        'The hub accepted the lighting change for $rooms.');
  }
}

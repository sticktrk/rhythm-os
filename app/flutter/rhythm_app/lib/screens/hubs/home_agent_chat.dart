import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:a2ui_flutter/a2ui_flutter.dart' show A2uiSurface;
import 'package:dio/dio.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart'
    show RhythmAssistantOperationId, RhythmAssistantTier, RhythmRoom;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import '../../genui/room_tuning.dart';
import '../../services/analytics_service.dart';
import '../../services/customer_assistant_service.dart';
import '../../services/home_agent_client.dart';
import '../../services/home_agent_catalog.dart';
import '../../services/lighting_chat_service.dart';
import '../../utils/app_color_temperature.dart';
import '../../widgets/assistant_chat_widgets.dart';
import '../../widgets/assistant_day_comparison.dart';
import '../../widgets/solar_orbit.dart' show CelestialColors;

class HomeAgentChat extends StatefulWidget {
  const HomeAgentChat(
      {super.key,
      required this.client,
      required this.hub,
      required this.current,
      this.initialRoomId,
      this.pickPhoto = pickLightingPhoto});
  final HomeAgentClient client;
  final LightingChatHub hub;
  final bool Function() current;
  final String? initialRoomId;
  final Future<Uint8List?> Function(ImageSource) pickPhoto;
  @override
  State<HomeAgentChat> createState() => _HomeAgentChatState();
}

/// Keep text from the last authenticated v2 conversation in memory only.
/// Photos, hub data, interactive controls and approvals are never restored.
class _Transcript {
  final messages = <({bool resident, String text})>[];
  final exchanges = <({String request, String answer})>[];
  String? focus, previousPlan;
  bool? shareConfiguration;

  void add(String text, bool resident) {
    messages.add((resident: resident, text: text));
    if (messages.length > 80) messages.removeAt(0);
  }

  // At most three complete exchanges fit alongside a new request in v2.
  void remember(String request, String answer) {
    if (request.isEmpty ||
        answer.isEmpty ||
        request.length > 3200 ||
        answer.length > 3200) {
      return;
    }
    exchanges.add((request: request, answer: answer));
    if (exchanges.length > 3) exchanges.removeAt(0);
  }
}

class _HomeAgentChatState extends State<HomeAgentChat> {
  final _input = TextEditingController(), _scroll = ScrollController();
  static ((Uri, String, String, String, String), _Transcript)? _recent;
  var _transcript = _Transcript();
  List<({bool resident, String text})> get _messages => _transcript.messages;
  final _reviews = <int, AgentReview>{};
  HomeAgentCatalog? _catalog;
  CustomerAction? _plan, _motion;
  List<CustomerAction> _history = [];
  String? _lastResult;
  String? _checkedSavedPlan;
  Uint8List? _photo;
  String? get _focus => _transcript.focus;
  set _focus(String? value) => _transcript.focus = value;
  ({
    String request,
    List<AgentTarget> rooms,
    bool allowWholeHome
  })? _roomQuestion;
  AgentLightQuestion? _lightQuestion;
  AgentTarget? _identified;
  ({String request, List<AgentTarget> choices})? _itemQuestion;
  ({AgentTarget light, RhythmRoom node, int kelvin})? _white;
  final _reviewErrors = <int, String>{};
  // Generated controls belong to the current turn only.
  late final _tuning = RoomTuningSession(onReview: _reviewTuning);
  String? _surface, _surfaceNote;
  ({String kind, AgentTarget target, CustomerAction data})? _outcome;
  List<CustomerAction>? _changes;
  ({CustomerAction change, CustomerAction review})? _revert;
  ({String roomId, String trialId, num? offset})? _trial;
  bool _showTrial = false;
  bool _busy = false;
  bool _designingScene = false;
  bool get _live => mounted && widget.current();
  List<CustomerAction> get _steps => (_plan?['steps'] as List? ?? [])
      .whereType<Map>()
      .map(CustomerAction.from)
      .toList();
  bool get _pending => _steps.any((s) => s['status'] == 'review');
  // Advice can return the last plan for late receipts on another phone.
  bool get _previousPlan =>
      _plan != null &&
      !_pending &&
      (_transcript.previousPlan == _plan!['id'] ||
          _lastResult == 'advice' ||
          _lastResult == 'photo_advice');

  @override
  void initState() {
    super.initState();
    _run(_open);
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    _tuning.dispose();
    super.dispose();
  }

  void _beginTurn() {
    _clearSurfaces();
    _showTrial = false;
    _changes = null;
    _revert = null;
    _checkedSavedPlan = null;
    if (!_previousPlan && !_pending) {
      for (final (i, step) in _steps.indexed) {
        final review = _reviews[i];
        if (review != null && !_checkable.contains(step['status'])) {
          _transcript.add(
              [
                _catalog!.targetLabel(review.target),
                review.title ?? _operation(step['operation']),
                _status(step['status']),
              ].join(' · '),
              false);
        }
      }
    }
    _transcript.previousPlan = _plan?['id'];
  }

  void _add(String text, {bool resident = false}) {
    if (!_live) return;
    setState(() {
      if (resident) _beginTurn();
      _transcript.add(text, resident);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_live && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.minScrollExtent);
      }
    });
  }

  Future<void> _run(Future<void> Function() fn) async {
    if (!_live || _busy) return;
    setState(() => _busy = true);
    try {
      await fn();
    } catch (e) {
      if (_live &&
          e is DioException &&
          [401, 403, 410].contains(e.response?.statusCode)) {
        setState(_resetConversation);
        _add(
            'Account or home access has changed. Reopen the assistant to check access.');
      } else if (_live) {
        _add(e is DioException && e.response?.statusCode == 429
            ? 'You’ve reached today’s chat limit. Try again tomorrow.'
            : 'That step could not be verified. Refresh progress to check the result.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _open({bool renewSession = false}) async {
    if ((renewSession || widget.client.session == null) &&
        !await widget.client.openSession()) {
      _add('Reopen AI Assistant to reconnect.');
      return;
    }
    if (!_live) return;
    await loadAssistantControlCatalog();
    if (!_live) return;
    final catalog = await HomeAgentCatalog.load(widget.hub, widget.client);
    if (!_live) return;
    final client = widget.client;
    final state = await client.call('status');
    if (!_live) return;
    setState(() {
      final account = client.accountId, session = client.session;
      if (account != null && session != null) {
        final key =
            (client.endpoint, account, client.home, client.instance, session);
        _transcript = _recent?.$1 == key ? _recent!.$2 : _Transcript();
        _recent = (key, _transcript);
      }
      if (_transcript.shareConfiguration == false) {
        catalog.shareConfiguration = false;
      }
      _catalog = catalog;
      final rooms = catalog.rooms;
      final previous = catalog.targets[_focus];
      _focus =
          rooms.where((t) => t.id == widget.initialRoomId).firstOrNull?.ref ??
              (previous != null && {'r', 'l'}.contains(previous.kind)
                  ? previous.ref
                  : rooms.length == 1
                      ? rooms.single.ref
                      : null);
    });
    await _showState(state, prepare: true);
  }

  Future<void> _refresh() async {
    final state = await widget.client.call('status');
    await _showState(state, prepare: true);
  }

  Future<void> _showState(CustomerAction state, {bool prepare = false}) async {
    if (!_live) return;
    final plan =
        state['plan'] is Map ? CustomerAction.from(state['plan']) : null;
    if (plan?['id'] != _plan?['id']) {
      _reviews.clear();
      _reviewErrors.clear();
    }
    setState(() {
      _plan = plan;
      _history = (state['history'] as List? ?? [])
          .whereType<Map>()
          .map(CustomerAction.from)
          .toList();
      _lastResult = state['lastResult'] as String?;
    });
    if (!prepare || plan == null || _catalog == null) return;
    for (final (index, step) in _steps.indexed) {
      if (step['status'] != 'review' || _reviews.containsKey(index)) continue;
      if ((plan['expires'] as num) < DateTime.now().millisecondsSinceEpoch) {
        break;
      }
      late AgentReview preview;
      try {
        preview =
            await _catalog!.review(step, widget.client.instance, plan['id']);
      } on FormatException catch (e) {
        if (_live) setState(() => _reviewErrors[index] = e.message);
        continue;
      }
      if (!_live) return;
      await widget.client.call('prepare',
          {'plan': plan['id'], 'index': index, 'digest': preview.digest});
      if (!_live) return;
      setState(() => _reviews[index] = preview);
    }
  }

  Future<void> _reloadCatalog() async {
    final catalog = await HomeAgentCatalog.load(widget.hub, widget.client);
    if (_live) {
      setState(() {
        catalog.shareConfiguration =
            _catalog?.shareConfiguration ?? catalog.shareConfiguration;
        _catalog = catalog;
      });
    }
  }

  void _askForRoom(String request, List<AgentTarget> candidates,
      {bool allowWholeHome = false}) {
    final catalog = _catalog!;
    _focus = null;
    final rooms = candidates.isEmpty ? catalog.rooms : candidates;
    _roomQuestion = rooms.isEmpty
        ? null
        : (request: request, rooms: rooms, allowWholeHome: allowWholeHome);
    if (rooms.isEmpty) {
      _add('The hub has no rooms yet.');
      return;
    }
    _add('Which room did you mean?');
  }

  void _askForLight(AgentLightQuestion question) {
    _focus = question.room.ref;
    _lightQuestion = question;
    if (question.lights.isEmpty) {
      _add(
          'I can’t find individual lights for this room on the connected hub.');
      return;
    }
    _add('Which light in ${_catalog!.targetLabel(question.room)}?');
  }

  Future<void> _identify(AgentTarget light) => _run(() async {
        if (_lightQuestion?.lights.contains(light) != true) return;
        final response = await widget.hub.call(
            RhythmAssistantOperationId.identifyDevice, {'device_id': light.id});
        if (!_live) return;
        final accepted = response['server_acknowledged'] == true;
        setState(() => _identified = accepted ? light : null);
        _add(accepted
            ? 'If the right light flashed, select the highlighted one.'
            : 'The hub couldn’t identify this light.');
      });

  Future<void> _selectLight(
      AgentLightQuestion question, AgentTarget light, String answer) async {
    final catalog = _catalog!;
    _focus = light.ref;
    if (!AgentLights.wantsFixedWhite(question.request)) {
      final scope = await catalog.context(light.ref, null);
      if (!_live) return;
      await _postTurn(
          answer,
          '${catalog.redact(question.request, light.ref)} (only ${light.ref})',
          scope,
          clarified: true);
      return;
    }
    _input.clear();
    _add(answer, resident: true);
    try {
      final node = (await catalog.whiteLight(light, question.room)).node;
      if (!_live) return;
      final range = node.lightCapabilities!.colorTemperature!;
      final requested =
          RegExp(r'\b(\d{3,5})\s*(?:k|kelvin)\b', caseSensitive: false)
              .firstMatch(question.request);
      final kelvin = range.clamp(int.tryParse(requested?[1] ?? '') ?? 3500);
      _white = (light: light, node: node, kelvin: kelvin);
      _transcript.remember(
          '${catalog.redact(question.request, light.ref)} (only ${light.ref})',
          'Selected ${light.ref} for a white temperature review.');
      _add(
          'Choose the white temperature for ${catalog.lightLabel(light)} in ${catalog.targetLabel(question.room)}.');
    } on FormatException catch (error) {
      if (!_live) return;
      _add(error.message);
      _askForLight(question);
    }
  }

  void _reviewWhite() => _run(() async {
        final choice = _white, catalog = _catalog;
        if (choice == null || catalog == null || _pending) return;
        final arguments =
            await catalog.whiteArguments(choice.node, choice.kelvin);
        if (!_live) return;
        final contract = catalog.modelContract(
            [_sceneContext(choice.light, AgentLights.operation)]);
        final reply = await widget.client.call('propose', {
          'id': const Uuid().v4(),
          'contract': contract,
          'step': {
            'target': choice.light.ref,
            'operation': AgentLights.operation,
            'arguments': arguments
          }
        });
        if (!_live) return;
        setState(_clearSurfaces);
        await _showState(reply, prepare: true);
        if (_live && _pending) {
          unawaited(AnalyticsService()
              .logLightingChatTurn(LightingChatOutcome.proposal));
        }
      });

  Widget _choices(List<AgentTarget> choices, bool enabled,
      {bool allowWholeHome = false}) {
    final catalog = _catalog!;
    Widget choice(
            String label, IconData icon, AgentTarget? target, bool canPick) =>
        ActionChip(
          avatar: Icon(icon, size: 18),
          label: Text(label),
          onPressed: canPick ? () => _send(label, picked: target) : null,
        );
    return ValueListenableBuilder(
      valueListenable: _input,
      builder: (context, draft, _) {
        final canPick = enabled && draft.text.isEmpty && _photo == null;
        if (_lightQuestion != null &&
            choices
                    .map((t) => LightingChatHub.words(catalog.lightLabel(t)))
                    .toSet()
                    .length <
                choices.length &&
            widget.hub.catalog
                .contains(RhythmAssistantOperationId.identifyDevice)) {
          return Column(children: [
            for (final light in choices)
              Row(children: [
                Expanded(
                    child: Align(
                        alignment: Alignment.centerLeft,
                        child: choice(
                            catalog.lightLabel(light),
                            light == _identified
                                ? Icons.check_circle
                                : Icons.lightbulb_outline,
                            light,
                            canPick))),
                TextButton.icon(
                    onPressed: canPick ? () => _identify(light) : null,
                    icon: const Icon(Icons.flash_on),
                    label: const Text('Flash light')),
              ])
          ]);
        }
        return Wrap(spacing: 8, children: [
          for (final target in choices)
            if (_itemQuestion != null)
              choice(catalog.choiceLabel(target), Icons.touch_app_outlined,
                  target, canPick)
            else if (target.kind == 'r')
              choice(catalog.targetLabel(target), Icons.meeting_room_outlined,
                  target, canPick)
            else
              choice(catalog.lightLabel(target), Icons.lightbulb_outline,
                  target, canPick),
          if (allowWholeHome)
            choice('The whole home', Icons.home_outlined, null, canPick),
        ]);
      },
    );
  }

  Widget _whiteCard(bool enabled) {
    final choice = _white!;
    final range = choice.node.lightCapabilities!.colorTemperature!;
    return AssistantReviewCard(children: [
      AssistantReviewHeader(
          target: _catalog!.lightLabel(choice.light),
          title: 'Fixed white · ${choice.kelvin} K',
          operation: AgentLights.operation,
          whiteKelvin: choice.kelvin),
      const SizedBox(height: 10),
      const AssistantNote(
          'Day and Sleep keep their brightness settings. Scenes stay separate.'),
      if (range.minKelvin < range.maxKelvin)
        Slider(
            inactiveColor: CelestialColors.orbitRing,
            activeColor: AppColorTemperature.curveColor(choice.kelvin),
            min: range.minKelvin.toDouble(),
            max: range.maxKelvin.toDouble(),
            divisions: ((range.maxKelvin - range.minKelvin) / 100)
                .round()
                .clamp(1, 245),
            value: choice.kelvin.toDouble(),
            semanticFormatterCallback: (v) => '${v.round()} kelvin',
            onChanged: !enabled
                ? null
                : (v) => setState(() => _white = (
                      node: choice.node,
                      light: choice.light,
                      kelvin: v.round()
                    ))),
      if (range.minKelvin < range.maxKelvin)
        const Padding(
          padding: EdgeInsets.only(left: 12, right: 12, bottom: 12),
          child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [AssistantNote('Warmer'), AssistantNote('Cooler')]),
        ),
      FilledButton(
          onPressed: enabled ? _reviewWhite : null,
          child: const Text('Review change'))
    ]);
  }

  Future<void> _send(String text, {AgentTarget? picked}) => _run(() async {
        final catalog = _catalog;
        final prompt = text.trim(), photo = _photo;
        if (catalog == null || (prompt.isEmpty && photo == null)) return;
        final lightQuestion = _lightQuestion;
        if (lightQuestion != null && photo == null) {
          final lights = lightQuestion.lights;
          final light = lights.contains(picked)
              ? picked
              : catalog.lightAnswer(prompt, lights);
          if (light != null) {
            await _selectLight(lightQuestion, light, prompt);
            return;
          }
          if (AgentLights.lightNumber(prompt) != null ||
              lights.any((t) =>
                  LightingChatHub.words(catalog.lightLabel(t)) ==
                  LightingChatHub.words(prompt))) {
            _input.clear();
            _add(prompt, resident: true);
            _askForLight(lightQuestion);
            return;
          }
        }
        final question = _roomQuestion;
        final candidateAnswers = question == null
            ? <AgentTarget>[]
            : catalog
                .roomsMatching(prompt)
                .where(question.rooms.contains)
                .toList();
        final room = question == null
            ? null
            : question.rooms.contains(picked)
                ? picked
                : catalog.roomAnswer(prompt, question.rooms) ??
                    (candidateAnswers.length == 1
                        ? candidateAnswers.single
                        : null);
        final choseHome = question?.allowWholeHome == true &&
            room == null &&
            LightingChatHub.isWholeHomeAnswer(prompt);
        if (question != null &&
            room == null &&
            !choseHome &&
            (LightingChatHub.roomAnswerNumber(prompt) != null ||
                candidateAnswers.length > 1)) {
          _input.clear();
          _add(prompt, resident: true);
          _askForRoom(question.request,
              candidateAnswers.isEmpty ? question.rooms : candidateAnswers,
              allowWholeHome: question.allowWholeHome);
          return;
        }
        var request = prompt;
        final item = _itemQuestion;
        if (choseHome) {
          request = '${question!.request} (for the whole home)';
        } else if (room != null) {
          request = catalog.resolveRoomMention(question!.request, room);
        } else if (item != null &&
            picked != null &&
            item.choices.contains(picked)) {
          request = catalog.resolveRoomMention(item.request, picked);
        }
        final redacted = catalog.redact(request);
        final namedLight = catalog.namedWhiteLight(request, redacted);
        if (photo == null && namedLight != null) {
          await _selectLight(namedLight, namedLight.lights.single, prompt);
          return;
        }
        if (photo == null &&
            (AgentLights.asksForOneLight(request) ||
                (redacted.contains('[ambiguous target]') &&
                    catalog.hasAmbiguousLight(request)))) {
          final named = room != null ? [room] : catalog.roomsIn(request);
          final focused = catalog.targets[_focus];
          final selected = named.length == 1
              ? named.single
              : named.isEmpty && focused?.kind == 'r'
                  ? focused
                  : null;
          if (selected != null && _canChooseLight) {
            _focus = selected.ref;
            // A clarification may request a picker, never a room change.
            await _postTurn(
                prompt,
                catalog
                    .redact(request, selected.ref)
                    .replaceAll('[ambiguous target]', 'light'),
                [
                  {'ref': selected.ref, 'included': true, 'tools': <String>[]}
                ],
                lightRequest: request);
            return;
          }
          _input.clear();
          _add(prompt, resident: true);
          if (selected == null) {
            _askForRoom(request, named);
          } else {
            _roomQuestion = null;
            _askForLight((
              request: request,
              room: selected,
              lights: catalog.lightsIn(selected)
            ));
          }
          return;
        }
        if (redacted.contains('[ambiguous target]')) {
          final choices = catalog.ambiguousRooms(request);
          _input.clear();
          _add(prompt, resident: true);
          if (choices.isNotEmpty) {
            _askForRoom(request, choices);
          } else {
            _itemQuestion =
                (request: request, choices: catalog.ambiguousTargets(request));
            _add('Which item did you mean?');
          }
          return;
        }
        _roomQuestion = null;
        if (room != null) _focus = room.ref;
        final mentioned = catalog.targets.values
            .where((t) => redacted.contains(t.ref))
            .toList();
        final namedRooms = mentioned.where((t) => t.kind == 'r');
        final mentionsRoom = room != null || namedRooms.isNotEmpty;
        final whole = LightingChatHub.refersToWholeHome(redacted);
        final hasExclusion = LightingChatHub.hasExclusion(redacted);
        final design = (_designingScene && !mentionsRoom && !hasExclusion) ||
            LightingChatHub.requestsSceneDesign(redacted,
                mentionsRoom: mentionsRoom,
                mentionsSavedScene: mentioned.any((t) => t.kind == 'c'));
        if (design &&
            (!widget.client.supportsSceneDrafts ||
                !catalog.canCreateHomeScene)) {
          _input.clear();
          _add(prompt, resident: true);
          _add(
              'Scene creation is unavailable in chat with this hub and assistant version.');
          return;
        }
        if (design || whole || hasExclusion || namedRooms.length > 1) {
          _focus = null;
        }
        final draft = design ? catalog.generatedSceneTarget : null;
        final context = draft == null
            ? await catalog.context(redacted, _focus, _motion)
            : [_sceneContext(draft, 'plan_generated_home_scene')];
        if (!_live) return;
        if (_designingScene != design) setState(() => _designingScene = design);
        if (!whole && mentioned.length == 1 && mentioned.single.kind == 'l') {
          _focus = mentioned.single.ref;
        } else if (!whole && namedRooms.length == 1) {
          final ref = namedRooms.single.ref;
          _focus = context.any((t) => t['ref'] == ref && t['included'] == true)
              ? ref
              : null;
        }
        final lookupAvailable = widget.client.supportsRoomLookup &&
            photo == null &&
            !design &&
            _motion == null &&
            !whole &&
            !hasExclusion;
        final bool? lookup =
            lookupAvailable && (room != null || mentioned.isEmpty)
                ? room == null
                : null;
        await _postTurn(prompt, redacted, context,
            photo: photo,
            scene: design,
            roomLookup: lookup,
            resolvedRequest: request,
            outstandingRequest: lookup == true ? question?.request : null,
            clarified: choseHome || room != null);
      });

  CustomerAction _sceneContext(AgentTarget target, String operation) => {
        'ref': target.ref,
        'included': true,
        'tools': [operation]
      };

  bool get _canChooseLight =>
      widget.client.supportsOutcomeControls &&
      widget.client.supportsLightChoices &&
      widget.client.supportsDocumentPlans;

  Future<void> _postTurn(
      String prompt, String redacted, List<CustomerAction> context,
      {Uint8List? photo,
      bool scene = false,
      bool includeHistory = true,
      bool? roomLookup,
      String? lightRequest,
      String? resolvedRequest,
      String? outstandingRequest,
      bool clarified = false}) async {
    final catalog = _catalog!;
    final history = _transcript.exchanges;
    final priorPairs = outstandingRequest == null ? 3 : 2;
    final original = outstandingRequest == null
        ? redacted
        : catalog.redact(outstandingRequest);
    final clock = Stopwatch()..start();
    final surfaces = lightRequest == null &&
        !scene &&
        photo == null &&
        widget.client.supportsSurfaces &&
        catalog.canTuneRooms;
    var turn = <String, dynamic>{
      'turn': const Uuid().v4(),
      'messages': [
        if (includeHistory)
          for (final pair in history.skip(
              (history.length - priorPairs).clamp(0, history.length))) ...[
            {'role': 'user', 'text': pair.request},
            {'role': 'assistant', 'text': pair.answer},
          ],
        if (outstandingRequest != null) ...[
          {'role': 'user', 'text': original},
          {'role': 'assistant', 'text': 'Which room did you mean?'},
        ],
        {'role': 'user', 'text': redacted}
      ],
      'targets': context,
      if (context.any((row) => row.containsKey('configuration')))
        'share_configuration': true,
      if (catalog.modelContract(context) case final contract?)
        'contract': contract,
      if (widget.client.supportsOutcomeControls) 'outcomes': true,
      if (_canChooseLight && !scene && photo == null) 'light_choices': true,
      if (roomLookup != null) 'room_lookup': roomLookup,
      if (roomLookup == true &&
          catalog.rooms.length == 1 &&
          catalog.rooms.single.ref == _focus)
        'sole_room': true,
      if (lightRequest == null && !scene && _motion != null) 'motion': _motion,
      'selected': scene ? null : _focus,
      if (surfaces) 'surfaces': true
    };
    _input.clear();
    setState(() => _photo = null);
    _add(prompt.isEmpty ? 'Shared a photo' : prompt, resident: true);
    try {
      var reply = await widget.client
          .call(photo == null ? 'turn' : 'photo', turn, photo);
      if (!_live) return;
      final query = reply['room_query'];
      if (roomLookup == true && reply['proposed'] == false && query is String) {
        final matches = catalog.roomsMatching(query);
        if (matches.length != 1) {
          _askForRoom(outstandingRequest ?? prompt, matches,
              allowWholeHome: query.isEmpty);
          unawaited(AnalyticsService().logHomeAgentProgress(
              turn['turn'] as String, 'answered',
              latencyMs: clock.elapsedMilliseconds, steps: 0));
          unawaited(AnalyticsService()
              .logLightingChatTurn(LightingChatOutcome.reply));
          return;
        }
        final inferred = matches.single;
        final scoped = await catalog.context(inferred.ref, inferred.ref);
        if (!_live) return;
        _focus = inferred.ref;
        turn = {
          'turn': const Uuid().v4(),
          'messages': turn['messages'],
          'room_lookup': false,
          if (widget.client.supportsOutcomeControls) 'outcomes': true,
          if (_canChooseLight) 'light_choices': true,
          'targets': scoped,
          if (scoped.any((row) => row.containsKey('configuration')))
            'share_configuration': true,
          if (catalog.modelContract(scoped) case final contract?)
            'contract': contract,
          'selected': inferred.ref,
          if (surfaces) 'surfaces': true
        };
        reply = await widget.client.call('turn', turn);
        if (!_live) return;
      }
      final answer = reply['text'];
      final outcome = reply['outcome'];
      if (widget.client.supportsOutcomeControls &&
          outcome != null &&
          (lightRequest == null ||
              outcome is Map && outcome['component'] == 'choose_light')) {
        await _showOutcome(
            outcome,
            (turn['targets'] as List).cast<CustomerAction>(),
            lightRequest ?? outstandingRequest ?? resolvedRequest ?? prompt);
        if (!_live) return;
      }
      final room = catalog.targets[_focus];
      if (lightRequest != null && _lightQuestion == null && room != null) {
        // Keep the room if a model replies with a prose clarification.
        _askForLight((
          request: lightRequest,
          room: room,
          lights: catalog.lightsIn(room)
        ));
      } else if (answer is String &&
          answer.isNotEmpty &&
          _roomQuestion == null &&
          _lightQuestion == null) {
        var visible = answer;
        for (final t in catalog.targets.values) {
          visible = visible.replaceAll(t.ref, catalog.targetLabel(t));
        }
        _add(visible);
      }
      if (surfaces && reply['a2ui'] != null) await _showSurface(reply['a2ui']);
      if (!_live) return;
      if (_roomQuestion == null && _lightQuestion == null && answer is String) {
        // Store the resolved request once. Local pickers, failed sends and
        // display labels aren't part of the next inference.
        final target = _focus;
        final grounded = (clarified || query is String) &&
            target != null &&
            !original.contains(target);
        _transcript.remember(grounded ? '$original ($target)' : original,
            catalog.redact(answer));
      }
      unawaited(AnalyticsService().logHomeAgentProgress(
          turn['turn'] as String, 'answered',
          latencyMs: clock.elapsedMilliseconds,
          steps: (reply['plan']?['steps'] as List?)?.length ?? 0));
      await _showState(reply, prepare: true);
      if (_live && scene) {
        setState(() => _designingScene =
            !_pending && reply['proposed'] != true && includeHistory);
      }
      unawaited(AnalyticsService().logLightingChatTurn(reply['proposed'] == true
          ? LightingChatOutcome.proposal
          : LightingChatOutcome.reply));
    } on DioException catch (e) {
      if (!_live) return;
      await _refresh();
      final code = e.response?.data;
      if (_live &&
          scene &&
          includeHistory &&
          !_pending &&
          code is Map &&
          const {
            'invalid_scene_draft',
            'invalid_proposal',
            'inference_unavailable',
            'inference_timeout'
          }.contains(code['error'])) {
        setState(() => _designingScene = true);
        _add(
            'I couldn’t prepare that palette. Try describing the colors or mood again.');
        return;
      }
      rethrow;
    } catch (_) {
      if (_live) await _refresh();
      rethrow;
    }
  }

  void _clearSurfaces() {
    _tuning.clear();
    _roomQuestion = null;
    _lightQuestion = null;
    _identified = null;
    _itemQuestion = null;
    _white = null;
    _surface = null;
    _surfaceNote = null;
    _outcome = null;
  }

  /// Shows a Worker-described room setting under the turn's last bubble,
  /// seeded with the hub's own values, or a short note when it cannot be.
  Future<void> _showSurface(Object? messages) async {
    final catalog = _catalog!;
    String? unused, note;
    try {
      final request =
          _tuning.accept(messages, (ref) => catalog.targets[ref]?.kind == 'r');
      if (!_live) return;
      unused = request.surfaceId;
      final room = catalog.targets[request.target]!;
      final values = await catalog.roomTuning(room, request.setting);
      if (!_live) return;
      if (values == null) {
        note =
            '${catalog.targetLabel(room)} isn’t following its daily lighting right now, so this setting can’t be changed in chat.';
      } else {
        _tuning.seed(request,
            roomName: catalog.targetLabel(room),
            current: values.current,
            minimum: values.minimum,
            maximum: values.maximum);
        unused = null;
        setState(() => _surface = request.surfaceId);
      }
    } on FormatException {
      note = 'That room setting couldn’t be shown. Describe the change again.';
    } on DioException {
      note = 'The hub didn’t share this room’s current setting. Try again.';
    } finally {
      if (unused != null) _tuning.discard(unused);
    }
    if (note != null && _live) setState(() => _surfaceNote = note);
  }

  /// The resident reviewed a room setting on the phone. The Worker records
  /// the phone-built step without inference; the native review card follows.
  void _reviewTuning(RoomTuningChoice choice) => _run(() async {
        final reply = await widget.client.call('propose', {
          'id': const Uuid().v4(),
          'step': {
            'target': choice.target,
            'operation': 'plan_room_tuning',
            'arguments': roomTuningArguments(choice.setting, choice.value)
          }
        });
        if (!_live) return;
        setState(_clearSurfaces);
        await _showState(reply, prepare: true);
      });

  AgentTarget? _savedScene(String planId, CustomerAction step) {
    if (step['operation'] != 'plan_generated_home_scene' ||
        !const {'verified', 'awaiting_owner', 'uncertain', 'claimed'}
            .contains(step['status'])) {
      return null;
    }
    return _catalog?.savedGeneratedScene(
        planId, CustomerAction.from(step['arguments']));
  }

  Future<void> _useScene(String planId, int index, CustomerAction step) =>
      _run(() async {
        await _reloadCatalog();
        if (!_live) return;
        final saved = _savedScene(planId, step);
        if (saved == null) {
          _add('The saved scene changed or was removed. Request a new review.');
          return;
        }
        if (step['status'] == 'awaiting_owner' && step['receipt'] is String) {
          // The exact saved scene also settles a save whose owner receipt expired.
          await widget.client.call('receipt', {
            'plan': planId,
            'index': index,
            'receipt': step['receipt'],
            'outcome': 'verified'
          });
          if (!_live) return;
        }
        await _postTurn(
            'Use ${saved.name} across the home.',
            'Apply ${saved.ref} to the whole home.',
            [_sceneContext(saved, 'plan_home_scene_edit')],
            scene: true,
            includeHistory: false);
      });

  Future<void> _showOutcome(
      Object? raw, List<CustomerAction> offered, String prompt) async {
    if (!validOutcome(raw)) throw const FormatException('Unsupported control');
    final ref = (raw as Map)['target'] as String,
        kind = raw['component'] as String;
    final target = _catalog!.targets[ref];
    if (target?.kind != 'r' ||
        !offered.any((t) =>
            t['ref'] == ref &&
            (t['included'] == true || kind == 'choose_room'))) {
      return;
    }
    var data = <String, dynamic>{};
    if (kind == 'choose_room') {
      _askForRoom(prompt, _catalog!.rooms);
      return;
    } else if (kind == 'choose_light') {
      if (!_canChooseLight ||
          offered.where((t) => t['included'] == true).length != 1) {
        return;
      }
      _askForLight(
          (request: prompt, room: target!, lights: _catalog!.lightsIn(target)));
      return;
    } else if (kind == 'explain_room') {
      data =
          await widget.hub.call('explain_room_output', {'room_id': target!.id});
      if (data['room_id'] != target.id || data['explanation'] is! Map) return;
    } else if ({'day_comparison', 'color_timeline'}.contains(kind)) {
      if (widget.hub.contract
              ?.operation('read_profile_curve')
              ?.inputSchema['properties']?['room_id'] ==
          null) {
        return;
      }
      final day = await widget.hub
          .call('read_profile_curve', {'room_id': target!.id, 'view': 'day'});
      if (day['room_id'] != target.id) return;
      data = {'samples': await daySamples(day['day_comparison'])};
    }
    if (!_live) return;
    if (_messages.isEmpty) _add(_catalog!.targetLabel(target!));
    setState(() => _outcome = (kind: kind, target: target!, data: data));
  }

  Widget _outcomeCard(
      ({String kind, AgentTarget target, CustomerAction data}) chosen,
      bool enabled) {
    final (:kind, :target, :data) = chosen;
    final trial = _trial;
    switch (kind) {
      case 'day_comparison':
      case 'color_timeline':
        return AssistantReviewCard(children: [
          Text(_catalog!.targetLabel(target)),
          AssistantDayComparison(
              samples: data['samples'],
              readOnly: true,
              showColors: kind == 'color_timeline')
        ]);
      case 'explain_room':
        final explanation = data['explanation'] as Map;
        String label(String key) => key.replaceAll('_', ' ');
        final blocked = (explanation['automation_suppressed_by'] as List? ?? [])
            .whereType<String>()
            .map(label);
        final lamps = (data['light_readback'] as List? ?? [])
            .whereType<Map>()
            .where((lamp) =>
                lamp['control_scope'] == 'ha_selected' &&
                lamp['adaptation_enabled'] is bool)
            .toList();
        final names = {for (final node in widget.hub.nodes) node.id: node.name};
        return AssistantReviewCard(children: [
          Text(_catalog!.targetLabel(target)),
          Text(
              'Current output uses ${label(explanation['output_rule'] ?? 'current profile')}.'),
          if (blocked.isNotEmpty)
            Text('Automation is paused by ${blocked.join(', ')}.'),
          for (final (i, lamp) in lamps.indexed)
            Text('${names[lamp['light_id']] ?? 'Lamp ${i + 1}'} · '
                '${lamp['adaptation_enabled'] == true ? 'Adapting' : 'Adaptation paused'}')
        ]);
      case 'try_now':
        if (!widget.hub.tools.contains('try_room_offset')) {
          return const SizedBox.shrink();
        }
        return AssistantReviewCard(children: [
          Text(
              'Try the daily curve in ${_catalog!.targetLabel(target)} for one minute'),
          Wrap(spacing: 8, children: [
            for (final minutes in [-60, 60])
              OutlinedButton(
                  onPressed: enabled ? () => _tryOffset(target, minutes) : null,
                  child:
                      Text(minutes < 0 ? 'One hour earlier' : 'One hour later'))
          ])
        ]);
      case 'keep_or_revert':
        if (trial == null || trial.roomId != target.id) {
          return const AssistantNote(
              'There is no current preview for this room.');
        }
        return _trialControls(target, enabled);
      default:
        return const SizedBox.shrink();
    }
  }

  Future<void> _tryOffset(AgentTarget target, int minutes) => _run(() async {
        final result = await widget.hub.call('try_room_offset',
            {'room_id': target.id, 'offset_minutes': minutes});
        if (!_live) return;
        if (result['room_id'] != target.id || result['trial_id'] is! String) {
          throw StateError('Unverified preview');
        }
        setState(_clearSurfaces);
        _showTrial = true;
        setState(() => _trial = (
              roomId: target.id,
              trialId: result['trial_id'] as String,
              offset: minutes
            ));
        _add(
            'The hub started a one-minute preview in ${_catalog!.targetLabel(target)}.');
      });

  Widget _trialControls(AgentTarget target, bool enabled) =>
      Wrap(spacing: 8, children: [
        if (_trial?.offset != null &&
            widget.client.supportsDocumentPlans &&
            target.tools.contains('plan_room_offset'))
          OutlinedButton(
              onPressed: enabled ? () => _keepTrial(target) : null,
              child: const Text('Review keeping this offset')),
        if (widget.hub.canUndo)
          OutlinedButton.icon(
              onPressed: enabled ? _undoTrial : null,
              icon: const Icon(Icons.undo),
              label: const Text('Undo preview'))
      ]);

  Future<void> _keepTrial(AgentTarget target) => _run(() async {
        final trial = _trial;
        if (trial == null ||
            trial.offset == null ||
            trial.roomId != target.id) {
          return;
        }
        final ended = await widget.hub.call('undo_room_trial',
            {'room_id': trial.roomId, 'trial_id': trial.trialId});
        if (!_live) return;
        if (ended['room_id'] != target.id ||
            ended['server_acknowledged'] != true) {
          throw StateError('Preview has changed');
        }
        setState(() => _trial = null);
        final contract = _catalog!
            .modelContract([_sceneContext(target, 'plan_room_offset')]);
        final reply = await widget.client.call('propose', {
          'id': const Uuid().v4(),
          'contract': contract,
          'step': {
            'target': target.ref,
            'operation': 'plan_room_offset',
            'arguments': {'offset_minutes': trial.offset}
          }
        });
        await _showState(reply, prepare: true);
      });

  void _configurationSharing() {
    final catalog = _catalog;
    if (_live && catalog != null) {
      setState(() {
        catalog.shareConfiguration = !catalog.shareConfiguration;
        // Prior replies can quote a named scene or a previous configuration.
        // Keep them on screen and start the next inference with fresh context.
        _transcript.shareConfiguration = catalog.shareConfiguration;
        _transcript.exchanges.clear();
        _clearSurfaces();
      });
    }
  }

  Future<void> _historyMenu() => _run(() async {
        final result = await widget.hub.call('read_change_history', {});
        if (!_live || result['changes'] is! List) return;
        setState(() {
          _changes = (result['changes'] as List)
              .whereType<Map>()
              .map(CustomerAction.from)
              .toList();
          _revert = null;
        });
      });

  Future<void> _reviewRevert(CustomerAction change) => _run(() async {
        final review = await widget.hub
            .call('plan_revert_change', {'change_id': change['change_id']});
        if (!_live) return;
        final op = review['operation'];
        if (review['reverts_change_id'] != change['change_id'] ||
            review['apply_arguments']?['plan_id'] != review['plan_id'] ||
            review['server_instance_id'] != widget.client.instance ||
            op is! String ||
            !op.startsWith('apply_') ||
            !widget.hub.catalog.contains(op) ||
            review['plan_id'] is! String) {
          throw const FormatException(
              'The original change can no longer be reverted.');
        }
        setState(() => _revert = (change: change, review: review));
      });

  Future<void> _applyRevert() => _run(() async {
        final review = _revert!.review;
        setState(() => _revert = null);
        final result = await widget.hub.call(review['operation'], {
          if (review['apply_arguments'] is Map)
            ...CustomerAction.from(review['apply_arguments']),
          'plan_id': review['plan_id'],
          'confirmed': true,
        });
        if (!_live) return;
        final verified = result['server_instance_id'] ==
                widget.client.instance &&
            result['operation'] == review['operation'] &&
            result['plan_id'] == review['plan_id'] &&
            (result['status'] == 'applied' ||
                (result['status'] == 'acknowledged' &&
                    result['result'] is Map &&
                    result['result']['canonical_readback_verified'] == true));
        _add(verified
            ? 'The hub restored the previous settings.'
            : result['status'] == 'awaiting_owner_approval'
                ? 'The owner can review the restoration in Assistant access.'
                : 'Check the hub’s current settings to verify the restoration.');
        setState(() => _changes = null);
      });

  Future<void> _undoTrial() => _run(() async {
        final trial = _trial!;
        final reply = await widget.hub.call('undo_room_trial',
            {'room_id': trial.roomId, 'trial_id': trial.trialId});
        if (!_live) return;
        setState(() => _trial = null);
        _add(reply['room_id'] == trial.roomId &&
                reply['server_acknowledged'] == true
            ? 'The hub ended the preview.'
            : 'Check the room to verify the preview ended.');
      });

  Future<void> _apply() => _run(() async {
        final planId = _plan!['id'];
        unawaited(AnalyticsService()
            .logHomeAgentProgress(planId, 'approved', steps: _steps.length));
        for (final (i, step) in _steps.indexed) {
          if (!_live || step['status'] != 'review') continue;
          final preview = _reviews[i];
          if (preview == null) return;
          // Re-read current scope just before consuming permission to dispatch.
          // For saved settings the hub validates the original reviewed plan on apply.
          if (LightingProposal.supported.contains(preview.operation)) {
            final fresh =
                await _catalog!.review(step, widget.client.instance, planId);
            if (fresh.digest != preview.digest) {
              _add(
                  'The room’s managed lights changed. Skip this plan and request a new review.');
              return;
            }
          }
          final claim = await widget.client.call(
              'claim', {'plan': planId, 'index': i, 'digest': preview.digest});
          if (!_live) return;
          final nonce = claim['claim'];
          if (nonce is! String) {
            await _refresh();
            return;
          }
          await _showState(claim);
          String outcome = 'uncertain';
          String? receipt;
          try {
            final res =
                await widget.hub.call(preview.operation, preview.arguments);
            if (!_live) return;
            if (widget.hub.canUndo &&
                res['room_id'] == preview.target.id &&
                res['trial_id'] is String &&
                {'set_room_color', 'try_room_offset'}
                    .contains(preview.operation)) {
              _showTrial = true;
              setState(() => _trial = (
                    roomId: preview.target.id,
                    trialId: res['trial_id'] as String,
                    offset: preview.arguments['offset_minutes'] as num?
                  ));
            }
            if (preview.operation == 'start_motion_walk' &&
                res['status'] == 'walk_started' &&
                res['walk_id'] is String) {
              outcome = 'walk_started';
              receipt = res['walk_id'];
            } else if (res['status'] == 'awaiting_owner_approval' &&
                res['plan_id'] is String &&
                res['plan_id'] == preview.arguments['plan_id']) {
              outcome = 'awaiting_owner';
              receipt = res['plan_id'];
            } else if (step['operation'] == 'plan_generated_home_scene') {
              if (res['server_instance_id'] == widget.client.instance &&
                  res['operation'] == 'apply_scene_edit' &&
                  res['status'] == 'applied' &&
                  res['after']?['id'] ==
                      HomeAgentCatalog.generatedSceneId(planId)) {
                await _reloadCatalog();
                if (!_live) return;
                if (_catalog!.savedGeneratedScene(
                        planId, CustomerAction.from(step['arguments'])) !=
                    null) {
                  outcome = 'verified';
                }
              }
            } else if (res['server_instance_id'] == widget.client.instance &&
                (_catalog?.documentPlans.containsKey(step['operation']) !=
                        true ||
                    (res['operation'] == preview.operation &&
                        res['plan_id'] == preview.arguments['plan_id'])) &&
                _catalog!.matchesWhiteReceipt(step, res, preview) &&
                (res['canonical_readback_verified'] == true ||
                    (res['status'] == 'applied' &&
                        (res.containsKey('after') ||
                            res.containsKey('canonical_readback'))))) {
              outcome = 'verified';
            } else if (res['server_instance_id'] == widget.client.instance &&
                ['queued', 'partially_applied'].contains(res['status'])) {
              outcome = res['status'] == 'queued' ? 'queued' : 'partial';
            } else if (res['room_id'] == preview.target.id &&
                res['server_acknowledged'] == true) {
              final lights = (res['light_readback'] as List? ?? [])
                  .whereType<Map>()
                  .where((l) => l['control_scope'] != 'outside_ha_selection')
                  .toList();
              final fresh = lights
                  .where((l) =>
                      l['verification'] == 'fresh_device_readback' &&
                      l['observed'] is Map)
                  .length;
              outcome = lights.isNotEmpty && fresh == lights.length
                  ? 'observed'
                  : 'acknowledged';
              _add(
                  '${_catalog!.targetLabel(preview.target)}: the hub accepted the adjustment. Fresh readings from $fresh of ${lights.length} managed lights.');
            }
          } catch (e) {
            if (e is DioException &&
                [400, 401, 403, 404, 409].contains(e.response?.statusCode)) {
              outcome = 'rejected';
            }
          }
          if (!_live) return;
          final reply = await widget.client.call('receipt', {
            'plan': planId,
            'index': i,
            'claim': nonce,
            'outcome': outcome,
            if (receipt != null) 'receipt': receipt
          });
          unawaited(AnalyticsService().logHomeAgentProgress(planId, outcome));
          await _showState(reply);
        }
      });
  Future<void> _inspect(String planId, int index, CustomerAction step) =>
      _run(() async {
        if (step['status'] == 'walk_started') {
          try {
            final data = await widget.hub
                .call('inspect_motion_walk', {'walk_id': step['receipt']});
            if (!_live ||
                data['server_instance_id'] != widget.client.instance) {
              return;
            }
            final rawStage = data['stage'];
            final stage = const {
              'detected',
              'routed',
              'suppressed',
              'command_not_needed',
              'command_queued',
              'command_attempted',
              'command_acknowledged',
              'no_command_issued',
              'command_uncertain'
            }.contains(rawStage)
                ? rawStage
                : 'waiting';
            final fresh = (data['lights'] as List? ?? [])
                .whereType<Map>()
                .where((l) => l['readback'] == 'fresh_device_readback')
                .length;
            _motion = {
              'sensor': step['target'],
              'room': step['arguments']['room'],
              'stage': stage,
              'detected': data['detected_at_epoch_ms'] != null,
              'missing_target': data['reason'] == 'missing_target',
              'fresh': fresh.clamp(0, 255)
            };
            final next = data['next_check'] ?? '';
            _add('Motion test: ${data['reason'] ?? data['status']}. $next');
            final lights =
                (data['lights'] as List? ?? []).whereType<Map>().toList();
            _add(
                'Detection: ${data['detected_at_epoch_ms'] == null ? 'none yet' : 'recorded'}. Routing: ${data['routed_targets'] is List ? (data['routed_targets'] as List).length : 0} targets. Fresh lamp readings: ${lights.where((l) => l['readback'] == 'fresh_device_readback').length}.');
          } catch (_) {
            _motion = null;
            _add(
                'This walk is unavailable or expired. Ask to start a fresh walk.');
          }
        } else if (step['status'] == 'awaiting_owner') {
          final receipt = step['receipt'];
          final res =
              await widget.hub.call('read_plan_outcome', {'plan_id': receipt});
          if (!_live) return;
          final isDraft = step['operation'] == 'plan_generated_home_scene';
          final isHomeApply = step['operation'] == 'plan_home_scene_edit';
          final isTuning = step['operation'] == 'plan_room_tuning';
          final isDocument =
              _catalog?.documentPlans.containsKey(step['operation']) == true;
          if ((((isDraft || isHomeApply) &&
                      widget.client.supportsSceneDrafts) ||
                  isTuning ||
                  isDocument) &&
              res['plan_id'] == receipt) {
            if (isDraft) await _reloadCatalog();
            if (!_live) return;
            String? outcome;
            if (res['status'] == 'declined') {
              outcome = 'rejected';
            } else if (res['server_instance_id'] == widget.client.instance) {
              if (isDraft &&
                  res['operation'] == 'apply_scene_edit' &&
                  res['status'] == 'applied' &&
                  res['after']?['id'] ==
                      HomeAgentCatalog.generatedSceneId(planId) &&
                  _savedScene(planId, step) != null) {
                outcome = 'verified';
              } else if (isHomeApply &&
                  res['operation'] == 'apply_home_scene_edit') {
                outcome = switch (res['status']) {
                  'queued' => 'queued',
                  'partially_applied' => 'partial',
                  'applied' when res['after'] is Map => 'verified',
                  _ => null
                };
              } else if (isDocument &&
                  !isDraft &&
                  !isHomeApply &&
                  !isTuning &&
                  widget.hub.contract
                          ?.operation(res['operation'] ?? '')
                          ?.tier ==
                      RhythmAssistantTier.persistentChange &&
                  res['status'] == 'applied' &&
                  _catalog!.matchesWhiteReceipt(step, res,
                      planId == _plan?['id'] ? _reviews[index] : null) &&
                  (res['canonical_readback_verified'] == true ||
                      res.containsKey('after') ||
                      res.containsKey('canonical_readback'))) {
                outcome = 'verified';
              } else if (isTuning &&
                  res['operation'] == 'apply_room_tuning' &&
                  res['status'] == 'applied' &&
                  res['canonical_readback_verified'] == true) {
                outcome = 'verified';
              }
            }
            if (outcome != null) {
              final state = await widget.client.call('receipt', {
                'plan': planId,
                'index': index,
                'receipt': receipt,
                'outcome': outcome
              });
              if (!_live) return;
              if (isDraft && outcome == 'verified') _checkedSavedPlan = planId;
              await _showState(state);
              if (planId != _plan?['id'] || _previousPlan) {
                _add(isDraft && outcome == 'verified'
                    ? 'Your scene is saved on the hub.'
                    : _status(outcome));
              }
              return;
            }
          }
          _add('Owner review: ${res['status'] ?? 'unknown'}.');
        } else if (step['operation'] == 'plan_generated_home_scene') {
          await _reloadCatalog();
          if (!_live) return;
          final saved = _savedScene(planId, step);
          _add(saved == null
              ? 'The hub has no matching saved scene.'
              : '${saved.name} is saved on the hub.');
        } else {
          final target = _catalog?.targets[step['target']];
          if (target?.kind == 'r') {
            final r = await widget.hub
                .call('explain_room_output', {'room_id': target!.id});
            _add(
                '${_catalog!.targetLabel(target)} now targets ${r['canonical_brightness']}% at ${r['canonical_kelvin']} K. The earlier command outcome is uncertain.');
          } else {
            _add(
                'Check the current settings on your hub before preparing another change.');
          }
        }
      });
  Future<void> _pick(ImageSource source) => _run(() async {
        try {
          final photo = await widget.pickPhoto(source);
          if (_live && photo != null) setState(() => _photo = photo);
        } on PlatformException {
          _add(source == ImageSource.camera
              ? 'The camera is unavailable. You can choose an existing photo or keep chatting.'
              : 'The photo library is unavailable. You can keep chatting.');
        } on FormatException {
          _add(
              'That image could not be attached. You can choose a smaller still or keep chatting.');
        }
      });
  void _startScene() {
    setState(() {
      _beginTurn();
      _designingScene = true;
      _roomQuestion = null;
      _focus = null;
    });
    _add('What colors or mood would you like for the scene?');
  }

  void _resetConversation() {
    _recent = null;
    _transcript = _Transcript();
    _catalog = null;
    _changes = null;
    _revert = null;
    _trial = null;
    _history = [];
    _motion = null;
    _roomQuestion = null;
    _designingScene = false;
    _checkedSavedPlan = null;
    _lastResult = null;
    _photo = null;
    _reviews.clear();
    _reviewErrors.clear();
    _plan = null;
    _input.clear();
    _clearSurfaces();
  }

  Future<void> _clear() => _run(() async {
        await widget.client.call('clear');
        if (!_live) return;
        setState(_resetConversation);
        await _open(renewSession: true);
      });
  String _status(String status) => switch (status) {
        'review' => 'Awaiting review',
        'claimed' => 'Sent or interrupted · check outcome',
        'observed' => 'Hub accepted · fresh lamp readings',
        'acknowledged' => 'Hub accepted',
        'verified' => 'Configuration verified',
        'queued' => 'Hub queued the change',
        'partial' => 'Configuration changed · some lights unresolved',
        'uncertain' => 'Outcome uncertain',
        'walk_started' => 'Walk in progress',
        'awaiting_owner' => 'Awaiting hub owner',
        'rejected' => 'Hub rejected',
        'cancelled' => 'Skipped',
        _ => status
      };
  static const _disclosure =
      'OpenAI processes the messages, lighting readings and photos you send. You review each lighting change.';
  static const _checkable = {
    'walk_started',
    'awaiting_owner',
    'uncertain',
    'claimed'
  };

  /// A readable name for a step the hub has not described yet.
  String _operation(String id) {
    final words =
        id.replaceFirst(RegExp(r'^(plan|apply)_'), '').replaceAll('_', ' ');
    return words.isEmpty ? words : words[0].toUpperCase() + words.substring(1);
  }

  /// One plain sentence saying what an undo puts back.
  String _revertSummary(CustomerAction change, HomeAgentCatalog? catalog) {
    final what = '“${_operation(change['operation']?.toString() ?? 'Change')}”';
    return switch (change['room_id']) {
      final String room =>
        'Puts ${catalog?.nameFor(room) ?? 'this room'} back to how it was '
            'before $what.',
      _ => 'Puts things back to how they were before $what.',
    };
  }

  Color _statusColor(String status) => switch (status) {
        'observed' || 'acknowledged' || 'verified' => const Color(0xFF22C55E),
        'claimed' ||
        'uncertain' ||
        'partial' ||
        'rejected' =>
          CelestialColors.warning,
        _ => CelestialColors.textSecondary
      };

  @override
  Widget build(BuildContext context) {
    final steps = _steps,
        plan = _previousPlan ? null : _plan,
        catalog = _catalog;
    String? label(AgentTarget? target) =>
        target == null ? null : catalog?.targetLabel(target);
    final expired = plan != null &&
        (plan['expires'] as num) < DateTime.now().millisecondsSinceEpoch;
    final earlier = [
      for (final old in [..._history, if (_previousPlan) _plan!])
        for (final (i, row) in (old['steps'] as List).whereType<Map>().indexed)
          if (_checkable.contains(row['status']) ||
              (row['status'] == 'verified' && old['id'] == _checkedSavedPlan))
            {...CustomerAction.from(row), 'planId': old['id'], 'index': i}
    ];
    final canAsk = !_busy && catalog != null && !_pending;
    final canDesign = canAsk &&
        widget.client.supportsSceneDrafts &&
        catalog.canCreateHomeScene;
    return PostHogMaskWidget(
        child: RhythmAssistantPage(
            title: 'AI Assistant',
            actions: [
              PopupMenuButton<String>(
                  tooltip: 'More options',
                  icon: const Icon(Icons.more_horiz),
                  onSelected: (v) {
                    if (v == 'configuration') {
                      _configurationSharing();
                    } else if (v == 'history') {
                      _historyMenu();
                    } else if (v == 'scene') {
                      _startScene();
                    } else if (v == 'refresh') {
                      _run(_catalog == null ? _open : _refresh);
                    } else {
                      _clear();
                    }
                  },
                  itemBuilder: (_) => [
                        if (catalog != null &&
                            (widget.client.supportsFullConfiguration ||
                                catalog.documentPlans.isNotEmpty))
                          PopupMenuItem(
                              enabled: !_busy,
                              value: 'configuration',
                              child: Text(catalog.shareConfiguration
                                  ? 'Stop sharing lighting settings'
                                  : 'Share lighting settings in this chat')),
                        if (widget.hub.catalog.containsAll(
                            {'read_change_history', 'plan_revert_change'}))
                          PopupMenuItem(
                              enabled: !_busy && !_pending,
                              value: 'history',
                              child: const Text('Change history')),
                        if (canDesign && !_designingScene)
                          const PopupMenuItem(
                              value: 'scene', child: Text('Make a scene')),
                        const PopupMenuItem(
                            value: 'refresh', child: Text('Refresh progress')),
                        const PopupMenuItem(
                            value: 'clear', child: Text('Clear conversation'))
                      ])
            ],
            body: Column(children: [
              Expanded(
                  child: AssistantChatList(
                      controller: _scroll,
                      hasMessages: _messages.isNotEmpty || plan != null,
                      children: [
                    if (_messages.isEmpty && plan == null && earlier.isEmpty)
                      LightingChatWelcome(
                          tools: widget.hub.tools,
                          onDesignScene: canDesign ? _startScene : null,
                          onPrompt: canAsk ? _send : null,
                          disclosure: _disclosure)
                    else if (_messages.isEmpty)
                      const AssistantNote(_disclosure),
                    if (_messages.isEmpty && _lastResult == 'photo_advice')
                      const Padding(
                          padding: EdgeInsets.only(top: 8),
                          child: AssistantNote(
                              'A photo was discussed earlier. You can continue here or share it again if another look would help.')),
                    if (_messages.isEmpty) const SizedBox(height: 14),
                    for (final row in earlier)
                      Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: AssistantReviewCard(children: [
                            Row(children: [
                              Expanded(
                                  child: _StepStatus(
                                      title: label(catalog
                                              ?.targets[row['target']]) ??
                                          'Previous request',
                                      status: _status(row['status']),
                                      color: _statusColor(row['status']))),
                              TextButton(
                                  onPressed: _busy
                                      ? null
                                      : () => _inspect(
                                          row['planId'], row['index'], row),
                                  child: const Text('Check progress')),
                            ]),
                            if (!_pending &&
                                _savedScene(row['planId'], row) != null)
                              TextButton(
                                  onPressed: _busy
                                      ? null
                                      : () => _useScene(
                                          row['planId'], row['index'], row),
                                  child: const Text('Use across the home')),
                          ])),
                    for (final m in _messages)
                      AssistantMessageBubble(
                          resident: m.resident, text: m.text),
                    if (_roomQuestion case final q?)
                      _choices(q.rooms, canAsk,
                          allowWholeHome: q.allowWholeHome),
                    if (_lightQuestion case final q?)
                      _choices(q.lights, canAsk),
                    if (_itemQuestion case final q?)
                      _choices(q.choices, canAsk),
                    if (_white != null) _whiteCard(canAsk),
                    if (_surfaceNote case final note?)
                      Padding(
                          padding: const EdgeInsets.only(bottom: 14),
                          child: AssistantNote(note)),
                    if (_tuning.surface(_surface ?? '') case final surface?)
                      Padding(
                          padding: const EdgeInsets.only(bottom: 14),
                          child: RoomTuningScope(
                              busy: _busy || _pending || catalog == null,
                              child: A2uiSurface(
                                  key: ObjectKey(surface), surface: surface))),
                    if (_outcome case final outcome?)
                      _outcomeCard(outcome, canAsk),
                    if (plan != null && steps.isNotEmpty)
                      Padding(
                          padding: const EdgeInsets.only(bottom: 14),
                          child: AssistantReviewCard(children: [
                            for (final (i, s) in steps.indexed) ...[
                              if (i > 0)
                                const Divider(
                                    height: 29,
                                    thickness: 1,
                                    color: CelestialColors.orbitRing),
                              _AgentStep(
                                  target: label(_reviews[i]?.target) ??
                                      (s['operation'] ==
                                              'plan_generated_home_scene'
                                          ? 'New whole-home scene'
                                          : null) ??
                                      label(catalog?.targets[s['target']]) ??
                                      'Target',
                                  title: _reviews[i]?.title ??
                                      _operation(s['operation']),
                                  detail: _reviews[i]?.detail,
                                  operation: s['operation'],
                                  arguments: s['arguments'] is Map
                                      ? CustomerAction.from(s['arguments'])
                                      : const {},
                                  status: _reviewErrors[i] ??
                                      (_savedScene(plan['id'], s) != null
                                          ? 'Saved on the hub'
                                          : _status(s['status'])),
                                  statusColor: _reviewErrors[i] != null
                                      ? CelestialColors.warning
                                      : _statusColor(s['status']),
                                  proof: switch (_reviews[i]) {
                                    final review?
                                        when !LightingProposal.supported
                                                .contains(review.operation) &&
                                            review.proof.isNotEmpty =>
                                      review.proof,
                                    _ => null
                                  },
                                  checkLabel: !_checkable.contains(s['status'])
                                      ? null
                                      : s['status'] == 'walk_started'
                                          ? 'Check walk'
                                          : 'Check outcome',
                                  onCheck: _busy
                                      ? null
                                      : () => _inspect(plan['id'], i, s)),
                              if (_reviews[i]?.dayComparison?['samples']
                                  case final List samples)
                                AssistantDayComparison(
                                    roomName:
                                        _reviews[i]?.dayComparison?['room_name']
                                            as String?,
                                    samples: samples
                                        .map((s) =>
                                            CustomerAction.from(s as Map))
                                        .toList()),
                              if (_savedScene(plan['id'], s) != null)
                                FilledButton.tonal(
                                    onPressed: _busy
                                        ? null
                                        : () => _useScene(plan['id'], i, s),
                                    child: const Text('Use across the home')),
                            ],
                            if (_pending) ...[
                              const SizedBox(height: 14),
                              Wrap(spacing: 8, children: [
                                FilledButton(
                                    onPressed: _busy ||
                                            expired ||
                                            steps.indexed.any((x) =>
                                                x.$2['status'] == 'review' &&
                                                !_reviews.containsKey(x.$1))
                                        ? null
                                        : _apply,
                                    child: Text(expired
                                        ? 'Review expired'
                                        : steps.length == 1 &&
                                                steps.single['operation'] ==
                                                    'plan_generated_home_scene'
                                            ? 'Save scene'
                                            : 'Apply reviewed steps')),
                                TextButton(
                                    onPressed: _busy
                                        ? null
                                        : () => _run(() async => _showState(
                                            await widget.client.call('cancel',
                                                {'plan': plan['id']}))),
                                    child: const Text('Skip remaining'))
                              ]),
                            ],
                          ])),
                    if (_trial case final trial? when _showTrial)
                      if (catalog?.rooms
                              .where((r) => r.id == trial.roomId)
                              .firstOrNull
                          case final target?)
                        _trialControls(target, canAsk),
                    if (_changes case final changes?)
                      AssistantReviewCard(children: [
                        Row(children: [
                          const Expanded(child: Text('Change history')),
                          IconButton(
                              tooltip: 'Close history',
                              onPressed: () => setState(() {
                                    _changes = null;
                                    _revert = null;
                                  }),
                              icon: const Icon(Icons.close))
                        ]),
                        if (changes.isEmpty)
                          const Text('No saved changes yet.'),
                        for (final change in changes)
                          ListTile(
                              title: Text(_operation(
                                  change['operation']?.toString() ?? 'Change')),
                              subtitle: Text([
                                if (change['room_id'] case final String room)
                                  catalog?.nameFor(room) ?? room,
                                if (change['applied_at_epoch_ms']
                                    case final int ms)
                                  DateTime.fromMillisecondsSinceEpoch(ms)
                                      .toLocal()
                                      .toString()
                                      .split('.')
                                      .first
                              ].join(' · ')),
                              trailing: change['can_revert'] == true
                                  ? TextButton(
                                      onPressed: _busy || _pending
                                          ? null
                                          : () => _reviewRevert(change),
                                      child: const Text('Review undo'))
                                  : null),
                        if (_revert case (:final change, :final review)?) ...[
                          const Divider(),
                          const Text('Restore previous settings'),
                          Text(_revertSummary(change, catalog)),
                          Theme(
                              data: Theme.of(context)
                                  .copyWith(dividerColor: Colors.transparent),
                              child: ExpansionTile(
                                  tilePadding: EdgeInsets.zero,
                                  childrenPadding:
                                      const EdgeInsets.only(bottom: 8),
                                  expandedAlignment: Alignment.centerLeft,
                                  iconColor: CelestialColors.accentBlue,
                                  collapsedIconColor:
                                      CelestialColors.textSecondary,
                                  title: Text('Review exact changes',
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelLarge),
                                  children: [
                                    SelectableText(
                                        const JsonEncoder.withIndent('  ')
                                            .convert({
                                          for (final key in [
                                            'before',
                                            'before_override',
                                            'before_offset_minutes',
                                            'proposal',
                                            'after',
                                            'after_override',
                                            'after_offset_minutes',
                                            'after_profile',
                                            'review',
                                            'requested'
                                          ])
                                            if (review.containsKey(key))
                                              key: review[key],
                                        }),
                                        style: const TextStyle(
                                            color:
                                                CelestialColors.textSecondary,
                                            fontFamily: 'monospace',
                                            fontSize: 12,
                                            height: 1.4))
                                  ])),
                          FilledButton(
                              onPressed:
                                  _busy || _pending ? null : _applyRevert,
                              child: const Text('Apply restoration'))
                        ]
                      ]),
                    if (_busy)
                      AssistantWorking(
                          label: catalog == null
                              ? 'Connecting to your hub…'
                              : 'Working…'),
                  ])),
              if (_designingScene)
                Row(children: [
                  const SizedBox(width: 20),
                  const Expanded(
                      child: AssistantNote('Designing a whole-home scene')),
                  TextButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() => _designingScene = false),
                      child: const Text('Cancel'))
                ]),
              if (_photo != null)
                Padding(
                    padding: const EdgeInsets.fromLTRB(16, 6, 6, 0),
                    child: Row(children: [
                      ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Image.memory(_photo!,
                              height: 44, width: 44, fit: BoxFit.cover)),
                      const SizedBox(width: 12),
                      const Expanded(
                          child:
                              AssistantNote('Photo ready to send to OpenAI')),
                      IconButton(
                          tooltip: 'Remove photo',
                          color: CelestialColors.textSecondary,
                          onPressed: _busy
                              ? null
                              : () => setState(() => _photo = null),
                          icon: const Icon(Icons.close_rounded)),
                    ])),
              AssistantComposer(
                  controller: _input,
                  hint: _pending
                      ? 'Review the change above'
                      : 'Message about your lights…',
                  sendLabel: 'Send message',
                  maxLength: 1000,
                  canSendEmpty: _photo != null,
                  onSend: canAsk ? _send : null,
                  leading: PopupMenuButton<ImageSource>(
                      tooltip: 'Add a photo',
                      enabled: !_busy && !_pending,
                      icon: const Icon(Icons.add_a_photo_outlined),
                      onSelected: _pick,
                      itemBuilder: (_) => const [
                            PopupMenuItem(
                                value: ImageSource.camera,
                                child: Text('Take photo')),
                            PopupMenuItem(
                                value: ImageSource.gallery,
                                child: Text('Choose photo')),
                          ])),
            ])));
  }
}

/// A target and where its request stands.
class _StepStatus extends StatelessWidget {
  const _StepStatus(
      {required this.title, required this.status, required this.color});
  final String title, status;
  final Color color;

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: Theme.of(context).textTheme.labelLarge),
        Text(status,
            style: TextStyle(color: color, fontSize: 13, height: 1.45)),
      ]);
}

/// One step of the agent's plan inside the review card.
class _AgentStep extends StatelessWidget {
  const _AgentStep(
      {required this.target,
      required this.title,
      required this.operation,
      required this.arguments,
      required this.status,
      required this.statusColor,
      this.detail,
      this.proof,
      this.checkLabel,
      this.onCheck});
  final String target, title, operation, status;
  final CustomerAction arguments;
  final Color statusColor;
  final String? detail, checkLabel;
  final CustomerAction? proof;
  final VoidCallback? onCheck;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      AssistantReviewHeader(
          target: target,
          title: title,
          operation: operation,
          whiteKelvin: operation == AgentLights.operation
              ? AgentLights.whiteTemperature(arguments)
              : null,
          arguments: arguments),
      const SizedBox(height: 12),
      if (operation == 'plan_generated_home_scene')
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Wrap(spacing: 6, children: [
            for (final key in const [
              'color_1',
              'color_2',
              'color_3',
              'color_4'
            ])
              if (arguments[key] case final String hex
                  when RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(hex))
                Semantics(
                    label: hex,
                    child: CircleAvatar(
                        radius: 12,
                        backgroundColor: Color(0xff000000 |
                            int.parse(hex.substring(1), radix: 16)))),
          ]),
        ),
      if (detail != null) Text(detail!),
      Text(status,
          style: TextStyle(color: statusColor, fontSize: 13, height: 1.45)),
      if (proof != null)
        Theme(
            data: theme.copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 8),
                expandedAlignment: Alignment.centerLeft,
                iconColor: CelestialColors.accentBlue,
                collapsedIconColor: CelestialColors.textSecondary,
                title: Text('Review exact changes',
                    style: theme.textTheme.labelLarge),
                children: [
                  SelectableText(
                      const JsonEncoder.withIndent('  ').convert(proof),
                      style: const TextStyle(
                          color: CelestialColors.textSecondary,
                          fontFamily: 'monospace',
                          fontSize: 12,
                          height: 1.4))
                ])),
      if (checkLabel != null)
        TextButton(onPressed: onCheck, child: Text(checkLabel!)),
    ]);
  }
}

import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';
import 'package:uuid/uuid.dart';

import '../../services/analytics_service.dart';
import '../../services/home_agent_client.dart';
import '../../widgets/assistant_chat_widgets.dart';
import '../../widgets/assistant_plan_review.dart';
import 'siri_request_log_screen.dart';

typedef RemoteChatOwnerApi = RhythmAuthApi? Function({required bool local});

class RemoteHomeAgentChat extends StatefulWidget {
  const RemoteHomeAgentChat({
    super.key,
    required this.client,
    required this.current,
    required this.ownerApi,
    this.pickPhoto = pickLightingPhoto,
  });

  final HomeAgentClient client;
  final bool Function() current;
  final RemoteChatOwnerApi ownerApi;
  final Future<Uint8List?> Function(ImageSource) pickPhoto;

  @override
  State<RemoteHomeAgentChat> createState() => _RemoteHomeAgentChatState();
}

typedef _Submission = ({String id, String text, Uint8List? photo});

class _RemoteHomeAgentChatState extends State<RemoteHomeAgentChat>
    with WidgetsBindingObserver {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _showSiriLog = false;
  final _waitingForReceipt = <String>{};
  RemoteHomeAgentState? _state;
  List<RhythmAssistantApproval> _approvals = [];
  Uint8List? _photo;
  _Submission? _submission;
  String? _notice;
  ({String id, Set<String> pendingBefore, Stopwatch timer})? _sent;
  Timer? _poll;
  int _polls = 0;
  bool _busy = false, _foreground = true;

  bool get _live => mounted && widget.current();
  bool get _needsCredential =>
      _state?.credentialId == null || _state?.error == 'credential_required';
  bool get _canSend =>
      !_needsCredential &&
      _state?.remoteAvailable == true &&
      _state?.running == false &&
      _submission == null &&
      !_busy;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_run(_open));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      _polls = 0;
      unawaited(_run(_refresh));
    } else {
      _poll?.cancel();
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (!_live || _busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action();
    } on DioException catch (error) {
      if (!_live) return;
      final reply = error.response;
      final body = reply?.data;
      final code = body is Map ? body['error'] : null;
      setState(() {
        if (reply?.statusCode == 401 ||
            (reply?.statusCode == 403 &&
                code != 'credential_required' &&
                code != 'remote_mcp_unavailable')) {
          _state = null;
          _approvals = [];
          _waitingForReceipt.clear();
          _input.clear();
          _photo = null;
          _submission = null;
          _sent = null;
        }
        _notice = switch (code) {
          'remote_mcp_unavailable' => _remoteInstructions,
          'hub_unavailable' =>
            'The hub couldn’t be reached. Check that it’s online and refresh chat.',
          'credential_required' ||
          'credential_revoked' =>
            'Assistant access has ended. A hub owner can reconnect it on home Wi-Fi.',
          'turn_in_progress' =>
            'A message is still being answered. Refresh chat to check it.',
          _ when reply?.statusCode == 401 || reply?.statusCode == 403 =>
            'Your account or home access changed. Reopen the assistant to check access.',
          _ when reply?.statusCode == 429 =>
            'You’ve reached today’s chat limit. Try again tomorrow.',
          _ =>
            'Couldn’t confirm what happened. Refresh chat to check the result.',
        };
      });
    } catch (_) {
      if (_live) {
        setState(() => _notice =
            'Couldn’t confirm what happened. Refresh chat to check the result.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      _schedulePoll();
    }
  }

  void _schedulePoll() {
    _poll?.cancel();
    if (!_live ||
        !_foreground ||
        _polls >= 32 ||
        (_state?.running != true && _waitingForReceipt.isEmpty)) {
      return;
    }
    _poll = Timer(const Duration(seconds: 3), () {
      _polls++;
      unawaited(_run(_refresh));
    });
  }

  Future<void> _open() async {
    final state = await widget.client.openRemote();
    await _show(state, loadReviews: false);
    // A different owner screen may have decided during our absence. The
    // Worker checks the hub for receipts on status and adds them to chat.
    if (_live && state.pending.isNotEmpty) await _refresh();
  }

  Future<void> _refresh() async => _show(await widget.client.remoteStatus());

  Future<void> _show(RemoteHomeAgentState state,
      {bool loadReviews = true}) async {
    if (!_live) return;
    final messageAdded =
        state.messages.lastOrNull?.id != _state?.messages.lastOrNull?.id;
    final newReview = !(_state?.pending.containsAll(state.pending) ?? false);
    setState(() {
      _state = state;
      _approvals = _approvals
          .where((approval) =>
              approval.credentialId == state.credentialId &&
              state.pending.contains(approval.planId))
          .toList();
      _waitingForReceipt.removeWhere((id) => !state.pending.contains(id));
      if (_submission case final pending?) {
        if (state.messages.any((m) => m.resident && m.id == pending.id)) {
          _submission = null;
          _input.clear();
          _photo = null;
        }
      }
    });
    if (_sent case final sent? when _submission == null && !state.running) {
      _sent = null;
      unawaited(AnalyticsService().logHomeAgentProgress(
          sent.id,
          state.error != null
              ? 'rejected'
              : sent.pendingBefore.containsAll(state.pending)
                  ? 'answered'
                  : 'awaiting_owner',
          latencyMs: sent.timer.elapsedMilliseconds));
    }
    if (messageAdded || newReview) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_live && _scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.minScrollExtent);
        }
      });
    }
    if (!loadReviews || state.pending.isEmpty || state.credentialId == null) {
      return;
    }
    final api = widget.ownerApi(local: false);
    if (api == null) return;
    try {
      final approvals = await api.listAssistantApprovals();
      if (!_live) return;
      setState(() {
        _approvals = approvals
            .where((approval) =>
                approval.credentialId == state.credentialId &&
                state.pending.contains(approval.planId))
            .toList();
        _waitingForReceipt.removeWhere(
            (id) => _approvals.any((approval) => approval.planId == id));
      });
    } on DioException {
      // A non-owner or a temporarily unreachable hub cannot act on a review.
      if (_live) setState(() => _approvals = []);
    }
  }

  Future<void> _setup() => _run(() async {
        final api = widget.ownerApi(local: true);
        if (api == null) {
          setState(() => _notice = _ownerInstructions);
          return;
        }
        final ({String id, String token}) issued;
        try {
          final auth = await api.getStatus();
          if (!_live) return;
          if (!auth.hasAuthenticatedOwner) {
            setState(() => _notice = _ownerInstructions);
            return;
          }
          issued = await api.createLightingChatCredential();
        } on DioException catch (error) {
          if (!_live) return;
          setState(() => _notice = switch (error.response?.statusCode) {
                404 => 'Update your hub to connect it to AI Assistant.',
                401 || 403 => _remoteInstructions,
                _ =>
                  'Couldn’t connect the assistant. Check that the hub is online.',
              });
          return;
        }
        RemoteHomeAgentState? linked;
        try {
          if (_live) {
            linked = await widget.client.connectRemote(issued.id, issued.token);
          }
        } catch (_) {
          // The registration may already have reached the Worker. Read it
          // back before revoking a credential the chat could be using.
          if (_live) {
            try {
              linked = await widget.client.remoteStatus();
            } catch (_) {
              // A credential without a verified handoff is revoked below.
            }
          }
          if (linked?.credentialId != issued.id) rethrow;
        } finally {
          if (linked?.credentialId != issued.id) {
            await api.revokeAgentCredential(issued.id);
          }
        }
        if (!_live) return;
        if (linked == null || linked.credentialId != issued.id) {
          throw StateError('The assistant did not confirm the credential');
        }
        await _show(linked);
      });

  Future<void> _send(String text) => _run(() async {
        if (_state?.running == true) return;
        final pending = _submission ??
            (id: const Uuid().v4(), text: text.trim(), photo: _photo);
        if (pending.text.isEmpty && pending.photo == null) return;
        _polls = 0;
        setState(() {
          _submission = pending;
          _sent ??= (
            id: pending.id,
            pendingBefore: _state?.pending ?? {},
            timer: Stopwatch()..start(),
          );
        });
        try {
          await _show(await widget.client
              .sendRemote(pending.id, pending.text, pending.photo));
        } on DioException catch (error) {
          final status = error.response?.statusCode ?? 0;
          final data = error.response?.data;
          final code = data is Map ? data['error'] : null;
          if (status >= 400 &&
              status < 500 &&
              code != 'turn_in_progress' &&
              _live) {
            setState(() {
              _submission = null;
              _sent = null;
            });
          }
          rethrow;
        }
      });

  Future<void> _decide(RhythmAssistantApproval approval, bool approve) =>
      _run(() async {
        if (_state?.credentialId != approval.credentialId ||
            _state?.pending.contains(approval.planId) != true) {
          return;
        }
        final api = widget.ownerApi(local: false);
        if (api == null) return;
        setState(() => _waitingForReceipt.add(approval.planId));
        _polls = 0;
        try {
          await api.decideAssistantApproval(approval.planId, approve: approve);
        } on DioException catch (error) {
          final status = error.response?.statusCode;
          if (status == 401 || status == 403) {
            if (_live) {
              setState(() {
                _waitingForReceipt.remove(approval.planId);
                _approvals = [];
                _notice = 'Only the hub owner can decide this change.';
              });
            }
            return;
          }
          // A lost response might still have approved the plan. Check the
          // cloud’s hub-verified receipt before accepting another tap.
        }
        if (_live) await _refresh();
      });

  Future<void> _pick(ImageSource source) => _run(() async {
        try {
          final photo = await widget.pickPhoto(source);
          if (_live && photo != null) setState(() => _photo = photo);
        } on PlatformException {
          if (_live) {
            setState(() => _notice = 'The photo picker is unavailable.');
          }
        } on FormatException {
          if (_live) {
            setState(() => _notice =
                'That photo could not be attached. Try a smaller image.');
          }
        }
      });

  Future<void> _clear() async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
              title: const Text('Clear conversation?'),
              content: const Text(
                  'This also disconnects the assistant from this hub.'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(dialog, false),
                    child: const Text('Cancel')),
                FilledButton(
                    onPressed: () => Navigator.pop(dialog, true),
                    child: const Text('Clear conversation')),
              ],
            ));
    if (confirmed != true) return;
    await _run(() async {
      final state = await widget.client.clearRemote();
      if (!_live) return;
      setState(() {
        _input.clear();
        _photo = null;
        _submission = null;
        _sent = null;
      });
      await _show(state);
    });
  }

  static const _ownerInstructions =
      'Open AI Assistant on home Wi-Fi with a phone paired as the hub owner.';
  static const _remoteInstructions =
      'AI Assistant needs remote access to your hub. On home Wi-Fi, open Rhythm Pro and turn on Remote access tunnel and Remote MCP.';
  static const _disclosure =
      'OpenAI processes chat messages, photos, and information the assistant reads from your hub. Persistent changes require the hub owner’s approval.';

  Widget _choices(RemoteHomeAgentCard card) {
    // A choice is a normal text reply. Two controls with the same name can't
    // identify a particular light or room, even across separate cards.
    String key(String name) =>
        name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final names = _state!.messages.last.cards
        .where((c) => c.selectable)
        .expand((c) => c.items)
        .map(key)
        .toList();
    bool unique(String item) =>
        key(item).isNotEmpty &&
        names.indexOf(key(item)) == names.lastIndexOf(key(item));
    return ValueListenableBuilder(
      valueListenable: _input,
      builder: (context, draft, _) {
        final enabled = _canSend && draft.text.isEmpty && _photo == null;
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 8, children: [
            for (final item in card.items)
              ActionChip(
                label: Text(item),
                onPressed: enabled && unique(item) ? () => _send(item) : null,
              )
          ]),
          if (!card.items.every(unique))
            const AssistantNote(
                'Some names match more than one item. Describe which one you mean.'),
        ]);
      },
    );
  }

  Widget _card(RemoteHomeAgentCard card) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: AssistantReviewCard(children: [
          Builder(
              builder: (context) => Text(card.title,
                  style: Theme.of(context).textTheme.titleMedium)),
          if (card.body.isNotEmpty) AssistantNote(card.body),
          if (card.selectable)
            _choices(card)
          else
            for (final item in card.items) Text(item),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    if (_showSiriLog) {
      return SiriRequestLogScreen(
          current: widget.current,
          close: () => setState(() => _showSiriLog = false));
    }
    final state = _state;
    return PostHogMaskWidget(
      child: RhythmAssistantPage(
        title: 'AI Assistant',
        actions: [
          PopupMenuButton<String>(
            tooltip: 'More options',
            icon: const Icon(Icons.more_horiz),
            onSelected: (value) {
              if (value == 'siri') {
                setState(() => _showSiriLog = true);
              } else if (value == 'clear') {
                _clear();
              } else {
                _run(_refresh);
              }
            },
            itemBuilder: (_) => [
              if (SiriRequestLogScreen.available)
                const PopupMenuItem(
                    value: 'siri', child: Text('Siri request log')),
              PopupMenuItem(
                  enabled: !_busy,
                  value: 'refresh',
                  child: const Text('Refresh chat')),
              PopupMenuItem(
                  enabled: !_busy &&
                      state != null &&
                      (state.messages.isNotEmpty || state.credentialId != null),
                  value: 'clear',
                  child: const Text('Clear conversation')),
            ],
          ),
        ],
        body: Column(children: [
          Expanded(
            child: AssistantChatList(
              controller: _scroll,
              hasMessages: state?.messages.isNotEmpty == true,
              children: [
                if (state?.messages.isEmpty == true)
                  LightingChatWelcome(
                      tools: const {},
                      onDesignScene: _canSend
                          ? () => _send('Help me design a scene.')
                          : null,
                      onPrompt: _canSend ? _send : null,
                      disclosure: _disclosure),
                for (final message in state?.messages ?? const []) ...[
                  if (message.text.isNotEmpty || message.photo)
                    AssistantMessageBubble(
                      resident: message.resident,
                      text: message.photo
                          ? message.text.isEmpty
                              ? 'Shared a photo'
                              : '${message.text}\nPhoto attached'
                          : message.text,
                    ),
                  if (!message.resident &&
                      message.id == state?.messages.last.id)
                    for (final card in message.cards) _card(card)
                  else if (message.text.isEmpty && !message.photo)
                    for (final card in message.cards)
                      AssistantMessageBubble(
                          resident: false,
                          text: [
                            card.title,
                            if (card.body.isNotEmpty) card.body,
                            ...card.items
                          ].join('\n')),
                ],
                if (state?.remoteAvailable == false ||
                    state?.error == 'remote_mcp_unavailable')
                  const AssistantNote(_remoteInstructions),
                if (state?.remoteAvailable == true && _needsCredential) ...[
                  const AssistantNote(
                      'The hub owner can connect AI Assistant on home Wi-Fi.'),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton(
                        onPressed: _busy ? null : _setup,
                        child: const Text('Connect assistant')),
                  ),
                ],
                for (final approval in _approvals)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: AssistantPlanReview(
                      approval: approval,
                      initiallyExpanded: true,
                      enabled: !_busy &&
                          !_waitingForReceipt.contains(approval.planId),
                      onDecide: (approve) => _decide(approval, approve),
                    ),
                  ),
                if (state?.pending.isNotEmpty == true && _approvals.isEmpty)
                  const AssistantNote(
                      'Waiting for the hub owner. Open this chat on a phone paired as the owner to review the change.'),
                if (_notice case final notice?)
                  AssistantMessageBubble(resident: false, text: notice),
                if (_submission != null && !_busy && state?.running == false)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton(
                      onPressed: () => _send(''),
                      child: const Text('Retry message'),
                    ),
                  ),
                if (state?.running == true ||
                    _waitingForReceipt.isNotEmpty ||
                    _busy)
                  AssistantWorking(
                    label: _waitingForReceipt.isNotEmpty
                        ? 'Checking the hub’s decision…'
                        : state == null
                            ? 'Opening chat…'
                            : 'Working…',
                  ),
              ],
            ),
          ),
          if (_photo case final photo?)
            ListTile(
              dense: true,
              leading: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.memory(photo,
                    height: 44, width: 44, fit: BoxFit.cover),
              ),
              title: const Text('Photo ready to send'),
              trailing: IconButton(
                tooltip: 'Remove photo',
                onPressed:
                    _canSend ? () => setState(() => _photo = null) : null,
                icon: const Icon(Icons.close_rounded),
              ),
            ),
          AssistantComposer(
            controller: _input,
            hint: 'Message about your lights…',
            sendLabel: 'Send message',
            maxLength: 1000,
            canSendEmpty: _photo != null,
            onSend: _canSend ? _send : null,
            leading: PopupMenuButton<ImageSource>(
              tooltip: 'Add a photo',
              enabled: _canSend,
              icon: const Icon(Icons.add_a_photo_outlined),
              onSelected: _pick,
              itemBuilder: (_) => const [
                PopupMenuItem(
                    value: ImageSource.camera, child: Text('Take photo')),
                PopupMenuItem(
                    value: ImageSource.gallery, child: Text('Choose photo')),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:rhythm_core/rhythm_core.dart' show DirectHubAccess;

import '../../providers/home_provider.dart';
import '../../providers/server_sync_provider.dart';
import '../../services/analytics_service.dart';
import '../../services/auth_service.dart';
import '../../services/customer_assistant_service.dart';
import '../../services/lighting_chat_service.dart';
import '../../services/home_agent_client.dart';
import 'home_agent_chat.dart';
import '../settings/dialogs/sign_in_modal.dart';
import '../../widgets/assistant_chat_widgets.dart';
import '../../widgets/connect_hub_screen.dart';

class LightingChatScreen extends StatefulWidget {
  const LightingChatScreen(
      {super.key,
      required this.openHub,
      required this.account,
      required this.current,
      required this.changes,
      required this.local,
      this.openAgent,
      this.pairPhone,
      this.initialRoomId});
  final Future<LightingChatHub> Function({bool reconnect}) openHub;
  final CustomerAssistantService account;
  final bool Function() current;
  final Listenable changes;
  final Future<HomeAgentClient?> Function()? openAgent;
  final bool local;
  final String? initialRoomId;
  final Future<void> Function()? pairPhone;

  static Future<void> show(BuildContext context,
      {required AssistantEntry source, String? initialRoomId}) async {
    unawaited(AnalyticsService().logAssistantOpened(source));
    if (CustomerAssistantService.signedIn() == null) {
      await SignInModal.show(context, returnToCaller: true);
      if (!context.mounted) return;
    }
    final account = CustomerAssistantService.signedIn();
    final user = AuthService().currentUserId;
    if (account == null || user == null) return;

    final homes = context.read<HomeProvider>(),
        sync = context.read<ServerSyncProvider>();
    bool connected() {
      final hub = homes.activeServerHub;
      return hub != null &&
          sync.connection.connected &&
          sync.connectedServerHub?.id == hub.id &&
          sync.connectedServerHub?.homeId == hub.homeId &&
          sync.activeConnectionEndpoint != null &&
          sync.connectedServerInstanceId != null;
    }

    if (!connected()) {
      await ConnectHubScreen.show(context);
      if (!context.mounted || !account.isCurrentAccount() || !connected()) {
        return;
      }
    }
    final hub = homes.activeServerHub!,
        endpoint = sync.activeConnectionEndpoint!;
    final instance = sync.connectedServerInstanceId!;
    final direct = DirectHubAccess.capture();
    bool current() =>
        account.isCurrentAccount() &&
        direct.isSameSelection &&
        homes.currentHome?.id == hub.homeId &&
        homes.activeServerHub?.id == hub.id &&
        sync.connection.connected &&
        sync.connectedServerHub?.id == hub.id &&
        sync.connectedServerHub?.homeId == hub.homeId &&
        sync.connectedServerInstanceId == instance &&
        sync.activeConnectionEndpoint == endpoint;
    final local = endpoint == hub.endpoint;
    await Navigator.push<void>(
        context,
        MaterialPageRoute(
            builder: (ctx) => LightingChatScreen(
                  openHub: ({bool reconnect = false}) => LightingChatConnection(
                    baseUrl: endpoint.baseUrl,
                    ownerToken: homes.activeServerHub?.token,
                    local: local,
                    accountId: user,
                    instance: instance,
                    current: () => ctx.mounted && current(),
                  ).open(reconnect: reconnect),
                  initialRoomId: initialRoomId,
                  openAgent: () => HomeAgentClient.discover(
                      hub.homeId, instance, () => ctx.mounted && current()),
                  pairPhone: () => ConnectHubScreen.show(ctx),
                  current: current,
                  local: local,
                  account: account,
                  changes:
                      Listenable.merge([homes, sync, DirectHubAccess.changes]),
                )));
  }

  @override
  State<LightingChatScreen> createState() => _LightingChatState();
}

class _LightingChatState extends State<LightingChatScreen> {
  StreamSubscription<void>? _accountSub;
  LightingChatHub? _hub;
  HomeAgentClient? _agent;
  Object? _issue;
  bool _busy = false, _ended = false;
  bool get _active =>
      mounted &&
      !_ended &&
      widget.current() &&
      widget.account.isCurrentAccount();

  @override
  void initState() {
    super.initState();
    widget.changes.addListener(_check);
    _accountSub = widget.account.accountChanges.listen((_) => _check());
    _connect();
  }

  void _check() {
    if (!mounted || _ended || _active) return;
    setState(() {
      _ended = true;
      _agent?.close();
      _agent = null;
      _hub?.close();
      _hub = null;
    });
  }

  @override
  void dispose() {
    widget.changes.removeListener(_check);
    _accountSub?.cancel();
    _agent?.close();
    _hub?.close();
    super.dispose();
  }

  Future<void> _connect({bool reconnect = false}) async {
    if (!_active || _busy) return;
    setState(() {
      _busy = true;
      _issue = null;
    });
    try {
      final hub = await widget.openHub(reconnect: reconnect);
      if (!_active) {
        hub.close();
        return;
      }
      HomeAgentClient? agent;
      try {
        agent = await widget.openAgent?.call();
      } catch (_) {
        hub.close();
        rethrow;
      }
      if (!_active) {
        agent?.close();
        hub.close();
        return;
      }
      if (agent == null) {
        hub.close();
        setState(() => _issue = const _SessionUnavailable());
        return;
      }
      setState(() {
        _hub = hub;
        _agent = agent;
      });
    } catch (error) {
      if (_active) setState(() => _issue = error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _connectionHelp() {
    final (message, action, callback) = switch (_issue) {
      LightingChatAccessIssue.owner => (
          'Pair this phone as the hub owner on your home Wi-Fi to start chatting.',
          'Pair this phone',
          widget.pairPhone == null
              ? null
              : () async {
                  await widget.pairPhone!();
                  if (_active) await _connect();
                }
        ),
      LightingChatAccessIssue.revoked when widget.local => (
          'Chat access for this phone has ended. Reconnect to use it again.',
          'Reconnect chat',
          () => _connect(reconnect: true)
        ),
      LightingChatAccessIssue.localNetwork ||
      LightingChatAccessIssue.revoked =>
        (
          'Open chat on your home Wi-Fi to connect this phone to your hub.',
          'Check connection',
          () => _connect()
        ),
      DioException(response: final r)
          when r?.statusCode == 403 && !widget.local =>
        (
          'To chat away from home, turn on Remote MCP in Rhythm Pro on your home Wi-Fi.',
          'Check connection',
          () => _connect()
        ),
      UnsupportedError() ||
      FormatException() ||
      DioException(response: Response(statusCode: 404)) =>
        (
          'Update your hub to use AI Assistant.',
          'Check connection',
          () => _connect()
        ),
      _SessionUnavailable() => (
          'AI Assistant is unavailable right now.',
          'Try again',
          () => _connect()
        ),
      _ => (
          'Your hub couldn’t open chat. Check that it’s online, then try again.',
          'Try again',
          () => _connect()
        ),
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      AssistantMessageBubble(resident: false, text: message),
      OutlinedButton(onPressed: callback, child: Text(action)),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final hub = _hub, agent = _agent;
    if (_active && hub != null && agent != null) {
      return HomeAgentChat(
          client: agent,
          hub: hub,
          current: () => _active,
          initialRoomId: widget.initialRoomId);
    }
    return RhythmAssistantPage(
      title: 'AI Assistant',
      body: ListView(padding: const EdgeInsets.all(20), children: [
        if (!_active)
          const AssistantNote(
              'Your account or hub changed. Open a new chat to continue.')
        else if (_busy)
          const AssistantWorking(label: 'Connecting to your hub…')
        else
          _connectionHelp(),
      ]),
    );
  }
}

class _SessionUnavailable {
  const _SessionUnavailable();
}

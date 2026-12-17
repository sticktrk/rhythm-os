import 'dart:async';

import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;
import 'package:uuid/uuid.dart';

import '../backend/backend.dart';
import '../config/supabase_config.dart';
import '../data/local_data_source.dart';
import '../providers/home_provider.dart';
import 'analytics_service.dart';
import 'customer_assistant_service.dart';
import 'home_agent_client.dart';
import 'lighting_chat_service.dart';
import 'server_identity.dart';
import 'settings_service.dart';
import 'siri_request_log.dart';
import 'voice_assistant.dart';

/// The Runner invokes the existing Dart assistant whether or not a Flutter
/// view exists. Credentials remain inside the normal Dart data and auth paths.
class VoiceAssistantChannel {
  static const _channel = MethodChannel('lighting.rhythm.app/ask');
  static String? _active;

  static Future<void> waitForBackgroundEngine() async {
    try {
      await _channel.invokeMethod<void>('starting');
    } on MissingPluginException {
      // No App Intents host in Flutter tests.
    }
  }

  static Future<void> listen({required bool cold}) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'cancel') {
        if (_active == call.arguments) _active = null;
        return null;
      }
      if (call.method != 'ask') throw MissingPluginException();
      final args = Map<String, dynamic>.from(call.arguments);
      final id = args['id'] as String;
      // The native App Intent forwards its request verbatim. Capture that
      // string before trimming, room resolution or input validation.
      final original = args['text'] as String;
      final request = SiriRequestLog.received(original,
          roomSelection: args['room'] != null);
      final text = original.trim();
      if (_active != null || text.isEmpty || text.length > 3200) {
        request?.finish(_active != null
            ? 'Busy'
            : text.isEmpty
                ? 'Empty request'
                : 'Request too long');
        return {'text': 'Please try a short lighting request.'};
      }
      _active = id;
      final clock = Stopwatch()..start();
      final journey = const Uuid().v4();
      final analytics = AnalyticsService();
      unawaited(analytics.logAssistantOpened(AssistantEntry.siri));
      unawaited(analytics.logVoiceRequest(journey, cold: cold));
      HomeAgentClient? agent;
      LightingChatHub? hub;
      VoiceAssistant? assistant;
      bool active() =>
          _active == id && clock.elapsed < const Duration(seconds: 20);

      Future<VoiceReply> run() async {
        if (cold) {
          if (!SupabaseConfig.isConfigured) return VoiceReply.unavailable;
          await LocalDataSource().initialize();
          await BackendProvider.initialize(
              BackendConfig.supabase(
                  url: SupabaseConfig.url, anonKey: SupabaseConfig.anonKey),
              initializeAnalytics: false,
              detectSessionInUri: false);
        }
        final account = CustomerAssistantService.signedIn();
        final data = LocalDataSource();
        if (account == null || !data.isInitialized) {
          return const VoiceReply(
              VoiceOutcome.unavailable, 'Sign in to Rhythm first.');
        }
        final user = BackendProvider.instance.auth.currentUserId!;
        final home = data.getSettingsValue(SettingsService.selectedHomeIdKey);
        if (home is! String || data.getHome(home) == null) {
          return VoiceReply.unavailable;
        }
        final target = preferredServerHub(data.getHubsForHome(home));
        final instance = target?.serverInstanceId;
        if (target == null ||
            !target.enabled ||
            instance == null ||
            serverIdentityKind(instance) != ServerIdentityKind.durable) {
          return const VoiceReply(VoiceOutcome.unavailable,
              'Connect to your selected hub in Rhythm first.');
        }
        bool current() {
          if (!active() ||
              !account.isCurrentAccount() ||
              !data.isInitialized ||
              data.getSettingsValue(SettingsService.selectedHomeIdKey) !=
                  home ||
              data.getHome(home) == null) {
            return false;
          }
          final selected = preferredServerHub(data.getHubsForHome(home));
          return selected != null &&
              selected.enabled &&
              selected.id == target.id &&
              selected.serverInstanceId == instance &&
              selected.endpoint == target.endpoint &&
              selected.token == target.token;
        }

        final client = await HomeAgentClient.discover(home, instance, current);
        agent = client;
        if (client == null || !current()) return VoiceReply.unavailable;
        client.siriRequest = request;
        if (!client.supportsRemoteChat) {
          hub = await LightingChatConnection(
                  baseUrl: target.endpoint.baseUrl,
                  ownerToken: target.token,
                  local: true,
                  accountId: user,
                  instance: instance,
                  current: current)
              .openVerifiedOwner();
        }
        final voice = assistant = VoiceAssistant(client, current);
        return voice.ask(text, id, roomRef: args['room'], hub: hub);
      }

      var reply = VoiceReply.unavailable;
      try {
        reply = await run().timeout(const Duration(seconds: 20));
      } catch (_) {
        reply = assistant?.interrupted ?? VoiceReply.unavailable;
      } finally {
        final cancelled = _active != id;
        if (!cancelled) _active = null;
        request?.finish(cancelled ? 'Cancelled' : reply.outcome.name);
        agent?.close();
        hub?.close();
        unawaited(analytics.logVoiceRequest(journey,
            cold: cold,
            outcome: cancelled ? VoiceOutcome.cancelled : reply.outcome,
            latencyMs: clock.elapsedMilliseconds));
        if (cold) {
          await LocalDataSource().close();
          if (BackendProvider.isInitialized) await Supabase.instance.dispose();
        }
      }
      return {'text': reply.text, 'rooms': reply.rooms};
    });
    try {
      await _channel.invokeMethod<void>('ready');
    } on MissingPluginException {
      // No native bridge in Flutter tests.
    }
  }
}

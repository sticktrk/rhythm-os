import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show FunctionException;
import '../backend/backend.dart';
import 'customer_assistant_service.dart';
import 'siri_request_log.dart';

/// The caller chooses the photo. The original asset and its metadata never
/// enter the conversation or the network transport.
Future<Uint8List?> pickLightingPhoto(ImageSource source) async {
  final file = await ImagePicker().pickImage(
      source: source,
      maxWidth: 1280,
      maxHeight: 1280,
      imageQuality: 85,
      requestFullMetadata: false);
  if (file == null) return null;
  try {
    if (await file.length() > 8 * 1024 * 1024) {
      throw const FormatException('Image too large');
    }
    return await compute(normalizeLightingPhoto, await file.readAsBytes());
  } finally {
    // Mobile pickers copy selected assets into the application's temporary
    // directory. Remove that copy only, preserving the library original.
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      try {
        final cache = await Directory.systemTemp.resolveSymbolicLinks();
        final copy = await File(file.path).resolveSymbolicLinks();
        if (copy.startsWith('$cache/')) await File(copy).delete();
      } on FileSystemException {
        // The picker or OS may already have reclaimed this temporary file.
      }
    }
  }
}

Uint8List normalizeLightingPhoto(Uint8List input) {
  final decoded = img.decodeImage(input);
  if (decoded == null) throw const FormatException('Unreadable photo');
  final oriented = img.bakeOrientation(decoded);
  final scaled = oriented.width > 1280 || oriented.height > 1280
      ? img.copyResize(oriented,
          width: oriented.width >= oriented.height ? 1280 : null,
          height: oriented.height > oriented.width ? 1280 : null)
      : oriented;
  final clean = img.Image.fromBytes(
      width: scaled.width,
      height: scaled.height,
      bytes: scaled.getBytes(order: img.ChannelOrder.rgb).buffer,
      numChannels: 3);
  final bytes = img.encodeJpg(clean, quality: 80);
  if (bytes.length > 1500000) throw const FormatException('Photo too large');
  return bytes;
}

class RemoteHomeAgentCard {
  RemoteHomeAgentCard.fromJson(Map card)
      : title = card['title'] as String,
        body = card['body'] as String? ?? '',
        selectable = card['selectable'] == true,
        items = (card['items'] as List? ?? []).whereType<String>().toList();

  final String title, body;
  final bool selectable;
  final List<String> items;
}

class RemoteHomeAgentState {
  RemoteHomeAgentState.fromJson(CustomerAction state)
      : credentialId = state['credential_id'] as String?,
        remoteAvailable = state['remote_available'] == true,
        running = state['running'] == true,
        error = state['error'] as String?,
        pending = {
          for (final plan in (state['pending'] as List? ?? []).whereType<Map>())
            if (plan['id'] case final String id) id,
        },
        messages = [
          for (final message
              in (state['messages'] as List? ?? []).whereType<Map>())
            if (message['id'] is String &&
                const {'user', 'assistant'}.contains(message['role']) &&
                message['text'] is String)
              (
                id: message['id'] as String,
                resident: message['role'] == 'user',
                text: message['text'] as String,
                photo: message['photo'] == true,
                cards: [
                  for (final card
                      in (message['surfaces'] as List? ?? []).whereType<Map>())
                    if (card['title'] is String)
                      RemoteHomeAgentCard.fromJson(card),
                ]
              ),
        ];

  final String? credentialId, error;
  final bool remoteAvailable, running;
  final Set<String> pending;
  final List<
      ({
        String id,
        bool resident,
        String text,
        bool photo,
        List<RemoteHomeAgentCard> cards
      })> messages;
}

class HomeAgentClient {
  HomeAgentClient(
      this.endpoint, this.home, this.instance, this.token, this.current,
      {Dio? transport, this.accountId})
      : _http = transport ??
            Dio(BaseOptions(
                connectTimeout: const Duration(seconds: 12),
                receiveTimeout: const Duration(seconds: 55),
                sendTimeout: const Duration(seconds: 20),
                followRedirects: false));
  final Uri endpoint;
  final String home, instance;
  final String? accountId;
  final String? Function() token;
  final bool Function() current;
  final Dio _http;
  // Only set on the dedicated client for a single Ask Rhythm invocation.
  SiriRequest? siriRequest;
  String? session;
  bool supportsSceneDrafts = false;
  bool supportsRoomLookup = false;
  bool supportsLightChoices = false;
  bool supportsSurfaces = false;
  bool supportsDocumentPlans = false;
  bool supportsFullConfiguration = false;
  bool supportsOutcomeControls = false;
  bool supportsWholeHomeAdjustments = false;
  bool supportsTimedPreviews = false;
  bool supportsRemoteChat = false;

  Future<bool> openSession() async {
    session = null;
    supportsSceneDrafts = false;
    supportsRoomLookup = false;
    supportsLightChoices = false;
    supportsSurfaces = false;
    supportsDocumentPlans = false;
    supportsFullConfiguration = false;
    supportsOutcomeControls = false;
    supportsWholeHomeAdjustments = false;
    supportsTimedPreviews = false;
    supportsRemoteChat = false;
    try {
      final state = await call('open');
      if (state['inference_provider'] != 'openai') return false;
      session = state['session'] as String;
      supportsSceneDrafts = state['scene_drafts'] == true;
      supportsRoomLookup = state['room_lookup'] == true;
      supportsLightChoices = state['light_choices'] == true;
      supportsSurfaces = state['surfaces'] == true;
      supportsDocumentPlans = state['document_plans'] == true;
      supportsOutcomeControls = state['outcome_controls'] == true;
      supportsWholeHomeAdjustments = state['whole_home_adjustments'] == true;
      supportsTimedPreviews = state['timed_previews'] == true;
      supportsFullConfiguration = state['full_configuration'] == true;
      supportsRemoteChat = state['remote_mcp_chat'] == true;
      return true;
    } on DioException catch (e) {
      final body = e.response?.data;
      final legacyCohort = e.response?.statusCode == 403 &&
          body is Map &&
          body['error'] == 'legacy_chat';
      if (e.response == null ||
          (e.response?.statusCode ?? 0) >= 500 ||
          legacyCohort ||
          e.response?.statusCode == 404) {
        return false;
      }
      rethrow;
    }
  }

  static Future<HomeAgentClient?> discover(
      String home, String instance, bool Function() current) async {
    final auth = BackendProvider.instance.auth;
    if (auth is! SupabaseAuthBackend || !current()) return null;
    const override = String.fromEnvironment('RHYTHM_LIGHTING_AGENT_URL');
    String? configured = override;
    if (override.isEmpty) {
      try {
        final data = (await auth.client.functions
                .invoke('lighting-agent-access', body: {'action': 'discover'}))
            .data;
        configured = data is Map ? data['endpoint'] as String? : null;
      } on FunctionException catch (e) {
        if (e.status == 401 || e.status == 403) rethrow;
        return null;
      } catch (_) {
        return null;
      }
    }
    final uri = Uri.tryParse(configured ?? '');
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        !current()) {
      return null;
    }
    final client = HomeAgentClient(uri, home, instance,
        () => auth.client.auth.currentSession?.accessToken, current,
        accountId: auth.currentUserId);
    try {
      if (await client.openSession()) return client;
      client.close();
      return null;
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  String reference(String kind, String id) =>
      '${kind}_${sha256.convert(utf8.encode(jsonEncode([
                session,
                kind,
                id
              ]))).toString().substring(0, 24)}';
  Future<CustomerAction> call(String method,
      [CustomerAction body = const {}, Uint8List? photo]) async {
    final inference = method == 'turn' || method == 'photo';
    if ((inference || method == 'propose') && session == null) {
      throw StateError('Open the lighting assistant before sending a message');
    }
    // Progress for the previous protocol still uses the v1 routes.
    final version =
        inference || method == 'open' || method == 'propose' ? 'v2' : 'v1';
    return _post(version, method, body, photo);
  }

  Future<RemoteHomeAgentState> openRemote() => _remote('open');
  Future<RemoteHomeAgentState> remoteStatus() => _remote('status');
  Future<RemoteHomeAgentState> clearRemote() => _remote('clear');

  Future<RemoteHomeAgentState> connectRemote(
          String credential, String secret) =>
      _remote('connect', {'credential_id': credential, 'token': secret});

  Future<RemoteHomeAgentState> sendRemote(
          String id, String text, Uint8List? photo) =>
      _remote(photo == null ? 'turn' : 'photo', {'id': id, 'text': text}, photo,
          id);

  Future<RemoteHomeAgentState> _remote(String method,
      [CustomerAction body = const {}, Uint8List? photo, String? turn]) async {
    if (!supportsRemoteChat) {
      throw StateError('This assistant does not support remote chat');
    }
    return RemoteHomeAgentState.fromJson(
        await _post('v3', method, body, photo, turn));
  }

  Future<CustomerAction> _post(
      String version, String method, CustomerAction body, Uint8List? photo,
      [String? turn]) async {
    final bearer = token();
    if (!current() || bearer == null) {
      throw StateError('Account or installation changed');
    }
    final data = photo == null
        ? body
        : FormData.fromMap({
            'turn': jsonEncode(body),
            'photo': MultipartFile.fromBytes(photo,
                filename: 'lighting.jpg',
                contentType: DioMediaType('image', 'jpeg'))
          });
    final request = siriRequest;
    if (request != null && method == 'turn' && photo == null) {
      if (body['text'] case final String text when version == 'v3') {
        request.sending(text);
      } else if (body['messages'] case [
        ...,
        {'role': 'user', 'text': String text}
      ]) {
        request.sending(text);
      }
    }
    final reply = await _http.postUri(endpoint.resolve('/$version/$method'),
        data: data,
        options: Options(headers: {
          'authorization': 'Bearer $bearer',
          'x-rhythm-home': home,
          'x-rhythm-installation': instance,
          if (version != 'v3' && session != null) 'x-rhythm-session': session,
          if (turn != null) 'x-rhythm-turn': turn,
        }, contentType: photo == null ? 'application/json' : null));
    if (!current() || reply.data is! Map) {
      throw StateError('Conversation changed');
    }
    return CustomerAction.from(reply.data as Map);
  }

  void close() => _http.close(force: true);
}

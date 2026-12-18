import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rhythm_app/screens/hubs/lighting_chat_screen.dart';
import 'package:rhythm_app/screens/hubs/remote_home_agent_chat.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_app/services/home_agent_client.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';

void main() {
  testWidgets('only a unique current choice sends its label as a chat reply',
      (tester) async {
    final submitted = <Map>[];
    final cloud = Dio()
      ..interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        if (request.uri.path == '/v3/turn') {
          submitted.add(request.data as Map);
        } else {
          expect(request.uri.path, '/v3/open');
        }
        handler
            .resolve(Response(requestOptions: request, statusCode: 200, data: {
          'credential_id': 'connected',
          'remote_available': true,
          'running': false,
          'messages': [
            {
              'id': 'old-choice',
              'role': 'assistant',
              'text': 'Which room?',
              'surfaces': [
                {
                  'title': 'Room',
                  'selectable': true,
                  'items': ['Office', 'Den']
                }
              ]
            },
            {'id': 'room', 'role': 'user', 'text': 'Office'},
            {
              'id': 'current-choice',
              'role': 'assistant',
              'text': 'Which light?',
              'surfaces': [
                {
                  'title': 'Office lights',
                  'selectable': true,
                  'items': ['Desk lamp', 'Pendant', 'pendant']
                },
                {
                  'title': 'Room settings',
                  'items': ['Dimmed']
                }
              ]
            },
            for (final turn in submitted)
              {'id': turn['id'], 'role': 'user', 'text': turn['text']},
          ],
        }));
      }));
    final client = HomeAgentClient(Uri.https('assistant.invalid'), 'home',
        'installation', () => 'account-token', () => true,
        transport: cloud)
      ..supportsRemoteChat = true;
    addTearDown(client.close);
    await tester.pumpWidget(MaterialApp(
        home: RemoteHomeAgentChat(
      client: client,
      current: () => true,
      ownerApi: ({required local}) => null,
    )));
    await tester.pumpAndSettle();
    Finder choice(String name) => find.widgetWithText(ActionChip, name);
    expect(choice('Den'), findsNothing);
    expect(choice('Dimmed'), findsNothing);
    expect(find.text('Dimmed'), findsOneWidget);
    expect(tester.widget<ActionChip>(choice('Pendant')).onPressed, isNull);
    expect(tester.widget<ActionChip>(choice('pendant')).onPressed, isNull);
    final field = find.byType(TextField);
    await tester.enterText(field, 'My own answer');
    await tester.pumpAndSettle();
    expect(tester.widget<ActionChip>(choice('Desk lamp')).onPressed, isNull);
    await tester.enterText(field, '');
    await tester.pumpAndSettle();
    await tester.tap(choice('Desk lamp'));
    await tester.pumpAndSettle();
    expect(submitted.single.keys, unorderedEquals(['id', 'text']));
    expect(submitted.single['text'], 'Desk lamp');
    expect(find.byType(ActionChip), findsNothing);
    expect(find.text('Office lights'), findsNothing);
    expect(find.text('Which light?'), findsOneWidget);
    expect(find.text('Desk lamp'), findsOneWidget);
  });

  testWidgets('v3 retrieves a backgrounded reply and declines only its plan',
      (tester) async {
    final requests = <String>[];
    final userMessages = <Map<String, Object?>>[];
    var running = false, pending = false, declined = false;
    var legacyCalls = 0;
    final cloud = Dio()
      ..interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        final path = request.uri.path;
        requests.add(path);
        if (path == '/v3/turn') {
          final submitted = request.data as Map;
          expect(submitted.keys, unorderedEquals(['id', 'text']));
          expect(request.headers['x-rhythm-turn'], submitted['id']);
          userMessages.add({
            'id': submitted['id'],
            'role': 'user',
            'text': submitted['text']
          });
          running = true;
        }
        handler.resolve(Response(
          requestOptions: request,
          statusCode: path == '/v3/turn' ? 202 : 200,
          data: {
            'credential_id': 'chat-credential',
            'remote_available': true,
            'running': running,
            'messages': [
              ...userMessages,
              if (pending || declined)
                {
                  'id': 'assistant-reply',
                  'role': 'assistant',
                  'text': 'A cloudy-day scene is ready to review.',
                  'surfaces': [
                    {
                      'title': 'Cloudy-day lighting',
                      'items': ['Softer lights in the kitchen'],
                    }
                  ]
                },
              if (declined)
                {
                  'id': 'host-decision',
                  'role': 'assistant',
                  'text': 'The hub owner declined the change.',
                },
            ],
            'pending': [
              if (pending) {'id': 'chat-plan'},
            ],
          },
        ));
      }));
    final owner = Dio(BaseOptions(baseUrl: 'https://hub.invalid/'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        final path = request.uri.path;
        requests.add(path);
        Map<String, dynamic> review(String plan, String credential) => {
              'plan_id': plan,
              'plan_operation': 'plan_scene',
              'agent_credential_id': credential,
              'review': {'change': 'Update the kitchen scene'},
            };
        if (request.method == 'POST') {
          expect(path, '/api/assistant/approvals/chat-plan');
          expect(request.data, {'decision': 'decline'});
          declined = true;
          pending = false;
        }
        handler.resolve(Response(
            requestOptions: request,
            statusCode: 200,
            data: request.method == 'POST'
                ? {'status': 'declined'}
                : {
                    'approvals': [
                      review('unrelated-plan', 'external-credential'),
                      review('untracked-plan', 'chat-credential'),
                      if (pending) review('chat-plan', 'chat-credential'),
                    ]
                  }));
      }));
    final client = HomeAgentClient(Uri.https('assistant.invalid'), 'home',
        'installation', () => 'account-token', () => true,
        transport: cloud)
      ..supportsRemoteChat = true;
    await tester.pumpWidget(MaterialApp(
        home: LightingChatScreen(
      current: () => true,
      changes: ValueNotifier(false),
      remoteOwnerApi: ({required local}) =>
          RhythmAuthApi(baseUrl: 'https://hub.invalid/', dio: owner),
      openHub: ({bool reconnect = false}) async {
        legacyCalls++;
        throw StateError('Unexpected legacy call');
      },
      openAgent: () async => client,
      local: false,
      account: CustomerAssistantService((_) async => {}, () => true),
    )));
    await tester.pumpAndSettle();
    expect(requests, ['/v3/open']);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
    await tester.enterText(
        find.byType(TextField), 'It’s cloudy out, adjust the home.');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pump(const Duration(milliseconds: 100));
    expect(running, isTrue, reason: requests.toString());

    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    running = false;
    pending = true;
    await tester.pump(const Duration(seconds: 5));
    expect(requests, ['/v3/open', '/v3/turn']);

    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();

    expect(find.text('Cloudy-day lighting'), findsOneWidget);
    expect(find.byKey(const ValueKey('unrelated-plan')), findsNothing);
    expect(find.byKey(const ValueKey('untracked-plan')), findsNothing);
    expect(find.byKey(const ValueKey('chat-plan')), findsOneWidget);
    final decline = find.widgetWithText(TextButton, 'Decline');
    await tester.ensureVisible(decline);
    await tester.tap(decline);
    await tester.pumpAndSettle();
    expect(find.text('The hub owner declined the change.'), findsOneWidget);
    expect(find.text('Cloudy-day lighting'), findsNothing);
    expect(find.text('A cloudy-day scene is ready to review.'), findsOneWidget);
    expect(legacyCalls, 0);
    expect(requests, [
      '/v3/open',
      '/v3/turn',
      '/v3/status',
      '/api/assistant/approvals',
      '/api/assistant/approvals/chat-plan',
      '/v3/status',
    ]);
  });

  testWidgets('v3 reconciles an owner decision made while chat was closed',
      (tester) async {
    final requests = <String>[];
    final cloud = Dio()
      ..interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        requests.add(request.uri.path);
        final opening = request.uri.path == '/v3/open';
        handler.resolve(Response(
          requestOptions: request,
          statusCode: 200,
          data: {
            'credential_id': 'chat-credential',
            'remote_available': true,
            'running': false,
            'messages': [
              if (!opening)
                {
                  'id': 'approval-receipt',
                  'role': 'assistant',
                  'text': 'The hub owner approved the change.',
                },
            ],
            'pending': [
              if (opening) {'id': 'chat-plan'},
            ],
          },
        ));
      }));
    final client = HomeAgentClient(Uri.https('assistant.invalid'), 'home',
        'installation', () => 'account-token', () => true,
        transport: cloud)
      ..supportsRemoteChat = true;
    await tester.pumpWidget(MaterialApp(
        home: LightingChatScreen(
      current: () => true,
      changes: ValueNotifier(false),
      remoteOwnerApi: ({required local}) =>
          throw StateError('A resolved review is never shown for approval'),
      openHub: ({bool reconnect = false}) async =>
          throw StateError('Unexpected legacy call'),
      openAgent: () async => client,
      local: false,
      account: CustomerAssistantService((_) async => {}, () => true),
    )));
    await tester.pumpAndSettle();
    expect(requests, ['/v3/open', '/v3/status']);
    expect(find.text('The hub owner approved the change.'), findsOneWidget);
    expect(find.textContaining('Waiting for the hub owner'), findsNothing);
  });

  testWidgets('v3 shows remote setup instructions and still restores messages',
      (tester) async {
    final cloud = Dio()
      ..interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        expect(request.uri.path, '/v3/open');
        handler
            .resolve(Response(requestOptions: request, statusCode: 200, data: {
          'remote_available': false,
          'running': false,
          'messages': [
            {'id': 'existing', 'role': 'assistant', 'text': 'Yesterday’s reply'}
          ],
        }));
      }));
    final client = HomeAgentClient(Uri.https('assistant.invalid'), 'home',
        'installation', () => 'account-token', () => true,
        transport: cloud)
      ..supportsRemoteChat = true;
    await tester.pumpWidget(MaterialApp(
        home: LightingChatScreen(
      current: () => true,
      changes: ValueNotifier(false),
      openHub: ({bool reconnect = false}) async =>
          throw StateError('Unexpected legacy call'),
      openAgent: () async => client,
      local: false,
      account: CustomerAssistantService((_) async => {}, () => true),
    )));
    await tester.pumpAndSettle();
    expect(find.text('Yesterday’s reply'), findsOneWidget);
    expect(find.textContaining('Remote access tunnel and Remote MCP'),
        findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';
import 'package:rhythm_app/screens/hubs/lighting_chat_screen.dart';

void main() {
  testWidgets(
      'unavailable assistant skips hub calls, retries, and observes account loss',
      (t) async {
    final account = ValueNotifier(true);
    var attempts = 0, hubCalls = 0;
    await t.pumpWidget(MaterialApp(
        home: LightingChatScreen(
      openHub: ({bool reconnect = false}) async {
        hubCalls++;
        return LightingChatHub([], {}, (_, __) async => {},
            () => throw StateError('unexpected hub call'));
      },
      openAgent: () async {
        attempts++;
        return null;
      },
      changes: account,
      current: () => account.value,
      local: true,
      account: CustomerAssistantService((_) async => {}, () => account.value),
    )));
    await t.pumpAndSettle();
    expect(find.text('AI Assistant is unavailable right now.'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect((attempts, hubCalls), (2, 0));
    account.value = false;
    await t.pump();
    expect(find.textContaining('Your account or hub changed'), findsOneWidget);
  });
}

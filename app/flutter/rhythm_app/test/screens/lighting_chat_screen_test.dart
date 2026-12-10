import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_app/services/lighting_chat_service.dart';
import 'package:rhythm_app/screens/hubs/lighting_chat_screen.dart';

void main() {
  testWidgets(
      'unavailable assistant closes hub, retries, and observes account loss',
      (t) async {
    final account = ValueNotifier(true);
    var attempts = 0, closes = 0;
    await t.pumpWidget(MaterialApp(
        home: LightingChatScreen(
      openHub: ({bool reconnect = false}) async => LightingChatHub([], {},
          (_, __) async => throw StateError('unexpected hub call'),
          () => closes++),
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
    expect((attempts, closes), (2, 2));
    account.value = false;
    await t.pump();
    expect(find.textContaining('Your account or hub changed'), findsOneWidget);
  });
}

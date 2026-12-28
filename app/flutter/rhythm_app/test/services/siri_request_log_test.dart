import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rhythm_app/screens/hubs/siri_request_log_screen.dart';
import 'package:rhythm_app/services/siri_request_log.dart';
import 'package:rhythm_app/services/voice_assistant_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('lighting.rhythm.app/ask');
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<void> ask(String original) async {
    final done = Completer<void>();
    await messenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(
          MethodCall('ask', {'text': original, 'id': 'fixture'})),
      (_) => done.complete(),
    );
    await done.future;
  }

  test('the App Intent message is observed verbatim before validation and trim',
      () async {
    final log = SiriRequestLog(() => true);
    addTearDown(log.dispose);
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMessageHandler(channel.name, null);
    });
    await VoiceAssistantChannel.listen(cold: false);
    await ask('  ');
    expect(log.entries, isEmpty);
    log.start();
    const phrase = '  Set “Kitchen” to café blue 🕯️  \n';
    await ask(phrase);
    expect(log.entries.single.original, phrase);
    expect(log.entries.single.outgoing, isEmpty);
    await ask(' \n ');
    expect(log.entries.first.original, ' \n ');
    expect(log.entries.first.outcome, 'Empty request');
    final long = 'a' * 3201;
    await ask(long);
    expect(log.entries.first.original, long);
    expect(log.entries.first.outcome, 'Request too long');
    expect(log.entries.first.outgoing, isEmpty);
  });

  testWidgets(
      'only a current log can collect attempts and late replies cannot undo clear',
      (tester) async {
    var current = true;
    final log = SiriRequestLog(() => current)..start();
    addTearDown(log.dispose);
    for (var i = 0; i < 6; i++) {
      SiriRequestLog.received('request $i', roomSelection: false);
    }
    expect(log.entries.map((e) => e.original),
        [for (var i = 5; i > 0; i--) 'request $i']);
    final previous = log.entries.first;
    log.clear();
    previous.sending('old request');
    previous.finish('old reply');
    expect(previous.outgoing, isEmpty);
    expect(log.entries, isEmpty);
    SiriRequestLog.received('current home', roomSelection: false);
    current = false;
    expect(SiriRequestLog.received('unrelated', roomSelection: false), isNull);
    expect(log.recording, isFalse);
    expect(log.entries, isEmpty);
    current = true;
    log.start();
    SiriRequestLog.received('expires', roomSelection: true);
    expect(log.entries.single.roomSelection, isTrue);
    await tester.pump(const Duration(minutes: 10));
    expect(log.recording, isFalse);
    expect(log.entries, isEmpty);
    expect(SiriRequestLog.received('expired', roomSelection: false), isNull);
  });

  testWidgets('the masked log shows both outgoing turns and clears on close',
      (t) async {
    await t.pumpWidget(MaterialApp(
        home: SiriRequestLogScreen(current: () => true, close: () {})));
    expect(SiriRequestLog.received('before', roomSelection: false), isNull);
    await t.tap(find.text('Start logging'));
    await t.pumpAndSettle();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    const original = '  Set the lights to “violet” \n';
    final request = SiriRequestLog.received(original, roomSelection: false)!;
    request.sending(original.trim());
    request.sending(original.trim());
    request.finish('acknowledged');
    await t.pump();
    expect(find.text(jsonEncode(original)), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(find.text(jsonEncode(original)), findsOneWidget);
    expect(find.text(jsonEncode(original.trim())), findsNWidgets(2));
    expect(find.textContaining('acknowledged'), findsOneWidget);
    await t.tap(find.byTooltip('Clear log'));
    await t.pumpAndSettle();
    expect(find.text(jsonEncode(original)), findsNothing);
    expect(find.text('Waiting for Ask Rhythm…'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    expect(SiriRequestLog.received('after', roomSelection: false), isNull);
    request.finish('late');
  });
}

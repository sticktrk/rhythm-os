import 'package:a2ui_core/a2ui_core.dart';
import 'package:a2ui_flutter/a2ui_flutter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rhythm_app/genui/room_tuning.dart';

const _ref = 'r_0123456789abcdef01234567';
const _id = 'tuning-11111111-1111-4111-8111-111111111111';

List<Map<String, dynamic>> _messages(
        {String setting = 'evening_brightness_width', num? suggested}) =>
    [
      {
        'version': '1.0',
        'createSurface': <String, dynamic>{
          'surfaceId': _id,
          'catalogId': roomTuningCatalogId
        }
      },
      {
        'version': '1.0',
        'updateComponents': {
          'surfaceId': _id,
          'components': [
            {
              'id': 'root',
              'component': 'RoomTuning',
              'target': _ref,
              'setting': setting,
              if (suggested != null) 'suggested': suggested,
              'roomName': {'@path': '/household/room_name'},
              'value': {'@path': '/household/value'},
              'current': {'@path': '/household/current'},
              'minimum': {'@path': '/household/minimum'},
              'maximum': {'@path': '/household/maximum'},
              'onReview': {
                'event': {'name': reviewRoomTuningEvent}
              }
            }
          ]
        }
      }
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadAssistantControlCatalog);
  late RoomTuningSession session;
  late List<RoomTuningChoice> reviews;
  setUp(() {
    reviews = [];
    session = RoomTuningSession(onReview: reviews.add);
    addTearDown(session.dispose);
  });

  test('the processor accepts only the three surface messages', () {
    expect(
        () => session.processor.processMessages([
              {
                'version': '1.0',
                'updateDataModel': {
                  'surfaceId': _id,
                  'path': '/household',
                  'value': {'current': 1}
                }
              }
            ]),
        throwsA(isA<A2uiValidationError>()));
  });

  test('a rejected payload leaves no surface behind', () async {
    final messages = _messages();
    (messages[0]['createSurface'] as Map)['dataModel'] = {
      'household': {'value': 2}
    };
    expect(() => session.accept(messages, (_) => true), throwsFormatException);
    expect(session.processor.model.allSurfaces, isEmpty);
    expect(
        () => session.accept(_messages(), (_) => false), throwsFormatException);
    expect(session.processor.model.allSurfaces, isEmpty);
  });

  Future<void> pump(WidgetTester t, {bool busy = false}) =>
      t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ListView(children: [
        RoomTuningScope(
            busy: busy, child: A2uiSurface(surface: session.surface(_id)!))
      ]))));

  testWidgets(
      'the evening width moves in tenths and reviews only a changed value',
      (t) async {
    session.seed(session.accept(_messages(), (ref) => ref == _ref),
        roomName: 'Kitchen', current: 0.85, minimum: 0.2, maximum: 2.0);
    await pump(t);
    expect(find.text('How long evenings stay bright'), findsOneWidget);
    expect(find.text('Now 0.85'), findsOneWidget);
    final slider = t.widget<Slider>(find.byType(Slider));
    expect((slider.value, slider.divisions), (0.85, 18));
    final review = find.widgetWithText(FilledButton, 'Review change');
    expect(t.widget<FilledButton>(review).onPressed, isNull);
    slider.onChanged!(1.23);
    await t.pump();
    expect(find.text('New 1.2'), findsOneWidget);
    await pump(t, busy: true);
    expect(t.widget<FilledButton>(review).onPressed, isNull);
    await pump(t);
    await t.tap(review);
    await t.pump();
    expect(reviews.single,
        (target: _ref, setting: 'evening_brightness_width', value: 1.2));
  });

  test(
      'a suggestion is clamped into the hub bounds and the room floor is whole',
      () async {
    session.seed(
        session.accept(_messages(setting: 'minimum_brightness', suggested: 90),
            (_) => true),
        roomName: 'Kitchen',
        current: 20,
        minimum: 1,
        maximum: 60);
    expect(session.surface(_id)!.dataModel.get('/household/value'), 60);
  });
}

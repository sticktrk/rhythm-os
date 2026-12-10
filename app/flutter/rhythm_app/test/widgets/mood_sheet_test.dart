import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/widgets/mood_sheet.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';

RhythmSceneDefinition _scene(String id) => RhythmSceneDefinition(
      id: id,
      name: 'Evening Glow',
      light: const RhythmLightScene(
        defaultOutput: RhythmLightSceneOutput.on(
          brightness: 60,
          color: RhythmLightColor.rgb(
            RhythmSceneRgbColor(r: 240, g: 80, b: 24),
          ),
        ),
      ),
    );

RhythmSceneDefinition _decodedPaletteScene(String id) =>
    RhythmSceneDefinition.fromJson({
      'id': id,
      'name': 'Color Carnival',
      'light': {
        'palette': [
          {
            'power': 'on',
            'brightness': 72,
            'color': {
              'kind': 'rgb',
              'rgb': {'r': 10, 'g': 20, 'b': 30},
            },
          },
          {
            'power': 'on',
            'brightness': 72,
            'color': {
              'kind': 'rgb',
              'rgb': {'r': 200, 'g': 40, 'b': 120},
            },
          },
        ],
      },
    });

RhythmSceneDefinition _huePaletteScene(String id) =>
    _decodedPaletteScene(id).copyWith(
      source: RhythmSceneSource.imported(
        provider: 'hue',
        externalId: id,
      ),
      extensions: const {'hue_palette_scene': true},
    );

RhythmSceneDefinition _ordinaryHueScene(String id) =>
    _decodedPaletteScene(id).copyWith(
      source: RhythmSceneSource.imported(
        provider: 'hue',
        externalId: id,
      ),
    );

void main() {
  test('scene swatch samples palette outputs', () {
    expect(
      rhythmSceneSwatch(_decodedPaletteScene('color-carnival')),
      const [Color(0xFF0A141E), Color(0xFFC82878)],
    );
  });

  testWidgets('color tab uses a wheel without quick-pick swatches',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoodSheet(
            initialTab: MoodTab.color,
            scenesLoader: () async => const [],
            onColorChanged: (_, __) {},
            onSceneSelected: (_, __) async => true,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 700));

    expect(find.byKey(const Key('mood_color_wheel')), findsOneWidget);
    expect(find.byKey(const Key('mood_color_preset_red')), findsNothing);
    expect(find.text('Red'), findsNothing);
    expect(find.text('Ember'), findsNothing);
    expect(find.text('Amber'), findsNothing);
    expect(find.text('Blue'), findsNothing);
  });

  testWidgets(
      'brightness slider stays under the picker and joins color choices',
      (tester) async {
    int? committedBrightness;
    int? selectedBrightness;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoodSheet(
            initialBrightness: 64,
            scenesLoader: () async => const [],
            onBrightnessChanged: (brightness) {
              committedBrightness = brightness;
            },
            onColorChanged: (_, brightness) {
              selectedBrightness = brightness;
            },
            onSceneSelected: (_, __) async => true,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 700));

    final sliderFinder = find.byKey(const Key('mood_brightness_slider'));
    expect(sliderFinder, findsOneWidget);
    expect(tester.widget<Slider>(sliderFinder).value, 64);
    expect(
      tester.getRect(sliderFinder).top,
      greaterThan(
        tester.getRect(find.byKey(const Key('mood_color_wheel'))).bottom,
      ),
    );

    tester.widget<Slider>(sliderFinder).onChanged!(37);
    await tester.pump();
    tester.widget<Slider>(sliderFinder).onChangeEnd!(37);
    await tester.pump();

    expect(committedBrightness, 37);
    expect(find.text('37%'), findsOneWidget);

    await tester.tap(find.byKey(const Key('mood_color_spectrum')));
    await tester.pump();

    expect(selectedBrightness, 37);
  });

  testWidgets('scene choices use the current picker brightness',
      (tester) async {
    final scene = _scene('evening-glow');
    int? selectedBrightness;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoodSheet(
            initialTab: MoodTab.scenes,
            initialBrightness: 64,
            initialScenes: [scene],
            scenesLoader: () async => [scene],
            onColorChanged: (_, __) {},
            onSceneSelected: (_, brightness) async {
              selectedBrightness = brightness;
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 700));

    final sliderFinder = find.byKey(const Key('mood_brightness_slider'));
    tester.widget<Slider>(sliderFinder).onChanged!(43);
    await tester.pump();
    await tester.tap(find.byKey(const Key('mood_scene_evening-glow')));
    await tester.pump();

    expect(selectedBrightness, 43);
  });

  testWidgets(
      'reapplying a scene enables its previously unavailable brightness',
      (tester) async {
    final scene = _scene('evening-glow');
    const guidance = 'Reapply the scene to enable brightness adjustment.';
    String? unavailableReason = guidance;
    int? committedBrightness;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: MoodSheet(
          initialTab: MoodTab.scenes,
          initialSceneId: scene.id,
          initialBrightness: 64,
          initialScenes: [scene],
          scenesLoader: () async => [scene],
          brightnessUnavailableReason: () => unavailableReason,
          onBrightnessChanged: (brightness) => committedBrightness = brightness,
          onColorChanged: (_, __) {},
          onSceneSelected: (_, __) async {
            unavailableReason = null;
            return true;
          },
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 700));
    final sliderFinder = find.byKey(const Key('mood_brightness_slider'));
    expect(tester.widget<Slider>(sliderFinder).onChanged, isNull);
    expect(find.text(guidance), findsOneWidget);
    expect(committedBrightness, isNull);

    await tester.tap(find.byKey(const Key('mood_scene_evening-glow')));
    await tester.pump();
    expect(find.text(guidance), findsNothing);
    tester.widget<Slider>(sliderFinder).onChanged!(43);
    await tester.pump();
    tester.widget<Slider>(sliderFinder).onChangeEnd!(43);
    expect(committedBrightness, 43);
  });

  testWidgets('choosing a color clears the active scene selection',
      (tester) async {
    final scene = _scene('evening-glow');
    var colorChangeCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoodSheet(
            initialTab: MoodTab.scenes,
            initialSceneId: scene.id,
            initialScenes: [scene],
            scenesLoader: () async => [scene],
            onColorChanged: (_, __) => colorChangeCount += 1,
            onSceneSelected: (_, __) async => true,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 700));

    expect(find.byIcon(Icons.check_rounded), findsOneWidget);

    await tester.tap(find.byKey(const Key('mood_tab_color')));
    await tester.pump(const Duration(milliseconds: 320));
    await tester.tap(find.byKey(const Key('mood_color_spectrum')));
    await tester.pump(const Duration(milliseconds: 80));

    expect(colorChangeCount, 1);

    await tester.tap(find.byKey(const Key('mood_tab_scenes')));
    await tester.pump(const Duration(milliseconds: 320));

    expect(find.byIcon(Icons.check_rounded), findsNothing);
  });

  testWidgets('refreshes a non-empty cached scene catalog', (tester) async {
    final cached = _scene('cached-scene');
    final refreshed = _scene('refreshed-scene');
    var loaderCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoodSheet(
            initialTab: MoodTab.scenes,
            initialScenes: [cached],
            scenesLoader: () async {
              loaderCalls += 1;
              return [refreshed];
            },
            onColorChanged: (_, __) {},
            onSceneSelected: (_, __) async => true,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(loaderCalls, 1);
    expect(find.byKey(const Key('mood_scene_refreshed-scene')), findsOneWidget);
    expect(find.byKey(const Key('mood_scene_cached-scene')), findsNothing);
  });

  testWidgets('Hue tab leads with palettes and expands ordinary Hue scenes',
      (tester) async {
    final hue = _huePaletteScene('hue-aurora');
    final ordinaryHue = _ordinaryHueScene('hue-relax');
    final saved = _decodedPaletteScene('saved-palette');
    final otherImported = _decodedPaletteScene('ha-palette').copyWith(
      source: const RhythmSceneSource.imported(
        provider: 'homeassistant',
        externalId: 'scene.palette',
      ),
      extensions: const {'hue_palette_scene': true},
    );
    final changedTabs = <MoodTab>[];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoodSheet(
            initialTab: MoodTab.scenes,
            initialScenes: [hue, ordinaryHue, saved, otherImported],
            scenesLoader: () async => [hue, ordinaryHue, saved, otherImported],
            showHueTab: true,
            onTabChanged: changedTabs.add,
            onColorChanged: (_, __) {},
            onSceneSelected: (_, __) async => true,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('mood_tab_hue')), findsOneWidget);
    expect(find.byKey(const Key('mood_scene_saved-palette')), findsOneWidget);
    expect(find.byKey(const Key('mood_scene_ha-palette')), findsOneWidget);
    expect(find.byKey(const Key('mood_scene_hue-aurora')), findsNothing);

    await tester.tap(find.byKey(const Key('mood_tab_hue')));
    await tester.pump(const Duration(milliseconds: 300));

    expect(changedTabs, [MoodTab.hue]);
    expect(find.byKey(const Key('mood_scene_hue-aurora')), findsOneWidget);
    expect(find.byKey(const Key('mood_scene_hue-relax')), findsNothing);
    expect(
      find.byKey(const Key('mood_scene_hue_badge_hue-aurora')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('mood_scene_hue_badge_saved-palette')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('mood_scene_hue_badge_ha-palette')),
      findsNothing,
    );

    await tester.drag(
      find.byKey(const ValueKey(MoodTab.hue)),
      const Offset(0, -120),
    );
    await tester.pump();
    tester
        .widget<InkWell>(find.byKey(const Key('mood_hue_more_toggle')))
        .onTap!();
    await tester.pump();
    await tester.drag(
      find.byKey(const ValueKey(MoodTab.hue)),
      const Offset(0, -180),
    );
    await tester.pump();

    expect(find.byKey(const Key('mood_scene_hue-relax')), findsOneWidget);
    expect(
      find.byKey(const Key('mood_scene_hue_badge_hue-relax')),
      findsNothing,
    );
  });

  testWidgets('non-Hue rooms keep the two-tab picker', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoodSheet(
            initialScenes: [_decodedPaletteScene('saved-palette')],
            scenesLoader: () async => [_decodedPaletteScene('saved-palette')],
            onColorChanged: (_, __) {},
            onSceneSelected: (_, __) async => true,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('mood_tab_color')), findsOneWidget);
    expect(find.byKey(const Key('mood_tab_scenes')), findsOneWidget);
    expect(find.byKey(const Key('mood_tab_hue')), findsNothing);
  });

  testWidgets('restores the prior selection when scene apply fails',
      (tester) async {
    final previous = _scene('previous-scene');
    final rejected = _scene('rejected-scene');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoodSheet(
            initialTab: MoodTab.scenes,
            initialSceneId: previous.id,
            initialScenes: [previous, rejected],
            scenesLoader: () async => [previous, rejected],
            onColorChanged: (_, __) {},
            onSceneSelected: (_, __) async => false,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 700));

    await tester.tap(find.byKey(const Key('mood_scene_rejected-scene')));
    await tester.pump();
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const Key('mood_scene_previous-scene')),
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('mood_scene_rejected-scene')),
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsNothing,
    );
  });
}

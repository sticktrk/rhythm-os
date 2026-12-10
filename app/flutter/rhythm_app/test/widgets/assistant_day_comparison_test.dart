import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rhythm_app/widgets/assistant_day_comparison.dart';

void main() {
  testWidgets('read-only caption describes the plotted configured series',
      (t) async {
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: AssistantDayComparison(readOnly: true, samples: [
      for (final hour in [0, 18, 23])
        {
          'hour': hour,
          'before': {'brightness': 20, 'kelvin': 2700},
          'after': {'brightness': 45, 'kelvin': 2700, 'state': 'active'}
        }
    ]))));
    final caption = find.textContaining('45%');
    expect(caption, findsOneWidget);
    expect(find.textContaining('20%'), findsNothing);
  });
}

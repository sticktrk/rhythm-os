import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

/// The hub samples both configurations at the same local hours. Keep the
/// selected hour accessible as text as well as showing the day's two curves.
class AssistantDayComparison extends StatefulWidget {
  const AssistantDayComparison(
      {super.key,
      required this.samples,
      this.roomName,
      this.showColors = false,
      this.readOnly = false});
  final List<Map<String, dynamic>> samples;
  final bool showColors, readOnly;
  final String? roomName;

  @override
  State<AssistantDayComparison> createState() => _AssistantDayComparisonState();
}

class _AssistantDayComparisonState extends State<AssistantDayComparison> {
  int? _selected;
  bool _warmth = false;

  Color _color(Map output) {
    if (output['brightness'] == 0) return Colors.black;
    final rgb = output['rgb'];
    if (rgb is Map &&
        ['r', 'g', 'b']
            .every((k) => rgb[k] is int && rgb[k] >= 0 && rgb[k] <= 255)) {
      return Color.fromARGB(255, rgb['r'], rgb['g'], rgb['b']);
    }
    // A warmth swatch conveys temperature when the target is white.
    final k = (output['kelvin'] as num).toDouble();
    return Color.lerp(const Color(0xffffa348), const Color(0xffdcf0ff),
        ((k - 1800) / 4700).clamp(0, 1))!;
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.samples;
    final index = (_selected ?? rows.indexWhere((s) => s['hour'] >= 18))
        .clamp(0, rows.length - 1);
    final sample = rows[index];
    // Read-only mode plots only the configured (`after`) series.
    final current = sample['after'];
    final unit = _warmth ? ' K' : '%';
    final key = _warmth ? 'kelvin' : 'brightness';
    final theme = Theme.of(context);
    final before = theme.colorScheme.onSurfaceVariant;
    final after = theme.colorScheme.primary;
    final minutes = (sample['hour'] * 60).round() % 1440;
    final time =
        TimeOfDay(hour: minutes ~/ 60, minute: minutes % 60).format(context);
    LineChartBarData line(String side, Color color) => LineChartBarData(
            spots: [
              for (final row in rows)
                FlSpot(row['hour'].toDouble(), row[side][key].toDouble())
            ],
            color: color,
            barWidth: 2,
            dashArray: side == 'before' ? [5, 3] : null,
            dotData: const FlDotData(show: false));
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(
          [
            widget.readOnly ? 'Configured day' : 'Simulated day',
            if (widget.roomName case final name? when name.isNotEmpty) name
          ].join(' · '),
          style: theme.textTheme.titleMedium),
      Wrap(spacing: 8, children: [
        ChoiceChip(
            label: const Text('Brightness'),
            selected: !_warmth,
            onSelected: (_) => setState(() => _warmth = false)),
        ChoiceChip(
            label: const Text('Warmth'),
            selected: _warmth,
            onSelected: (_) => setState(() => _warmth = true)),
      ]),
      const SizedBox(height: 10),
      SizedBox(
          height: 110,
          child: LineChart(LineChartData(
              minX: 0,
              maxX: 24,
              minY: 0,
              maxY: _warmth ? null : 100,
              gridData: const FlGridData(show: false),
              titlesData: const FlTitlesData(show: false),
              borderData: FlBorderData(show: false),
              lineTouchData: const LineTouchData(enabled: false),
              extraLinesData: ExtraLinesData(verticalLines: [
                VerticalLine(
                    x: sample['hour'].toDouble(),
                    color: theme.dividerColor,
                    strokeWidth: 1)
              ]),
              lineBarsData: [
                if (!widget.readOnly) line('before', before),
                line('after', after)
              ]))),
      Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: const [Text('Midnight'), Text('Noon'), Text('Midnight')]),
      Slider(
          value: index.toDouble(),
          min: 0,
          max: (rows.length - 1).toDouble(),
          divisions: rows.length - 1,
          label: time,
          semanticFormatterCallback: (v) {
            final m = (rows[v.round()]['hour'] * 60).round() % 1440;
            return TimeOfDay(hour: m ~/ 60, minute: m % 60).format(context);
          },
          onChanged: (v) => setState(() => _selected = v.round())),
      if (widget.showColors ||
          rows.any((row) =>
              row['before']['rgb'] != null || row['after']['rgb'] != null))
        for (final side in [if (!widget.readOnly) 'before', 'after'])
          Row(children: [
            SizedBox(
                width: 56,
                child: Text(widget.readOnly
                    ? 'Color'
                    : side == 'before'
                        ? 'Before'
                        : 'After')),
            for (final row in rows)
              Expanded(child: Container(height: 14, color: _color(row[side])))
          ]),
      if (widget.readOnly)
        Text(
            '$time · ${current[key].round()}$unit · ${(current['mode'] ?? '').toString()} ${(current['state'] ?? '').toString()}')
      else
        Text(
            '$time · Before ${sample['before'][key].round()}$unit · After ${sample['after'][key].round()}$unit'),
    ]);
  }
}

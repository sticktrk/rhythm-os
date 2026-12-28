import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:posthog_flutter/posthog_flutter.dart';

import '../../services/siri_request_log.dart';
import '../../widgets/assistant_chat_widgets.dart';

/// Mounted inside the account-bound assistant so a change of home or
/// account tears down the observer and its contents with the chat.
class SiriRequestLogScreen extends StatefulWidget {
  const SiriRequestLogScreen(
      {super.key, required this.current, required this.close});

  static bool get available =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
  final bool Function() current;
  final VoidCallback close;

  @override
  State<SiriRequestLogScreen> createState() => _SiriRequestLogScreenState();
}

class _SiriRequestLogScreenState extends State<SiriRequestLogScreen>
    with WidgetsBindingObserver {
  late final _log = SiriRequestLog(() => mounted && widget.current());
  bool _hidden = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(() => _hidden = state != AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _log.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope<Object?>(
        canPop: false,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) widget.close();
        },
        child: PostHogMaskWidget(
          child: ListenableBuilder(
              listenable: _log,
              builder: (context, _) {
                final entries = _log.entries;
                return RhythmAssistantPage(
                  title: 'Siri request log',
                  actions: [
                    if (entries.isNotEmpty)
                      IconButton(
                          onPressed: _log.clear,
                          tooltip: 'Clear log',
                          icon: const Icon(Icons.delete_outline)),
                  ],
                  body: _hidden || !widget.current()
                      ? const SizedBox.shrink()
                      : ListView(
                          padding: const EdgeInsets.all(20),
                          children: [
                            const Text(
                                'Keep this screen open and use Ask Rhythm on your iPhone or HomePod. Lighting commands still run.'),
                            const SizedBox(height: 12),
                            const Text(
                                'This phone keeps the last five requests in memory. The log clears when you leave, stop logging or reach 10 minutes.'),
                            const SizedBox(height: 16),
                            FilledButton.icon(
                              onPressed:
                                  _log.recording ? _log.stop : _log.start,
                              icon: Icon(_log.recording
                                  ? Icons.stop
                                  : Icons.play_arrow),
                              label: Text(_log.recording
                                  ? 'Stop and clear'
                                  : 'Start logging'),
                            ),
                            if (_log.recording && entries.isEmpty)
                              const Padding(
                                  padding: EdgeInsets.only(top: 24),
                                  child: Text('Waiting for Ask Rhythm…')),
                            for (final request in entries)
                              _RequestCard(request),
                          ],
                        ),
                );
              }),
        ),
      );
}

class _RequestCard extends StatelessWidget {
  const _RequestCard(this.request);
  final SiriRequest request;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final time = request.time.toLocal().toString().substring(11, 19);
    final outgoing = request.outgoing;
    Widget field(String label, String value) => Padding(
          padding: const EdgeInsets.only(top: 14),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label,
                style: theme.textTheme.labelLarge
                    ?.copyWith(color: theme.colorScheme.primary)),
            const SizedBox(height: 4),
            // Quoting exposes leading/trailing spaces and line breaks.
            SelectableText(jsonEncode(value), style: theme.textTheme.bodyLarge),
          ]),
        );
    return Card(
      margin: const EdgeInsets.only(top: 16),
      child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                  '$time · ${request.roomSelection ? 'Room selection · ' : ''}${request.outcome ?? 'In progress'}'),
              field('From Siri', request.original),
              if (outgoing.isEmpty && request.outcome != null)
                const Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Text('No request to the planner.')),
              for (final (i, text) in outgoing.indexed)
                field(
                    outgoing.length == 1
                        ? 'To planner'
                        : 'To planner · ${i + 1}',
                    text),
              if (outgoing.isNotEmpty)
                Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                        outgoing.every((s) => s == request.original)
                            ? 'Text unchanged.'
                            : outgoing
                                    .every((s) => s == request.original.trim())
                                ? 'Only surrounding whitespace was removed.'
                                : 'Rhythm may replace names with private references.',
                        style: theme.textTheme.bodySmall)),
            ],
          )),
    );
  }
}

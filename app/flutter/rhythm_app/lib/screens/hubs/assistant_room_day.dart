import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';
import '../../genui/room_tuning.dart';
import '../../providers/server_sync_provider.dart';
import '../../services/analytics_service.dart';
import '../../widgets/assistant_chat_widgets.dart';
import '../../widgets/assistant_day_comparison.dart';
import 'lighting_chat_screen.dart';

/// Read directly from the selected hub, including when the model is offline.
class AssistantRoomDay extends StatefulWidget {
  const AssistantRoomDay(
      {super.key,
      required this.roomId,
      required this.roomName,
      required this.instance});
  final String roomId, roomName, instance;
  @override
  State<AssistantRoomDay> createState() => _AssistantRoomDayState();
}

class _AssistantRoomDayState extends State<AssistantRoomDay> {
  late Future<List<Map<String, dynamic>>> _day = _read();

  bool _current(ServerSyncProvider sync) =>
      sync.connection.connected &&
      sync.connectedServerInstanceId == widget.instance;

  Future<List<Map<String, dynamic>>> _read() async {
    final sync = context.read<ServerSyncProvider>();
    if (!_current(sync)) throw StateError('The selected hub changed.');
    final api = sync.connection.api,
        contract = await api.getAssistantContract();
    final op = contract?.operation('read_profile_curve');
    if (!mounted || !_current(sync)) {
      throw StateError('The selected hub changed.');
    }
    if (op?.tier != RhythmAssistantTier.read ||
        op?.inputSchema['properties']?['room_id'] == null) {
      throw UnsupportedError(
          'Update the hub to view this room’s simulated day.');
    }
    final response = await api.callAssistantOperation(contract!,
        'read_profile_curve', {'view': 'day', 'room_id': widget.roomId});
    if (!mounted || !_current(sync) || response['room_id'] != widget.roomId) {
      throw StateError('The selected room changed.');
    }
    return daySamples(response['day_comparison']);
  }

  @override
  Widget build(BuildContext context) {
    final sync = context.watch<ServerSyncProvider>();
    return RhythmAssistantPage(
        title: widget.roomName,
        body: ListView(padding: const EdgeInsets.all(20), children: [
          if (!_current(sync))
            const Text('Reconnect to the selected hub to see its day.')
          else ...[
            FutureBuilder(
                future: _day,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(snapshot.error is UnsupportedError
                              ? 'Update your hub to see its simulated day.'
                              : 'The hub could not supply this room’s day.'),
                          TextButton(
                              onPressed: () => setState(() => _day = _read()),
                              child: const Text('Try again'))
                        ]);
                  }
                  if (!snapshot.hasData) {
                    return const AssistantWorking(
                        label: 'Reading this room’s day…');
                  }
                  final samples = snapshot.data!;
                  String time(num hour) {
                    final minutes = (hour * 60).round();
                    return TimeOfDay(hour: minutes ~/ 60, minute: minutes % 60)
                        .format(context);
                  }

                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        AssistantDayComparison(
                            samples: samples, readOnly: true, showColors: true),
                        const SizedBox(height: 16),
                        Text('Scheduled lighting',
                            style: Theme.of(context).textTheme.titleMedium),
                        for (final (i, s) in samples.indexed)
                          if (i == 0 ||
                              samples[i - 1]['before']['mode'] !=
                                  s['before']['mode'] ||
                              samples[i - 1]['before']['state'] !=
                                  s['before']['state'])
                            Text(
                                '${time(s['hour'])} · ${s['before']['mode'] ?? 'Current mode'} · ${s['before']['state'] ?? 'Current state'}'),
                      ]);
                }),
            const SizedBox(height: 16),
            FilledButton.icon(
                onPressed: () => LightingChatScreen.show(context,
                    source: AssistantEntry.room, initialRoomId: widget.roomId),
                icon: const Icon(Icons.auto_awesome_outlined),
                label: const Text('Ask about this room')),
          ]
        ]));
  }
}

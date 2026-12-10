import 'dart:async';

import 'package:a2ui_core/a2ui_core.dart';
import 'package:a2ui_flutter/a2ui_flutter.dart';
import 'package:json_schema_builder/json_schema_builder.dart' show Schema;
import 'package:material_ui/material_ui.dart';

import '../widgets/assistant_chat_widgets.dart';
import '../widgets/solar_orbit.dart' show CelestialColors;

/// The phone's own A2UI catalog. The lighting Worker may only describe a
/// RoomTuning surface; the phone seeds every household value locally.
const roomTuningCatalogId = 'https://rhythm.lighting/a2ui/catalog/v1.json';
const roomTuningSettings = {'minimum_brightness', 'evening_brightness_width'};
const reviewRoomTuningEvent = 'review_room_tuning';

/// The fixed bindings a RoomTuning component must use. The Worker never
/// writes the data model, so no other path can hold a value.
const _bindings = {
  'roomName': '/household/room_name',
  'value': '/household/value',
  'current': '/household/current',
  'minimum': '/household/minimum',
  'maximum': '/household/maximum',
};

final _surfaceId = RegExp(
    r'^tuning-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

/// What the phone accepted from the Worker's messages.
class RoomTuningRequest {
  RoomTuningRequest(this.surfaceId, this.target, this.setting, this.suggested);
  final String surfaceId, target, setting;
  final num? suggested;
}

/// The resident's reviewed choice. [target] and [setting] come from the
/// accepted messages, [value] from the local data model.
typedef RoomTuningChoice = ({String target, String setting, num value});

/// Whether the chat is busy, for the surfaces it renders.
class RoomTuningScope extends InheritedWidget {
  const RoomTuningScope({super.key, required this.busy, required super.child});
  final bool busy;

  static bool busyOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<RoomTuningScope>()?.busy ??
      true;

  @override
  bool updateShouldNotify(RoomTuningScope oldWidget) => busy != oldWidget.busy;
}

/// One message processor per chat. It has no outbound listener: actions are
/// handled on the phone and nothing goes back to the agent.
class RoomTuningSession {
  RoomTuningSession({required this.onReview}) {
    _subscriptions.add(processor.model.onAction.subscribe(_onAction));
  }

  final void Function(RoomTuningChoice choice) onReview;
  final processor = MessageProcessor<ComponentImplementation>(
      catalogs: [roomTuningCatalog],
      validationConfig: const ValidationConfig(
          allowedMessages: ['createSurface', 'updateComponents', 'deleteSurface']));
  final _accepted = <String, RoomTuningRequest>{};
  final _seeded = <String, ({num current, num minimum, num maximum})>{};
  final _subscriptions = <Subscription>[];

  SurfaceModel<ComponentImplementation>? surface(String id) =>
      _seeded.containsKey(id) ? processor.model.getSurface(id) : null;

  /// Processes [messages] strictly, then checks that they are exactly the
  /// contract's fixed RoomTuning surface for a room [knownRoom] accepts.
  /// Throws [FormatException] and leaves no surface behind otherwise.
  RoomTuningRequest accept(Object? messages, bool Function(String) knownRoom) {
    try {
      processor.processMessages(messages);
    } on A2uiError {
      _dropUnaccepted(messages);
      throw const FormatException('Invalid surface messages');
    }
    try {
      final request = _validate(messages);
      if (!knownRoom(request.target)) {
        throw const FormatException('Unknown room');
      }
      _accepted[request.surfaceId] = request;
      return request;
    } on FormatException {
      _dropUnaccepted(messages);
      rethrow;
    }
  }

  void _dropUnaccepted(Object? messages) {
    final created = {
      if (messages is List)
        for (final m in messages)
          if (m is Map && m['createSurface'] is Map)
            m['createSurface']['surfaceId']
    };
    for (final id in created.whereType<String>()) {
      if (!_accepted.containsKey(id) && processor.model.getSurface(id) != null) {
        processor.model.deleteSurface(id);
      }
    }
  }

  static RoomTuningRequest _validate(Object? messages) {
    bool keys(Object? map, Set<String> allowed, [Set<String>? required]) =>
        map is Map &&
        map.keys.every(allowed.contains) &&
        (required ?? allowed).every(map.containsKey);
    if (messages is! List || messages.length != 2) {
      throw const FormatException('Unexpected messages');
    }
    final [create, update] = messages;
    if (!keys(create, {'version', 'createSurface'}) ||
        !keys(update, {'version', 'updateComponents'}) ||
        (create as Map)['version'] != '1.0' ||
        (update as Map)['version'] != '1.0') {
      throw const FormatException('Unexpected envelope');
    }
    final surface = create['createSurface'], body = update['updateComponents'];
    if (!keys(surface, {'surfaceId', 'catalogId'}) ||
        !keys(body, {'surfaceId', 'components'})) {
      throw const FormatException('Unexpected message body');
    }
    final id = (surface as Map)['surfaceId'];
    final components = (body as Map)['components'];
    if (id is! String ||
        !_surfaceId.hasMatch(id) ||
        surface['catalogId'] != roomTuningCatalogId ||
        body['surfaceId'] != id ||
        components is! List ||
        components.length != 1) {
      throw const FormatException('Unexpected surface');
    }
    final root = components.single;
    if (!keys(root, {
      'id',
      'component',
      'target',
      'setting',
      'suggested',
      'onReview',
      ..._bindings.keys
    }, {
      'id',
      'component',
      'target',
      'setting',
      'onReview',
      ..._bindings.keys
    })) {
      throw const FormatException('Unexpected component');
    }
    root as Map;
    final target = root['target'],
        setting = root['setting'],
        suggested = root['suggested'],
        review = root['onReview'];
    if (root['id'] != 'root' ||
        root['component'] != 'RoomTuning' ||
        target is! String ||
        !RegExp(r'^r_[0-9a-f]{24}$').hasMatch(target) ||
        !roomTuningSettings.contains(setting) ||
        (suggested != null && suggested is! num) ||
        review is! Map ||
        review.length != 1 ||
        review['event'] is! Map ||
        (review['event'] as Map).length != 1 ||
        review['event']['name'] != reviewRoomTuningEvent ||
        _bindings.entries.any((b) {
          final v = root[b.key];
          return v is! Map || v.length != 1 || v['@path'] != b.value;
        })) {
      throw const FormatException('Unexpected component values');
    }
    return RoomTuningRequest(id, target, setting as String, suggested as num?);
  }

  /// Seeds the household values read from the hub, then shows the surface.
  void seed(RoomTuningRequest request,
      {required String roomName,
      required num current,
      required num minimum,
      required num maximum}) {
    final surface = processor.model.getSurface(request.surfaceId);
    if (surface == null || minimum >= maximum) {
      throw const FormatException('Surface unavailable');
    }
    num value = (request.suggested ?? current).clamp(minimum, maximum);
    if (request.setting == 'minimum_brightness') value = value.round();
    surface.dataModel.set('/household', {
      'room_name': roomName,
      'current': current,
      'minimum': minimum,
      'maximum': maximum,
      'value': value,
    });
    _seeded[request.surfaceId] =
        (current: current, minimum: minimum, maximum: maximum);
  }

  void discard(String id) {
    _accepted.remove(id);
    _seeded.remove(id);
    if (processor.model.getSurface(id) != null) {
      processor.model.deleteSurface(id);
    }
  }

  void clear() {
    for (final id in [...processor.model.allSurfaces.map((s) => s.id)]) {
      discard(id);
    }
  }

  void _onAction(A2uiRendererAction action) {
    final request = _accepted[action.surfaceId];
    final bounds = _seeded[action.surfaceId];
    if (action.name != reviewRoomTuningEvent ||
        request == null ||
        bounds == null) {
      return;
    }
    final raw = processor.model
        .getSurface(action.surfaceId)
        ?.dataModel
        .get('/household/value');
    if (raw is! num ||
        raw < bounds.minimum ||
        raw > bounds.maximum ||
        _same(raw, bounds.current)) {
      return;
    }
    final value = request.setting == 'minimum_brightness'
        ? raw.round()
        : (raw * 100).round() / 100;
    onReview((target: request.target, setting: request.setting, value: value));
  }

  void dispose() {
    for (final s in _subscriptions) {
      s.unsubscribe();
    }
    processor.dispose();
  }
}

bool _same(num a, num b) => (a - b).abs() < 0.005;

final roomTuningCatalog = CatalogImplementation(
  id: roomTuningCatalogId,
  protocolVersion: A2uiProtocolVersion.v1_0,
  components: [
    ComponentImplementation(
      name: 'RoomTuning',
      schema: Schema.object(properties: {
        'target': Schema.string(pattern: r'^r_[0-9a-f]{24}$'),
        'setting': Schema.string(enumValues: roomTuningSettings.toList()),
        'suggested': Schema.number(minimum: 0.2, maximum: 100),
        'roomName': CommonSchemasV1.dynamicString,
        'value': CommonSchemasV1.dynamicNumber,
        'current': CommonSchemasV1.dynamicNumber,
        'minimum': CommonSchemasV1.dynamicNumber,
        'maximum': CommonSchemasV1.dynamicNumber,
        'onReview': Schema.fromMap({r'$ref': r'common_types.json#/$defs/Action'}),
      }, required: [
        'target',
        'setting',
        'roomName',
        'value',
        'current',
        'minimum',
        'maximum',
        'onReview'
      ]),
      builder: (context, node, props, buildChild) {
        final binding = props.writable('value');
        return RoomTuningCard(
            setting: props.string('setting') ?? '',
            roomName: props.string('roomName') ?? '',
            value: props.number('value'),
            current: props.number('current'),
            minimum: props.number('minimum'),
            maximum: props.number('maximum'),
            onChanged: binding == null
                ? null
                : (value) {
                    try {
                      binding.set(value);
                    } on A2uiDataError {
                      // The binding is fixed and local; nothing to report.
                    }
                  },
            onReview: () => unawaited(props.action('onReview')?.call()));
      },
    ),
  ],
);

/// The native rendering of a RoomTuning component.
class RoomTuningCard extends StatelessWidget {
  const RoomTuningCard(
      {super.key,
      required this.setting,
      required this.roomName,
      required this.value,
      required this.current,
      required this.minimum,
      required this.maximum,
      required this.onChanged,
      required this.onReview});
  final String setting, roomName;
  final double? value, current, minimum, maximum;
  final ValueChanged<num>? onChanged;
  final VoidCallback onReview;

  bool get _brightness => setting == 'minimum_brightness';

  String _format(double v) => _brightness
      ? '${v.round()}%'
      : v.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '');

  @override
  Widget build(BuildContext context) {
    final busy = RoomTuningScope.busyOf(context);
    final value = this.value,
        current = this.current,
        minimum = this.minimum,
        maximum = this.maximum;
    if (value == null ||
        current == null ||
        minimum == null ||
        maximum == null ||
        minimum >= maximum) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final shown = value.clamp(minimum, maximum).toDouble();
    final divisions = _brightness
        ? (maximum - minimum).round()
        : ((maximum - minimum) * 10).round();
    num snap(double v) => _brightness
        ? v.round()
        : ((v * 10).round() / 10).clamp(minimum, maximum);
    return AssistantReviewCard(children: [
      AssistantReviewHeader(
          target: roomName,
          title: _brightness
              ? 'Dimmest brightness'
              : 'How long evenings stay bright',
          operation: 'plan_room_tuning'),
      const SizedBox(height: 12),
      Text(
          _brightness
              ? 'The lowest level this room dims to in the evening and overnight. Warmth stays the same.'
              : 'Lower keeps the room bright later into the evening, then dims it faster. Warmth stays the same.',
          style: const TextStyle(
              color: CelestialColors.textSecondary, fontSize: 13, height: 1.45)),
      const SizedBox(height: 12),
      Row(children: [
        Expanded(
            child: Text('Now ${_format(current)}',
                style: theme.textTheme.bodyMedium)),
        Text('New ${_format(shown)}', style: theme.textTheme.titleMedium),
      ]),
      Slider(
          value: shown,
          min: minimum,
          max: maximum,
          divisions: divisions > 0 ? divisions : null,
          label: _format(shown),
          semanticFormatterCallback: (v) => _format(snap(v).toDouble()),
          onChanged: busy || onChanged == null
              ? null
              : (v) => onChanged!(snap(v))),
      Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
              onPressed: busy || _same(shown, current) ? null : onReview,
              child: const Text('Review change'))),
    ]);
  }
}

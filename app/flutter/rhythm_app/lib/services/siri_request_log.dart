import 'dart:async';

import 'package:flutter/foundation.dart';

/// An opt-in observer owned by the visible Siri log. No disk, analytics or
/// background engine storage. A late reply cannot repopulate a cleared log.
class SiriRequestLog extends ChangeNotifier {
  SiriRequestLog(this.current);

  static SiriRequestLog? _active;
  final bool Function() current;
  final _entries = <SiriRequest>[];
  List<SiriRequest> get entries => List.unmodifiable(_entries);
  Timer? _expiry;
  bool get recording => _active == this;

  bool get _canRecord {
    if (!recording) return false;
    try {
      if (current()) return true;
    } catch (_) {
      // A disappearing screen must never interrupt a lighting command.
    }
    stop();
    return false;
  }

  void start() {
    if (recording || !current()) return;
    _active?.stop();
    _active = this;
    _expiry = Timer(const Duration(minutes: 10), stop);
    notifyListeners();
  }

  void clear() {
    _entries.clear();
    notifyListeners();
  }

  void stop() {
    if (recording) _active = null;
    _expiry?.cancel();
    clear();
  }

  @override
  void dispose() {
    if (recording) _active = null;
    _expiry?.cancel();
    _entries.clear();
    super.dispose();
  }

  static SiriRequest? received(String original, {required bool roomSelection}) {
    final log = _active;
    if (log == null || !log._canRecord) return null;
    final request = SiriRequest._(log, original, roomSelection);
    log._entries.insert(0, request);
    if (log._entries.length > 5) log._entries.removeLast();
    log.notifyListeners();
    return request;
  }

  void _update(SiriRequest entry, VoidCallback edit) {
    if (!_canRecord || !_entries.contains(entry)) return;
    edit();
    notifyListeners();
  }
}

class SiriRequest {
  SiriRequest._(this._log, this.original, this.roomSelection);
  final SiriRequestLog _log;
  final DateTime time = DateTime.now();
  final String original;
  final bool roomSelection;
  final _outgoing = <String>[];
  List<String> get outgoing => List.unmodifiable(_outgoing);
  String? _outcome;
  String? get outcome => _outcome;

  void sending(String text) => _log._update(this, () => _outgoing.add(text));
  void finish(String outcome) => _log._update(this, () => _outcome = outcome);
}

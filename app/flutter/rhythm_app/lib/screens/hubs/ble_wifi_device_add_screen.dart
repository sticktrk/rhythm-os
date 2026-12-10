import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart';
import 'package:uuid/uuid.dart';

import '../../providers/server_sync_provider.dart';
import '../../services/analytics_service.dart';
import '../../services/device_commissioning_flow.dart';
import '../../services/device_cloud_broker_service.dart';
import '../../services/nearby_ble_discovery_service.dart';
import '../../services/phone_ble_wifi_service.dart';
import '../../widgets/commissioning_wifi_dialog.dart';

export '../../services/phone_ble_wifi_service.dart'
    show BleWifiDiscoveredCandidate;
import '../../widgets/solar_orbit.dart';
import '../../widgets/stage_timeline.dart';

class BleWifiPairedDevice {
  const BleWifiPairedDevice({
    required this.nativeDeviceId,
    required this.name,
    required this.deviceType,
    this.manufacturer,
    this.model,
  });

  final String nativeDeviceId;
  final String name;
  final String deviceType;
  final String? manufacturer;
  final String? model;
}

class BleWifiDevicePairingResult {
  const BleWifiDevicePairingResult({
    required this.device,
    this.warnings = const [],
  });

  final BleWifiPairedDevice device;
  final List<String> warnings;
}

typedef BleWifiPairingRequest = Future<Map<String, dynamic>?> Function({
  required String hubType,
  required Map<String, dynamic> params,
  required Duration receiveTimeout,
  required String sessionId,
});

/// Stage names shared with every appliance hub that implements the
/// vendor-neutral `ble_wifi_nearby_scan` onboarding method.
abstract final class BleWifiPairingStage {
  static const discover = 'discover';
  static const provision = 'provision';
  static const adopt = 'adopt';
}

/// Drives staged Bluetooth-to-Wi-Fi onboarding for any family the appliance
/// advertises: a supported phone finds the device and joins it to Wi-Fi using
/// the Box's saved credentials. The Box handles Bluetooth when phone setup is
/// unsupported or explicitly selected after a failed phone attempt. The app
/// brokers registration through the family's cloud broker, and the Box adopts
/// the LAN credentials only after a signed readback. Nothing here is specific
/// to one manufacturer.
class BleWifiDeviceAddScreen extends StatefulWidget {
  const BleWifiDeviceAddScreen({
    super.key,
    required this.family,
    this.analyticsSource = 'unknown',
    this.journeyId,
    this.inputMethod = 'nearby_sheet',
    @visibleForTesting this.pairingRequest,
    @visibleForTesting this.phoneService,
    @visibleForTesting this.pairingResult,
    @visibleForTesting this.wifiCredentials,
    @visibleForTesting this.canonicalDevices,
    @visibleForTesting this.cloudService,
    @visibleForTesting this.progressEvents,
    @visibleForTesting this.completeRetryDelay = const Duration(seconds: 5),
    @visibleForTesting this.completeRetryLimit = 12,
  });

  final NearbyBleFamily family;
  final String analyticsSource;
  final String? journeyId;
  final String inputMethod;
  final BleWifiPairingRequest? pairingRequest;
  final PhoneBleWifiService? phoneService;
  final Future<RhythmPairingResultStatus?> Function(String)? pairingResult;
  final Future<RhythmCommissioningWifi?> Function()? wifiCredentials;
  final Future<List<Map<String, dynamic>>?> Function()? canonicalDevices;
  final DeviceCloudBrokerService? cloudService;
  final Stream<RhythmPairingProgress>? progressEvents;
  final Duration completeRetryDelay;
  final int completeRetryLimit;

  static Future<BleWifiDevicePairingResult?> show(
    BuildContext context, {
    required NearbyBleFamily family,
    String analyticsSource = 'unknown',
    String? journeyId,
    String inputMethod = 'nearby_sheet',
  }) {
    return Navigator.of(context).push<BleWifiDevicePairingResult>(
      MaterialPageRoute(
        builder: (_) => BleWifiDeviceAddScreen(
          family: family,
          analyticsSource: analyticsSource,
          journeyId: journeyId,
          inputMethod: inputMethod,
        ),
      ),
    );
  }

  @override
  State<BleWifiDeviceAddScreen> createState() => _BleWifiDeviceAddScreenState();
}

class _BleWifiDeviceAddScreenState extends State<BleWifiDeviceAddScreen> {
  static const _accent = Color(0xFF26C6DA);
  static const _danger = Color(0xFFEF5350);
  static const _discoverTimeout = Duration(seconds: 45);
  static const _provisionTimeout = Duration(minutes: 3);
  static const _adoptTimeout = Duration(seconds: 75);
  static const _stages = [
    StageTimelineItem(label: 'Find the device', icon: Icons.radar_rounded),
    StageTimelineItem(label: 'Join Wi-Fi', icon: Icons.wifi_rounded),
    StageTimelineItem(label: 'Register', icon: Icons.cloud_rounded),
    StageTimelineItem(label: 'Add to Rhythm', icon: Icons.light_mode_rounded),
  ];

  late final String _journeyId =
      widget.journeyId ?? 'ble-wifi-${const Uuid().v4()}';
  StreamSubscription<RhythmPairingProgress>? _progressSubscription;
  String? _activeSessionId;
  late final _flow = DeviceCommissioningFlow<BleWifiDevicePairingResult>(
    readReceipt: _readReceipt,
  );
  int get _attemptNumber => _flow.attemptNumber;
  int _stageIndex = 0;
  String? _message;
  bool get _running => _flow.isRunning;
  bool _failed = false;
  bool _flowCompleted = false;
  String? _error;

  /// Retained across retries so an already-provisioned device is never sent a
  /// second Wi-Fi payload; only registration and adoption are repeated.
  late final PhoneBleWifiService? _phoneService = PhoneBleWifiServices.create(
      _family.phoneProvisioningProtocol,
      service: widget.phoneService);
  // Prefer the phone only when its platform and the advertised protocol are
  // supported. Explicit fallback choices remain selected across retries.
  late bool _usePhone = _phoneService != null;
  PhoneBleWifiService? get _phone => _usePhone ? _phoneService : null;
  RhythmCommissioningWifi? _wifi;
  String get _commissioner => _phone == null ? 'server' : 'phone';

  String? _retainedDsn;
  String? _retainedTicket;
  bool _provisioned = false;
  bool _ticketExpired = false;
  bool _uncertainProvision = false;

  NearbyBleFamily get _family => widget.family;

  DeviceCloudBrokerService get _cloud =>
      widget.cloudService ?? DeviceCloudBrokerService.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _start();
    });
  }

  @override
  void dispose() {
    _progressSubscription?.cancel();
    _flow.dispose();
    unawaited(_phoneService?.dispose());
    _wifi = null;
    _retainedDsn = null;
    _retainedTicket = null;
    super.dispose();
  }

  Stream<RhythmPairingProgress>? get _pairingProgressStream {
    final injected = widget.progressEvents;
    if (injected != null) return injected;
    return context
        .read<ServerSyncProvider?>()
        ?.connection
        .pairingProgressEvents;
  }

  void _subscribeToProgress() {
    _progressSubscription?.cancel();
    _progressSubscription = _pairingProgressStream?.listen((event) {
      if (!mounted || event.hubType != _family.hubType || _flowCompleted) {
        return;
      }
      if (event.sessionId != _activeSessionId) return;
      if (event.stage == RhythmPairingStage.complete ||
          event.stage == RhythmPairingStage.failed) {
        return;
      }
      final message = event.message.trim();
      if (message.isEmpty) return;
      setState(() => _message = message);
    });
  }

  Future<Map<String, dynamic>?> _pair(
    String stage,
    Map<String, dynamic> params,
    Duration timeout,
  ) {
    _activeSessionId = _flow.stageSessionId(stage);
    // Protocol metadata also guarantees durable final-adoption receipts. Legacy
    // profiles keep their existing request behavior on older appliances.
    if (stage == BleWifiPairingStage.adopt &&
        _family.phoneProvisioningProtocol != null) {
      _flow.expectReceipt(_activeSessionId);
    }
    final request = widget.pairingRequest;
    final body = {
      'stage': stage,
      'rendezvous': _commissioner,
      'correlation_id': _journeyId,
      if (_family.profileId != null) 'profile_id': _family.profileId,
      ...params,
    };
    if (request != null) {
      return request(
        hubType: _family.hubType,
        params: body,
        receiveTimeout: timeout,
        sessionId: _activeSessionId!,
      );
    }
    return context.read<ServerSyncProvider>().api.pairDevice(
          hubType: _family.hubType,
          params: body,
          receiveTimeout: timeout,
          sessionId: _activeSessionId!,
        );
  }

  Future<void> _start({bool? usePhone}) async {
    if (_running || _flowCompleted) return;
    final start = await _flow.begin();
    if (!mounted) return;
    if (start.state == CommissioningStartState.recovered) {
      _finishAdoption(start.result!);
      return;
    }
    if (start.state == CommissioningStartState.inactive) return;
    if (start.state != CommissioningStartState.ready) {
      _fail(
        start.state == CommissioningStartState.pending
            ? 'The Rhythm Box is still finishing the previous attempt. Try again shortly.'
            : 'The previous pairing result could not be checked. Check the connection to your Rhythm Box and try again.',
        failureStage: 'handoff',
      );
      return;
    }
    if (usePhone != null) _usePhone = usePhone && _phoneService != null;
    _subscribeToProgress();
    setState(() {
      _failed = false;
      _error = null;
      _uncertainProvision = false;
      _stageIndex = _provisioned ? 2 : 0;
      _message = null;
    });
    HapticFeedback.mediumImpact();
    AnalyticsService().logBleWifiPairingAttempted(
      journeyId: _journeyId,
      source: widget.analyticsSource,
      inputMethod: widget.inputMethod,
      family: _family.id,
      attemptNumber: _attemptNumber,
      commissioner: _commissioner,
      resumed: _provisioned,
    );
    try {
      final broker = _family.cloudBroker;
      if (broker == null) {
        _fail(
          'This device type needs a cloud step this app cannot run yet.',
          failureStage: 'no_cloud_broker',
        );
        return;
      }
      if (!_cloud.canUse) {
        _fail(
          'Sign in to your Rhythm account to add this device.',
          failureStage: 'not_signed_in',
        );
        return;
      }
      if (!_provisioned) {
        if (_phone != null && !await _loadPhoneWifi()) return;
        if (!mounted) return;
        final candidate = await _discover();
        if (candidate == null || !mounted) return;
        final begin = await _cloud.begin(broker, candidate.dsn,
            setupTokenLength: _phone?.setupTokenLength);
        if (!mounted) return;
        if (!begin.ok || begin.setupToken == null || begin.ticket == null) {
          _fail(
            deviceCloudBrokerFailureMessage(begin),
            failureStage: 'cloud_begin',
          );
          return;
        }
        _retainedDsn = candidate.dsn;
        _retainedTicket = begin.ticket;
        _ticketExpired = false;
        final provisioned = await _provision(candidate, begin.setupToken!);
        if (!provisioned || !mounted) return;
        _provisioned = true;
      }
      final credentials = await _complete(broker);
      if (credentials == null || !mounted) return;
      await _adopt(credentials);
    } catch (_) {
      if (!mounted || _flowCompleted) return;
      _fail(
        'Could not reach the Rhythm Box. Check its connection and try again.',
        failureStage: 'request_exception',
      );
    } finally {
      _wifi = null;
      _flow.end();
      if (mounted) setState(() {});
    }
  }

  Future<bool> _loadPhoneWifi() async {
    setState(() =>
        _message = 'Getting the saved Wi-Fi details from your Rhythm Box.');
    try {
      final loader = widget.wifiCredentials;
      _wifi = await (loader != null
          ? loader()
          : context
              .read<ServerSyncProvider>()
              .api
              .getCommissioningWifiCredentials());
      if (!mounted) return false;
      _wifi ??= await showDialog<RhythmCommissioningWifi>(
        context: context,
        builder: (_) =>
            CommissioningWifiDialog(validateWifi: _phone!.validateWifi),
      );
      if (!mounted) return false;
      if (_wifi == null) {
        _fail('Wi-Fi setup was cancelled.', failureStage: 'wifi_cancelled');
        return false;
      }
      _phone!.validateWifi(_wifi!);
      return true;
    } catch (_) {
      if (mounted) {
        _fail(
          'Could not use the saved Wi-Fi details. Check that this app is connected as the Rhythm Box owner and try again.',
          failureStage: 'wifi_credentials',
        );
      }
      return false;
    }
  }

  /// Upper-cased serials of devices Rhythm already owns. Some devices keep
  /// advertising their setup service after joining Wi-Fi. An unreadable device
  /// list filters nothing, and adoption still verifies identity.
  Future<Set<String>> _knownSerials() async {
    try {
      final loader = widget.canonicalDevices;
      final devices = await (loader != null
          ? loader()
          : context.read<ServerSyncProvider?>()?.api.getCanonicalDevices());
      return {
        for (final device in devices ?? const <Map<String, dynamic>>[])
          for (final id in device['hardware_ids'] as List? ?? const [])
            if (id is Map && id['type'] == 'serial')
              if (id['value']?.toString().trim().toUpperCase()
                  case final String serial when serial.isNotEmpty)
                serial,
      };
    } catch (_) {
      return const {};
    }
  }

  Future<BleWifiDiscoveredCandidate?> _discover() async {
    setState(() {
      _stageIndex = 0;
      _message = _phone != null
          ? 'Put the device in setup mode and keep it near your phone.'
          : 'Put the device in setup mode and keep it near your Rhythm Box.';
    });
    final knownSerials = await _knownSerials();
    if (!mounted) return null;
    List<BleWifiDiscoveredCandidate> candidates;
    final phone = _phone;
    if (phone != null) {
      try {
        candidates = await phone.discover(knownSerials: knownSerials);
      } on PhoneBleWifiFailure catch (error) {
        if (mounted) _fail(error.message, failureStage: 'phone_discover');
        return null;
      } catch (_) {
        if (mounted) {
          _fail(
              'Phone Bluetooth discovery failed. Check Bluetooth and try again.',
              failureStage: 'phone_discover');
        }
        return null;
      }
    } else {
      final response =
          await _pair(BleWifiPairingStage.discover, const {}, _discoverTimeout);
      if (!mounted) return null;
      final failure = _responseFailure(response);
      if (failure != null) {
        _fail(failure, failureStage: 'discover');
        return null;
      }
      candidates = _candidatesFromResponse(response!);
    }
    if (!mounted) return null;
    final found = candidates.length;
    candidates = [
      for (final candidate in candidates)
        if (!knownSerials.contains(candidate.dsn.toUpperCase())) candidate,
    ];
    if (candidates.isEmpty && found > 0) {
      _fail(bleWifiAlreadyAddedMessage, failureStage: 'discover_already_added');
      return null;
    }
    if (candidates.isEmpty) {
      _fail(
        'No device in setup mode was found. Put it in setup mode and try '
        'again.',
        failureStage: 'discover_empty',
      );
      return null;
    }
    if (candidates.length == 1) return candidates.single;
    final chosen = await showDialog<BleWifiDiscoveredCandidate>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('Choose the device to add'),
        children: [
          for (final candidate in candidates)
            SimpleDialogOption(
              key: ValueKey('ble-wifi-candidate-${candidate.dsn}'),
              onPressed: () => Navigator.of(dialogContext).pop(candidate),
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.light_mode_rounded),
                title: Text('${_family.label} …${candidate.dsnSuffix}'),
                subtitle: const Text('Serial ends with these characters'),
              ),
            ),
        ],
      ),
    );
    if (chosen == null && mounted) {
      _fail('Choose a device to continue.', failureStage: 'candidate_declined');
    }
    return chosen;
  }

  Future<bool> _provision(
    BleWifiDiscoveredCandidate candidate,
    String setupToken,
  ) async {
    setState(() {
      _stageIndex = 1;
      _message = 'Sending your Wi-Fi details to the device. This can take a '
          'minute.';
    });
    final phone = _phone;
    if (phone != null) {
      try {
        await phone.provision(candidate, setupToken, _wifi!);
        return true;
      } catch (error) {
        if (!mounted) return false;
        // An unexpected transport exception cannot prove that no write occurred.
        final failure = error is PhoneBleWifiFailure
            ? error
            : const PhoneBleWifiFailure('Phone setup did not finish.',
                uncertain: true);
        _uncertainProvision = failure.uncertain;
        _fail(
            failure.uncertain
                ? '${failure.message} Try registration without sending Wi-Fi again.'
                : failure.message,
            failureStage: failure.uncertain
                ? 'phone_provision_uncertain'
                : 'phone_provision');
        return false;
      } finally {
        _wifi = null;
      }
    }
    final response = await _pair(
        BleWifiPairingStage.provision,
        {
          'dsn': candidate.dsn,
          'address': candidate.address,
          'setup_token': setupToken,
        },
        _provisionTimeout);
    if (!mounted) return false;
    final failure = _responseFailure(response);
    if (failure == null) return true;
    final uncertain = _details(response)?['uncertain'] == true;
    _uncertainProvision = uncertain;
    _fail(
      uncertain
          ? '$failure If the device shows it joined Wi-Fi, continue without '
              'sending Wi-Fi again.'
          : failure,
      failureStage: uncertain ? 'provision_uncertain' : 'provision',
    );
    return false;
  }

  /// Reconcile an uncertain Wi-Fi write without resending it. Cloud identity
  /// and Box LAN readback, rather than user confirmation, establish success.
  Future<void> _continueAfterUncertainProvision() async {
    if (_retainedDsn == null || _retainedTicket == null) return;
    _provisioned = true;
    await _start();
  }

  Future<DeviceCloudBrokerResponse?> _complete(String broker) async {
    final dsn = _retainedDsn;
    final ticket = _retainedTicket;
    if (dsn == null || ticket == null) {
      _fail(
        'This setup session expired. Start over from the scan.',
        failureStage: 'ticket_missing',
      );
      return null;
    }
    setState(() {
      _stageIndex = 2;
      _message = 'Registering the device and fetching its network key.';
    });
    Future<DeviceCloudBrokerResponse> reconcile() async {
      var response = _ticketExpired
          ? await _cloud.key(broker, dsn)
          : await _cloud.complete(broker, dsn, ticket);
      if (response.error == 'invalid_ticket' && mounted) {
        // The device may already be registered. Reconcile existing ownership
        // instead of making Retry Registration send Wi-Fi a second time.
        _ticketExpired = true;
        response = await _cloud.key(broker, dsn);
      }
      return response;
    }

    var response = await reconcile();
    var attempts = 0;
    while (!response.ok && response.lanPending && mounted) {
      attempts += 1;
      if (attempts > widget.completeRetryLimit) break;
      setState(() {
        _message = 'Waiting for the device to appear on your network…';
      });
      await Future<void>.delayed(widget.completeRetryDelay);
      if (!mounted) return null;
      response = await reconcile();
    }
    if (!mounted) return null;
    if (!response.ok || !response.hasCredentials) {
      _fail(
        deviceCloudBrokerFailureMessage(response),
        failureStage:
            response.lanPending ? 'cloud_lan_pending' : 'cloud_complete',
      );
      return null;
    }
    if (response.dsn != dsn) {
      _fail(
        'The cloud returned a different device. Start over from the scan.',
        failureStage: 'cloud_identity',
      );
      return null;
    }
    return response;
  }

  Future<void> _adopt(DeviceCloudBrokerResponse credentials) async {
    setState(() {
      _stageIndex = 3;
      _message = 'Checking the device on your network.';
    });
    final response = await _pair(
      BleWifiPairingStage.adopt,
      credentials.adoptParams(),
      _adoptTimeout,
    );
    if (!mounted) return;
    if (response?['status'] == 'failed' ||
        (response?['status'] == 'complete' &&
            _deviceFromResponse(response!) != null)) {
      _flow.acceptTerminalResponse();
    }
    final failure = _responseFailure(response);
    if (failure != null) {
      _fail(failure, failureStage: 'adopt');
      return;
    }
    final device = _deviceFromResponse(response!);
    if (device == null) {
      _fail(
        'The Rhythm Box finished but did not report the new light.',
        failureStage: 'adopt_missing_device',
      );
      return;
    }
    _finishAdoption(BleWifiDevicePairingResult(
      device: device,
      warnings: _responseWarnings(response),
    ));
  }

  Future<CommissioningReceipt<BleWifiDevicePairingResult>?> _readReceipt(
    String sessionId,
  ) async {
    final loader = widget.pairingResult;
    final receipt = await (loader != null
        ? loader(sessionId)
        : context.read<ServerSyncProvider>().api.getPairingResult(sessionId));
    if (receipt == null ||
        receipt.sessionId != sessionId ||
        (receipt.hubType != null && receipt.hubType != _family.hubType)) {
      return null;
    }
    switch (receipt.state) {
      case RhythmPairingResultState.notFound:
        return const CommissioningReceipt(CommissioningReceiptState.notFound);
      case RhythmPairingResultState.pending:
        return const CommissioningReceipt(CommissioningReceiptState.pending);
      case RhythmPairingResultState.terminal:
        final result = receipt.result;
        if (result == null) return null;
        if (!result.succeeded) {
          return const CommissioningReceipt(CommissioningReceiptState.failed);
        }
        if (result.completedDevices.isEmpty) return null;
        final device = result.completedDevices.first;
        return CommissioningReceipt(
          CommissioningReceiptState.complete,
          result: BleWifiDevicePairingResult(
            device: BleWifiPairedDevice(
              nativeDeviceId: device.deviceId,
              name: device.name,
              deviceType: device.deviceType,
              manufacturer: device.manufacturer,
              model: device.model,
            ),
            warnings: result.warnings,
          ),
        );
    }
  }

  void _finishAdoption(BleWifiDevicePairingResult result) {
    _flowCompleted = true;
    AnalyticsService().logBleWifiPairingCompleted(
      journeyId: _journeyId,
      source: widget.analyticsSource,
      inputMethod: widget.inputMethod,
      family: _family.id,
      attemptNumber: _attemptNumber,
      commissioner: _commissioner,
      outcome: 'succeeded',
    );
    HapticFeedback.heavyImpact();
    Navigator.of(context).pop(result);
  }

  void _fail(String message, {required String failureStage}) {
    if (!mounted || _flowCompleted) return;
    AnalyticsService().logBleWifiPairingCompleted(
      journeyId: _journeyId,
      source: widget.analyticsSource,
      inputMethod: widget.inputMethod,
      family: _family.id,
      attemptNumber: _attemptNumber,
      commissioner: _commissioner,
      outcome: 'failed',
      failureStage: failureStage,
    );
    HapticFeedback.lightImpact();
    setState(() {
      _failed = true;
      _error = message;
    });
  }

  String? _responseFailure(Map<String, dynamic>? response) {
    if (response == null) {
      return 'The Rhythm Box did not answer the pairing request.';
    }
    final httpStatus = response['http_status'] as int?;
    if (httpStatus != null && httpStatus != 200) {
      return _responseError(response) ??
          'The Rhythm Box rejected the pairing request.';
    }
    if (response['status'] == 'failed') {
      return _responseError(response) ?? 'Device setup failed.';
    }
    if (response['status'] != 'complete') {
      return _responseError(response) ??
          'The Rhythm Box returned an unexpected pairing result.';
    }
    return null;
  }

  Map<String, dynamic>? _details(Map<String, dynamic>? response) =>
      _jsonMap(response?['details']);

  List<BleWifiDiscoveredCandidate> _candidatesFromResponse(
    Map<String, dynamic> response,
  ) {
    final raw = _details(response)?['candidates'];
    if (raw is! List) return const [];
    final candidates = <BleWifiDiscoveredCandidate>[];
    for (final entry in raw) {
      final map = _jsonMap(entry);
      final dsn = map?['dsn']?.toString().trim() ?? '';
      final address = map?['address']?.toString().trim() ?? '';
      if (dsn.isEmpty || address.isEmpty) continue;
      candidates.add(BleWifiDiscoveredCandidate(dsn: dsn, address: address));
    }
    return candidates;
  }

  BleWifiPairedDevice? _deviceFromResponse(Map<String, dynamic> response) {
    final devices = response['devices'];
    final raw = devices is List && devices.isNotEmpty
        ? devices.first
        : response['device'];
    final device = _jsonMap(raw);
    if (device == null) return null;
    final id = (device['device_id'] ?? device['native_id'] ?? device['id'])
            ?.toString()
            .trim() ??
        '';
    if (id.isEmpty) return null;
    return BleWifiPairedDevice(
      nativeDeviceId: id,
      name: device['name'] as String? ?? _family.label,
      deviceType: device['device_type'] as String? ?? 'light',
      manufacturer: device['manufacturer'] as String?,
      model: device['model'] as String?,
    );
  }

  String? _responseError(Map<String, dynamic> response) {
    final error = response['error'];
    if (error is String && error.trim().isNotEmpty) return error.trim();
    if (error is Map) {
      final message = error['message'];
      if (message is String && message.trim().isNotEmpty) {
        return message.trim();
      }
    }
    return null;
  }

  List<String> _responseWarnings(Map<String, dynamic> response) {
    return (response['warnings'] as List? ?? const [])
        .whereType<String>()
        .map((warning) => warning.trim())
        .where((warning) => warning.isNotEmpty)
        .toList(growable: false);
  }

  Map<String, dynamic>? _jsonMap(Object? value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return value.cast<String, dynamic>();
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final message = _failed
        ? _error
        : (_message ??
            (_phone != null
                ? 'Keep the device powered on and close to your phone.'
                : 'Keep the device powered on and close to your Rhythm Box.'));
    return PopScope(
      canPop: !_running,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || !_running) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text(
                'Setup is still in progress. Keep this screen open until it '
                'finishes.',
              ),
            ),
          );
      },
      child: Scaffold(
        key: const ValueKey('ble-wifi-pairing-screen'),
        backgroundColor: CelestialColors.backgroundDark,
        appBar: AppBar(
          backgroundColor: CelestialColors.backgroundDark,
          foregroundColor: CelestialColors.textPrimary,
          title: Text('Add ${_family.label}'),
          elevation: 0,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 28),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _accent.withValues(alpha: 0.14),
                    border: Border.all(color: _accent.withValues(alpha: 0.42)),
                  ),
                  child: const Icon(
                    Icons.light_mode_rounded,
                    color: _accent,
                    size: 36,
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Text(
                'Adding a ${_family.label}',
                style: const TextStyle(
                  color: CelestialColors.textPrimary,
                  fontSize: 25,
                  height: 1.15,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: 9),
              Text(
                _phone != null
                    ? 'Your phone sends the saved Rhythm Box Wi-Fi details over Bluetooth. Keep the device near your phone; the Box connects to it over your network.'
                    : 'Your Rhythm Box joins the device to its Wi-Fi network and '
                        'registers it for you. No manufacturer account or login is '
                        'needed.',
                style: TextStyle(
                  color: CelestialColors.textSecondary.withValues(alpha: 0.84),
                  fontSize: 14,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 26),
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: CelestialColors.backgroundCard,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: (_failed ? _danger : _accent).withValues(
                      alpha: 0.34,
                    ),
                  ),
                ),
                child: StageTimeline(
                  stages: _stages,
                  activeIndex: _stageIndex,
                  activeMessage: message,
                  failed: _failed,
                  accent: _accent,
                ),
              ),
              if (_failed && _error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  key: const ValueKey('ble-wifi-pairing-error'),
                  style: const TextStyle(
                    color: _danger,
                    fontSize: 13,
                    height: 1.4,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              if (_failed) ...[
                const SizedBox(height: 18),
                if (_uncertainProvision) ...[
                  SizedBox(
                    height: 52,
                    child: FilledButton.icon(
                      key: const ValueKey('ble-wifi-continue-registration'),
                      onPressed:
                          _running ? null : _continueAfterUncertainProvision,
                      style: FilledButton.styleFrom(
                        backgroundColor: _accent,
                        foregroundColor: const Color(0xFF00363B),
                      ),
                      icon: const Icon(Icons.cloud_done_rounded),
                      label: const Text(
                        'Try Registration',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                SizedBox(
                  height: 52,
                  child: FilledButton.icon(
                    key: const ValueKey('ble-wifi-retry'),
                    onPressed: _running
                        ? null
                        : () {
                            if (_uncertainProvision) {
                              // A fresh scan means a fresh ticket; never reuse
                              // the token of an uncertain write.
                              _provisioned = false;
                              _retainedTicket = null;
                              _retainedDsn = null;
                            }
                            _start();
                          },
                    style: FilledButton.styleFrom(
                      backgroundColor: _uncertainProvision
                          ? CelestialColors.backgroundCard
                          : _accent,
                      foregroundColor: _uncertainProvision
                          ? CelestialColors.textPrimary
                          : const Color(0xFF00363B),
                    ),
                    icon: const Icon(Icons.refresh_rounded),
                    label: Text(
                      _provisioned && !_uncertainProvision
                          ? 'Retry Registration'
                          : 'Scan Again',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
                if (_phoneService != null &&
                    !_provisioned &&
                    !_uncertainProvision) ...[
                  const SizedBox(height: 10),
                  if (_usePhone)
                    OutlinedButton.icon(
                      key: const ValueKey('ble-wifi-server-fallback'),
                      onPressed:
                          _running ? null : () => _start(usePhone: false),
                      icon: const Icon(Icons.router_rounded),
                      label: const Text('Try from Rhythm Box'),
                    )
                  else
                    OutlinedButton.icon(
                      key: const ValueKey('ble-wifi-phone-fallback'),
                      onPressed:
                          _running ? null : () => _start(usePhone: true),
                      icon: const Icon(Icons.phone_android_rounded),
                      label: const Text('Try from phone'),
                    ),
                ],
                const SizedBox(height: 10),
                SizedBox(
                  height: 48,
                  child: TextButton(
                    key: const ValueKey('ble-wifi-cancel'),
                    onPressed:
                        _running ? null : () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:rhythm_core/rhythm_core.dart'
    show HubEndpoint, DirectHubAccess, DirectHubAccessLease;
import 'package:rhythm_sdk/rhythm_sdk.dart';

import '../../providers/server_sync_provider.dart';
import '../../services/analytics_service.dart';
import '../../services/device_commissioning_flow.dart';
import '../../services/demo_server_api.dart';
import '../../services/hue/hue_service_locator.dart';
import '../../services/matter_setup_payload.dart';
import '../../services/phone_matter_commissioner.dart';
import '../../widgets/solar_orbit.dart';
import '../../widgets/stage_timeline.dart';
import '../network/saved_wifi_screen.dart';
import 'matter_add_method.dart';
import 'device_pairing_scanner_screen.dart';

class MatterDevicePairingResult {
  const MatterDevicePairingResult({
    required this.nativeDeviceId,
    required this.name,
    required this.deviceType,
    this.manufacturer,
    this.model,
    this.warnings = const <String>[],
  });

  final String nativeDeviceId;
  final String name;
  final String deviceType;
  final String? manufacturer;
  final String? model;
  final List<String> warnings;
}

enum _PairingPhase { input, pairing, failed }

/// Full-screen modal for pairing a Matter device through Rhythm's backend.
///
/// Design language: "Signal Acquisition Console" — engineering blueprint dark,
/// editorial monospace eyebrows, a QR viewfinder treated as a capture surface,
/// a terminal-style payload console, and a radar-lock visualization while the
/// server is commissioning.
class MatterDeviceAddScreen extends StatefulWidget {
  const MatterDeviceAddScreen({
    super.key,
    required this.endpoint,
    required this.addMethod,
    this.authToken,
    this.initialSetupPayload,
    this.initialInputMethod = 'camera',
    this.analyticsSource = 'unknown',
    this.journeyId,
    this.phoneCommissioningAvailable = false,
    @visibleForTesting this.pairingApi,
    @visibleForTesting this.phoneCommissioner,
    @visibleForTesting this.onReviewSavedNetworks,
  });

  final HubEndpoint endpoint;
  final MatterAddMethod addMethod;
  final String? authToken;
  final String? initialSetupPayload;
  final String initialInputMethod;
  final String analyticsSource;
  final String? journeyId;
  final RhythmMatterApi? pairingApi;
  final PhoneMatterCommissioner? phoneCommissioner;
  final VoidCallback? onReviewSavedNetworks;

  /// Whether this Box and phone support the phone-assisted handoff. It is
  /// offered only as recovery after a Box attempt fails.
  final bool phoneCommissioningAvailable;

  static Future<MatterDevicePairingResult?> show(
    BuildContext context, {
    required HubEndpoint endpoint,
    required MatterAddMethod addMethod,
    bool phoneCommissioningAvailable = false,
    String? authToken,
    String? initialSetupPayload,
    String initialInputMethod = 'camera',
    String analyticsSource = 'unknown',
    String? journeyId,
  }) {
    return Navigator.of(context).push(
      PageRouteBuilder(
        opaque: false,
        barrierColor: Colors.black54,
        pageBuilder: (context, animation, secondaryAnimation) {
          return MatterDeviceAddScreen(
            endpoint: endpoint,
            addMethod: addMethod,
            phoneCommissioningAvailable: phoneCommissioningAvailable,
            authToken: authToken,
            initialSetupPayload: initialSetupPayload,
            initialInputMethod: initialInputMethod,
            analyticsSource: analyticsSource,
            journeyId: journeyId,
          );
        },
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          final curve = CurvedAnimation(
            parent: animation,
            curve: Curves.easeOutCubic,
            reverseCurve: Curves.easeInCubic,
          );
          return SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 1),
              end: Offset.zero,
            ).animate(curve),
            child: child,
          );
        },
        transitionDuration: const Duration(milliseconds: 350),
        reverseTransitionDuration: const Duration(milliseconds: 300),
      ),
    );
  }

  @override
  State<MatterDeviceAddScreen> createState() => _MatterDeviceAddScreenState();
}

class _MatterDeviceAddScreenState extends State<MatterDeviceAddScreen>
    with TickerProviderStateMixin {
  static const _teal = Color(0xFF00BCD4);
  static const _tealDeep = Color(0xFF00838F);
  static const _amber = CelestialColors.sunWarm;
  static const _danger = Color(0xFFEF5350);
  static const _pairingRequestTimeout = Duration(minutes: 4);

  final _setupPayloadController = TextEditingController();
  late final AnimationController _pulseController;
  late final AnimationController _sweepController;
  late final RhythmMatterApi _pairingApi;
  final DirectHubAccessLease _directHubLease = DirectHubAccess.capture();
  late final PhoneMatterCommissioner _phoneCommissioner;
  late MatterAddMethod _activeAddMethod;
  late final String _journeyId;
  late final DeviceCommissioningFlow<RhythmMatterPairingResponse> _flow;
  String get _pairingSessionId => _flow.sessionId;
  int get _attemptNumber => _flow.attemptNumber;

  _PairingPhase _phase = _PairingPhase.input;
  String? _errorText;
  String? _failedStage;
  bool _hasFailedOnce = false;
  bool get _pairingRequestInFlight => _flow.isRunning;
  String _inputMethod = 'manual_code';
  StreamSubscription<RhythmPairingProgress>? _progressSub;
  RhythmPairingProgress? _latestProgress;
  // The server can step back to an earlier stage while it recovers and
  // retries; the timeline only moves forward and the message explains.
  int _furthestStageIndex = 0;

  @override
  void initState() {
    super.initState();
    _pairingApi = widget.pairingApi ??
        RhythmMatterApi(
          baseUrl: widget.endpoint.baseUrl,
          authToken: widget.authToken,
        );
    _phoneCommissioner =
        widget.phoneCommissioner ?? const PhoneMatterCommissioner();
    _activeAddMethod = widget.addMethod;
    _journeyId = widget.journeyId ??
        'matter-pair-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
    _flow = DeviceCommissioningFlow(readReceipt: _readReceipt);
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2000),
    )..repeat(reverse: true);
    _sweepController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2400),
    )..repeat();
    _setupPayloadController.addListener(_handlePayloadChanged);
    final initialSetupPayload = widget.initialSetupPayload;
    if (initialSetupPayload != null &&
        isLikelyMatterSetupPayload(initialSetupPayload)) {
      _inputMethod = widget.initialInputMethod;
      _phase = _PairingPhase.pairing;
      _setupPayloadController.text = initialSetupPayload;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _startPairing();
        }
      });
    }
  }

  @override
  void dispose() {
    _setupPayloadController.removeListener(_handlePayloadChanged);
    _setupPayloadController.dispose();
    _pulseController.dispose();
    _sweepController.dispose();
    _progressSub?.cancel();
    if (_flow.isRunning) {
      unawaited(_phoneCommissioner.cancel(_pairingSessionId));
    }
    _flow.dispose();
    super.dispose();
  }

  void _subscribeToPairingProgress() {
    _progressSub?.cancel();
    final connection = context.read<ServerSyncProvider?>()?.connection;
    if (connection == null) return;
    _progressSub = connection.pairingProgressEvents.listen((event) {
      if (!mounted) return;
      // Only this attempt's events may drive the timeline; an event without
      // a session id could belong to another client's pairing.
      if (event.sessionId != _pairingSessionId) return;
      if (event.hubType != 'matter') return;
      // The pairing response owns the failure screen (message, retry
      // actions) and arrives right behind this event. Showing "failed" here
      // would leave a dead-end screen with no way forward.
      if (event.stage == RhythmPairingStage.failed) return;
      setState(() {
        _latestProgress = event;
        final index = _matterPairingStageIndex(event.stage);
        if (index > _furthestStageIndex) _furthestStageIndex = index;
      });
    });
  }

  void _clearPairingProgress() {
    _progressSub?.cancel();
    _progressSub = null;
    _latestProgress = null;
    _furthestStageIndex = 0;
  }

  bool get _supportsQrScan {
    return supportsDevicePairingCamera;
  }

  String get _setupPayload =>
      normalizeMatterSetupPayload(_setupPayloadController.text);

  bool get _hasSetupPayload => _setupPayload.isNotEmpty;

  bool get _looksLikeMatterPayload =>
      isLikelyMatterSetupPayload(_setupPayloadController.text);

  bool get _usesWifiCommissioningPreflight =>
      _activeAddMethod.requiresWifiCommissioningPreflight;

  String get _sessionShortId {
    final tail = _pairingSessionId.split('-').last;
    return tail.length > 8 ? tail.substring(tail.length - 8) : tail;
  }

  String get _phaseTag => switch (_phase) {
        _PairingPhase.input => '01 / CAPTURE',
        _PairingPhase.pairing => '02 / TRANSMIT',
        _PairingPhase.failed => '03 / ABORT',
      };

  Color get _phaseAccent => switch (_phase) {
        _PairingPhase.input => _teal,
        _PairingPhase.pairing => _amber,
        _PairingPhase.failed => _danger,
      };

  void _handlePayloadChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _scanQrCode() async {
    final result = await DevicePairingScannerScreen.show(
      context,
      showEnterCodeAction: false,
      journeyId: _journeyId,
    );
    final payload = result?.payload;
    if (!mounted ||
        result?.action != DevicePairingScannerAction.matter ||
        payload == null) {
      return;
    }

    _setupPayloadController.text = payload;
    _inputMethod = 'camera';
    _setupPayloadController.selection = TextSelection.collapsed(
      offset: payload.length,
    );

    await _startPairing();
  }

  Future<void> _startPairing({MatterAddMethod? retryMethod}) async {
    final setupPayload = _setupPayload;
    if (!_directHubLease.isCurrent ||
        !isLikelyMatterSetupPayload(setupPayload) ||
        _pairingRequestInFlight) {
      return;
    }

    final start = await _flow.begin();
    if (!mounted) return;
    if (start.state == CommissioningStartState.recovered) {
      _handlePairingResponse(start.result!);
      return;
    }
    if (start.state == CommissioningStartState.inactive) return;
    if (start.state != CommissioningStartState.ready) {
      _showPairingError(
        start.state == CommissioningStartState.pending
            ? 'The Rhythm Box is still finishing the previous attempt.'
            : 'The previous pairing result could not be checked.',
        detail:
            'Keep the device powered on, check the connection to your Rhythm Box, and try again.',
        failureStage: 'handoff',
      );
      return;
    }
    try {
      if (retryMethod != null) _activeAddMethod = retryMethod;
      AnalyticsService().logMatterPairingAttempted(
        journeyId: _journeyId,
        source: widget.analyticsSource,
        inputMethod: _inputMethod,
        addMethod: _analyticsAddMethod,
        attemptNumber: _attemptNumber,
      );
      FocusScope.of(context).unfocus();
      HapticFeedback.mediumImpact();
      _subscribeToPairingProgress();
      setState(() {
        _phase = _PairingPhase.pairing;
        _errorText = null;
        _latestProgress = null;
        _furthestStageIndex = 0;
      });

      if (HueServiceLocator.isDemoMode) {
        await _simulateDemoPairing();
        return;
      }

      if (_usesWifiCommissioningPreflight) {
        final wifiStatus = await _pairingApi.getWifiStatus();
        if (!mounted) return;

        if (wifiStatus != null && !wifiStatus.readyForMatterPairing) {
          final details = <String>[
            if (wifiStatus.configPresent != true)
              'Wi-Fi configuration is not present on the server appliance.',
            if (wifiStatus.connected != true)
              'The server appliance is not currently connected to Wi-Fi.',
            'Connect the appliance to Wi-Fi first, then try again.',
            'You do not need to enter network credentials here.',
          ];
          _showPairingError(
            'This Rhythm appliance is not ready to add a new device.',
            detail: details.join(' '),
            failureStage: 'wifi_preflight',
          );
          return;
        }
      }

      if (_activeAddMethod.usesPhoneCommissioner) {
        _flow.expectReceipt();
      }
      _directHubLease.check();
      final result = _activeAddMethod.usesPhoneCommissioner
          ? await _phoneCommissioner.commission(
              baseUrl: widget.endpoint.baseUrl,
              authToken: widget.authToken,
              originalSetupPayload: setupPayload,
              sessionId: _pairingSessionId,
            )
          : await _pairingApi.pairDevice(
              setupPayload: setupPayload,
              rendezvous: _activeAddMethod.rendezvous,
              network: 'wifi',
              receiveTimeout: _pairingRequestTimeout,
              sessionId: _pairingSessionId,
            );

      if (result.status == 'failed' ||
          (result.status == 'complete' &&
              (result.device?['device_id'] as String?)?.isNotEmpty == true)) {
        _flow.acceptTerminalResponse();
      }
      _handlePairingResponse(result);
    } on PhoneMatterCommissioningException catch (error) {
      if (mounted) {
        _showPairingError(
          'Phone commissioning did not complete.',
          detail: error.message,
          failureStage: error.stage,
        );
      }
    } catch (_) {
      if (mounted) {
        _showPairingError(
          'Pairing request failed.',
          detail: 'Check the connection to your Rhythm Box and try again.',
          failureStage: 'request_exception',
        );
      }
    } finally {
      _flow.end();
    }
  }

  Future<CommissioningReceipt<RhythmMatterPairingResponse>?> _readReceipt(
    String sessionId,
  ) async {
    final receipt = await _pairingApi.getPairingResult(sessionId);
    final state = switch (receipt?.status) {
      'complete' => CommissioningReceiptState.complete,
      'failed' => CommissioningReceiptState.failed,
      'not_found' => CommissioningReceiptState.notFound,
      'pending' => CommissioningReceiptState.pending,
      _ => null,
    };
    return state == null ? null : CommissioningReceipt(state, result: receipt);
  }

  void _handlePairingResponse(RhythmMatterPairingResponse result) {
    if (!mounted) return;

    if (result.httpStatus != null && result.httpStatus != 200) {
      _showPairingError(
        'The server rejected the pairing request.',
        detail: result.error,
        failureStage: 'server_rejected',
      );
      return;
    }

    if (result.status == 'failed') {
      const wifiSetupGuidance = 'Check the selected Wi-Fi network, its saved '
          'credentials, and the signal where the device is installed, then try again.';
      // Only structured, recognized server evidence can diagnose a transport.
      // Older appliances and future stages retain the generic failure path.
      final stage = switch (result.failureStage) {
        'matter_bluetooth' => 'matter_bluetooth',
        'matter_network_discovery' => 'matter_network_discovery',
        'matter_wifi_setup' => 'matter_wifi_setup',
        _ => 'commissioning',
      };
      _showPairingError(
        switch (stage) {
          'matter_bluetooth' => 'Bluetooth setup failed.',
          'matter_wifi_setup' => 'Could not join Wi-Fi.',
          'matter_network_discovery' =>
            'Could not reach the device on the network.',
          _ => 'Pairing failed.',
        },
        detail: switch (stage) {
          'matter_wifi_setup' => _userFacingMatterPairingDetail(result.error,
                  technicalFallback: wifiSetupGuidance) ??
              wifiSetupGuidance,
          'matter_bluetooth' =>
            'Move the Rhythm Box closer to the device, put the device back '
                'in pairing mode, and try again.',
          'matter_network_discovery' =>
            'Check the device’s Wi-Fi connection and the Rhythm Box’s local '
                'network connection. For Thread devices, check the border '
                'router. Then try again.',
          _ => _userFacingMatterPairingDetail(result.error),
        },
        failureStage: stage,
        recoveryAction: result.recoveryAction,
      );
      return;
    }

    final device = result.device;
    if (result.status == 'complete' && device != null) {
      final nativeDeviceId = device['device_id'] as String? ?? '';
      if (nativeDeviceId.isEmpty) {
        _showPairingError(
          'Pairing completed, but the server returned no device ID.',
          failureStage: 'invalid_response',
        );
        return;
      }

      _logPairingCompleted(
        outcome: 'succeeded',
        recoveryAction: result.recoveryAction,
      );
      HapticFeedback.heavyImpact();
      Navigator.of(context).pop(
        MatterDevicePairingResult(
          nativeDeviceId: nativeDeviceId,
          name: device['name'] as String? ?? 'Device',
          deviceType: device['device_type'] as String? ?? 'light',
          manufacturer: device['manufacturer'] as String?,
          model: device['model'] as String?,
          warnings: result.warnings,
        ),
      );
      return;
    }

    _showPairingError(
      'Pairing did not complete.',
      detail:
          result.error ?? 'Unexpected status: ${result.status ?? 'unknown'}',
      failureStage: 'unexpected_status',
    );
  }

  String? _userFacingMatterPairingDetail(String? detail,
      {String? technicalFallback}) {
    final trimmed = detail?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;

    final lower = trimmed.toLowerCase();
    const technicalMarkers = <String>[
      'bluez',
      'chip error',
      'blemanagerimpl.cpp',
      'pasesession.cpp',
      'native/chip_bridge',
      'chip sidecar',
      'chip rpc',
    ];
    if (technicalMarkers.any(lower.contains)) {
      if (technicalFallback != null) return technicalFallback;
      if (_activeAddMethod == MatterAddMethod.onNetworkSetupCode) {
        return 'Rhythm could not reach the device over your local Matter '
            'network. Keep its sharing window open and check that the Rhythm '
            'Box can use your Thread border router\'s IPv6 route, then try '
            'again.';
      }
      return 'Rhythm could not identify whether Bluetooth or network setup '
          'failed. Check that the device is in pairing mode and the Rhythm '
          'Box is connected, then try again.';
    }

    return trimmed;
  }

  Future<void> _simulateDemoPairing() async {
    await Future.delayed(const Duration(milliseconds: 1500));
    if (!mounted) return;

    final nativeId = 'matter-demo-${DateTime.now().millisecondsSinceEpoch}';
    const name = 'Matter Bulb';
    DemoServerApi.instance.addDemoMatterDevice(
      nativeId: nativeId,
      name: name,
    );

    _logPairingCompleted(outcome: 'succeeded');
    HapticFeedback.heavyImpact();
    Navigator.of(context).pop(
      MatterDevicePairingResult(
        nativeDeviceId: nativeId,
        name: name,
        deviceType: 'light',
        manufacturer: 'Demo Lighting',
        model: 'Matter Bulb',
      ),
    );
  }

  String get _analyticsAddMethod => switch (_activeAddMethod) {
        MatterAddMethod.automatic => 'automatic',
        MatterAddMethod.phoneCommissioning => 'phone_commissioning',
        MatterAddMethod.onNetworkSetupCode => 'on_network_setup_code',
        MatterAddMethod.bleWifiCommissioning => 'ble_wifi_commissioning',
      };

  void _logPairingCompleted({
    required String outcome,
    String? failureStage,
    String? recoveryAction,
  }) {
    AnalyticsService().logMatterPairingCompleted(
      journeyId: _journeyId,
      source: widget.analyticsSource,
      inputMethod: _inputMethod,
      addMethod: _analyticsAddMethod,
      attemptNumber: _attemptNumber,
      outcome: outcome,
      failureStage: failureStage,
      recoveryAction: recoveryAction,
      pairingSessionId: _pairingSessionId,
    );
  }

  void _showPairingError(
    String message, {
    String? detail,
    required String failureStage,
    String? recoveryAction,
  }) {
    _progressSub?.cancel();
    _progressSub = null;
    _logPairingCompleted(
      outcome: 'failed',
      failureStage: failureStage,
      recoveryAction: recoveryAction,
    );
    setState(() {
      _phase = _PairingPhase.failed;
      _hasFailedOnce = true;
      _failedStage = failureStage;
      _errorText =
          detail == null || detail.isEmpty ? message : '$message\n\n$detail';
    });
  }

  void _resetToInput() {
    _clearPairingProgress();
    setState(() {
      _phase = _PairingPhase.input;
      _errorText = null;
    });
  }

  /// A rejected Wi-Fi join is the first proof a saved network is wrong, so
  /// the failure leads straight to where the owner can correct it.
  VoidCallback? get _reviewSavedNetworks {
    if (_failedStage != 'matter_wifi_setup') return null;
    if (widget.onReviewSavedNetworks != null) {
      return widget.onReviewSavedNetworks;
    }
    final sync = context.read<ServerSyncProvider?>();
    if (sync == null || !sync.supportsSavedWifiProfiles) return null;
    return () => Navigator.of(context).push(
          MaterialPageRoute<void>(
              builder: (_) => SavedWifiScreen(api: sync.api)),
        );
  }

  void _retryFromRhythmBox() {
    _startPairing(retryMethod: MatterAddMethod.automatic);
  }

  bool get _canRetryFromPhone =>
      widget.phoneCommissioningAvailable ||
      widget.addMethod.usesPhoneCommissioner;

  void _retryFromPhone() {
    _startPairing(retryMethod: MatterAddMethod.phoneCommissioning);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: CelestialColors.backgroundDark,
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 280),
                  transitionBuilder: (child, anim) => FadeTransition(
                    opacity: anim,
                    child: child,
                  ),
                  child: KeyedSubtree(
                    key: ValueKey(_phase),
                    child: switch (_phase) {
                      _PairingPhase.input => _buildInputPhase(),
                      _PairingPhase.pairing => _buildPairingPhase(),
                      _PairingPhase.failed => _buildFailurePhase(),
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Header
  // ──────────────────────────────────────────────────────────────────────────

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
      child: Column(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _CloseButton(onTap: () => Navigator.of(context).pop()),
              const Spacer(),
              _PhaseTag(text: _phaseTag, accent: _phaseAccent),
            ],
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              _BreathingPip(
                controller: _pulseController,
                color: _phaseAccent,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _activeAddMethod.actionLabel.toUpperCase(),
                  style: const TextStyle(
                    color: CelestialColors.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 2.6,
                  ),
                ),
              ),
              Text(
                _sessionShortId,
                style: TextStyle(
                  color: CelestialColors.textSecondary.withValues(alpha: 0.55),
                  fontSize: 10.5,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w600,
                  letterSpacing: 1.6,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const _HairlineRule(),
        ],
      ),
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Phase 1 — input
  // ──────────────────────────────────────────────────────────────────────────

  Widget _buildInputPhase() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 14),
        _buildDeviceReadinessCard(),
        const SizedBox(height: 30),
        const _SectionKicker(
          accent: _teal,
          label: 'SIGNAL CAPTURE',
          counter: '02 / 02',
        ),
        const SizedBox(height: 18),
        if (_supportsQrScan) ...[
          _QrScanButton(
            accent: _teal,
            accentDeep: _tealDeep,
            onTap: _scanQrCode,
          ),
          const SizedBox(height: 18),
          const _OrDivider(label: 'OR ENTER MANUALLY'),
          const SizedBox(height: 18),
        ],
        _PayloadConsole(
          controller: _setupPayloadController,
          accent: _teal,
          warning: _amber,
          helperText: _setupPayloadController.text.isEmpty
              ? (_activeAddMethod == MatterAddMethod.onNetworkSetupCode
                  ? 'Paste the new setup code from the Matter app that '
                      'already controls this device.'
                  : 'Paste the setup payload or the code printed on the '
                      'device.')
              : (_looksLikeMatterPayload
                  ? (_activeAddMethod.usesPhoneCommissioner
                      ? 'Ready. Keep this phone near the device for setup.'
                      : 'Ready to send to the server.')
                  : 'Enter a Matter QR payload or the numeric Matter setup '
                      'code printed on the device.'),
          isValidLooking: _looksLikeMatterPayload,
        ),
        const SizedBox(height: 28),
        _PrimaryTransmitButton(
          label: 'Add Device',
          enabled: _hasSetupPayload &&
              _looksLikeMatterPayload &&
              !_pairingRequestInFlight,
          onTap: _startPairing,
        ),
        const SizedBox(height: 40),
      ],
    );
  }

  Widget _buildDeviceReadinessCard() {
    final isOnNetwork = _activeAddMethod == MatterAddMethod.onNetworkSetupCode;
    final usesPhone = _activeAddMethod.usesPhoneCommissioner;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: CelestialColors.backgroundCard.withValues(alpha: 0.82),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _teal.withValues(alpha: 0.18)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: _teal.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(13),
            ),
            child: const Icon(
              Icons.power_settings_new_rounded,
              color: _teal,
              size: 23,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isOnNetwork
                      ? 'Open Matter pairing mode'
                      : usesPhone
                          ? 'Keep this phone nearby'
                          : 'Ready the device',
                  style: TextStyle(
                    color: CelestialColors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  isOnNetwork
                      ? (_hasFailedOnce
                          ? 'Reopen pairing mode in the app that already '
                              'controls this device and use the new code it '
                              'provides. Keep the existing connection in place; '
                              'do not factory-reset the device.'
                          : 'In the app that already controls this device, '
                              'choose “Turn On Pairing Mode” or “Add another '
                              'controller,” then use the new Matter code it '
                              'provides. Keep the device powered and on the '
                              'same home network.')
                      : usesPhone
                          ? (_hasFailedOnce
                              ? 'Reopen the device’s pairing window, keep this '
                                  'phone beside it, and try again. You will use '
                                  'the same Matter code.'
                              : 'Keep this phone beside the powered device. '
                                  'Your phone handles Bluetooth and network '
                                  'setup; the Rhythm Box finishes automatically.')
                          : (_hasFailedOnce
                              ? 'Put the device back in pairing mode, then try its '
                                  'setup code again. Follow the device maker’s '
                                  'reset instructions if needed.'
                              : 'Keep the device powered on and in pairing mode '
                                  'while Rhythm connects to it.'),
                  style: TextStyle(
                    color:
                        CelestialColors.textSecondary.withValues(alpha: 0.78),
                    fontSize: 13,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Phase 2 — pairing
  // ──────────────────────────────────────────────────────────────────────────

  Widget _buildPairingPhase() {
    final progress = _latestProgress;
    final activeIndex = _furthestStageIndex;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 28),
        Center(
          child: _SignalLockHero(
            pulse: _pulseController,
            sweep: _sweepController,
            accent: _teal,
            accentDeep: _tealDeep,
            accentSecondary: _amber,
          ),
        ),
        const SizedBox(height: 32),
        _SectionKicker(
          accent: _amber,
          label: 'TRANSMITTING',
          counter: 'SESSION $_sessionShortId',
        ),
        const SizedBox(height: 14),
        Text(
          _matterPairingTitle(activeIndex),
          style: const TextStyle(
            color: CelestialColors.textPrimary,
            fontSize: 20,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.3,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          // What the server is doing right now is shown once, under the active
          // step. This line is only the standing instruction.
          switch (_activeAddMethod) {
            MatterAddMethod.automatic =>
              'For a new device, the Rhythm Box uses Bluetooth first, then '
                  'finds it on your network. Keep the Box near the device during setup.',
            MatterAddMethod.phoneCommissioning =>
              'Keep this phone near the device while it joins the network '
                  'and the Rhythm Box finishes pairing.',
            MatterAddMethod.onNetworkSetupCode =>
              'Keep this screen open while Rhythm finds the device and '
                  'adds it.',
            MatterAddMethod.bleWifiCommissioning =>
              'The Rhythm Box uses Bluetooth first, then finds the device '
                  'on Wi-Fi. Keep the Box near the device during setup.',
          },
          style: TextStyle(
            color: CelestialColors.textSecondary.withValues(alpha: 0.75),
            fontSize: 14,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 22),
        Container(
          padding: const EdgeInsets.fromLTRB(20, 22, 20, 22),
          decoration: BoxDecoration(
            color: CelestialColors.backgroundCard.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: _teal.withValues(alpha: 0.12),
              width: 1,
            ),
          ),
          child: StageTimeline(
            stages: [
              StageTimelineItem(
                label: _activeAddMethod.usesPhoneCommissioner
                    ? 'Phone setup'
                    : 'Contacting Rhythm Box',
                icon: _activeAddMethod.usesPhoneCommissioner
                    ? Icons.phone_android_outlined
                    : Icons.outbox_outlined,
              ),
              const StageTimelineItem(
                label: 'Finding and pairing device',
                icon: Icons.radar_outlined,
              ),
              const StageTimelineItem(
                label: 'Saving device',
                icon: Icons.check_circle_outline,
              ),
            ],
            activeIndex: activeIndex,
            activeMessage: _matterPairingActiveMessage(progress),
            accent: _teal,
          ),
        ),
        const SizedBox(height: 20),
        _PayloadEcho(payload: _setupPayload),
        const SizedBox(height: 32),
      ],
    );
  }

  /// Map the server's `PairingStage` onto the UI timeline.
  ///
  /// 0 = Contacting Rhythm Box / Phone setup, 1 = Finding and pairing,
  /// 2 = Saving. Returns 3 (== stages.length) when complete.
  ///
  /// The server commissions in one blocking call that covers discovery, the
  /// secure session, and the network join, so those share a single step
  /// instead of pretending to track each one.
  int _matterPairingStageIndex(RhythmPairingStage stage) {
    return switch (stage) {
      RhythmPairingStage.requested => 0,
      RhythmPairingStage.hubConnecting => 0,
      RhythmPairingStage.searching => 1,
      RhythmPairingStage.connecting => 1,
      RhythmPairingStage.commissioning => 1,
      RhythmPairingStage.finalizing => 2,
      RhythmPairingStage.complete => 3,
      // Never stored; the pairing response drives the failure screen.
      RhythmPairingStage.failed => 0,
    };
  }

  String? _matterPairingActiveMessage(RhythmPairingProgress? progress) {
    if (progress == null) return null;
    final trimmed = progress.message.trim();
    if (trimmed.isEmpty) return null;
    return trimmed;
  }

  /// Always names the same step the timeline highlights.
  String _matterPairingTitle(int activeIndex) {
    return switch (activeIndex) {
      0 => _activeAddMethod.usesPhoneCommissioner
          ? 'Setting up from this phone'
          : 'Contacting Rhythm Box',
      1 => 'Finding and pairing device',
      2 => 'Saving device',
      _ => 'Device added',
    };
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Phase 3 — failure
  // ──────────────────────────────────────────────────────────────────────────

  Widget _buildFailurePhase() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 36),
        Center(
          child: _FailureGlyph(pulse: _pulseController),
        ),
        const SizedBox(height: 24),
        Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: _danger.withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: _danger.withValues(alpha: 0.35),
                width: 1,
              ),
            ),
            child: Text(
              'TRANSMISSION FAILED · RETRY AVAILABLE',
              style: TextStyle(
                color: _danger.withValues(alpha: 0.95),
                fontSize: 10.5,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w700,
                letterSpacing: 1.6,
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        Container(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
          decoration: BoxDecoration(
            color: CelestialColors.backgroundCard.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: _danger.withValues(alpha: 0.18),
              width: 1,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                margin: const EdgeInsets.only(top: 5, right: 12),
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: _danger.withValues(alpha: 0.85),
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: _danger.withValues(alpha: 0.5),
                      blurRadius: 6,
                      spreadRadius: 0.5,
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Text(
                  _errorText ?? 'Pairing failed.',
                  style: TextStyle(
                    color: CelestialColors.textPrimary.withValues(alpha: 0.88),
                    fontSize: 13.5,
                    height: 1.55,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 28),
        _PrimaryTransmitButton(
          label: 'Try Again',
          enabled: true,
          onTap: _resetToInput,
        ),
        if (_reviewSavedNetworks != null) ...[
          const SizedBox(height: 12),
          _SecondaryGhostButton(
            label: 'Review saved networks',
            onTap: _reviewSavedNetworks!,
          ),
        ],
        if (_activeAddMethod.usesPhoneCommissioner) ...[
          const SizedBox(height: 12),
          _SecondaryGhostButton(
            label: 'Try from Rhythm Box',
            onTap: _retryFromRhythmBox,
          ),
        ] else if (_canRetryFromPhone) ...[
          const SizedBox(height: 12),
          _SecondaryGhostButton(
            label: 'Try from phone',
            onTap: _retryFromPhone,
          ),
        ],
        const SizedBox(height: 12),
        _SecondaryGhostButton(
          label: 'Close',
          onTap: () => Navigator.of(context).pop(),
        ),
        const SizedBox(height: 40),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Header chrome
// ─────────────────────────────────────────────────────────────────────────────

class _CloseButton extends StatelessWidget {
  const _CloseButton({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: CelestialColors.backgroundCard.withValues(alpha: 0.7),
          border: Border.all(
            color: CelestialColors.orbitRing.withValues(alpha: 0.75),
            width: 1,
          ),
        ),
        child: Icon(
          Icons.close_rounded,
          color: CelestialColors.textPrimary.withValues(alpha: 0.85),
          size: 18,
        ),
      ),
    );
  }
}

class _PhaseTag extends StatelessWidget {
  const _PhaseTag({required this.text, required this.accent});
  final String text;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: accent.withValues(alpha: 0.30),
          width: 1,
        ),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: accent.withValues(alpha: 0.95),
          fontSize: 10.5,
          fontFamily: 'monospace',
          fontWeight: FontWeight.w700,
          letterSpacing: 1.6,
        ),
      ),
    );
  }
}

class _BreathingPip extends StatelessWidget {
  const _BreathingPip({required this.controller, required this.color});
  final AnimationController controller;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final t = Curves.easeInOut.transform(controller.value);
        return Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: color.withValues(alpha: 0.4 + t * 0.4),
                blurRadius: 6 + t * 6,
                spreadRadius: t * 1.5,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _HairlineRule extends StatelessWidget {
  const _HairlineRule();

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 16,
          height: 1,
          color: CelestialColors.textSecondary.withValues(alpha: 0.35),
        ),
        const SizedBox(width: 6),
        Container(
          width: 3,
          height: 3,
          decoration: BoxDecoration(
            color: CelestialColors.textSecondary.withValues(alpha: 0.45),
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Container(
            height: 1,
            color: CelestialColors.textSecondary.withValues(alpha: 0.18),
          ),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Editorial section kicker used throughout the pairing flow.
// ─────────────────────────────────────────────────────────────────────────────

class _SectionKicker extends StatelessWidget {
  const _SectionKicker({
    required this.accent,
    required this.label,
    required this.counter,
  });
  final Color accent;
  final String label;
  final String counter;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.95),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: accent.withValues(alpha: 0.55),
                blurRadius: 8,
                spreadRadius: 1,
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              color: CelestialColors.textPrimary.withValues(alpha: 0.95),
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 2.4,
            ),
          ),
        ),
        Text(
          counter,
          style: TextStyle(
            color: CelestialColors.textSecondary.withValues(alpha: 0.7),
            fontSize: 11,
            fontFamily: 'monospace',
            fontWeight: FontWeight.w600,
            letterSpacing: 1.4,
          ),
        ),
      ],
    );
  }
}

class _OrDivider extends StatelessWidget {
  const _OrDivider({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Container(
            height: 1,
            color: CelestialColors.textSecondary.withValues(alpha: 0.18),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Text(
            label,
            style: TextStyle(
              color: CelestialColors.textSecondary.withValues(alpha: 0.55),
              fontSize: 10,
              fontFamily: 'monospace',
              fontWeight: FontWeight.w700,
              letterSpacing: 1.6,
            ),
          ),
        ),
        Expanded(
          child: Container(
            height: 1,
            color: CelestialColors.textSecondary.withValues(alpha: 0.18),
          ),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// QR scan button — primary scan affordance.
//
// Deliberately styled like a tactile button (icon tile + label + chevron),
// not a camera viewfinder, so it reads as "tap to launch the scanner"
// rather than "the camera is already live."
// ─────────────────────────────────────────────────────────────────────────────

class _QrScanButton extends StatefulWidget {
  const _QrScanButton({
    required this.accent,
    required this.accentDeep,
    required this.onTap,
  });

  final Color accent;
  final Color accentDeep;
  final VoidCallback onTap;

  @override
  State<_QrScanButton> createState() => _QrScanButtonState();
}

class _QrScanButtonState extends State<_QrScanButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onTapDown: (_) => setState(() => _pressed = true),
      onTapCancel: () => setState(() => _pressed = false),
      onTapUp: (_) => setState(() => _pressed = false),
      behavior: HitTestBehavior.opaque,
      child: AnimatedScale(
        scale: _pressed ? 0.985 : 1.0,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        child: Container(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                widget.accent.withValues(alpha: 0.12),
                widget.accent.withValues(alpha: 0.04),
              ],
            ),
            border: Border.all(
              color: widget.accent.withValues(alpha: 0.55),
              width: 1.2,
            ),
            boxShadow: [
              BoxShadow(
                color: widget.accent.withValues(alpha: _pressed ? 0.10 : 0.22),
                blurRadius: _pressed ? 8 : 18,
                offset: Offset(0, _pressed ? 2 : 8),
              ),
            ],
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Tactile icon tile.
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(13),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [widget.accent, widget.accentDeep],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: widget.accent.withValues(alpha: 0.45),
                      blurRadius: 14,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: Stack(
                  children: [
                    // Subtle top highlight.
                    Positioned(
                      top: 0,
                      left: 10,
                      right: 10,
                      child: Container(
                        height: 1,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.28),
                          borderRadius: BorderRadius.circular(1),
                        ),
                      ),
                    ),
                    const Center(
                      child: Icon(
                        Icons.qr_code_scanner_rounded,
                        color: Colors.white,
                        size: 28,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Scan QR Code',
                      style: TextStyle(
                        color: CelestialColors.textPrimary,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.2,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      'Opens the camera to read the QR on the device.',
                      style: TextStyle(
                        color: CelestialColors.textSecondary
                            .withValues(alpha: 0.7),
                        fontSize: 12,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.accent.withValues(alpha: 0.16),
                  border: Border.all(
                    color: widget.accent.withValues(alpha: 0.5),
                    width: 1,
                  ),
                ),
                child: Icon(
                  Icons.arrow_forward_rounded,
                  color: widget.accent,
                  size: 16,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Payload console — terminal-style text field
// ─────────────────────────────────────────────────────────────────────────────

class _PayloadConsole extends StatelessWidget {
  const _PayloadConsole({
    required this.controller,
    required this.accent,
    required this.warning,
    required this.helperText,
    required this.isValidLooking,
  });

  final TextEditingController controller;
  final Color accent;
  final Color warning;
  final String helperText;
  final bool isValidLooking;

  @override
  Widget build(BuildContext context) {
    final empty = controller.text.isEmpty;
    final statusColor = empty
        ? CelestialColors.textSecondary.withValues(alpha: 0.55)
        : (isValidLooking ? accent : warning);
    final statusLabel =
        empty ? 'AWAITING INPUT' : (isValidLooking ? 'READY' : 'UNVERIFIED');

    return Container(
      decoration: BoxDecoration(
        color: CelestialColors.backgroundCard.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: empty
              ? CelestialColors.orbitRing.withValues(alpha: 0.7)
              : statusColor.withValues(alpha: 0.45),
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top metadata strip.
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 12, 8),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: CelestialColors.orbitRing.withValues(alpha: 0.35),
                  width: 1,
                ),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Container(
                  width: 5,
                  height: 5,
                  decoration: BoxDecoration(
                    color: statusColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'PAYLOAD · MT://',
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color:
                          CelestialColors.textSecondary.withValues(alpha: 0.75),
                      fontSize: 10.5,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.5,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    statusLabel,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: TextStyle(
                      color: statusColor,
                      fontSize: 10,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
          // Text field.
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
            child: TextField(
              controller: controller,
              keyboardType: TextInputType.visiblePassword,
              textInputAction: TextInputAction.done,
              autocorrect: false,
              enableSuggestions: false,
              cursorColor: accent,
              cursorWidth: 1.5,
              style: const TextStyle(
                color: CelestialColors.textPrimary,
                fontSize: 15,
                fontFamily: 'monospace',
                letterSpacing: 0.4,
                fontWeight: FontWeight.w500,
              ),
              minLines: 1,
              maxLines: 3,
              decoration: InputDecoration(
                isCollapsed: true,
                border: InputBorder.none,
                hintText: 'MT:Y.K908OC16750648G00   ·   3497-123-4567',
                hintStyle: TextStyle(
                  color: CelestialColors.textSecondary.withValues(alpha: 0.35),
                  fontSize: 13,
                  fontFamily: 'monospace',
                  letterSpacing: 0.4,
                ),
              ),
            ),
          ),
          // Helper text.
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
            child: Text(
              helperText,
              style: TextStyle(
                color: CelestialColors.textSecondary.withValues(alpha: 0.65),
                fontSize: 11.5,
                height: 1.45,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Buttons
// ─────────────────────────────────────────────────────────────────────────────

class _PrimaryTransmitButton extends StatelessWidget {
  const _PrimaryTransmitButton({
    required this.label,
    required this.enabled,
    required this.onTap,
  });
  final String label;
  final bool enabled;
  final VoidCallback onTap;

  static const _teal = Color(0xFF00BCD4);
  static const _tealDeep = Color(0xFF00838F);

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 58,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          gradient: enabled
              ? const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [_teal, _tealDeep],
                )
              : null,
          color: enabled
              ? null
              : CelestialColors.backgroundCard.withValues(alpha: 0.55),
          border: Border.all(
            color: enabled
                ? _teal.withValues(alpha: 0.55)
                : CelestialColors.orbitRing.withValues(alpha: 0.5),
            width: 1,
          ),
          boxShadow: enabled
              ? [
                  BoxShadow(
                    color: _teal.withValues(alpha: 0.32),
                    blurRadius: 20,
                    offset: const Offset(0, 8),
                  ),
                ]
              : null,
        ),
        child: Stack(
          children: [
            // Inner top highlight line.
            if (enabled)
              Positioned(
                top: 0,
                left: 14,
                right: 14,
                child: Container(
                  height: 1,
                  color: Colors.white.withValues(alpha: 0.22),
                ),
              ),
            Positioned(
              left: 18,
              top: 0,
              bottom: 0,
              child: Center(
                child: Icon(
                  Icons.bolt_rounded,
                  size: 18,
                  color:
                      (enabled ? Colors.white : CelestialColors.textSecondary)
                          .withValues(alpha: enabled ? 0.9 : 0.4),
                ),
              ),
            ),
            Center(
              child: Text(
                label,
                style: TextStyle(
                  color: enabled
                      ? Colors.white
                      : CelestialColors.textSecondary.withValues(alpha: 0.45),
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.5,
                ),
              ),
            ),
            Positioned(
              right: 18,
              top: 0,
              bottom: 0,
              child: Center(
                child: Icon(
                  Icons.arrow_forward_rounded,
                  size: 18,
                  color:
                      (enabled ? Colors.white : CelestialColors.textSecondary)
                          .withValues(alpha: enabled ? 0.85 : 0.35),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SecondaryGhostButton extends StatelessWidget {
  const _SecondaryGhostButton({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 50,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: CelestialColors.orbitRing.withValues(alpha: 0.7),
            width: 1,
          ),
        ),
        child: Center(
          child: Text(
            label,
            style: TextStyle(
              color: CelestialColors.textSecondary.withValues(alpha: 0.95),
              fontSize: 14,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.4,
            ),
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Pairing hero — radar / signal lock
// ─────────────────────────────────────────────────────────────────────────────

class _SignalLockHero extends StatelessWidget {
  const _SignalLockHero({
    required this.pulse,
    required this.sweep,
    required this.accent,
    required this.accentDeep,
    required this.accentSecondary,
  });

  final Animation<double> pulse;
  final Animation<double> sweep;
  final Color accent;
  final Color accentDeep;
  final Color accentSecondary;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 220,
      height: 220,
      child: AnimatedBuilder(
        animation: Listenable.merge([pulse, sweep]),
        builder: (context, _) {
          return Stack(
            alignment: Alignment.center,
            children: [
              Positioned.fill(
                child: CustomPaint(
                  painter: _SignalLockPainter(
                    pulse: pulse.value,
                    sweep: sweep.value,
                    accent: accent,
                    accentSecondary: accentSecondary,
                  ),
                ),
              ),
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [accent, accentDeep],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: accent.withValues(
                        alpha: 0.35 + pulse.value * 0.25,
                      ),
                      blurRadius: 24 + pulse.value * 12,
                      spreadRadius: 1 + pulse.value * 2,
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.memory_outlined,
                  color: Colors.white,
                  size: 26,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _SignalLockPainter extends CustomPainter {
  _SignalLockPainter({
    required this.pulse,
    required this.sweep,
    required this.accent,
    required this.accentSecondary,
  });

  final double pulse;
  final double sweep;
  final Color accent;
  final Color accentSecondary;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxR = size.shortestSide / 2;

    // Three concentric expanding rings, phase-shifted.
    for (var i = 0; i < 3; i++) {
      final phase = (pulse + i / 3) % 1.0;
      final radius = maxR * (0.30 + phase * 0.68);
      final opacity = (1.0 - phase) * 0.32;
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..color = accent.withValues(alpha: opacity)
          ..strokeWidth = 1.1
          ..style = PaintingStyle.stroke,
      );
    }

    // Outer dotted ring — 60 tiny dots around the circumference.
    final dotPaint = Paint()..color = accent.withValues(alpha: 0.30);
    const dotCount = 60;
    for (var i = 0; i < dotCount; i++) {
      final angle = (i / dotCount) * math.pi * 2;
      final r = maxR * 0.96;
      canvas.drawCircle(
        center.translate(math.cos(angle) * r, math.sin(angle) * r),
        i % 5 == 0 ? 1.4 : 0.8,
        dotPaint,
      );
    }

    // Radar sweep cone — a soft sector that rotates.
    final sweepAngle = sweep * math.pi * 2;
    const coneWidth = 0.7;
    final cone = Path()
      ..moveTo(center.dx, center.dy)
      ..arcTo(
        Rect.fromCircle(center: center, radius: maxR * 0.9),
        sweepAngle - coneWidth,
        coneWidth,
        false,
      )
      ..close();
    canvas.drawPath(
      cone,
      Paint()
        ..shader = SweepGradient(
          startAngle: sweepAngle - coneWidth,
          endAngle: sweepAngle,
          colors: [
            accent.withValues(alpha: 0.0),
            accent.withValues(alpha: 0.20),
          ],
          transform: const GradientRotation(0),
        ).createShader(Rect.fromCircle(center: center, radius: maxR * 0.9)),
    );

    // Leading edge of the sweep, a bright radial line.
    canvas.drawLine(
      center,
      Offset(
        center.dx + math.cos(sweepAngle) * maxR * 0.9,
        center.dy + math.sin(sweepAngle) * maxR * 0.9,
      ),
      Paint()
        ..shader = LinearGradient(
          colors: [
            accent.withValues(alpha: 0.0),
            accent.withValues(alpha: 0.85),
            accentSecondary.withValues(alpha: 0.9),
          ],
          stops: const [0.0, 0.7, 1.0],
        ).createShader(
          Rect.fromPoints(
            center,
            Offset(
              center.dx + math.cos(sweepAngle) * maxR * 0.9,
              center.dy + math.sin(sweepAngle) * maxR * 0.9,
            ),
          ),
        )
        ..strokeWidth = 1.5
        ..strokeCap = StrokeCap.round,
    );

    // Crosshair reticle — 4 ticks just outside the central chip.
    final reticle = Paint()
      ..color = accent.withValues(alpha: 0.55)
      ..strokeWidth = 1
      ..strokeCap = StrokeCap.round;
    const tickLen = 8.0;
    final tickRadius = maxR * 0.42;
    canvas.drawLine(
      center.translate(-tickRadius - tickLen, 0),
      center.translate(-tickRadius, 0),
      reticle,
    );
    canvas.drawLine(
      center.translate(tickRadius, 0),
      center.translate(tickRadius + tickLen, 0),
      reticle,
    );
    canvas.drawLine(
      center.translate(0, -tickRadius - tickLen),
      center.translate(0, -tickRadius),
      reticle,
    );
    canvas.drawLine(
      center.translate(0, tickRadius),
      center.translate(0, tickRadius + tickLen),
      reticle,
    );
  }

  @override
  bool shouldRepaint(covariant _SignalLockPainter old) =>
      old.pulse != pulse || old.sweep != sweep;
}

class _PayloadEcho extends StatelessWidget {
  const _PayloadEcho({required this.payload});
  final String payload;

  @override
  Widget build(BuildContext context) {
    if (payload.isEmpty) return const SizedBox.shrink();
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: CelestialColors.backgroundCard.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: CelestialColors.orbitRing.withValues(alpha: 0.5),
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'MT://  ',
              style: TextStyle(
                color: CelestialColors.textSecondary.withValues(alpha: 0.45),
                fontSize: 11,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w700,
                letterSpacing: 1.0,
              ),
            ),
            Flexible(
              child: Text(
                payload,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: CelestialColors.textSecondary.withValues(alpha: 0.7),
                  fontSize: 11.5,
                  fontFamily: 'monospace',
                  letterSpacing: 0.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Failure glyph — a red ringed cross with a slow breathing halo.
// ─────────────────────────────────────────────────────────────────────────────

class _FailureGlyph extends StatelessWidget {
  const _FailureGlyph({required this.pulse});
  final Animation<double> pulse;

  static const _danger = Color(0xFFEF5350);

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: pulse,
      builder: (context, _) {
        final t = pulse.value;
        return SizedBox(
          width: 110,
          height: 110,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: 110,
                height: 110,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: _danger.withValues(alpha: 0.10 + t * 0.10),
                    width: 1,
                  ),
                ),
              ),
              Container(
                width: 82,
                height: 82,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: _danger.withValues(alpha: 0.20 + t * 0.15),
                    width: 1,
                  ),
                ),
              ),
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _danger.withValues(alpha: 0.18),
                  border: Border.all(
                    color: _danger.withValues(alpha: 0.55),
                    width: 1.5,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: _danger.withValues(alpha: 0.25 + t * 0.20),
                      blurRadius: 18 + t * 8,
                      spreadRadius: t * 2,
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.close_rounded,
                  color: Colors.white,
                  size: 28,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

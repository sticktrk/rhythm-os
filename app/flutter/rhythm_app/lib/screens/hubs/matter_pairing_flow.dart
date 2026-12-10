import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:rhythm_sdk/rhythm_sdk.dart' show RhythmDevice, RhythmDeviceType;
import 'package:uuid/uuid.dart';

import '../../providers/home_provider.dart';
import '../../providers/server_sync_provider.dart';
import '../../widgets/home_assistant_device_setup.dart';
import '../../services/hue/hue_service_locator.dart';
import '../../services/phone_matter_commissioner.dart';
import '../../services/server_endpoint_resolver.dart';
import '../../widgets/device_detail_sheet.dart';
import '../../widgets/blocking_operation_overlay.dart';
import 'device_pairing_code_entry_screen.dart';
import 'device_pairing_scanner_screen.dart';
import 'matter_add_method.dart';
import 'matter_device_add_screen.dart';

Future<void> startMatterPairingFlow(
  BuildContext context, {
  MatterAddMethod? preferredMethod,
  String analyticsSource = 'unknown',
  DevicePairingScannerResult? initialIntakeResult,
  String? journeyId,
  String? targetRoomId,
  String? targetRoomName,
  RhythmDeviceType? expectedDeviceType,
}) async {
  final homeProvider = context.read<HomeProvider>();
  final syncProvider = context.read<ServerSyncProvider>();
  if (syncProvider.deviceManagementOwnedByHomeAssistant) {
    await HomeAssistantDeviceSetup.show(context);
    return;
  }
  final serverHub = homeProvider.activeServerHub;
  if (serverHub == null) return;
  final activeJourneyId = journeyId ?? 'matter-pair-${const Uuid().v4()}';

  final addMethod = await _resolveMatterAddMethod(
    context,
    syncProvider: syncProvider,
    preferredMethod: preferredMethod,
  );
  if (!context.mounted || addMethod == null) return;
  // The Rhythm Box is always the first attempt. A supported phone is offered
  // only as explicit recovery after a Box attempt fails.
  final phoneCommissioningAvailable =
      syncProvider.canCommissionMatterWithPhone &&
          await const PhoneMatterCommissioner().isSupported();
  if (!context.mounted) return;

  final serverEndpoint = await ServerEndpointResolver.resolve(
    serverHub,
    syncProvider: syncProvider,
  );
  if (!context.mounted) return;

  MatterDevicePairingResult? pairingResult;
  var pendingIntakeResult = initialIntakeResult;
  while (pairingResult == null) {
    if (!context.mounted) return;

    DevicePairingScannerResult? intakeResult;
    if (pendingIntakeResult != null) {
      intakeResult = pendingIntakeResult;
      pendingIntakeResult = null;
    } else if (supportsDevicePairingCamera) {
      final scanResult = await DevicePairingScannerScreen.show(
        context,
        journeyId: activeJourneyId,
        matterOnNetworkAvailable: syncProvider.canAddMatterOnNetworkDevice,
      );
      if (!context.mounted || scanResult == null) return;
      intakeResult = scanResult.action == DevicePairingScannerAction.enterCode
          ? await DevicePairingCodeEntryScreen.show(
              context,
              journeyId: activeJourneyId,
              matterOnNetworkAvailable:
                  syncProvider.canAddMatterOnNetworkDevice,
              matterAddMethod: scanResult.matterAddMethod ??
                  (addMethod == MatterAddMethod.onNetworkSetupCode
                      ? addMethod
                      : null),
            )
          : scanResult;
      if (!context.mounted) return;
      if (intakeResult == null) continue;
    } else {
      intakeResult = await DevicePairingCodeEntryScreen.show(
        context,
        journeyId: activeJourneyId,
        matterOnNetworkAvailable: syncProvider.canAddMatterOnNetworkDevice,
        matterAddMethod:
            addMethod == MatterAddMethod.onNetworkSetupCode ? addMethod : null,
      );
      if (!context.mounted || intakeResult == null) return;
    }

    if (intakeResult.action != DevicePairingScannerAction.matter) {
      continue;
    }

    pairingResult = await MatterDeviceAddScreen.show(
      context,
      endpoint: serverEndpoint.endpoint,
      authToken: serverEndpoint.hub.token,
      addMethod: intakeResult.matterAddMethod ?? addMethod,
      phoneCommissioningAvailable: phoneCommissioningAvailable,
      analyticsSource: analyticsSource,
      journeyId: activeJourneyId,
      initialSetupPayload: intakeResult.payload,
      initialInputMethod: intakeResult.inputMethod,
    );
  }
  if (!context.mounted) return;

  final warningMessage = matterPairingWarningMessage(pairingResult);
  if (warningMessage != null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(warningMessage),
        duration: const Duration(seconds: 8),
      ),
    );
  }

  final finalizingOverlay = showBlockingOperationOverlay(
    context,
    message: 'Finishing setup…',
  );
  ({RhythmDevice device, String parentNodeId})? pairedDevice;
  try {
    if (HueServiceLocator.isDemoMode) {
      await syncProvider.fullRefresh();
    } else {
      await syncProvider.connection.reconnect();
    }
    if (!context.mounted) return;
    pairedDevice = await _resolvePairedMatterDevice(context, pairingResult);
  } finally {
    finalizingOverlay.remove();
  }
  if (!context.mounted) return;

  if (pairedDevice == null) {
    final allowsRoomless = syncProvider.supportsMatterRoomlessDevices;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          allowsRoomless
              ? '${pairingResult.name} was added. You can leave it unassigned or move it into a room from the Matter device list once it appears.'
              : '${pairingResult.name} was added. You can assign it to a room from the Matter device list once it appears.',
        ),
      ),
    );
    return;
  }

  if (targetRoomId != null && targetRoomName != null) {
    if (expectedDeviceType != null &&
        pairedDevice.device.type != expectedDeviceType) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '${pairingResult.name} was added as a '
            '${_matterDeviceTypeLabel(pairedDevice.device.type)}, but it is '
            'not a ${_matterDeviceTypeLabel(expectedDeviceType)}.',
          ),
        ),
      );
      return;
    }
    await assignCanonicalDeviceToRoom(
      context,
      device: pairedDevice.device,
      currentParentNodeId: pairedDevice.parentNodeId,
      targetRoomId: targetRoomId,
      targetRoomName: targetRoomName,
      analyticsSource: analyticsSource,
    );
    return;
  }

  await showDeviceNodeAssignmentFlow(
    context,
    device: pairedDevice.device,
    currentParentNodeId: pairedDevice.parentNodeId,
    allowNoRoom: syncProvider.supportsMatterRoomlessDevices,
    analyticsSource: analyticsSource,
  );
}

@visibleForTesting
String? matterPairingWarningMessage(MatterDevicePairingResult result) {
  final warnings = result.warnings
      .map((warning) => warning.trim())
      .where((warning) => warning.isNotEmpty)
      .toList(growable: false);
  if (warnings.isEmpty) return null;
  final additional = warnings.length == 1
      ? ''
      : ' ${warnings.length - 1} additional warning(s) were reported.';
  return '${result.name} was added, but recovery needs attention. '
      '${warnings.first}$additional';
}

String _matterDeviceTypeLabel(RhythmDeviceType type) => switch (type) {
      RhythmDeviceType.motion => 'motion sensor',
      RhythmDeviceType.button => 'button',
      RhythmDeviceType.contact => 'contact sensor',
      RhythmDeviceType.light => 'light',
    };

Future<({RhythmDevice device, String parentNodeId})?>
    _resolvePairedMatterDevice(
  BuildContext context,
  MatterDevicePairingResult pairingResult,
) async {
  final syncProvider = context.read<ServerSyncProvider>();

  for (int attempt = 0; attempt < 5; attempt++) {
    final devices = await syncProvider.api.getCanonicalDevices();
    if (!context.mounted) return null;

    if (devices != null) {
      for (final device in devices) {
        final endpoints = device['endpoints'] as List<dynamic>? ?? const [];
        final matchesNativeId = endpoints.any((endpoint) {
          final nativeId =
              (endpoint as Map<String, dynamic>)['native_id'] as String?;
          return nativeId == pairingResult.nativeDeviceId;
        });
        if (!matchesNativeId) continue;

        final canonicalId = device['id'] as String?;
        if (canonicalId == null || canonicalId.isEmpty) continue;

        return (
          device: RhythmDevice(
            id: canonicalId,
            type: RhythmDeviceType.fromString(
              device['device_type'] as String? ?? pairingResult.deviceType,
            ),
            name: device['name'] as String? ?? pairingResult.name,
            manufacturer:
                device['manufacturer'] as String? ?? pairingResult.manufacturer,
            model: device['model'] as String? ?? pairingResult.model,
          ),
          parentNodeId: _canonicalParentNodeId(
            device,
            topologyParentId:
                syncProvider.topologyNodeById(canonicalId)?.parentId,
          ),
        );
      }
    }

    if (attempt < 4) {
      await Future.delayed(const Duration(seconds: 1));
    }
  }

  return null;
}

String _canonicalParentNodeId(
  Map<String, dynamic> canonicalDevice, {
  String? topologyParentId,
}) {
  final roomId = canonicalDevice['room_id']?.toString().trim() ?? '';
  if (roomId.isNotEmpty) return roomId;
  final parentId = canonicalDevice['parent_id']?.toString().trim() ?? '';
  if (parentId.isNotEmpty) return parentId;
  return topologyParentId ?? '';
}

Future<MatterAddMethod?> _resolveMatterAddMethod(
  BuildContext context, {
  required ServerSyncProvider syncProvider,
  MatterAddMethod? preferredMethod,
}) async {
  if (preferredMethod != null) return preferredMethod;
  return syncProvider.canAddMatterDevice ? MatterAddMethod.automatic : null;
}

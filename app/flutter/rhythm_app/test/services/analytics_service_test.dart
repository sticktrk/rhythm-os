import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/backend/backend.dart';
import 'package:rhythm_app/services/analytics_service.dart';

import '../helpers/capturing_analytics_backend.dart';

void main() {
  late CapturingAnalyticsBackend backend;
  late AnalyticsService analytics;

  setUp(() async {
    backend = CapturingAnalyticsBackend();
    await backend.initialize();
    BackendProvider.setInstanceForTesting(
      auth: OfflineAuthBackend(),
      analytics: backend,
    );
    analytics = AnalyticsService();
    analytics.resetForTesting();
    await analytics.initialize();
  });

  tearDown(() {
    analytics.resetForTesting();
    BackendProvider.resetForTesting();
  });

  test('voice requests record bounded outcomes without speech or room data', () async {
    const journey = '12345678-1234-4234-8234-123456789012';
    await analytics.logAssistantOpened(AssistantEntry.siri);
    await analytics.logVoiceRequest(journey, cold: false);
    await analytics.logVoiceRequest(journey, cold: false,
        outcome: VoiceOutcome.acknowledged, latencyMs: 300);
    await analytics.logVoiceRequest('private room name', cold: true);
    expect(backend.events.map((e) => e.name), [
      'assistant_opened', 'voice_request_submitted', 'voice_request_finished'
    ]);
    expect(backend.events.first.properties, {'source': 'siri'});
    expect(backend.events.last.properties, {
      'launch': 'warm', 'journey_id': journey, 'outcome': 'acknowledged', 'latency_ms': 300
    });
    analytics.resetForTesting();
    await analytics.logVoiceRequest(journey, cold: true);
    expect(backend.events, hasLength(3));
  });

  test('HA Matter analytics accepts only bounded action and outcome labels',
      () async {
    await analytics.logHaMatterAction(action: 'pair', outcome: 'unknown');
    await analytics.logHaMatterAction(
        action: 'save_code', outcome: 'completed');
    await analytics.logHaMatterAction(
        action: 'MT:PRIVATE', outcome: 'completed');
    await analytics.logHaMatterAction(action: 'pair', outcome: 'owner-token');
    expect(backend.events, hasLength(2));
    expect(backend.events.first.properties, {
      'deployment': 'home_assistant_addon',
      'action': 'pair',
      'outcome': 'unknown',
    });
    expect(backend.events.toString(), isNot(contains('PRIVATE')));
    await analytics.logHaMatterAction(
        action: 'pair',
        outcome: 'attempt',
        sessionId: '12345678-1234-4234-8234-123456789012');
    expect(backend.events.last.properties['journey_id'],
        '12345678-1234-4234-8234-123456789012');
    await analytics.logHaMatterAction(
        action: 'pair', outcome: 'unknown', sessionId: 'MT:PRIVATE');
    expect(backend.events.last.properties.containsKey('journey_id'), isFalse);
  });

  test('Health operation analytics excludes health values and scope identity', () async {
    await analytics.logAppleHealthAction('enable', 'opaque-journey');
    await analytics.logAppleHealthOutcome('succeeded', 'none', 'opaque-journey');
    await analytics.logAppleHealthOutcome('failed', 'private-error', 'opaque-journey');
    await analytics.logAppleHealthAction('private-action', 'opaque-journey');
    expect(backend.events.map((event) => event.name), [
      'apple_health_sync_action', 'apple_health_sync_outcome', 'apple_health_sync_outcome']);
    expect(backend.events.first.properties, {'action': 'enable', 'journey_id': 'opaque-journey'});
    expect(backend.events[1].properties, {'outcome': 'succeeded', 'failure_stage': 'none', 'journey_id': 'opaque-journey'});
    expect(backend.events.last.properties.containsKey('failure_stage'), isFalse);
    for (final event in backend.events) {
      expect(event.properties.keys, isNot(anyElement(isIn([
        'node_id', 'home_id', 'server_id', 'sleep_time', 'wake_time', 'duration', 'sample_count']))));
      expect(event.properties.toString(), isNot(contains('private-error')));
    }
    analytics.resetForTesting();
    await analytics.logAppleHealthAction('sync', 'opaque-journey');
    expect(backend.events, hasLength(3));
  });

  test('Monster removal analytics is bounded, private, and optional', () async {
    await analytics.logMonsterDeviceRemoval(
        journeyId: 'opaque-journey', stage: 'confirmation');
    await analytics.logMonsterDeviceRemoval(
        journeyId: 'opaque-journey', stage: 'attempt', outcome: 'secret');
    await analytics.logMonsterDeviceRemoval(
        journeyId: 'opaque-journey', stage: 'completed', outcome: 'failed');
    await analytics.logMonsterDeviceRemoval(
        journeyId: 'opaque-journey', stage: 'private-error');
    await analytics.logMonsterDeviceRemoval(
        journeyId: 'opaque-journey',
        stage: 'completed',
        outcome: 'private-error');
    expect(backend.events, hasLength(3));
    expect(backend.events.map((event) => event.name),
        everyElement('monster_device_removal'));
    expect(backend.events.last.properties, {
      'journey_id': 'opaque-journey',
      'stage': 'completed',
      'outcome': 'failed',
    });
    expect(backend.events[1].properties.keys, ['journey_id', 'stage']);
    expect(backend.events.map((event) => event.properties).toString(),
        isNot(contains('private-error')));
    analytics.resetForTesting();
    await analytics.logMonsterDeviceRemoval(
        journeyId: 'opaque-journey', stage: 'attempt');
    expect(backend.events, hasLength(3));
  });

  test('Monster removal analytics cannot block removal when capture fails', () async {
    final unavailable = _UnavailableAnalyticsBackend();
    await unavailable.initialize();
    BackendProvider.setInstanceForTesting(
      auth: OfflineAuthBackend(), analytics: unavailable,
    );
    await expectLater(analytics.logMonsterDeviceRemoval(
      journeyId: 'opaque-journey', stage: 'attempt',
    ), completes);
    await expectLater(analytics.logMonsterDeviceRemoval(
      journeyId: 'opaque-journey', stage: 'completed', outcome: 'succeeded',
    ), completes);
  });

  test('lighting settings analytics bounds counts and excludes private failures', () async {
    await analytics.logLightingSettingsRestore(
      outcome: 'started',
      fromAppliance: true,
    );
    await analytics.logLightingSettingsRestore(
      outcome: 'succeeded',
      fromAppliance: true,
      appliedNodes: 5,
      skippedNodes: 2,
    );
    await analytics.logLightingSettingsRestore(
      outcome: 'failed',
      fromAppliance: false,
      appliedNodes: -1,
      skippedNodes: 99999,
      failureStage: 'private-error-token',
    );
    await analytics.logLightingSettingsRestore(
      outcome: 'private-error-token',
      fromAppliance: false,
    );
    expect(backend.events.map((event) => event.name), [
      'backup_restore_started',
      'backup_restore_succeeded',
      'backup_restore_failed',
    ]);
    expect(backend.events[1].properties, {
      'restore_kind': 'lighting_settings',
      'deployment': 'home_assistant_addon',
      'source_kind': 'appliance_backup',
      'applied_nodes': 5,
      'skipped_nodes': 2,
    });
    expect(backend.events.last.properties['applied_nodes'], 0);
    expect(backend.events.last.properties['skipped_nodes'], 4096);
    expect(
        backend.events.last.properties.containsKey('failure_stage'), isFalse);
    expect(backend.events.toString(), isNot(contains('private-error-token')));
  });

  test(
      'mobile enrollment analytics excludes approval, identity, and raw failures',
      () async {
    await analytics.logMobileEnrollmentCompleted(
      journeyId: 'opaque-enrollment',
      outcome: 'failed',
      failureStage: 'exchange',
    );
    await analytics.logMobileEnrollmentCompleted(
      journeyId: 'opaque-enrollment',
      outcome: 'succeeded',
      failureStage: 'secret-approval',
    );
    await analytics.logMobileEnrollmentCompleted(
      journeyId: 'opaque-enrollment',
      outcome: 'raw-private-error',
    );
    expect(backend.events, hasLength(2));
    expect(backend.events.first.name, 'mobile_enrollment_completed');
    expect(backend.events.first.properties.keys.toSet(), {
      'journey_id',
      'deployment',
      'transport',
      'outcome',
      'failure_stage',
    });
    expect(
        backend.events.last.properties.containsKey('failure_stage'), isFalse);
    expect(
        backend.events.last.properties.toString(), isNot(contains('secret')));
    analytics.resetForTesting();
    await analytics.logMobileEnrollmentCompleted(
        journeyId: 'opaque-enrollment', outcome: 'failed');
    expect(backend.events, hasLength(2));
  });

  test('Wi-Fi analytics is bounded, private, and optional', () async {
    await analytics.logWifiAction(
        networkChange: false,
        journeyId: 'opaque-journey',
        action: 'save',
        outcome: 'attempt');
    await analytics.logWifiAction(
        networkChange: true,
        journeyId: 'opaque-journey',
        action: 'change',
        outcome: 'succeeded');
    await analytics.logWifiAction(
        networkChange: true,
        journeyId: 'opaque-journey',
        action: 'Fixture SSID',
        outcome: 'password-secret');
    expect(backend.events, hasLength(2));
    for (final event in backend.events) {
      expect(
          event.properties.keys.toSet(), {'journey_id', 'action', 'outcome'});
      expect(event.properties.toString(), isNot(contains('secret')));
      expect(event.properties.toString(), isNot(contains('SSID')));
    }
    analytics.resetForTesting();
    await analytics.logWifiAction(
        networkChange: true,
        journeyId: 'opaque-journey',
        action: 'change',
        outcome: 'failed');
    expect(backend.events, hasLength(2));
  });

  test('Wi-Fi conflicts report a bounded reason without network data',
      () async {
    await analytics.logWifiAction(
        networkChange: true,
        journeyId: 'opaque-journey',
        action: 'change',
        outcome: 'failed',
        reason: 'device_recovering');
    expect(backend.events.single.properties['reason'], 'device_recovering');
    await analytics.logWifiAction(
        networkChange: true,
        journeyId: 'opaque-journey',
        action: 'change',
        outcome: 'failed',
        reason: 'private SSID or password');
    expect(backend.events.last.properties.containsKey('reason'), isFalse);
    expect(backend.events.toString(), isNot(contains('private SSID')));
  });

  test('device network analytics contains outcomes only and is optional',
      () async {
    await analytics.logDeviceNetworkOpened();
    await analytics.logDeviceNetworkRefreshCompleted(outcome: 'succeeded');
    await analytics.logDeviceNetworkRefreshCompleted(outcome: 'failed');
    await analytics.logDeviceNetworkCopyCompleted(outcome: 'succeeded');
    expect(backend.events.map((event) => event.name), [
      'device_network_opened',
      'device_network_refresh_completed',
      'device_network_refresh_completed',
      'device_network_copy_completed',
    ]);
    expect(backend.events.first.properties, isEmpty);
    for (final event in backend.events.skip(1)) {
      expect(event.properties.keys, ['outcome']);
    }
    analytics.resetForTesting();
    await analytics.logDeviceNetworkOpened();
    await analytics.logDeviceNetworkRefreshCompleted(outcome: 'failed');
    expect(backend.events, hasLength(4));
  });

  test('device network analytics failure does not block the caller', () async {
    final unavailable = _UnavailableAnalyticsBackend();
    await unavailable.initialize();
    BackendProvider.setInstanceForTesting(
      auth: OfflineAuthBackend(),
      analytics: unavailable,
    );
    await analytics.logDeviceNetworkOpened();
    await analytics.logDeviceNetworkRefreshCompleted(outcome: 'succeeded');
    await analytics.logDeviceNetworkCopyCompleted(outcome: 'failed');
  });

  test('recent feature events use stable privacy-safe properties', () async {
    await analytics.logRoomDeviceAddMethodSelected(
      source: 'room_settings_light',
      deviceType: 'light',
      method: 'existing',
    );
    await analytics.logDevicePairingCodeDetected(
      codeKind: 'homekit',
      outcome: 'guidance_shown',
    );
    await analytics.logMatterPairingCompleted(
      journeyId: 'matter-pair-123',
      source: 'add_review',
      inputMethod: 'camera',
      addMethod: 'automatic',
      attemptNumber: 1,
      outcome: 'failed',
      failureStage: 'wifi_preflight',
    );
    await analytics.logMoodSceneApplyCompleted(
      journeyId: 'mood-scene-123',
      sceneSource: 'native_hue',
      outcome: 'succeeded',
    );
    await analytics.logGlobalRoomActionCompleted(
      journeyId: 'global-room-123',
      action: 'set_brightness',
      sceneRoomCount: 2,
      eligibleCount: 3,
      attemptedCount: 2,
      completedCount: 2,
      outcome: 'partial',
    );
    await analytics.logRoomCardDetailToggled(
      control: 'color',
      roomMode: 'on',
      expanded: true,
    );
    await analytics.logRoomCardSettingsOpened(nodeKind: 'room');
    await analytics.logRoomLightSettingsOpened(
      hasOverrides: true,
      overrideProfileCount: 1,
    );
    await analytics.logRoomLightSettingsSaveCompleted(
      journeyId: 'room-light-settings-123',
      profile: 'rhythm',
      outcome: 'succeeded',
      changedFieldCount: 2,
      dayColorMode: 'static_temperature',
      dayBrightnessMode: 'fixed',
    );
    await analytics.logRoomLightSettingsResetCompleted(
      journeyId: 'room-light-settings-456',
      profile: 'all',
      outcome: 'failed',
      failureStage: 'request',
    );
    await analytics.logBulbIdentifyCompleted(
      source: 'room_sheet_long_press',
      outcome: 'succeeded',
    );
    await analytics.logDeviceRoomMoveCompleted(
      journeyId: 'device-room-move-123',
      source: 'device_detail',
      destination: 'room',
      outcome: 'partial',
      failureStage: 'authoritative_refresh',
    );
    await analytics.logMatterSetupCodeRecoveryAttempted(
      source: 'device_network',
    );
    await analytics.logMatterSetupCodeRecoveryCompleted(
      source: 'device_network',
      outcome: 'failed',
      failureStage: 'not_available',
    );
    await analytics.logButtonControlTargetsSaveCompleted(
      journeyId: 'button-control-targets-123',
      source: 'device_detail',
      targetCountBucket: 'two_to_three',
      outcome: 'failed',
      failureStage: 'request_or_refresh',
    );
    await analytics.logRemovedBulbArchiveCompleted(
      journeyId: 'removed-bulb-archive-123',
      hubType: 'matter',
      outcome: 'succeeded',
    );
    await analytics.logRemovedBulbsOpened(hubType: 'matter', count: 2);
    await analytics.logRemovedBulbRetryCompleted(
      journeyId: 'removed-bulb-retry-123',
      hubType: 'matter',
      outcome: 'failed',
      failureStage: 'recovery_unavailable',
    );
    await analytics.logRemovedBulbPurgeCompleted(
      journeyId: 'removed-bulb-purge-123',
      hubType: 'matter',
      outcome: 'succeeded',
    );
    await analytics.logUnreachableDeviceAttention(
      journeyId: 'unreachable-device-journey-123',
      action: 'still_installed',
      state: 'awaiting_recovery',
    );

    expect(
      backend.events.map((event) => event.name),
      [
        'room_device_add_method_selected',
        'device_pairing_code_detected',
        'matter_pairing_completed',
        'mood_scene_apply_completed',
        'global_room_action_completed',
        'room_card_detail_toggled',
        'room_card_settings_opened',
        'room_light_settings_opened',
        'room_light_settings_save_completed',
        'room_light_settings_reset_completed',
        'bulb_identify_completed',
        'device_room_move_completed',
        'matter_setup_code_recovery_attempted',
        'matter_setup_code_recovery_completed',
        'button_control_targets_save_completed',
        'removed_bulb_archive_completed',
        'removed_bulbs_opened',
        'removed_bulb_retry_completed',
        'removed_bulb_purge_completed',
        'unreachable_device_attention',
      ],
    );
    expect(backend.events.first.properties, {
      'source': 'room_settings_light',
      'device_type': 'light',
      'method': 'existing',
    });
    expect(
      backend.events[2].properties,
      containsPair('failure_stage', 'wifi_preflight'),
    );
    expect(
      backend.events[3].properties,
      containsPair('scene_source', 'native_hue'),
    );
    expect(
      backend.events[4].properties,
      containsPair('completed_count', 2),
    );
    expect(backend.events[4].properties, containsPair('scene_room_count', 2));
    expect(
      backend.events[5].properties,
      {
        'control': 'color',
        'room_mode': 'on',
        'expanded': 1,
      },
    );
    expect(
      backend.events[6].properties,
      {'node_kind': 'room'},
    );
    expect(
      backend.events[8].properties,
      containsPair('changed_field_count', 2),
    );
    expect(
      backend.events[8].properties,
      containsPair('day_color_mode', 'static_temperature'),
    );
    expect(
      backend.events[8].properties,
      containsPair('day_brightness_mode', 'fixed'),
    );
    expect(
      backend.events[9].properties,
      containsPair('failure_stage', 'request'),
    );
    expect(
      backend.events[10].properties,
      {
        'source': 'room_sheet_long_press',
        'outcome': 'succeeded',
      },
    );
    expect(
      backend.events[11].properties,
      containsPair('failure_stage', 'authoritative_refresh'),
    );
    expect(backend.events[12].properties, {'source': 'device_network'});
    expect(backend.events[13].properties, {
      'source': 'device_network',
      'outcome': 'failed',
      'failure_stage': 'not_available',
    });
    expect(backend.events[14].properties, {
      'journey_id': 'button-control-targets-123',
      'source': 'device_detail',
      'target_count_bucket': 'two_to_three',
      'outcome': 'failed',
      'failure_stage': 'request_or_refresh',
    });
    expect(backend.events[15].properties, {
      'journey_id': 'removed-bulb-archive-123',
      'hub_type': 'matter',
      'source': 'device_detail',
      'outcome': 'succeeded',
    });
    expect(backend.events[16].properties, {
      'hub_type': 'matter',
      'source': 'hub_detail',
      'count': 2,
    });
    expect(backend.events[17].properties, {
      'journey_id': 'removed-bulb-retry-123',
      'hub_type': 'matter',
      'source': 'removed_bulbs',
      'outcome': 'failed',
      'failure_stage': 'recovery_unavailable',
    });
    expect(backend.events[18].properties, {
      'journey_id': 'removed-bulb-purge-123',
      'hub_type': 'matter',
      'source': 'removed_bulbs',
      'outcome': 'succeeded',
    });
    expect(backend.events[19].properties, {
      'journey_id': 'unreachable-device-journey-123',
      'action': 'still_installed',
      'state': 'awaiting_recovery',
      'source': 'add_review',
    });

    final serialized = backend.events
        .map((event) => '${event.name}:${event.properties}')
        .join('\n');
    for (final forbidden in [
      'setup_payload',
      'qr_payload',
      'scene_id',
      'room_id',
      'device_id',
      'kelvin',
      'rgb',
      'xy',
      '3500',
      'error',
      'MT:RECOVERY-SECRET',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('Matter pairing completion joins only opaque attempt IDs', () async {
    for (final id in [
      'pair-01234567-89ab-cdef-0123-456789abcdef',
      'MT:PRIVATE-CODE'
    ]) {
      await analytics.logMatterPairingCompleted(
        journeyId: 'matter-test',
        source: 'scanner',
        inputMethod: 'camera',
        addMethod: 'automatic',
        attemptNumber: 1,
        outcome: 'failed',
        failureStage: 'matter_bluetooth',
        pairingSessionId: id,
      );
    }
    expect(backend.events.first.properties['pairing_session_id'],
        'pair-01234567-89ab-cdef-0123-456789abcdef');
    expect(backend.events.last.properties.containsKey('pairing_session_id'),
        isFalse);
    expect(backend.events.toString(), isNot(contains('MT:PRIVATE')));
  });

  test('Matter pairing analytics allowlist repeat-pair recovery actions',
      () async {
    await analytics.logMatterPairingCompleted(
      journeyId: 'matter-recovery-1',
      source: 'scanner',
      inputMethod: 'camera',
      addMethod: 'automatic',
      attemptNumber: 1,
      outcome: 'succeeded',
      recoveryAction: 'existing_connection_recovered',
    );
    await analytics.logMatterPairingCompleted(
      journeyId: 'matter-recovery-2',
      source: 'scanner',
      inputMethod: 'camera',
      addMethod: 'automatic',
      attemptNumber: 1,
      outcome: 'succeeded',
      recoveryAction: 'MT:RECOVERY-SECRET',
    );

    expect(
      backend.events.first.properties['recovery_action'],
      'existing_connection_recovered',
    );
    expect(
      backend.events.last.properties.containsKey('recovery_action'),
      isFalse,
    );
    expect(
      backend.events
          .map((event) => event.properties.values.join(':'))
          .join('\n'),
      isNot(contains('MT:RECOVERY-SECRET')),
    );
  });

  test('room schedule analytics exclude identity and exact times', () async {
    await analytics.logRoomScheduleOpened(source: 'room_settings');
    await analytics.logRoomScheduleSaveAttempted(
      journeyId: 'room-schedule-save-journey-1',
      attemptNumber: 2,
      inputMethod: 'step_button',
      changeKind: 'times',
      source: 'follow_time',
    );
    await analytics.logRoomScheduleSaveCompleted(
      journeyId: 'room-schedule-save-journey-1',
      attemptNumber: 2,
      inputMethod: 'step_button',
      changeKind: 'times',
      source: 'follow_time',
      outcome: 'failed',
      failureStage: 'appliance_ack',
    );
    await analytics.logRoomScheduleTestCompleted(
      journeyId: 'room-schedule-test-journey-1',
      attemptNumber: 1,
      inputMethod: 'button',
      source: 'wake_sleep_presets',
      action: 'wake',
      outcome: 'succeeded',
    );
    await analytics.logRoomScheduleInlinePresetChanged(
      journeyId: 'room-schedule-preset-journey-1',
      attemptNumber: 1,
      inputMethod: 'popup_menu',
      mode: 'sleep',
      behavior: 'standby',
    );

    expect(backend.events.map((event) => event.name), [
      'room_schedule_opened',
      'room_schedule_save_attempted',
      'room_schedule_save_completed',
      'room_schedule_test_completed',
      'room_schedule_inline_preset_changed',
    ]);
    expect(backend.events[1].properties, {
      'journey_id': 'room-schedule-save-journey-1',
      'attempt_number': 2,
      'input_method': 'step_button',
      'change_kind': 'times',
      'source': 'follow_time',
    });
    expect(
      backend.events[2].properties['journey_id'],
      backend.events[1].properties['journey_id'],
    );
    expect(backend.events[3].properties, containsPair('attempt_number', 1));
    expect(backend.events[4].properties, containsPair('behavior', 'standby'));
    final serialized = backend.events
        .map((event) => '${event.name}:${event.properties}')
        .join('\n');
    for (final forbidden in [
      'room_id',
      'room_name',
      'device_id',
      'wake_time',
      'sleep_time',
      '07:15',
      '23:45',
      'error',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('named schedule analytics keep attempts and outcomes bounded', () async {
    await analytics.logLightSchedulesOpened(source: 'presets');
    await analytics.logLightScheduleMutationAttempted(
      journeyId: 'schedule-journey-1',
      mutation: 'update',
      inputMethod: 'editor',
    );
    await analytics.logLightScheduleMutationCompleted(
      journeyId: 'schedule-journey-1',
      mutation: 'update',
      inputMethod: 'editor',
      triggerKind: 'solar',
      solarEvent: 'sunrise',
      offsetDirection: 'before',
      outcome: 'succeeded',
    );
    await analytics.logLightScheduleAssignmentAttempted(
      journeyId: 'assignment-journey-1',
      assignmentKind: 'named',
      overrideScope: 'transition',
    );
    await analytics.logLightScheduleAssignmentCompleted(
      journeyId: 'assignment-journey-1',
      assignmentKind: 'named',
      overrideScope: 'transition',
      outcome: 'failed',
      failureStage: 'appliance_ack',
    );

    expect(backend.events.map((event) => event.name), [
      'light_schedules_opened',
      'light_schedule_mutation_attempted',
      'light_schedule_mutation_completed',
      'light_schedule_assignment_attempted',
      'light_schedule_assignment_completed',
    ]);
    expect(backend.events[2].properties,
        containsPair('offset_direction', 'before'));
    expect(
      backend.events[3].properties['journey_id'],
      backend.events[4].properties['journey_id'],
    );
    final serialized = backend.events
        .map((event) => '${event.name}:${event.properties}')
        .join('\n');
    for (final forbidden in [
      'schedule_id',
      'schedule_name',
      'room_id',
      'device_id',
      'offset_minutes',
      'wake_time',
      'sleep_time',
      'location',
      'raw',
      'error',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('support report analytics correlate privacy-safe outcomes', () async {
    await analytics.logSupportReportAttempted(
      journeyId: 'support-report-123',
      reportKind: 'feature',
      bundleScope: 'server_and_app',
    );
    await analytics.logSupportReportCompleted(
      journeyId: 'support-report-123',
      reportKind: 'feature',
      bundleScope: 'app_only_after_server_failure',
      outcome: 'failed',
      failureStage: 'submission',
    );

    expect(backend.events.map((event) => event.name), [
      'support_report_attempted',
      'support_report_completed',
    ]);
    expect(backend.events.first.properties, {
      'journey_id': 'support-report-123',
      'report_kind': 'feature',
      'bundle_scope': 'server_and_app',
    });
    expect(backend.events.last.properties, {
      'journey_id': 'support-report-123',
      'report_kind': 'feature',
      'bundle_scope': 'app_only_after_server_failure',
      'outcome': 'failed',
      'failure_stage': 'submission',
    });

    final serialized = backend.events
        .map((event) => '${event.name}:${event.properties}')
        .join('\n');
    for (final forbidden in [
      'summary',
      'endpoint',
      'bundle_path',
      'reference_code',
      'error',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('daytime Low Glow profile analytics stay bounded and privacy-safe',
      () async {
    await analytics.logLightProfileOpened('day_idle');
    await analytics.logLightProfileSaved('day_idle');
    await analytics.logLightProfileSaveFailed(
      'day_idle',
      stage: 'profile',
    );

    expect(backend.events.map((event) => event.name), [
      'light_profile_opened',
      'light_profile_saved',
      'light_profile_save_failed',
    ]);
    expect(backend.events[0].properties, {'profile': 'day_idle'});
    expect(backend.events[1].properties, {'profile': 'day_idle'});
    expect(backend.events[2].properties, {
      'profile': 'day_idle',
      'stage': 'profile',
    });
    final serialized = backend.events
        .map((event) => '${event.name}:${event.properties}')
        .join('\n');
    for (final forbidden in [
      'brightness',
      'color',
      'home_id',
      'room_id',
      'device_id',
      'error',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('Hue Bridge lifecycle analytics omit device and Bridge identity',
      () async {
    await analytics.logHueBridgeButtonPairingAttempted(
      journeyId: 'hue-button-journey',
      source: 'hue_bridge_hub_detail',
      attemptNumber: 1,
    );
    await analytics.logHueBridgeButtonPairingCompleted(
      journeyId: 'hue-button-journey',
      source: 'hue_bridge_hub_detail',
      attemptNumber: 1,
      outcome: 'failed',
      failureStage: 'bridge_search',
    );
    await analytics.logHueBridgeDeviceRemovalCompleted(
      journeyId: 'hue-remove-journey',
      deviceType: 'button',
      outcome: 'succeeded',
      force: false,
    );

    expect(backend.events.map((event) => event.name), [
      'hue_bridge_button_pairing_attempted',
      'hue_bridge_button_pairing_completed',
      'hue_bridge_device_removal_completed',
    ]);
    expect(backend.events.last.properties, {
      'journey_id': 'hue-remove-journey',
      'device_type': 'button',
      'outcome': 'succeeded',
      'force': 0,
    });
    final serialized = backend.events
        .map((event) => '${event.name}:${event.properties}')
        .join('\n');
    for (final forbidden in [
      'device_id',
      'device_name',
      'hub_address',
      'serial',
      'error',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('Hue room authority analytics record room scope without identities',
      () async {
    await analytics.logHueAuthorityReviewOpened(
      journeyId: 'hue-authority-journey',
      source: 'settings',
      authorityScope: 'room',
      roomCount: 2,
      hadPriorReview: true,
    );
    await analytics.logHueAuthorityReviewSubmitted(
      journeyId: 'hue-authority-journey',
      source: 'settings',
      authorityScope: 'room',
      roomCount: 2,
      hueRoomCount: 1,
      rhythmRoomCount: 1,
      bridgeTakeoverRequested: true,
    );
    await analytics.logHueAuthorityReviewCompleted(
      journeyId: 'hue-authority-journey',
      source: 'settings',
      authorityScope: 'room',
      outcome: 'succeeded',
      bridgeTakeoverRequested: true,
    );

    expect(
      backend.events.map((event) => event.properties['authority_scope']),
      everyElement('room'),
    );
    expect(
      backend.events[1].properties,
      containsPair('bridge_takeover_requested', 1),
    );
    final serialized = backend.events
        .map((event) => '${event.name}:${event.properties}')
        .join('\n');
    for (final forbidden in [
      'room_id',
      'room_name',
      'hub_address',
      'resource_id',
      'error',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('Mood picker analytics use privacy-bounded categories', () async {
    await analytics.logMoodPickerOpened(
      roomSource: 'matter',
      hasHueTab: true,
    );
    await analytics.logMoodPickerTabChanged(
      roomSource: 'matter',
      tab: 'hue',
    );
    await analytics.logMoodSceneSelected(
      roomSource: 'matter',
      sceneCategory: 'hue_palette',
      success: true,
    );

    expect(
      backend.events.map((event) => event.name),
      [
        'mood_picker_opened',
        'mood_picker_tab_changed',
        'mood_scene_selected',
      ],
    );
    expect(
      backend.events[0].properties,
      containsPair('has_hue_tab', 1),
    );
    expect(
      backend.events[1].properties,
      containsPair('tab', 'hue'),
    );
    expect(
      backend.events[2].properties,
      containsPair('scene_category', 'hue_palette'),
    );
    expect(
      backend.events[2].properties,
      containsPair('success', 1),
    );
    expect(
      backend.events.expand((event) => event.properties.keys),
      isNot(contains(anyOf('room_id', 'scene_id', 'scene_name'))),
    );
  });

  test('light delivery warning analytics excludes bulb and hub identity',
      () async {
    await analytics.logLightDeliveryWarningOpened(
      surface: 'room_card',
      affectedBulbCount: 2,
      hasUnresolvedTarget: false,
      failureKind: 'light_update',
    );

    final event = backend.events.single;
    expect(event.name, 'light_delivery_warning_opened');
    expect(event.properties, {
      'surface': 'room_card',
      'affected_bulb_count': 2,
      'has_unresolved_target': 0,
      'failure_kind': 'light_update',
    });
    expect(
      event.properties.keys,
      isNot(contains(anyOf(
        'room_id',
        'bulb_id',
        'bulb_name',
        'hub_key',
        'target',
        'detail',
      ))),
    );
  });

  test('startup milestones queue until the analytics backend is ready',
      () async {
    analytics.resetForTesting();
    backend.dispose();

    await analytics.logStartupAllRoomsVisible(
      elapsedMs: 120,
      fromCache: true,
      roomCountBucket: '2_4',
    );
    await analytics.logStartupAllRoomsInteractive(
      elapsedMs: 340,
      showedCachedRooms: true,
      roomCountBucket: '2_4',
    );

    expect(backend.events, isEmpty);

    await backend.initialize();
    await analytics.initialize();

    expect(
      backend.events.map((event) => event.name),
      [
        'app_startup_all_rooms_visible',
        'app_startup_all_rooms_interactive',
      ],
    );
    expect(backend.events.first.properties, {
      'elapsed_ms': 120,
      'from_cache': 1,
      'room_count_bucket': '2_4',
      'presentation_state': 'cached_read_only',
      'orientation_policy': 'portrait_up',
    });
    expect(
      backend.events.last.properties,
      containsPair('orientation_policy', 'portrait_up'),
    );
    final serialized = backend.events
        .map((event) => '${event.name}:${event.properties}')
        .join('\n');
    for (final forbidden in [
      'room_name',
      'home_name',
      'hub_id',
      'endpoint',
      'token',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('layout cloud sync analytics excludes profile and layout identity',
      () async {
    await analytics.logRoomLayoutCloudSyncCompleted(
      direction: 'restore',
      outcome: 'succeeded',
      pageCount: 2,
      roomCount: 5,
    );

    final event = backend.events.single;
    expect(event.name, 'room_layout_cloud_sync_completed');
    expect(event.properties, {
      'direction': 'restore',
      'outcome': 'succeeded',
      'page_count_bucket': '2_4',
      'room_count_bucket': '5_plus',
    });
    expect(
      event.properties.keys,
      isNot(containsAll(['user_id', 'home_id', 'hub_id', 'room_id'])),
    );
  });

  test('Matter bulb tester analytics stays bounded and privacy-safe', () async {
    await analytics.logMatterBulbTesterStarted(
      journeyId: 'matter-bulb-test-123',
      source: 'device_detail',
      plannedTestCount: 21,
    );
    await analytics.logMatterBulbTesterSaveCompleted(
      journeyId: 'matter-bulb-test-123',
      outcome: 'partial',
      answeredTestCount: 19,
      skippedXyTestCount: 2,
      xyOutcome: 'failed',
      serverOutcome: 'saved',
      cloudOutcome: 'not_uploaded',
    );

    expect(
      backend.events.map((event) => event.name),
      [
        'matter_bulb_tester_started',
        'matter_bulb_tester_save_completed',
      ],
    );
    expect(backend.events.first.properties, {
      'journey_id': 'matter-bulb-test-123',
      'source': 'device_detail',
      'planned_test_count': 21,
    });
    expect(backend.events.last.properties, {
      'journey_id': 'matter-bulb-test-123',
      'outcome': 'partial',
      'answered_test_count': 19,
      'skipped_xy_test_count': 2,
      'xy_outcome': 'failed',
      'server_outcome': 'saved',
      'cloud_outcome': 'not_uploaded',
    });
    final keys = backend.events.expand((event) => event.properties.keys);
    for (final forbiddenKey in [
      'device_id',
      'node_id',
      'home_id',
      'device_name',
      'operator_notes',
      'error',
    ]) {
      expect(keys, isNot(contains(forbiddenKey)));
    }
  });

  test('Bulb Audition analytics records bounded scenario outcomes', () async {
    await analytics.logBulbAuditionStarted(
      journeyId: 'bulb-audition-123',
      source: 'device_detail',
      plannedTestCount: 14,
    );
    await analytics.logBulbAuditionScenarioCompleted(
      journeyId: 'bulb-audition-123',
      scenario: 'turn_on_from_off',
      outcome: 'needs_audition',
      failureStage: 'color',
    );
    await analytics.logBulbAuditionSaveCompleted(
      journeyId: 'bulb-audition-123',
      outcome: 'succeeded',
      answeredTestCount: 13,
      serverOutcome: 'saved',
      cloudOutcome: 'uploaded',
    );

    expect(backend.events.map((event) => event.name), [
      'bulb_audition_started',
      'bulb_audition_scenario_completed',
      'bulb_audition_save_completed',
    ]);
    expect(backend.events[1].properties, {
      'journey_id': 'bulb-audition-123',
      'scenario': 'turn_on_from_off',
      'outcome': 'needs_audition',
      'failure_stage': 'color',
    });
    final serialized = backend.events
        .expand((event) => event.properties.entries)
        .map((entry) => '${entry.key}:${entry.value}')
        .join('|');
    for (final forbidden in ['device_id', 'node_id', 'device_name', 'notes']) {
      expect(serialized, isNot(contains(forbidden)));
    }
  });

  test('analytics remains a no-op when the backend is unavailable', () async {
    BackendProvider.resetForTesting();

    await expectLater(
      analytics.logMoodSceneApplyCompleted(
        journeyId: 'mood-scene-offline',
        sceneSource: 'rhythm',
        outcome: 'failed',
        failureStage: 'offline',
      ),
      completes,
    );
  });

  test('unreachable-device attention analytics excludes device identity',
      () async {
    await analytics.logUnreachableDeviceAttention(
      journeyId: 'unreachable-device-random-1',
      action: 'still_installed',
      state: 'pending',
    );

    final event = backend.events.single;
    expect(event.name, 'unreachable_device_attention');
    expect(event.properties, {
      'journey_id': 'unreachable-device-random-1',
      'action': 'still_installed',
      'state': 'pending',
      'source': 'add_review',
    });
    expect(
      event.properties.keys,
      isNot(containsAll(['device_id', 'native_id', 'hub_address', 'name'])),
    );
  });
}

class _UnavailableAnalyticsBackend extends CapturingAnalyticsBackend {
  @override
  Future<void> logEvent(String name, [Map<String, Object>? params]) async {
    throw StateError('Analytics unavailable');
  }
}

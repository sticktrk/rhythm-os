part of 'admin_api_server_test.dart';

void _staffAssistantScenarios() {
  group('staff MCP', () {
    late _StaffFixture service;
    setUp(() async {
      service = await _StaffFixture.create();
    });

    test('rejects untrusted browser origins and unsupported transport versions',
        () async {
      final uri = Uri.parse('http://admin.test/api/assistant/mcp');
      final handler = service.server.handler;
      final wildcard = _testServer(
          client: _HandlerClient(service.handle), allowedOrigins: {'*'});
      expect(
          (await wildcard.handler(Request('GET', uri, headers: {
            'origin': 'https://console.test',
            'authorization': 'Bearer staff-session'
          })))
              .statusCode,
          405);
      expect((await handler(Request('GET', uri))).statusCode, 401);
      expect(
          (await handler(Request('GET', uri,
                  headers: {'authorization': 'Bearer staff-session'})))
              .statusCode,
          405);
      expect(
          (await handler(Request('POST', uri,
                  headers: {'origin': 'https://untrusted.test'})))
              .statusCode,
          403);
      expect(
          (await handler(Request('POST', uri,
                  headers: {'mcp-protocol-version': '1900-01-01'})))
              .statusCode,
          400);
      expect(
          (await handler(Request('POST', uri,
                  headers: {'origin': 'http://127.0.0.1:5173'})))
              .statusCode,
          401);
    });
    test(
        'finds a home, reads status and log diagnoses, continues with scoped tools in one session',
        () async {
      final init = await service.rpc('initialize', {});
      expect(init['serverInfo']['name'], 'rhythm-staff');
      final templates = await service.rpc('resources/templates/list', {});
      expect(templates['resourceTemplates'], isEmpty);
      for (final short in ['', 'ad']) {
        await service.call('staff_find_homes', {'query': short}, failure: true);
      }
      final prefix = await service.call('staff_find_homes', {'query': 'ada@'});
      expect(prefix['homes'], isEmpty);
      final found = await service
          .call('staff_find_homes', {'query': ' ADA@example.com '});
      final hub = found['homes'].single['hubs'].single['hub_ref'];
      final selected = {'hub_ref': hub};
      final listed =
          await service.call('staff_list_fleet', {'hub_id': 'hub-1'});
      expect(listed['hubs'].single['hub_ref'], hub);
      final probe = await service.call('staff_probe_hub', selected);
      expect(probe['identity_verified'], true);
      final status = await service.call('staff_read_hub_status', selected);
      expect(status['server_version'], '1.2.3');
      final logs = await service.call('staff_list_logs', selected);
      final tail = await service.call('staff_read_log',
          {...selected, 'source_ref': logs['sources'].single['source_ref']});
      final logsAudit =
          service.audit.where((e) => e['operation'] == 'staff_read_log').single;
      expect(logsAudit, containsPair('hub_id', 'hub-1'));
      expect(logsAudit, containsPair('outcome', 'ok'));
      expect(
          service.audit
              .where((e) => e['operation'] == 'staff_find_homes')
              .last['outcome'],
          'ok');
      expect(jsonEncode(service.audit), isNot(contains('example.com')));
      expect(tail['diagnostics'], [
        {
          'category': 'network_offline',
          'line': 10,
          'observed_at': '2026-11-18T06:03:00.000Z'
        }
      ]);
      expect(logs['sources'].single['family'], 'remote_tunnel');
      expect(logs['sources'].single['modified_at'], '2026-11-18T06:04:00.000Z');
      final excluded = await service.call('staff_read_log', {
        ...selected,
        'source_ref': logs['sources'].single['source_ref'],
        'since': '2026-11-18T06:04:00Z'
      });
      expect(excluded['diagnostics'], isEmpty);
      await service.call(
          'staff_read_log',
          {
            ...selected,
            'source_ref': logs['sources'].single['source_ref'],
            'since': '2026-11-18 01:00:00'
          },
          failure: true);
      final catalog = await service.call('staff_select_hub', selected);
      expect(catalog['tools'].map((e) => e['id']),
          contains('get_topology_snapshot'));
      expect(catalog['tools'].map((e) => e['id']),
          isNot(contains('explain_room_output')));
      final topo = await service.call('staff_call_hub_tool', {
        ...selected,
        'operation_id': 'get_topology_snapshot',
        'arguments': {}
      });
      final room = topo['nodes'].first['id'];
      expect(room, startsWith('ref_'));
      final matched = await service.call('staff_find_hub_nodes',
          {...selected, 'query': 'Ada Home', 'kind': 'room'});
      expect(matched['total_matches'], 1);
      expect(matched['nodes'].single['id'], room);
      final none = await service.call('staff_find_hub_nodes',
          {...selected, 'query': 'Ada Home', 'kind': 'motion_sensor'});
      expect(none['nodes'], isEmpty);
      final preview = await service.call('staff_call_hub_tool', {
        ...selected,
        'operation_id': 'plan_motion_target',
        'arguments': {
          'room_id': room,
          'sensor_id': room,
          'correlation_id': 'test-walk'
        }
      });
      expect(preview['scope']['after_targets'], [room]);
      await service.call('staff_apply_plan',
          {'plan_id': preview['plan_id'], 'confirmed': false},
          failure: true);
      expect(service.writes, 0);
      final waiting = await service.call('staff_apply_plan',
          {...preview['apply_arguments'], 'confirmed': true});
      expect(waiting['status'], 'awaiting_console_approval');
      expect(service.writes, 0);
      await service.approve(preview['plan_id'], origin: null, status: 403);
      service.role = 'support';
      await service.approve(preview['plan_id'], status: 403);
      service.role = 'admin';
      await service.approve(preview['plan_id']);
      await service.approve(preview['plan_id'], status: 409);
      expect(service.writes, 1);
      expect(service.legacyRequests, 0);
    });

    test('accepts only current and exact untimed room preview schemas',
        () async {
      const previews = {
        'set_room_color',
        'try_room_offset',
        'preview_room_scene_draft',
      };
      final listed =
          await service.call('staff_list_fleet', {'hub_id': 'hub-1'});
      final hub = listed['hubs'].single['hub_ref'];
      Future<Map<String, dynamic>> selected() async {
        final catalog =
            await service.call('staff_select_hub', {'hub_ref': hub});
        return {
          for (final tool in catalog['tools'])
            if (previews.contains(tool['id'])) tool['id'] as String: tool,
        };
      }

      final current = await selected();
      expect(current.keys, unorderedEquals(previews));
      for (final tool in current.values) {
        expect(
            tool['input_schema']['properties'], contains('duration_seconds'));
      }
      service.editContract = (op) {
        if (previews.contains(op['id'])) {
          op['input_schema']['properties'].remove('duration_seconds');
        }
      };
      final legacy = await selected();
      expect(legacy.keys, unorderedEquals(previews));
      for (final tool in legacy.values) {
        expect(tool['input_schema']['properties'],
            isNot(contains('duration_seconds')));
        expect(tool['description'], isNot(contains('duration_seconds')));
      }
      service.role = 'support';
      expect(await selected(), isEmpty);
      service.role = 'admin';

      service.editContract = (op) {
        if (!previews.contains(op['id'])) return;
        final schema = op['input_schema'];
        schema['properties'].remove('duration_seconds');
        schema['additionalProperties'] = true;
      };
      expect(await selected(), isEmpty);
      service.editContract = null;
      expect(await selected(), current);
    });

    test('returns an actionable owner handoff without forwarding hub prose',
        () async {
      final listed =
          await service.call('staff_list_fleet', {'hub_id': 'hub-1'});
      final hub = listed['hubs'].single['hub_ref'];
      final handoff = await service.call('staff_call_hub_tool', {
        'hub_ref': hub,
        'operation_id': 'get_handoff',
        'arguments': {'step': 'owner_access'}
      });
      expect(handoff['status'], 'handoff');
      expect(handoff['actor'], 'owner');
      expect(handoff['step'], 'owner_access');
      expect(handoff['surface'], 'rhythm_app');
      expect(handoff['instructions'], contains('hub'));
      expect(handoff['hub_ref'], hub);
      expect(handoff.containsKey('plan_id'), isFalse);
    });

    test('requires private review of portable settings before a staff write',
        () async {
      final listed =
          await service.call('staff_list_fleet', {'hub_id': 'hub-1'});
      final hub = listed['hubs'].single['hub_ref'];
      final review = await service.call('staff_call_hub_tool', {
        'hub_ref': hub,
        'operation_id': 'plan_profile_bundle_reset',
        'arguments': {}
      });
      expect(review['status'], 'handoff');
      expect(review['surface'], 'staff_hub_console');
      expect(review['hub_ref'], hub);
      expect(review['pauses_adaptation'], true);
      expect(review['affected_room_count'], 1);
      expect(review.containsKey('plan_id'), isFalse);
      expect(review.containsKey('apply_arguments'), isFalse);
      expect(service.writes, 0);
    });

    test('hands off any truncated or partly hidden review', () async {
      final listed =
          await service.call('staff_list_fleet', {'hub_id': 'hub-1'});
      final hub = listed['hubs'].single['hub_ref'];
      for (final extra in [
        {
          'proposal': {
            'custom_parameters': {'private_canary': 'sensitive'}
          }
        },
        {'effect': 'private_canary'},
        {'after_targets': List.generate(257, (i) => 'room-$i')},
      ]) {
        service.extraReview = extra;
        final result = await service.call('staff_call_hub_tool', {
          'hub_ref': hub,
          'operation_id': 'plan_motion_target',
          'arguments': {
            'room_id': 'room',
            'sensor_id': 'sensor',
            'correlation_id': 'test'
          }
        });
        expect(result['status'], 'handoff');
        expect(result['surface'], 'staff_hub_console');
        expect(result.containsKey('plan_id'), isFalse);
        expect(result.containsKey('apply_arguments'), isFalse);
      }
      expect(service.writes, 0);
    });

    test('preserves a complete reviewed firmware change', () async {
      final listed =
          await service.call('staff_list_fleet', {'hub_id': 'hub-1'});
      final result = await service.call('staff_call_hub_tool', {
        'hub_ref': listed['hubs'].single['hub_ref'],
        'operation_id': 'plan_hub_update',
        'arguments': {}
      });
      expect(result['status'], 'review');
      expect(result['scope']['before']['reason'], 'component_drift');
      expect(result['scope']['before']['latest_version'], '1.2.4');
      expect(result['apply_arguments']['plan_id'], startsWith('ref_'));
    });

    test('checks role, actor, live identity and current grant at every call',
        () async {
      final hub =
          (await service.call('staff_list_fleet', {'hub_id': 'hub-1'}))['hubs']
              .single['hub_ref'];
      final selected = {'hub_ref': hub};
      final logs = await service.call('staff_list_logs', selected);
      final scoped = {
        ...selected,
        'source_ref': logs['sources'].single['source_ref']
      };
      final preview = await service.call('staff_plan_delete_hub', selected);
      service.actor = 'other';
      await service.call('staff_select_hub', selected, failure: true);
      await service.call('staff_apply_plan',
          {'plan_id': preview['plan_id'], 'confirmed': true},
          failure: true);
      service.actor = 'staff-user';
      service.role = 'support';
      final tools = await service.rpc('tools/list', {});
      expect(tools['tools'].map((e) => e['name']),
          isNot(contains('staff_apply_plan')));
      await service.call('staff_apply_plan',
          {'plan_id': preview['plan_id'], 'confirmed': true},
          failure: true);
      expect(service.audit.last, containsPair('operation', 'staff_apply_plan'));
      expect(service.audit.last, containsPair('outcome', 'refused'));
      final catalog = await service.call('staff_select_hub', selected);
      expect(catalog['tools'].map((e) => e['id']),
          isNot(contains('adjust_room_brightness')));
      await service.call(
          'staff_control_hub',
          {
            ...selected,
            'operation_id': 'adjust_room_brightness',
            'arguments': {}
          },
          failure: true);
      await service.call('staff_call_hub_tool',
          {...selected, 'operation_id': 'apply_motion_target', 'arguments': {}},
          failure: true);
      final readOnly = await service.call('staff_call_hub_tool', {
        ...selected,
        'operation_id': 'plan_motion_target',
        'arguments': {
          'room_id': 'room',
          'sensor_id': 'sensor',
          'correlation_id': 'safe'
        }
      });
      expect(readOnly['can_apply'], false);
      expect(readOnly['scope']['after_targets'], hasLength(1));
      expect(readOnly.containsKey('plan_id'), false);
      expect(readOnly.containsKey('apply_arguments'), false);
      await service.call('staff_find_hub_nodes', {...selected, 'query': 'ada'});
      service.liveHub = 'other-hub';
      await service.call('staff_select_hub', selected, failure: true);
      service.liveHub = 'srv-test';
      service.granted = false;
      final callsBefore = service.deviceCalls;
      for (final op in [
        'staff_probe_hub',
        'staff_select_hub',
        'staff_read_hub_status',
        'staff_list_logs'
      ]) {
        final error = await service.call(op, selected, failure: true);
        expect(error['content'].single['text'],
            contains('current customer support grant'));
      }
      await service.call('staff_read_log', scoped, failure: true);
      expect(service.deviceCalls, callsBefore);
      expect(service.legacyRequests, 0);
      expect(service.writes, 0);
      expect(service.deleted, 0);
    });

    test(
        'the full console preview binds its approval to one actor and native plan',
        () async {
      final result = await service.server.handler(Request('POST',
          Uri.parse('http://admin.test/api/hubs/hub-1/device-admin/proxy'),
          headers: {
            'authorization': 'Bearer staff-session',
            'content-type': 'application/json'
          },
          body: jsonEncode({
            'method': 'POST',
            'path': 'api/assistant/operations/plan_motion_target',
            'expectedServerInstanceId': 'srv-test',
            'body': {
              'sensor_id': 'room',
              'room_id': 'room',
              'correlation_id': 'console-review'
            }
          })));
      expect(result.statusCode, 200);
      final body = jsonDecode(await result.readAsString())['body'];
      expect(body['after_targets'], ['private_canary']);
      final planId = body['console_plan_id'] as String;
      expect(service.writes, 0);
      service.actor = 'another-admin';
      await service.approve(planId, status: 409);
      service.actor = 'staff-user';
      final receipt = await service.approve(planId);
      expect(receipt['canonical_readback_verified'], true);
      await service.approve(planId, status: 409);
      expect(service.writes, 1);
    });

    test(
        'scoped model results retain handoffs, walk evidence, and partial dispatch without exporting labels or household history',
        () async {
      final selected = {
        'hub_ref': (await service
                .call('staff_list_fleet', {'hub_id': 'hub-1'}))['hubs']
            .single['hub_ref']
      };
      Future<Map<String, dynamic>> invoke(
              String id, Map<String, dynamic> args) =>
          service.call('staff_call_hub_tool',
              {...selected, 'operation_id': id, 'arguments': args});
      final handoff = await invoke('get_handoff', {'step': 'ha_area'});
      expect(handoff['handoff']['actor'], 'ha_administrator');
      expect(handoff['handoff']['instruction'], contains('Home Assistant'));
      final walk = await invoke('inspect_motion_walk', {'walk_id': 'walk'});
      expect(walk['reason'], 'external_room_authority');
      expect(walk['next_check'], contains('ownership'));
      expect(walk['lights'].single['resident_power_on'], false);
      expect(walk.containsKey('detected_at_epoch_ms'), false);
      final preview = await invoke('plan_home_scene_edit',
          {'scene_id': 'scene', 'target_mode': 'rooms'});
      final receipt = await service.approve(preview['plan_id']);
      expect(receipt['status'], 'partially_applied');
      expect(receipt['dispatch']['failed_target_count'], 1);
      expect(
          receipt['dispatch']['targets'].single['unresolved_node_ids'].single,
          startsWith('ref_'));
      final limitation = await service.call(
          'staff_control_hub',
          {
            ...selected,
            'operation_id': 'adjust_room_brightness',
            'arguments': {'room_id': 'room', 'direction': 'up'}
          },
          failure: true);
      expect(
          limitation['content'].single['text'], contains('current room state'));
      service.role = 'support';
      final deletePreview =
          await service.call('staff_plan_delete_hub', selected);
      expect(deletePreview['can_apply'], false);
      expect(deletePreview.containsKey('apply_arguments'), false);
    });

    test(
        'light audition and room undo receipts preserve typed restoration evidence',
        () async {
      final listed =
          await service.call('staff_list_fleet', {'hub_id': 'hub-1'});
      Future<Map<String, dynamic>> control(
              String operation, Map<String, dynamic> arguments) =>
          service.call('staff_control_hub', {
            'hub_ref': listed['hubs'].single['hub_ref'],
            'operation_id': operation,
            'arguments': arguments
          });

      service.trialReceipt = {
        'status': 'trial',
        'trial_id': 'private_canary_trial',
        'light_id': 'private_canary_light',
        'server_acknowledged': true,
        'physical_verification': 'see_per_light_readback',
        'light_readback': [
          {'verification': 'no_fresh_readback'}
        ]
      };
      final trial = await control('audition_light', {
        'light_id': 'private_canary_light',
        'output': {'power': 'off', 'brightness': 1}
      });
      expect(trial['status'], 'trial');
      expect(trial['trial_id'], startsWith('ref_'));
      expect(
          trial['light_readback'].single['verification'], 'no_fresh_readback');
      expect(trial.containsKey('restored'), false);
      final undo = {
        'light_id': trial['light_id'],
        'trial_id': trial['trial_id']
      };
      for (final reason in [
        'restore_requested',
        'skipped_changed_ownership',
        'skipped_missing_target',
        'skipped_paused_target'
      ]) {
        final restored = reason == 'restore_requested';
        service.trialReceipt = {
          'status': reason,
          'restoration': reason,
          'restored': restored,
          'server_acknowledged': restored,
          'physical_verification': 'see_per_light_readback'
        };
        final receipt = await control('audition_light', undo);
        expect(receipt['status'], reason);
        expect(receipt['restoration'], reason);
        expect(receipt['restored'], restored);
        expect(receipt['physical_verification'], 'see_per_light_readback');
      }

      service.trialReceipt.remove('status');
      final room = await control(
          'undo_room_trial', {'room_id': 'room-1', 'trial_id': 'room-trial'});
      expect(room.containsKey('status'), false);
      expect(room['restoration'], 'skipped_paused_target');
      expect(room['restored'], false);

      service.trialReceipt = {'status': 'acknowledged'};
      expect((await control('audition_light', undo))['status'], 'acknowledged');

      service.trialReceipt = {
        'status': {
          'hours': [23]
        },
        'restoration': 'private_canary',
        'restored': 'true'
      };
      final malformed = await control('audition_light', undo);
      expect(malformed['status'], isNull);
      expect(malformed.containsKey('restoration'), false);
      expect(malformed.containsKey('restored'), false);
    });

    test(
        'numeric profile review samples on the selected hub and waits for the console',
        () async {
      final home = await service.call('staff_find_homes',
          {'query': 'ada@example.com', 'account_email_only': true});
      final ref = home['homes'].single['hubs'].single['hub_ref'];
      expect(
          (await service.call('staff_find_homes',
              {'query': 'Ada Home', 'account_email_only': true}))['homes'],
          isEmpty);
      final probe = await service.call('staff_probe_hub', {'hub_ref': ref});
      expect(service.audit.last['audit_ref'], probe['audit_ref']);
      expect(service.audit.last['hub_id'], 'hub-1');
      service.duplicateInstallation = true;
      await service.call('staff_probe_hub', {'hub_ref': ref}, failure: true);
      service.duplicateInstallation = false;
      final partial = await service.call('staff_find_hub_nodes',
          {'hub_ref': ref, 'query': 'Ada', 'exact': true});
      expect(partial['nodes'], isEmpty);
      final input = {
        'hub_ref': ref,
        'profile_id': 'rhythm',
        'overrides': {'max_brightness': 60}
      };
      final review = await service.call('staff_plan_profile_tuning', input);
      expect(review['scope']['changes']['max_brightness'],
          {'before': 80, 'after': 60});
      expect(review['scope']['current_curve']['brightness'], [80]);
      expect(review['scope']['candidate_curve']['brightness'], [60]);
      final approved = await service.call('staff_apply_plan',
          {'plan_id': review['plan_id'], 'confirmed': true});
      expect(approved['status'], 'awaiting_console_approval');
      expect(service.writes, 0);
      expect((await service.approve(review['plan_id']))['status'], 'applied');
      final outcome = await service
          .call('staff_read_plan_outcome', {'plan_id': review['plan_id']});
      expect(outcome['canonical_readback_verified'], true);
      expect(outcome['status'], 'applied');
      service.actor = 'other';
      await service.call(
          'staff_read_plan_outcome', {'plan_id': review['plan_id']},
          failure: true);
      service.actor = 'staff-user';
      expect(service.writes, 1);
      await service.call(
          'staff_plan_profile_tuning',
          {
            ...input,
            'overrides': {'name': 'private_canary'}
          },
          failure: true);
      service.extraReview = {'new_effect': 'private_canary'};
      final handoff = await service.call('staff_plan_profile_tuning', input);
      expect(handoff['status'], 'handoff');
      expect(handoff.containsKey('plan_id'), false);
      service.extraReview = {};
      service.rowChanged = true;
      await service.call('staff_plan_profile_tuning', input, failure: true);
      expect(service.writes, 1);
    });

    test('submits a reviewed fleet report once with a private bundle transfer',
        () async {
      final hub =
          (await service.call('staff_list_fleet', {'hub_id': 'hub-1'}))['hubs']
              .single['hub_ref'];
      final review = await service.call('staff_plan_fleet_report', {
        'hub_ref': hub,
        'category': 'network_offline',
        'severity': 'warning'
      });
      expect(review['scope']['attachments'], ['private diagnostic bundle']);
      expect(service.uploads, 0);
      final args = {
        ...review['apply_arguments'] as Map<String, dynamic>,
        'confirmed': true
      };
      final waiting = await service.call('staff_apply_plan', args);
      expect(waiting['status'], 'awaiting_console_approval');
      expect(service.uploads, 0);
      final result = await service.approve(args['plan_id']);
      expect(result['status'], 'submitted');
      expect(result['issue_created'], true);
      expect(result['support_reference'], startsWith('ref_'));
      expect(service.uploads, 1);
      await service.call('staff_apply_plan', args, failure: true);
      expect(service.uploads, 1);
    });

    test('requires an unchanged cloud record for the confirmed delete',
        () async {
      final hub =
          (await service.call('staff_list_fleet', {'hub_id': 'hub-1'}))['hubs']
              .single['hub_ref'];
      final preview =
          await service.call('staff_plan_delete_hub', {'hub_ref': hub});
      final args = {'plan_id': preview['plan_id'], 'confirmed': true};
      final waiting = await service.call('staff_apply_plan', args);
      expect(waiting['status'], 'awaiting_console_approval');
      expect(service.deleted, 0);
      final listing = await service.server.handler(Request(
          'GET', Uri.parse('http://admin.test/api/hubs/hub-1/assistant/plans'),
          headers: {'authorization': 'Bearer staff-session'}));
      expect(
          jsonDecode(await listing.readAsString())['plans'].single['plan_id'],
          preview['plan_id']);
      service.rowChanged = true;
      await service.approve(preview['plan_id'], status: 409);
      expect(service.deleted, 0);
      service.rowChanged = false;
      final fresh =
          await service.call('staff_plan_delete_hub', {'hub_ref': hub});
      final res = await service.approve(fresh['plan_id']);
      expect(res['status'], 'applied');
      expect(service.deleted, 1);
      await service.approve(fresh['plan_id'], status: 409);
      expect(service.deleted, 1);
    });
  });
}

class _StaffFixture {
  late final AdminApiServer server;
  late final Map<String, dynamic> envelope;
  String role = 'admin', actor = 'staff-user', liveHub = 'srv-test';
  final audit = <Map<String, dynamic>>[];
  bool granted = true, rowChanged = false, duplicateInstallation = false;
  Map<String, dynamic> extraReview = {};
  Map<String, dynamic> trialReceipt = {};
  void Function(Map<String, dynamic>)? editContract;
  int deviceCalls = 0, writes = 0, deleted = 0, legacyRequests = 0, uploads = 0;

  static Future<_StaffFixture> create() async {
    const aad = 'hub:hub-1:token:t1:scope:beta_admin';
    final f = _StaffFixture();
    final digest = await Sha256().hash(utf8.encode('support-key'));
    final encrypted = await AesGcm.with256bits().encrypt(
        utf8.encode('synthetic-support'),
        secretKey: SecretKey(digest.bytes),
        aad: utf8.encode(aad));
    f.envelope = {
      'version': 'support_access_token_v1',
      'algorithm': 'aes-gcm-256',
      'key_derivation': 'sha256-env-v1',
      'key_id': 'default',
      'aad': aad,
      'ciphertext': base64Url.encode(encrypted.cipherText),
      'nonce': base64Url.encode(encrypted.nonce),
      'mac': base64Url.encode(encrypted.mac.bytes)
    };
    f.server = _testServer(
        client: _HandlerClient(f.handle),
        auditLog: (line) => f.audit.add(jsonDecode(line)));
    return f;
  }

  Future<Map<String, dynamic>> approve(String id,
      {String? origin = 'http://127.0.0.1:5173', int status = 200}) async {
    final response = await server.handler(Request(
        'POST', Uri.parse('http://admin.test/api/assistant/plans/$id/approve'),
        headers: {
          'authorization': 'Bearer staff-session',
          if (origin != null) 'origin': origin
        }));
    final body = jsonDecode(await response.readAsString());
    expect(response.statusCode, status, reason: '$body');
    return body as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> rpc(
      String method, Map<String, dynamic> params) async {
    final response = await server.handler(Request(
        'POST', Uri.parse('http://admin.test/api/assistant/mcp'),
        headers: {
          'authorization': 'Bearer staff-session',
          'content-type': 'application/json'
        },
        body: jsonEncode(
            {'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params})));
    expect(response.statusCode, 200);
    final serialized = await response.readAsString();
    for (final private in [
      'legacy-token',
      'service-role-key',
      'synthetic-support',
      'synthetic-short-session',
      'signed-upload',
      'device.test',
      'private_canary',
      'native-plan',
      'home-1',
      'ada@example.com',
      'Ada Home',
      'Raleigh',
      'Kitchen Light Box'
    ]) {
      expect(serialized, isNot(contains(private)),
          reason: 'Privacy boundary for $method');
    }
    return (jsonDecode(serialized) as Map)['result'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> call(String name, Map<String, dynamic> args,
      {bool failure = false}) async {
    final result = await rpc('tools/call', {'name': name, 'arguments': args});
    expect(result['isError'] == true, failure,
        reason: '$name: ${result['content']}');
    return failure
        ? result
        : result['structuredContent'] as Map<String, dynamic>;
  }

  Future<http.Response> handle(http.BaseRequest request) async {
    final path = request.url.path;
    if (path == '/auth/v1/user') {
      return _jsonResponse({'id': actor, 'email': 'ada@example.com'});
    }
    final auth = _staffAuthResponse(request, role: role);
    if (auth != null) return auth;
    if (path == '/rest/v1/hub_support_access_grants') {
      expect(request.url.queryParameters['hub_id'], 'eq.hub-1');
      expect(request.url.queryParameters['revoked_at'], 'is.null');
      return _jsonResponse([
        if (granted)
          {
            'id': 'grant1',
            'home_id': 'home-1',
            'hub_id': 'hub-1',
            'token_id': 't1',
            'scope': 'beta_admin',
            'encrypted_token': envelope
          }
      ]);
    }
    if (path == '/rest/v1/hubs' && request.method == 'DELETE') {
      expect(request.url.queryParameters['id'], 'eq.hub-1');
      expect(request.url.queryParameters['server_instance_id'], 'eq.srv-test');
      expect(request.url.queryParameters['home_id'], 'eq.home-1');
      expect(request.url.queryParameters['updated_at'], 'is.null');
      if (rowChanged) return _jsonResponse([]);
      deleted++;
      return _jsonResponse([
        {'id': 'hub-1', 'home_id': 'home-1', 'name': 'private_canary'}
      ]);
    }
    if (path == '/rest/v1/hub_remote_access') {
      expect(request.url.queryParameters['home_id'], 'eq.home-1');
      expect(request.url.queryParameters['server_instance_id'], 'eq.srv-test');
      return _jsonResponse([
        {'hostname': 'hub-1.relay.test'}
      ]);
    }
    if (path == '/rest/v1/hubs' && request.method == 'GET') {
      final rows = jsonDecode(_supabaseResponse(request).body) as List;
      rows.first['remote_endpoint']['host'] = 'hub-1.relay.test';
      if (duplicateInstallation) {
        rows.add({...rows.first as Map, 'id': 'other-record'});
      }
      return _jsonResponse(rows);
    }
    if (path == '/rest/v1/support_debug_bundle_submissions') {
      final body = jsonDecode((request as http.Request).body) as Map;
      expect(body['summary'], contains('network_offline'));
      expect(body['bundle_storage_path'], contains('staff-user/fleet/'));
      return _jsonResponse([
        {...body, 'reference_code': 'private_canary'}
      ]);
    }
    if (request.url.host == 'supabase.test') return _supabaseResponse(request);
    expect(request.url.host, 'hub-1.relay.test');
    expect(request.followRedirects, isFalse,
        reason: 'Scoped device call $path');
    if (path == '/api/auth/support-session-token') {
      expect(request.headers['Authorization'], 'Bearer synthetic-support');
      return _jsonResponse({'token': 'synthetic-short-session'});
    }
    deviceCalls++;
    if (request.headers['Authorization'] == 'Bearer legacy-token') {
      legacyRequests++;
    }
    expect(request.headers['Authorization'], 'Bearer synthetic-short-session');
    if (path == '/api/diag/debug-bundle') {
      expect(request.followRedirects, isFalse);
      final body = jsonDecode((request as http.Request).body) as Map;
      expect(body['upload_url'], endsWith('?token=signed-upload-token'));
      uploads++;
      return _jsonResponse({
        'uploaded': true,
        'file_name': 'private_canary.tar.gz',
        'size_bytes': 400
      });
    }
    if (path == '/api/state') {
      expect(request.followRedirects, isFalse);
      return _jsonResponse(
          {'server_instance_id': liveHub, 'version': '1.2.3', 'nodes': []});
    }
    if (path == '/api/diag/logs') {
      return _jsonResponse({
        'sources': [
          {
            'id': 'cloudflared.log.private_canary',
            'bytes': 20,
            'modified_at': '2026-11-18T01:04:00-05:00'
          }
        ]
      });
    }
    if (path == '/api/diag/logs/cloudflared.log.private_canary/tail') {
      return _jsonResponse({
        'tail': {
          'lines': [
            {
              'line_number': 10,
              'text':
                  '2026-11-18T01:03:00-05:00 network unreachable https://device.test/?signed-upload=private_canary'
            },
            {
              'line_number': 11,
              'text':
                  '2026-11-18T06:03:59Z private_canary motion activity error: network unreachable'
            }
          ]
        }
      });
    }
    if (path == '/api/assistant/contract') {
      final operations = (jsonDecode(staffHubCatalogJson) as List)
          .cast<Map<String, dynamic>>();
      if (editContract != null) operations.forEach(editContract!);
      return _jsonResponse({
        'operations': [
          for (final op in operations.where((op) => [
                'read_profile_curve',
                'plan_profile_edit',
                'apply_profile_edit',
                'plan_hub_update',
                'apply_device_plan',
                'get_handoff',
                'plan_profile_bundle_reset',
                'apply_profile_bundle_reset',
                'get_topology_snapshot',
                'plan_motion_target',
                'apply_motion_target',
                'inspect_motion_walk',
                'plan_home_scene_edit',
                'apply_home_scene_edit',
                'audition_light',
                'set_room_color',
                'try_room_offset',
                'preview_room_scene_draft',
                'undo_room_trial',
                'adjust_room_brightness',
                'explain_room_output'
              ].contains(op['id'])))
            {
              ...op,
              'location': 'hub',
              'invocation_path': '/api/assistant/operations/${op['id']}',
              'description': 'private_canary',
              if (op['id'] == 'explain_room_output')
                'input_schema': {
                  'type': 'object',
                  'properties': {
                    'private_canary': {
                      'enum': ['private_canary']
                    }
                  },
                  'required': ['private_canary']
                }
            }
        ]
      });
    }
    final config = {
      'id': 'rhythm',
      'name': 'private_canary',
      'max_brightness': 80
    };
    if (path == '/api/config') return _jsonResponse(config);
    if (path.endsWith('/read_profile_curve')) {
      final args = jsonDecode((request as http.Request).body);
      return _jsonResponse({
        'config': config,
        'curve': {
          'hours': [8],
          'brightness': [args['profile']['max_brightness']],
          'kelvin': [3000]
        }
      });
    }
    if (path.endsWith('/plan_profile_edit')) {
      final args = jsonDecode((request as http.Request).body);
      return _jsonResponse({
        'server_instance_id': liveHub,
        'plan_id': 'native-plan',
        ...extraReview,
        'operation': 'apply_profile_edit',
        'potentially_affected_rooms': [
          {'name': 'private_canary'}
        ],
        'review': {
          'before': {...config, if (rowChanged) 'max_brightness': 70},
          'after': args['profile']
        },
        'apply_arguments': {
          'plan_id': 'native-plan',
          'server_instance_id': liveHub
        }
      });
    }
    if (path.endsWith('/apply_profile_edit')) {
      writes++;
      return _jsonResponse({
        'status': 'applied',
        'canonical_readback': {...config, 'max_brightness': 60}
      });
    }
    if (path.endsWith('/plan_hub_update')) {
      return _jsonResponse({
        'server_instance_id': liveHub,
        'plan_id': 'native-plan',
        'status': 'ready',
        'operation': 'apply_device_plan',
        'change': 'plan_hub_update',
        'before': {
          'current_version': '1.2.3',
          'latest_version': '1.2.4',
          'current_package_version': '1.2.3',
          'latest_package_version': '1.2.4',
          'current_image_version': null,
          'latest_image_version': null,
          'update_available': true,
          'reason': 'component_drift',
          'review_revision': 'private_canary'
        },
        'requested': {},
        'requires_confirmation': true,
        'expires_in_seconds': 300,
        'apply_arguments': {'plan_id': 'native-plan'}
      });
    }
    if (path.endsWith('/get_handoff')) {
      final step = jsonDecode((request as http.Request).body)['step'];
      return _jsonResponse({
        'status': 'handoff',
        'actor': step == 'ha_area' ? 'ha_administrator' : 'owner',
        'step': step,
        'instructions': 'private_canary',
        'resume_server_instance_id': liveHub
      });
    }
    if (path.endsWith('/plan_profile_bundle_reset')) {
      return _jsonResponse({
        'server_instance_id': liveHub,
        'plan_id': 'native-plan',
        'operation': 'apply_profile_bundle_reset',
        'requires_confirmation': true,
        'potentially_affected_rooms': [
          {'id': 'private_canary', 'name': 'Ada Home'}
        ],
        'pauses_adaptation': true,
        'review': {'before': 'private_canary'},
        'apply_arguments': {'plan_id': 'native-plan'}
      });
    }
    if (path.endsWith('/get_topology_snapshot')) {
      return _jsonResponse({
        'nodes': [
          {
            'id': 'private_canary',
            'kind': 'room',
            'name': 'Ada Home',
            'private_canary': 'private_canary'
          }
        ]
      });
    }
    if (path.endsWith('/audition_light') || path.endsWith('/undo_room_trial')) {
      final args = jsonDecode((request as http.Request).body);
      if (path.endsWith('/audition_light') && args.containsKey('trial_id')) {
        expect(args['trial_id'], 'private_canary_trial');
        expect(args['light_id'], 'private_canary_light');
      }
      return _jsonResponse(trialReceipt);
    }
    if (path.endsWith('/adjust_room_brightness')) {
      return http.Response(
          jsonEncode({
            'error': {
              'code': 'lighting_unavailable',
              'message': 'private_canary'
            }
          }),
          400);
    }
    if (path.endsWith('/inspect_motion_walk')) {
      return _jsonResponse({
        'status': 'walk_active',
        'stage': 'suppressed',
        'reason': 'external_room_authority',
        'next_check': 'private_canary',
        'detected_at_epoch_ms': 1234,
        'lights': [
          {
            'device_id': 'private_canary',
            'availability': 'unavailable',
            'resident_power_on': false
          }
        ]
      });
    }
    if (path.endsWith('/plan_home_scene_edit')) {
      return _jsonResponse({
        'server_instance_id': 'srv-test',
        'operation': 'apply_home_scene_edit',
        'requires_confirmation': true,
        'before': {},
        'affected_rooms': ['private_canary'],
        'apply_arguments': {'plan_id': 'native-plan'}
      });
    }
    if (path.endsWith('/apply_home_scene_edit')) {
      return _jsonResponse({
        'status': 'partially_applied',
        'physical_verification': 'not_observed',
        'dispatch': {
          'failed_target_count': 1,
          'targets': [
            {
              'target_id': 'private_canary',
              'applied': false,
              'unresolved_node_ids': ['private_canary']
            }
          ]
        },
        'vendor': 'private_canary'
      });
    }
    if (path.endsWith('/plan_motion_target')) {
      final args = jsonDecode((request as http.Request).body);
      expect(args['room_id'], anyOf('private_canary', 'room'));
      return _jsonResponse({
        'server_instance_id': 'srv-test',
        'operation': 'apply_motion_target',
        'status': 'ready',
        'plan_id': 'native-plan',
        'room_id': args['room_id'],
        'sensor_id': args['sensor_id'],
        'physical_room_id': null,
        'control_targets': [],
        'before_targets': [],
        'after_targets': ['private_canary'],
        'requires_confirmation': true,
        'correlation_id': args['correlation_id'],
        'topology_resource_sha256': 'private_canary',
        'integrations': ['hue'],
        ...extraReview,
        'apply_arguments': {
          'plan_id': 'native-plan',
          'server_instance_id': 'srv-test'
        }
      });
    }
    if (path.endsWith('/apply_motion_target')) {
      final args = jsonDecode((request as http.Request).body);
      expect(args, {
        'plan_id': 'native-plan',
        'server_instance_id': 'srv-test',
        'confirmed': true
      });
      writes++;
      return _jsonResponse(
          {'status': 'applied', 'canonical_readback_verified': true});
    }
    if (path.endsWith('/read_hub_status')) {
      return _jsonResponse({
        'server_version': '1.2.3',
        'status': 'private_canary',
        'secret': 'synthetic-support',
        'signed_url': 'https://device.test/?signed-upload'
      });
    }
    throw StateError('Unexpected ${request.method} $path');
  }
}

import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/services/home_agent_client.dart';
import 'package:rhythm_app/services/siri_request_log.dart';

void main() {
  final requests = <RequestOptions>[];
  late HomeAgentClient client;
  var status = 200;
  late Map<String, dynamic> response;

  setUp(() {
    requests.clear();
    status = 200;
    response = {
      'session': 'fixture-session',
      'inference_provider': 'openai',
      'room_lookup': true,
      'scene_drafts': true,
    };
    final http = Dio();
    http.interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
      requests.add(request);
      final reply =
          Response(requestOptions: request, statusCode: status, data: response);
      if (status == 200) {
        handler.resolve(reply);
      } else {
        handler.reject(DioException(
            requestOptions: request,
            response: reply,
            type: DioExceptionType.badResponse));
      }
    }));
    client = HomeAgentClient(Uri.https('fixture.invalid'), 'home', 'hub',
        () => 'fixture-token', () => true,
        transport: http);
  });
  tearDown(() => client.close());

  test('light choices require an explicit capability on every open', () async {
    response['light_choices'] = true;
    expect(await client.openSession(), isTrue);
    expect(client.supportsLightChoices, isTrue);
    response.remove('light_choices');
    expect(await client.openSession(), isTrue);
    expect(client.supportsLightChoices, isFalse);
  });

  test('only a voice client records outgoing text from the actual request',
      () async {
    final log = SiriRequestLog(() => true)..start();
    addTearDown(log.dispose);
    final trace = SiriRequestLog.received('  Set Kitchen to blue ',
        roomSelection: false)!;
    response['remote_mcp_chat'] = true;
    expect(await client.openSession(), isTrue);
    await client.call('turn', {
      'messages': [
        {'role': 'user', 'text': 'unrelated chat'}
      ]
    });
    expect(trace.outgoing, isEmpty);
    client.siriRequest = trace;
    const prompt = 'Set r_0123456789abcdef01234567 to blue';
    for (final lookup in [true, false]) {
      await client.call('turn', {
        'voice_request': true,
        'room_lookup': lookup,
        'messages': [
          {'role': 'assistant', 'text': 'unrelated reply'},
          {'role': 'user', 'text': prompt}
        ]
      });
      expect(requests.last.data['messages'].last['text'], trace.outgoing.last);
    }
    await client.call('status');
    await client.sendRemote('fixture-id', 'Set Kitchen to blue', null);
    expect(trace.outgoing, [prompt, prompt, requests.last.data['text']]);
    expect(trace.original, '  Set Kitchen to blue ');
    log.stop();
    await client.sendRemote('later', 'another request', null);
    expect(trace.outgoing, hasLength(3));
  });

  test('whole-home batch support is negotiated on each open', () async {
    response['whole_home_adjustments'] = true;
    response['timed_previews'] = true;
    expect(await client.openSession(), isTrue);
    expect(client.supportsWholeHomeAdjustments, isTrue);
    expect(client.supportsTimedPreviews, isTrue);
    response.remove('whole_home_adjustments');
    response.remove('timed_previews');
    expect(await client.openSession(), isTrue);
    expect(client.supportsWholeHomeAdjustments, isFalse);
    expect(client.supportsTimedPreviews, isFalse);
  });

  test('text and photos use the OpenAI protocol; progress survives a rollback',
      () async {
    expect(await client.openSession(), isTrue);
    expect(client.supportsSceneDrafts && client.supportsRoomLookup, isTrue);
    await client.call('turn', {'messages': []});
    await client.call('photo', {}, Uint8List.fromList([1]));
    status = 404;
    await expectLater(client.call('photo', {}, Uint8List.fromList([2])),
        throwsA(isA<DioException>()));
    status = 200;
    await client.call('status');
    expect(requests.map((r) => r.uri.path),
        ['/v2/open', '/v2/turn', '/v2/photo', '/v2/photo', '/v1/status']);
    expect(requests[2].data, isA<FormData>());
    expect(requests.last.headers['x-rhythm-session'], 'fixture-session');
  });

  test('capability-gated remote chat sends the photo with no hub context',
      () async {
    response['remote_mcp_chat'] = true;
    expect(await client.openSession(), isTrue);
    response = {
      'remote_available': true,
      'credential_id': 'id',
      'running': true,
    };
    final state = await client.sendRemote(
        'turn-id', 'Set a cloudy-day scene', Uint8List.fromList([1, 2, 3]));
    expect(state.running, isTrue);
    expect(state.credentialId, 'id');
    final upload = requests.last;
    expect(upload.uri.path, '/v3/photo');
    expect(upload.headers['x-rhythm-turn'], 'turn-id');
    expect(upload.headers, isNot(contains('x-rhythm-session')));
    final data = upload.data as FormData;
    expect(data.fields.single.key, 'turn');
    expect(data.fields.single.value,
        '{"id":"turn-id","text":"Set a cloudy-day scene"}');
    expect(data.files.single.key, 'photo');
  });

  test('old or mismatched providers cannot receive resident input', () async {
    expect(await client.openSession(), isTrue);
    response.remove('inference_provider');
    expect(await client.openSession(), isFalse);
    expect(client.session, isNull);
    expect(client.supportsSceneDrafts || client.supportsRoomLookup, isFalse);
    await expectLater(client.call('turn', {'messages': []}), throwsStateError);
    status = 404;
    expect(await client.openSession(), isFalse);
    await expectLater(
        client.call('photo', {}, Uint8List.fromList([1])), throwsStateError);
    expect(requests.map((r) => r.uri.path), everyElement('/v2/open'));
    status = 403;
    response = {'error': 'membership_required'};
    await expectLater(client.openSession(), throwsA(isA<DioException>()));
  });
}

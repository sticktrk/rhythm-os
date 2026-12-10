import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';

void main() {
  for (final change in ['remove_member', 'revoke_support']) {
    test('resident completes $change even when the target Box is offline',
        () async {
      final review = {
        'status': 'review',
        'change': change,
        'plan_id': 'p',
        'home_id': 'home'
      };
      final calls = <CustomerAction>[];
      final service = CustomerAssistantService((body) async {
        calls.add(body);
        return {
          ...review,
          'status': body.containsKey('operation')
              ? 'awaiting_device'
              : body.containsKey('device_claim')
                  ? 'claimed'
                  : 'applied'
        };
      }, () => true);
      final result = await service.confirmAccountChange(review);
      expect(result['status'], 'applied');
      expect(calls, [
        {
          'operation': 'apply_customer_plan',
          'arguments': {'plan_id': 'p', 'confirmed': true}
        },
        {'device_claim': 'p'},
        {'device_complete': 'p', 'outcome': 'acknowledged'},
      ]);
    });
  }

}

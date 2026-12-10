import '../backend/backend.dart';

typedef CustomerAction = Map<String, dynamic>;

bool _accountChange(CustomerAction action) =>
    action['change'] == 'remove_member' || action['change'] == 'revoke_support';

/// Account-bound transport. Only the claim/complete calls coordinate local
/// work. The owner key, signed LAN proof and diagnostic bytes stay with the
/// services that already handle them.
class CustomerAssistantService {
  CustomerAssistantService(this.post, this.isCurrentAccount,
      {this.accountChanges = const Stream.empty()});

  static CustomerAssistantService? signedIn() {
    if (!BackendProvider.isInitialized) return null;
    final auth = BackendProvider.instance.auth;
    if (auth is! SupabaseAuthBackend || !auth.isSignedIn || auth.isAnonymous) {
      return null;
    }
    final account = auth.currentUserId;
    if (account == null) return null;
    return CustomerAssistantService((body) async {
      final result =
          await auth.client.functions.invoke('customer-assistant', body: body);
      if (result.status != 200 || result.data is! Map) {
        throw StateError('Customer operation unavailable');
      }
      return CustomerAction.from(result.data as Map);
    }, () => auth.currentUserId == account && !auth.isAnonymous,
        accountChanges: auth.authStateChanges.map<void>((_) {}));
  }

  final Stream<void> accountChanges;
  final Future<CustomerAction> Function(CustomerAction) post;
  final bool Function() isCurrentAccount;

  Future<CustomerAction> _request(CustomerAction body) async {
    if (!isCurrentAccount()) throw StateError('Account changed');
    final response = await post(body);
    if (!isCurrentAccount() || response.containsKey('error')) {
      throw StateError('The account request could not be verified');
    }
    return response;
  }

  Future<CustomerAction> call(String operation,
          [CustomerAction arguments = const {}]) =>
      _request({'operation': operation, 'arguments': arguments});

  static const _reviewFields = [
    'plan_id',
    'change',
    'home_id',
    'hub_id',
    'member_id',
    'server_instance_id',
    'report_summary',
    'include_bundle'
  ];

  /// A single-use lease prevents two phones or a stale conversation from
  /// executing a reviewed action twice, even after a lost response.
  Future<CustomerAction> confirmAccountChange(CustomerAction review) async {
    if (!_accountChange(review)) throw StateError('Unsupported account change');
    final id = review['plan_id'];
    if (id is! String ||
        id.isEmpty ||
        !{'review', 'awaiting_device'}.contains(review['status'])) {
      throw StateError('Request a fresh review');
    }
    final result = review['status'] == 'review'
        ? await call('apply_customer_plan', {'plan_id': id, 'confirmed': true})
        : review;
    if (result['status'] != 'awaiting_device') return result;
    if (!_reviewFields.every((key) => result[key] == review[key])) {
      throw StateError('Device handoff changed');
    }
    final claim = await _request({'device_claim': id});
    final acknowledged = claim['status'] == 'claimed' &&
        _reviewFields.every((key) => claim[key] == review[key]);
    // A lost completion receipt is ambiguous even when the device succeeded.
    // Do not send it from a new account or repeat the claimed action.
    try {
      final receipt = await _request({
        'device_complete': id,
        'outcome': acknowledged ? 'acknowledged' : 'uncertain'
      });
      if (acknowledged &&
          receipt['plan_id'] == id &&
          receipt['status'] == 'applied') {
        return {...receipt, 'change': review['change']};
      }
    } catch (_) {
      // The claim might have completed before the response was lost.
    }
    return {'status': 'uncertain', 'change': review['change'], 'plan_id': id};
  }
}

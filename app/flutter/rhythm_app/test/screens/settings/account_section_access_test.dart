import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:rhythm_app/backend/auth/auth_user.dart';
import 'package:rhythm_app/models/plan_tier.dart';
import 'package:rhythm_app/providers/home_provider.dart';
import 'package:rhythm_app/providers/subscription_provider.dart';
import 'package:rhythm_app/screens/settings/sections/account_section.dart';
import 'package:rhythm_app/services/customer_assistant_service.dart';
import 'package:rhythm_core/rhythm_core.dart';

class _Homes extends HomeProvider {
  _Homes(this._home);
  final Home _home;
  @override
  Home? get currentHome => _home;
}

class _Plan extends ChangeNotifier implements SubscriptionProvider {
  @override
  PlanTier get tier => PlanTier.basic;
  @override
  bool get isPro => false;
  @override
  bool has(Entitlement e) => tier.grants(e) && !e.isComingSoon;
  @override
  bool isEligibleFor(Entitlement e) => tier.grants(e);
  @override
  bool get isDemoOverrideActive => false;
  @override
  PlanTier? get demoOverride => null;
  @override
  Future<void> setDemoOverride(PlanTier? tier) async {}
  @override
  Future<void> changePlan(PlanTier tier) async {}
  @override
  Future<void> refresh() async {}
}

void main() {
  const guidance = 'Review the removed phone’s credential on each listed hub.';
  final home = Home.create(id: 'home-1', name: 'Home', ownerId: 'owner');

  Future<List<CustomerAction>> pump(WidgetTester t) async {
    final calls = <CustomerAction>[];
    const review = {
      'status': 'review',
      'plan_id': 'plan-1',
      'change': 'remove_member',
      'home_id': 'home-1',
      'member_id': 'member-1'
    };
    final service = CustomerAssistantService((body) async {
      calls.add(body);
      return switch (body) {
        {'operation': 'list_home_members'} => {
            'members': [
              {'member_id': 'owner', 'role': 'owner', 'is_self': true},
              {'member_id': 'member-1', 'display_name': 'Sam', 'role': 'member'}
            ]
          },
        {'operation': 'plan_customer_change'} => review,
        {'operation': 'apply_customer_plan'} => {
            ...review,
            'status': 'awaiting_device'
          },
        {'device_claim': _} => {...review, 'status': 'claimed'},
        _ => {
            ...review,
            'status': 'applied',
            'next_step': {
              'actor': 'home_owner',
              'surface': 'hub_device_credentials',
              'hub_ids': <String>[],
              'instructions': guidance
            }
          },
      };
    }, () => true);
    await t.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<HomeProvider>.value(value: _Homes(home)),
          ChangeNotifierProvider<SubscriptionProvider>.value(value: _Plan()),
        ],
        child: MaterialApp(
            home: Scaffold(
                body: AccountSection(
                    user: const AuthUser(id: 'owner', isAnonymous: false),
                    assistant: () => service)))));
    await t.tap(find.text('Remove household member'));
    await t.pumpAndSettle();
    expect(find.text('Sam'), findsOneWidget);
    expect(find.text('owner'), findsNothing);
    await t.tap(find.text('Sam'));
    await t.pumpAndSettle();
    expect(find.text('Remove Sam from Home?'), findsOneWidget);
    return calls;
  }

  testWidgets('removing a member shows the hub credential follow-up',
      (t) async {
    final calls = await pump(t);
    await t.tap(find.text('Remove'));
    await t.pumpAndSettle();
    expect(calls.last, {'device_complete': 'plan-1', 'outcome': 'acknowledged'});
    expect(find.text('Member removed.'), findsOneWidget);
    expect(find.text(guidance), findsOneWidget);
  });

  testWidgets('cancelling the confirmation applies nothing', (t) async {
    final calls = await pump(t);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(calls.map((c) => c['operation']),
        ['list_home_members', 'plan_customer_change']);
  });

  testWidgets('support revoke is for any member, removal for the owner',
      (t) async {
    final shared = home.copyWith(memberIds: ['owner', 'member-1']);
    Future<void> show(String id) => t.pumpWidget(MultiProvider(
            providers: [
              ChangeNotifierProvider<HomeProvider>.value(value: _Homes(shared)),
              ChangeNotifierProvider<SubscriptionProvider>.value(
                  value: _Plan()),
            ],
            child: MaterialApp(
                home: Scaffold(
                    body: AccountSection(
                        user: AuthUser(id: id, isAnonymous: false),
                        assistant: () => null)))));
    await show('member-1');
    expect(find.text('Revoke support access'), findsOneWidget);
    expect(find.text('Remove household member'), findsNothing);
    await show('owner');
    expect(find.text('Revoke support access'), findsOneWidget);
    expect(find.text('Remove household member'), findsOneWidget);
    await show('stranger');
    expect(find.text('Revoke support access'), findsNothing);
    expect(find.text('Remove household member'), findsNothing);
  });
}

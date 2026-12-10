import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import '../../../config/feature_flags.dart';
import '../../../providers/home_provider.dart';
import '../../../services/customer_assistant_service.dart';
import '../../../models/plan_tier.dart';
import '../../../providers/subscription_provider.dart';
import '../../../widgets/plan_tier_modal.dart';
import '../../../widgets/solar_orbit.dart'; // For CelestialColors
import '../../../widgets/settings_row.dart';
import '../../../backend/auth/auth_user.dart';
import '../dialogs/sign_in_modal.dart';

/// Account section showing sign-in card or profile info.
class AccountSection extends StatelessWidget {
  final AuthUser? user;
  final CustomerAssistantService? Function() assistant;

  const AccountSection(
      {super.key,
      this.user,
      this.assistant = CustomerAssistantService.signedIn});

  @override
  Widget build(BuildContext context) {
    final subscription = context.watch<SubscriptionProvider>();
    final isSignedIn = user != null && !user!.isAnonymous;
    final isAnonymous = user != null && user!.isAnonymous;
    final home = isSignedIn ? context.watch<HomeProvider?>()?.currentHome : null;
    final owner = home != null && home.ownerId == user!.id;
    // Any member can end a support grant; only the owner removes members.
    final member = owner || (home?.memberIds.contains(user!.id) ?? false);
    final rows = <Widget>[
      if (owner)
        SettingsRow(
            icon: Icons.person_remove_outlined,
            label: 'Remove household member',
            onTap: () =>
                _manageAccess(context, home.id, home.name, member: true)),
      if (member)
        SettingsRow(
            icon: Icons.key_off_outlined,
            label: 'Revoke support access',
            onTap: () =>
                _manageAccess(context, home!.id, home.name, member: false)),
      // Profile (email) is shown inside App Settings, not here — top-of-Settings
      // only surfaces a sign-in call to action while signed out.
      if (FeatureFlags.auxSignIn && !isSignedIn)
        if (isAnonymous)
          SettingsRow(
            icon: Icons.person_add_outlined,
            iconColor: const Color(0xFFFFC107),
            label: 'Create Account',
            value: 'Sync layout & backup',
            onTap: () => SignInModal.show(context),
          )
        else
          SettingsRow(
            icon: Icons.cloud_outlined,
            iconColor: CelestialColors.accentBlue,
            label: 'Sign In',
            value: 'Sync layout & backup',
            onTap: () => SignInModal.show(context),
          ),
      if (FeatureFlags.entitlementsEnabled)
        SettingsRow(
          icon: Icons.workspace_premium_outlined,
          iconColor: subscription.isPro
              ? const Color(0xFFFFC107)
              : const Color(0xFF90A4AE),
          label: 'Plan',
          trailing: _PlanPill(tier: subscription.tier),
          onTap: () => PlanTierModal.show(context),
        ),
    ];

    if (rows.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSectionHeader(
          title:
              FeatureFlags.entitlementsEnabled ? 'Account & Plan' : 'Account',
          icon: Icons.account_circle_outlined,
          subtitle: isSignedIn
              ? 'Your account and cloud sync.'
              : 'Sign in to sync your setup across devices.',
        ),
        SettingsGroup(children: rows),
      ],
    );
  }

  Future<void> _manageAccess(
      BuildContext context, String homeId, String homeName,
      {required bool member}) async {
    final service = assistant();
    if (service == null) return;
    bool current() =>
        context.mounted &&
        service.isCurrentAccount() &&
        context.read<HomeProvider>().currentHome?.id == homeId;
    final title = member ? 'Remove household member' : 'Revoke support access';
    String result;
    String? credentials;
    try {
      final list = await service.call(
          member ? 'list_home_members' : 'list_home_hubs', {'home_id': homeId});
      if (!context.mounted || !current()) return;
      final items = (list[member ? 'members' : 'hubs'] as List)
          .whereType<Map>()
          .where(
              (e) => !member || (e['is_self'] != true && e['role'] != 'owner'));
      final key = member ? 'member_id' : 'hub_id';
      String name(Map row) => (row['display_name'] ?? row[key]).toString();
      final row = await showDialog<Map>(
          context: context,
          builder: (ctx) =>
              SimpleDialog(title: Text('$title · $homeName'), children: [
                if (items.isEmpty)
                  const Padding(
                      padding: EdgeInsets.all(16),
                      child: Text('No eligible entries.')),
                for (final entry in items)
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(ctx, entry),
                      child: Text(name(entry))),
                SimpleDialogOption(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('Cancel')),
              ]));
      if (row == null || !current()) return;
      final args = {
        'change': member ? 'remove_member' : 'revoke_support',
        'home_id': homeId,
        key: row[key]
      };
      final review = await service.call('plan_customer_change', args);
      if (!context.mounted || !current()) return;
      if (review['status'] != 'review' ||
          args.keys.any((k) => review[k] != args[k])) {
        throw StateError('Stale review');
      }
      final approve = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                  title: Text(title),
                  content: Text(member
                      ? 'Remove ${name(row)} from $homeName?'
                      : 'End support access to ${name(row)} in $homeName?'),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('Cancel')),
                    FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: Text(member ? 'Remove' : 'Revoke'))
                  ]));
      if (approve != true || !current()) return;
      final receipt = await service.confirmAccountChange(review);
      result = receipt['status'] == 'applied'
          ? (member ? 'Member removed.' : 'Support access revoked.')
          : 'Check the current access before trying again.';
      // A removed member's phone can still hold a hub credential.
      if (receipt['next_step'] case {'instructions': final String steps}
          when receipt['status'] == 'applied') {
        credentials = steps;
      }
    } catch (_) {
      result = 'The account service could not verify this change.';
    }
    if (!context.mounted || !current()) return;
    if (credentials != null) {
      await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
                  title: Text(result),
                  content: Text(credentials!),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('OK'))
                  ]));
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(result)));
    }
  }
}

class _PlanPill extends StatelessWidget {
  const _PlanPill({required this.tier});

  final PlanTier tier;

  @override
  Widget build(BuildContext context) {
    final color = tier.isPaid
        ? const Color(0xFFFFC107)
        : CelestialColors.textSecondary.withValues(alpha: 0.7);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: tier.isPaid ? 0.18 : 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(
        tier.displayName,
        style: TextStyle(
          color: color,
          fontSize: 13,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.1,
        ),
      ),
    );
  }
}

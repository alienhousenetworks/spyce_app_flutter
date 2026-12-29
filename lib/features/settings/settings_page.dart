import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../core/theme/spyce_colors.dart';
import '../../data/repositories/api_repositories.dart';
import '../auth/auth_controller.dart';
import '../../shared/widgets/delete_account_flow.dart';


class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  String version = '';
  bool? identityVerified;
  bool isPaused = false;
  bool _pauseSaving = false;

  @override
  void initState() {
    super.initState();
    PackageInfo.fromPlatform().then((info) {
      if (mounted) {
        setState(() => version = '${info.version}+${info.buildNumber}');
      }
    });
    _loadVerification();
    _loadPauseState();
  }

  Future<void> _loadPauseState() async {
    try {
      final me = await ref.read(profileRepositoryProvider).getMyProfile();
      if (!mounted) return;
      setState(() => isPaused = me.isPaused);
    } catch (_) {}
  }

  Future<void> _togglePauseProfile(bool next) async {
    if (_pauseSaving) return;
    if (next) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Pause Profile?'),
          content: const Text(
            'Your profile will be hidden from Discover and chat messaging will be paused until you unpause. Your existing matches are kept.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Pause', style: TextStyle(color: SpyceColors.pink)),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() {
      _pauseSaving = true;
      isPaused = next;
    });
    try {
      await ref.read(profileRepositoryProvider).updateMyProfile({
        'is_paused': next,
      });
    } catch (_) {
      if (mounted) setState(() => isPaused = !next);
    } finally {
      if (mounted) setState(() => _pauseSaving = false);
    }
  }

  Future<void> _loadVerification() async {
    try {
      final cfg = await ref.read(verificationRepositoryProvider).getConfig();
      if (!mounted) return;
      setState(() => identityVerified = cfg.verified);
    } catch (_) {}
  }

  Future<void> _logout() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Log out?'),
        content: const Text('You will need to sign back in to continue.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              'Log out',
              style: TextStyle(color: SpyceColors.pink),
            ),
          ),
        ],
      ),
    );
    if (ok == true) {
      await ref.read(authControllerProvider.notifier).logout();
      if (!mounted) return;
      context.go('/auth');
    }
  }

  @override
  Widget build(BuildContext context) {
    final user = ref.watch(authControllerProvider).user;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new, size: 18),
          onPressed: () => context.pop(),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          _section('Account', [
            _tile(
              icon: Icons.person_outline,
              title: user?.email ?? 'Signed in',
              subtitle: user?.username != null ? '@${user!.username}' : null,
            ),
            _divider(),
            _tile(
              icon: Icons.verified_user_outlined,
              title: 'Identity verification',
              subtitle: identityVerified == true
                  ? 'Verified'
                  : identityVerified == false
                      ? 'Required for Discover'
                      : 'Check status',
              onTap: () => context.push('/app/settings/verification'),
            ),
          ]),
          const SizedBox(height: 20),
          _section('Preferences', [
            _tile(
              icon: Icons.notifications_outlined,
              title: 'Notifications',
              onTap: () => context.push('/app/settings/notifications'),
            ),
            _divider(),
            _tile(
              icon: Icons.shield_outlined,
              title: 'Safety & blocks',
              subtitle: 'Blocked people, report & unblock',
              onTap: () => context.push('/app/settings/safety'),
            ),
            _divider(),
            _tile(
              icon: Icons.workspace_premium_outlined,
              title: 'Premium',
              onTap: () => context.push('/app/premium'),
            ),
          ]),
          const SizedBox(height: 20),
          _section('Legal', [
            _tile(
              icon: Icons.privacy_tip_outlined,
              title: 'Privacy Policy',
              onTap: () => context.push('/app/settings/legal/privacy'),
            ),
            _divider(),
            _tile(
              icon: Icons.gavel_outlined,
              title: 'Terms of Service',
              onTap: () => context.push('/app/settings/legal/terms'),
            ),
            _divider(),
            _tile(
              icon: Icons.menu_book_outlined,
              title: 'Community Guidelines',
              onTap: () => context.push('/app/settings/legal/community'),
            ),
            _divider(),
            _tile(
              icon: Icons.fact_check_outlined,
              title: 'Privacy consent (DPDP)',
              subtitle: 'Matchmaking, location, sensitive data',
              onTap: () => context.push('/app/settings/consent'),
            ),
          ]),
          const SizedBox(height: 20),
          _section('Account Control', [
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              secondary: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: SpyceColors.flameDim,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(
                  Icons.pause_circle_outline,
                  color: SpyceColors.flameSoft,
                  size: 20,
                ),
              ),
              title: Text(
                'Pause Profile',
                style: GoogleFonts.dmSans(
                  color: SpyceColors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                isPaused
                    ? 'Paused — hidden from Discover & chats paused'
                    : 'Free · Take a break without losing matches',
                style: GoogleFonts.dmSans(
                  color: SpyceColors.dark200,
                  fontSize: 12,
                ),
              ),
              value: isPaused,
              activeTrackColor: SpyceColors.flame,
              onChanged: _pauseSaving ? null : _togglePauseProfile,
            ),
          ]),
          const SizedBox(height: 28),
          OutlinedButton.icon(
            onPressed: _logout,
            icon: const Icon(Icons.logout_rounded, color: Colors.white70),
            label: Text(
              'Sign out',
              style: GoogleFonts.dmSans(
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
            style: OutlinedButton.styleFrom(
              side: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
              minimumSize: const Size(double.infinity, 52),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: () => startDeleteAccountFlow(context, ref),
            icon: const Icon(Icons.delete_forever, color: SpyceColors.pink),
            label: const Text(
              'Delete Account',
              style: TextStyle(color: SpyceColors.pink, fontWeight: FontWeight.bold),
            ),
            style: OutlinedButton.styleFrom(
              side: BorderSide(color: SpyceColors.pink.withValues(alpha: 0.5)),
              minimumSize: const Size(double.infinity, 50),
            ),
          ),
          if (version.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text(
              'SPYCE $version',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: SpyceColors.dark300,
                fontSize: 12,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Text(
            title.toUpperCase(),
            style: GoogleFonts.syne(
              fontWeight: FontWeight.w700,
              fontSize: 12,
              letterSpacing: 1.1,
              color: SpyceColors.dark100,
            ),
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: SpyceColors.dark800,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.18),
              width: 1.0,
            ),
            boxShadow: [
              BoxShadow(
                color: SpyceColors.flame.withValues(alpha: 0.26),
                blurRadius: 16,
                spreadRadius: 1,
              ),
            ],
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(20),
            clipBehavior: Clip.antiAlias,
            child: Theme(
              data: Theme.of(context).copyWith(
                splashFactory: NoSplash.splashFactory,
                highlightColor: Colors.transparent,
                splashColor: Colors.transparent,
              ),
              child: Column(children: children),
            ),
          ),
        ),
      ],
    );
  }

  Widget _divider() {
    return const Divider(height: 1, indent: 52, endIndent: 12);
  }

  Widget _tile({
    required IconData icon,
    required String title,
    String? subtitle,
    VoidCallback? onTap,
  }) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: SpyceColors.flameDim,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Icon(icon, color: SpyceColors.flameSoft, size: 20),
      ),
      title: Text(
        title,
        style: GoogleFonts.dmSans(
          color: SpyceColors.white,
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: subtitle != null
          ? Text(
              subtitle,
              style: const TextStyle(color: SpyceColors.dark200, fontSize: 12),
            )
          : null,
      trailing: onTap != null
          ? const Icon(Icons.chevron_right_rounded, color: SpyceColors.dark300)
          : null,
      onTap: onTap,
    );
  }
}

import 'dart:async';

import 'package:dostr_flutter/dostr_flutter.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'l10n/app_localizations_context.dart';
import 'login_popup.dart';
import 'main.dart';
import 'version.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  StreamSubscription<NostrSigner?>? _authSub;

  @override
  void initState() {
    super.initState();
    _authSub = accounts.authStateChanges.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _authSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final loggedPubkey = accounts.loggedPubkey;

    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                l10n.appBarTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Text(' '),
            Text(
              appVersion,
              style: Theme.of(context).appBarTheme.titleTextStyle,
            ),
          ],
        ),
        actions: [
          NLocaleSwitcher(
            currentLocale: localeNotifier.value,
            onLocaleChanged: (locale) => localeNotifier.value = locale,
          ),
          const SizedBox(width: 4),
          Builder(
            builder: (context) {
              final profileIcon = loggedPubkey == null
                  ? CircleAvatar(
                      radius: 14,
                      backgroundColor: Theme.of(
                        context,
                      ).colorScheme.surfaceContainerHighest,
                      child: Icon(
                        Icons.person_outline,
                        size: 16,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    )
                  : NPicture(
                      dostrFlutter: dostrFlutter,
                      circleAvatarRadius: 14,
                    );
              return IconButton(
                tooltip: l10n.profileTooltip,
                onPressed: () {
                  if (loggedPubkey != null) {
                    context.push('/profile');
                    return;
                  }
                  showNLoginPopup(
                    context: context,
                    dostrFlutter: dostrFlutter,
                    onLoggedIn: () {},
                  );
                },
                icon: profileIcon,
              );
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (loggedPubkey != null) ...[
            NUserProfile(
              key: ValueKey(loggedPubkey),
              dostrFlutter: dostrFlutter,
              onLogout: () => setState(() {}),
            ),
            const SizedBox(height: 16),
          ] else ...[
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      l10n.profileNoAccount,
                      style: Theme.of(context).textTheme.bodyMedium,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () => showNLoginPopup(
                        context: context,
                        dostrFlutter: dostrFlutter,
                        onLoggedIn: () {},
                      ),
                      icon: const Icon(Icons.login),
                      label: Text(l10n.logIn),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
          ],
          _NavCard(
            icon: Icons.manage_accounts,
            title: l10n.tabAccounts,
            onTap: () => context.push('/accounts'),
          ),
          const SizedBox(height: 8),
          _NavCard(
            icon: Icons.person,
            title: l10n.tabProfile,
            onTap: () => context.push('/profile'),
          ),
          const SizedBox(height: 8),
          _NavCard(
            icon: Icons.hub,
            title: l10n.tabRelays,
            onTap: () => context.push('/relays'),
          ),
          const SizedBox(height: 8),
          _NavCard(
            icon: Icons.cloud_upload,
            title: l10n.tabBlossom,
            onTap: () => context.push('/blossom'),
          ),
          const SizedBox(height: 8),
          _NavCard(
            icon: Icons.widgets,
            title: l10n.tabWidgets,
            onTap: () => context.push('/widgets'),
          ),
          const SizedBox(height: 8),
          _NavCard(
            icon: Icons.enhanced_encryption,
            title: 'NIP-49',
            onTap: () => context.push('/nip49'),
          ),
          const SizedBox(height: 8),
          _NavCard(
            icon: Icons.bolt,
            title: 'NIP-57 Zaps',
            onTap: () => context.push('/nip57'),
          ),
          const SizedBox(height: 8),
          _NavCard(
            icon: Icons.sync,
            title: 'NIP-77 Sync',
            onTap: () => context.push('/nip77'),
          ),
        ],
      ),
    );
  }
}

class _NavCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final VoidCallback onTap;

  const _NavCard({
    required this.icon,
    required this.title,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: Icon(icon),
        title: Text(title),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      ),
    );
  }
}

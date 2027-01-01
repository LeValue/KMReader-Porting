import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../core/content_locks.dart';
import '../core/models.dart';
import '../core/repository.dart';
import '../features/settings/settings_style.dart';
import '../features/settings/komga_accounts_page.dart';
import 'common.dart';
import 'device_lock_gate.dart';
import 'strings.dart';

String catalogTitle(
  BuildContext context,
  Repository repository,
  CatalogItem item,
) {
  final style = repository.locks.appearance(item);
  return style != null && (style.maskTitle || style.hide)
      ? tr(context, 'Locked content')
      : item.title;
}

Widget lockedCover(Widget image, LockAppearance? style) {
  if (style == null) return image;
  return ClipRect(
    child: Stack(
      alignment: Alignment.center,
      fit: StackFit.passthrough,
      children: [
        if (style.blur)
          ImageFiltered(
            imageFilter: ui.ImageFilter.blur(
              sigmaX: 12,
              sigmaY: 12,
              tileMode: TileMode.clamp,
            ),
            child: image,
          )
        else
          image,
        const Positioned.fill(
          child: Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.black54,
                shape: BoxShape.circle,
              ),
              child: Padding(
                padding: EdgeInsets.all(7),
                child: Icon(Icons.lock_outline, color: Colors.white, size: 18),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

Future<bool> _authenticate(BuildContext context, Repository repository) async {
  final lock = context.findAncestorWidgetOfExactType<DeviceLockGate>()?.lock;
  if (lock == null || lock.locked || lock.busy) return false;
  final ok = await lock.verifyAccess(
    tr(context, 'Authenticate to access protected content'),
  );
  if (!context.mounted || repository.closed || lock.locked) return false;
  if (!ok && lock.error != null) showError(context, lock.error!);
  return ok;
}

Future<void> manageKomgaAccounts(
  BuildContext context,
  Repository repository,
) async {
  // The account editor includes library names even for hidden local items.
  if (repository.locks.rules.isNotEmpty &&
      !await _authenticate(context, repository)) {
    return;
  }
  if (!context.mounted || repository.closed) return;
  await repository.store.contentPrivacy.privateDialog(() async {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => KomgaAccountsPage(repository: repository),
      ),
    );
  });
}

Future<bool> unlockItem(
  BuildContext context,
  Repository repository,
  CatalogItem item,
) async {
  if (repository.locks.accessible(item)) return true;
  if (!await _authenticate(context, repository)) return false;
  repository.locks.grant(item);
  return true;
}

/// Also guards routes already in the navigation stack when their rule changes.
class ContentGate extends StatelessWidget {
  const ContentGate({
    super.key,
    required this.repository,
    required this.item,
    required this.child,
  });
  final Repository repository;
  final CatalogItem item;
  final Widget child;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: repository.store.contentPrivacy,
    builder: (context, _) => repository.locks.accessible(item)
        ? child
        : Scaffold(
            appBar: AppBar(title: Text(tr(context, 'Locked content'))),
            body: Center(
              child: FilledButton.icon(
                onPressed: () => unlockItem(context, repository, item),
                icon: const Icon(Icons.lock_open),
                label: Text(tr(context, 'Unlock')),
              ),
            ),
          ),
  );
}

String _target(String kind) => switch (kind) {
  'books' => 'Book',
  'series' => 'Series',
  _ => 'Library',
};

class ContentLockButton extends StatelessWidget {
  const ContentLockButton({
    super.key,
    required this.repository,
    required this.item,
  });
  final Repository repository;
  final CatalogItem item;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: repository.store.contentPrivacy,
    builder: (context, _) {
      final existing = repository.locks.direct(item) != null;
      return IconButton(
        tooltip: tr(context, existing ? 'Edit content lock' : 'Lock content'),
        icon: Icon(existing ? Icons.lock_outline : Icons.lock_open_outlined),
        onPressed: () => editContentLock(context, repository, item),
      );
    },
  );
}

Future<void> editContentLock(
  BuildContext context,
  Repository repository,
  CatalogItem? item,
) async {
  if (!await _authenticate(context, repository) || !context.mounted) return;
  await repository.store.contentPrivacy.privateDialog(
    () => _editor(context, repository, item),
  );
}

Future<void> _editor(
  BuildContext context,
  Repository repository,
  CatalogItem? item,
) async {
  final locks = repository.locks;
  final rule = item == null ? null : locks.direct(item);
  var inherit = item != null && rule?.appearance == null;
  final inherited = item == null
      ? locks.privacy.defaults
      : locks.inherited(item);
  final initial = rule?.appearance ?? inherited;
  var blur = initial.blur, mask = initial.maskTitle, hide = initial.hide;
  final action = await showDialog<String>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (dialog, update) => AlertDialog(
        title: Text(
          tr(
            dialog,
            item == null
                ? 'Default visibility'
                : rule == null
                ? 'Lock content'
                : 'Edit content lock',
          ),
        ),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (item != null) ...[
                Text(
                  item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(dialog).textTheme.titleSmall,
                ),
                if (item.kind != 'books')
                  Text(tr(dialog, 'Also protects all books inside.')),
                if (repository.profile.admin &&
                    repository.profile.source == 'komga' &&
                    (item.kind == 'libraries' ||
                        item.kind == 'series' ||
                        item.kind == 'books' &&
                            item.book.seriesId.isNotEmpty)) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.admin_panel_settings_outlined),
                    title: Text(tr(dialog, 'Server protection')),
                    subtitle: Text(
                      tr(
                        dialog,
                        item.kind == 'books'
                            ? 'Entire series on all clients'
                            : 'All clients',
                      ),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: repository.offline
                        ? null
                        : () => Navigator.pop(dialog, 'server'),
                  ),
                  const Divider(),
                  Text(
                    tr(dialog, 'On this device'),
                    style: Theme.of(dialog).textTheme.titleSmall,
                  ),
                ],
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: Text(tr(dialog, 'Default')),
                  value: inherit,
                  onChanged: (value) => update(() => inherit = value),
                ),
                const Divider(),
              ],
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(tr(dialog, 'Hide from catalogs')),
                value: inherit ? inherited.hide : hide,
                onChanged: inherit
                    ? null
                    : (value) => update(() => hide = value),
              ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(tr(dialog, 'Blur cover')),
                value: inherit ? inherited.blur : blur,
                onChanged: inherit || hide
                    ? null
                    : (value) => update(() => blur = value),
              ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(tr(dialog, 'Hide title')),
                value: inherit ? inherited.maskTitle : mask,
                onChanged: inherit || hide
                    ? null
                    : (value) => update(() => mask = value),
              ),
              if (!inherit && !hide && !blur && !mask)
                Text(
                  tr(dialog, 'Lock only'),
                  style: Theme.of(dialog).textTheme.bodySmall,
                ),
              if (rule != null)
                Center(
                  child: TextButton.icon(
                    onPressed: () => Navigator.pop(dialog, 'remove'),
                    icon: const Icon(Icons.lock_open),
                    label: Text(tr(dialog, 'Remove lock')),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: Text(tr(dialog, 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, 'save'),
            child: Text(tr(dialog, 'Save')),
          ),
        ],
      ),
    ),
  );
  if (action == null || repository.closed) return;
  if (action == 'server') {
    if (!context.mounted || item == null) return;
    await editServerProtection(context, repository, item);
    return;
  }
  final appearance = LockAppearance(blur: blur, maskTitle: mask, hide: hide);
  if (item == null) {
    locks.privacy.setDefaults(appearance);
  } else if (action == 'remove') {
    locks.remove(item);
  } else {
    locks.save(item, inherit ? null : appearance);
  }
}

Future<void> _manage(BuildContext context, Repository repository) async {
  if (!await _authenticate(context, repository) || !context.mounted) return;
  final locks = repository.locks;
  await locks.privacy.privateDialog(() async {
    await showDialog<void>(
      context: context,
      builder: (dialog) => ListenableBuilder(
        listenable: locks.privacy,
        builder: (dialog, _) {
          final rules = locks.rules.toList();
          return AlertDialog(
            title: Text(tr(dialog, 'Protected content')),
            content: SizedBox(
              width: 440,
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: rules.length,
                itemBuilder: (_, index) {
                  final item = rules[index].item;
                  final open = locks.accessible(item);
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(open ? Icons.lock_open : Icons.lock_outline),
                    title: Text(
                      item.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${tr(dialog, _target(item.kind))} · ${tr(dialog, open ? 'Lock again' : 'Unlock')}',
                    ),
                    onTap: () {
                      if (open) {
                        locks.relock(item);
                      } else {
                        locks.grant(item);
                      }
                    },
                    trailing: IconButton(
                      tooltip: tr(dialog, 'Edit content lock'),
                      icon: const Icon(Icons.tune),
                      onPressed: () => _editor(dialog, repository, item),
                    ),
                  );
                },
              ),
            ),
            actions: [
              if (rules.isNotEmpty)
                TextButton(
                  onPressed: () {
                    locks.grantAll();
                    Navigator.pop(dialog);
                  },
                  child: Text(tr(dialog, 'Unlock all')),
                ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog),
                child: Text(tr(dialog, 'Done')),
              ),
            ],
          );
        },
      ),
    );
  });
}

class ContentLockSettings extends StatelessWidget {
  const ContentLockSettings({super.key, required this.repository, this.local});
  final Repository repository;
  final Repository? local;
  @override
  Widget build(BuildContext context) => SettingsScaffold(
    title: 'Protected content',
    body: SafeArea(
      child: ListenableBuilder(
        listenable: repository.store.contentPrivacy,
        builder: (context, _) {
          final defaults = repository.locks.privacy.defaults;
          final labels = [
            if (defaults.hide)
              'Hide from catalogs'
            else ...[
              if (defaults.blur) 'Blur cover',
              if (defaults.maskTitle) 'Hide title',
              if (!defaults.maskTitle && !defaults.blur) 'Lock only',
            ],
          ];
          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.visibility_outlined),
                      title: Text(tr(context, 'Default visibility')),
                      subtitle: Text(
                        labels.map((label) => tr(context, label)).join(' · '),
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => editContentLock(context, repository, null),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: Text(
                      tr(
                        context,
                        'Open a book, series or library and tap the lock. More specific visibility settings take priority.',
                      ),
                    ),
                  ),
                  for (final repo in [repository, ?local])
                    Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: ListTile(
                        leading: const Icon(Icons.lock_outline),
                        title: Text(tr(context, repo.profile.name)),
                        subtitle: Text(
                          tr(
                            context,
                            repo.locks.rules.isEmpty
                                ? 'No protected content'
                                : 'Unlock or edit protected content',
                          ),
                        ),
                        enabled: repo.locks.rules.isNotEmpty,
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _manage(context, repo),
                      ),
                    ),
                  if (repository.locks.privacy.hasGrants)
                    TextButton.icon(
                      onPressed: repository.locks.privacy.relock,
                      icon: const Icon(Icons.lock_reset),
                      label: Text(tr(context, 'Lock all again')),
                    ),
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: Text(
                      tr(
                        context,
                        'Protection is local to this device. While content is unlocked, returning to the app requires device authentication.',
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
}

class ContentAccessButton extends StatelessWidget {
  const ContentAccessButton({super.key, required this.repository});
  final Repository repository;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: repository.store.contentPrivacy,
    builder: (context, _) {
      final locks = repository.locks;
      if (locks.rules.isEmpty) return const SizedBox.shrink();
      return IconButton(
        tooltip: tr(
          context,
          locks.hasGrants ? 'Lock all again' : 'Protected content',
        ),
        icon: Icon(locks.hasGrants ? Icons.lock_open : Icons.lock_outline),
        onPressed: locks.hasGrants
            ? locks.privacy.relock
            : () => _manage(context, repository),
      );
    },
  );
}

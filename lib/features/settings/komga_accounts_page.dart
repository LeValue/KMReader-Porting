import 'package:flutter/material.dart';

import '../../core/komga_accounts.dart';
import '../../core/models.dart';
import '../../core/repository.dart';
import '../../ui/common.dart';
import '../../ui/strings.dart';
import '../../ui/wheel_scroll.dart';
import 'settings_style.dart';

String _ruleTitle(BuildContext context, Json rule) =>
    '${tr(context, rule['kind'] == 'series' ? 'Series' : 'Library')} · ${text(rule['name'])}';

Future<void> editServerProtection(
  BuildContext context,
  Repository repository,
  CatalogItem item,
) async {
  final accounts = KomgaAccounts(repository);
  try {
    final snapshot = await accounts.load();
    final kind = item.kind == 'books' ? 'series' : item.kind;
    final id = item.kind == 'books' ? item.book.seriesId : item.id;
    final key = '$kind:$id';
    final exists = object(snapshot['rules']).containsKey(key);
    if (!context.mounted) return;
    final title = exists ? 'Remove server protection' : 'Protect on Komga';
    final message = [
      item.title,
      if (item.kind == 'books')
        tr(
          context,
          'This applies to the entire series, including every volume.',
        ),
      tr(
        context,
        exists ? 'Readers will regain access within their Komga permissions.' : 'Hide from readers on all clients. Administrators and readers with full protected access keep access.',
      ),
    ].join('\n\n');
    if (!await confirm(context, title, message) || !context.mounted) return;
    await accounts.change(
      snapshot,
      exists ? 'remove' : 'protect',
      exists ? {'key': key} : {'kind': kind, 'id': id},
    );
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr(context, 'Server permissions updated.'))),
      );
    }
  } catch (error) {
    if (context.mounted) showError(context, error);
  }
}

class KomgaAccountsPage extends StatefulWidget {
  const KomgaAccountsPage({super.key, required this.repository});
  final Repository repository;
  @override
  State<KomgaAccountsPage> createState() => _AccountsState();
}

class _AccountsState extends State<KomgaAccountsPage> {
  late final accounts = KomgaAccounts(widget.repository);
  Json? data;
  Object? error;
  bool busy = false;
  String search = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      data = await accounts.load();
    } catch (e) {
      error = e;
      data = null;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _edit([Json? user]) async {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) =>
            _AccountEditor(accounts: accounts, snapshot: data!, user: user),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _change(String action, [String? key]) async {
    final snapshot = data!;
    if (key != null &&
        !await confirm(
          context,
          'Remove server protection',
          '${_ruleTitle(context, object(snapshot['rules'][key]))}\n\n${tr(context, 'Readers will regain access within their Komga permissions.')}',
        )) {
      return;
    }
    if (!mounted || busy) return;
    setState(() => busy = true);
    try {
      await accounts.change(snapshot, action, {'key': ?key});
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      busy = false;
      if (mounted) await _load();
    }
  }

  @override
  Widget build(BuildContext context) => SettingsScaffold(
    title: 'Manage accounts',
    actions: [
      IconButton(
        tooltip: tr(context, 'Refresh'),
        onPressed: busy ? null : _load,
        icon: const Icon(Icons.refresh),
      ),
      IconButton(
        tooltip: tr(context, 'Create account'),
        onPressed: busy || data == null ? null : () => _edit(),
        icon: const Icon(Icons.person_add_alt_1_outlined),
      ),
    ],
    body: error != null
        ? FailureView(error: error!, retry: _load)
        : data == null
        ? const Center(child: CircularProgressIndicator.adaptive())
        : _body(data!),
  );

  Widget _body(Json snapshot) {
    final users = (snapshot['users'] as List)
        .map(object)
        .where((u) => text(u['email']).toLowerCase().contains(search));
    final rules = object(snapshot['rules']);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (busy) const LinearProgressIndicator(),
            TextField(
              key: const ValueKey('account-search'),
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                hintText: tr(context, 'Search accounts'),
              ),
              onChanged: (v) => setState(() => search = v.trim().toLowerCase()),
            ),
            const SizedBox(height: 14),
            if (snapshot['pending'] == true)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.warning_amber_rounded),
                  title: Text(
                    tr(context, 'Server permissions need to be reapplied.'),
                  ),
                  subtitle: Text(
                    tr(
                      context,
                      'Access may still be open. Apply the rules and check again.',
                    ),
                  ),
                  onTap: busy ? null : () => _change('sync'),
                ),
              ),
            if (users.isEmpty)
              Padding(
                padding: const EdgeInsets.all(20),
                child: Text(tr(context, 'No accounts found')),
              ),
            Card(
              child: Column(
                children: [for (final user in users) _tile(snapshot, user)],
              ),
            ),
            const SizedBox(height: 22),
            Text(
              tr(context, 'Server protection'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              tr(
                context,
                'Protect a library or series from its lock menu. Other clients only see authorized content.',
              ),
            ),
            const SizedBox(height: 10),
            if (rules.isNotEmpty)
              Card(
                child: Column(
                  children: [
                    for (final e in rules.entries)
                      ListTile(
                        leading: const Icon(Icons.lock_outline),
                        title: Text(_ruleTitle(context, object(e.value))),
                        trailing: IconButton(
                          tooltip: tr(context, 'Remove server protection'),
                          onPressed: busy
                              ? null
                              : () => _change('remove', e.key),
                          icon: const Icon(Icons.lock_open_outlined),
                        ),
                      ),
                  ],
                ),
              ),
            if (rules.isNotEmpty || snapshot['pending'] == true)
              OutlinedButton.icon(
                onPressed: busy ? null : () => _change('sync'),
                icon: const Icon(Icons.sync),
                label: Text(tr(context, 'Reapply permissions')),
              ),
          ],
        ).withWheelScrolling(),
      ),
    );
  }

  Widget _tile(Json snapshot, Json user) {
    final admin = (user['roles'] as List).contains('ADMIN');
    final self = user['id'] == snapshot['owner'];
    final grants = user['grants'];
    return ListTile(
      leading: Icon(
        admin ? Icons.admin_panel_settings_outlined : Icons.person_outline,
      ),
      title: Text(
        text(user['email']),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        [
          if (self) tr(context, 'Your account'),
          tr(
            context,
            admin
                ? 'Administrator'
                : grants == '*'
                ? 'Full protected access'
                : (grants as List).isEmpty
                ? 'No protected access'
                : 'Selected protected content',
          ),
        ].join(' · '),
      ),
      trailing: self ? null : const Icon(Icons.chevron_right),
      onTap: busy || self ? null : () => _edit(user),
    );
  }
}

class _AccountEditor extends StatefulWidget {
  const _AccountEditor({
    required this.accounts,
    required this.snapshot,
    this.user,
  });
  final KomgaAccounts accounts;
  final Json snapshot;
  final Json? user;
  @override
  State<_AccountEditor> createState() => _EditorState();
}

class _EditorState extends State<_AccountEditor> {
  late final user = widget.user;
  final email = TextEditingController();
  final password = TextEditingController(), repeat = TextEditingController();
  late final roles = Set<String>.from(
    user?['roles'] ?? ['USER', 'PAGE_STREAMING'],
  );
  late final libraries = object(widget.snapshot['libraries']);
  late final rules = object(widget.snapshot['rules']);
  late final base = object(user?['base']);
  late bool allLibraries = base['all'] == true;
  late final selected = Set<String>.from(base['libraryIds'] ?? [])
      .intersection(libraries.keys.toSet());
  late final grants = Set<String>.from(
    user?['grants'] is List ? user!['grants'] : [],
  );
  late String mode = user?['grants'] == '*'
      ? 'all'
      : grants.isEmpty
      ? 'none'
      : 'some';
  bool busy = false;
  bool get admin => roles.contains('ADMIN');
  static const roleNames = {
    'ADMIN': 'Administrator',
    'PAGE_STREAMING': 'Read pages',
    'FILE_DOWNLOAD': 'Download files',
    'KOBO_SYNC': 'Kobo Sync',
    'KOREADER_SYNC': 'KOReader Sync',
  };

  @override
  void dispose() {
    email.dispose();
    password.dispose();
    repeat.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() task) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await task();
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        setState(() => busy = false);
        showError(context, error);
      }
    }
  }

  Future<void> _save() async {
    if (user == null &&
        (!email.text.trim().contains('@') ||
            password.text.isEmpty ||
            password.text != repeat.text)) {
      showError(context, 'Check the email and matching passwords.');
      return;
    }
    if (!admin && mode == 'some' && grants.isEmpty) {
      showError(context, 'Choose at least one protected item.');
      return;
    }
    if (!admin &&
        mode == 'some' &&
        grants.any((key) => !_canGrant(key, object(rules[key])))) {
      showError(context, 'Also grant access to the parent library.');
      return;
    }
    if (admin &&
        !(user?['roles'] as List? ?? []).contains('ADMIN') &&
        !await confirm(
          context,
          'Administrator',
          'This account will manage users and have unrestricted access to the server.',
        )) {
      return;
    }
    if (!mounted) return;
    await _run(
      () => widget.accounts.change(
        widget.snapshot,
        user == null ? 'create' : 'update',
        {
          if (user == null) ...{
            'email': email.text.trim(),
            'password': password.text,
          } else
            'id': user!['id'],
          'roles': roles.toList(),
          'allLibraries': allLibraries,
          'libraryIds': selected.toList(),
          'grants': mode == 'all'
              ? '*'
              : mode == 'none'
              ? []
              : grants.toList(),
        },
      ),
    );
  }

  Future<void> _delete() async {
    if (!await confirm(
          context,
          'Delete account',
          '${user!['email']}\n\n${tr(context, 'This permanently deletes the account and all its reading progress.')}',
        ) ||
        !mounted) {
      return;
    }
    await _run(
      () => widget.accounts.change(widget.snapshot, 'delete', {
        'id': user!['id'],
      }),
    );
  }

  Future<void> _reset() async {
    if (password.text.isEmpty || password.text != repeat.text) {
      showError(context, 'Passwords must match and cannot be empty.');
      return;
    }
    if (!await confirm(context, 'Reset password', text(user!['email'])) ||
        !mounted) {
      return;
    }
    await _run(
      () => widget.accounts.password(text(user!['id']), password.text),
    );
  }

  Widget _passwords() => Column(
    children: [
      for (final controller in [password, repeat])
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: TextField(
            controller: controller,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: tr(
                context,
                controller == password ? 'New password' : 'Confirm password',
              ),
            ),
          ),
        ),
    ],
  );

  Widget _heading(String name) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 20, 4, 8),
    child: Text(
      tr(context, name),
      style: Theme.of(context).textTheme.titleMedium,
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: SettingsScaffold(
      title: user == null ? 'Create account' : 'Edit account',
      actions: [
        TextButton(
          onPressed: busy ? null : _save,
          child: Text(tr(context, 'Save')),
        ),
      ],
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 700),
          child: AbsorbPointer(
            absorbing: busy,
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (busy) const LinearProgressIndicator(),
                if (user == null) ...[
                  TextField(
                    controller: email,
                    keyboardType: TextInputType.emailAddress,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: tr(context, 'Email'),
                    ),
                  ),
                  _passwords(),
                ] else
                  Text(
                    text(user!['email']),
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                _heading('Permissions'),
                Card(
                  child: Column(
                    children: [
                      for (final role in roleNames.entries)
                        SwitchListTile.adaptive(
                          title: Text(tr(context, role.value)),
                          value: roles.contains(role.key),
                          onChanged: (v) => setState(() {
                            if (v) {
                              roles.add(role.key);
                            } else {
                              roles.remove(role.key);
                            }
                            if (role.key == 'ADMIN' && !v) {
                              mode = 'none';
                              grants.clear();
                              allLibraries = false;
                              selected.clear();
                            }
                          }),
                        ),
                    ],
                  ),
                ),
                if (admin)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      tr(
                        context,
                        'Administrators can manage all server permissions.',
                      ),
                    ),
                  )
                else ...[
                  _heading('Libraries'),
                  Card(
                    child: Column(
                      children: [
                        SwitchListTile.adaptive(
                          title: Text(tr(context, 'All libraries')),
                          value: allLibraries,
                          onChanged: (v) => setState(() => allLibraries = v),
                        ),
                        if (!allLibraries)
                          for (final entry in libraries.entries)
                            CheckboxListTile(
                              value: selected.contains(entry.key),
                              title: Text(text(entry.value)),
                              onChanged: (v) => setState(
                                () => v == true
                                    ? selected.add(entry.key)
                                    : selected.remove(entry.key),
                              ),
                            ),
                      ],
                    ),
                  ),
                  if (!allLibraries && selected.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(8),
                      child: Text(
                        tr(
                          context,
                          'No libraries selected. This reader will have an empty catalog.',
                        ),
                      ),
                    ),
                  _heading('Protected content'),
                  Text(
                    tr(
                      context,
                      'Only within the selected libraries. Other Komga restrictions still apply.',
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    key: ValueKey(mode),
                    initialValue: mode,
                    isExpanded: true,
                    items: [
                      for (final option in {
                        'none': 'None',
                        'some': 'Selected only',
                        'all': 'All, including future locks',
                      }.entries)
                        DropdownMenuItem(
                          value: option.key,
                          child: Text(
                            tr(context, option.value),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (value) => setState(() => mode = value!),
                  ),
                  if (mode == 'some') ...[
                    if (rules.isEmpty)
                      Text(tr(context, 'No protected content')),
                    Card(
                      child: Column(
                        children: [
                          for (final e in rules.entries)
                            _grant(e.key, object(e.value)),
                        ],
                      ),
                    ),
                  ],
                ],
                if (user != null) ...[
                  const SizedBox(height: 22),
                  Card(
                    child: ExpansionTile(
                      title: Text(tr(context, 'Reset password')),
                      childrenPadding: const EdgeInsets.all(12),
                      children: [
                        _passwords(),
                        FilledButton(
                          onPressed: _reset,
                          child: Text(tr(context, 'Reset password')),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.error,
                    ),
                    onPressed: _delete,
                    icon: const Icon(Icons.person_remove_outlined),
                    label: Text(tr(context, 'Delete account')),
                  ),
                ],
              ],
            ).withWheelScrolling(),
          ),
        ),
      ),
    ),
  );

  bool _canGrant(String key, Json rule) {
    final library = rule['kind'] == 'libraries'
        ? rule['id']
        : rule['libraryId'];
    final parent = 'libraries:$library';
    final available = allLibraries || selected.contains(library);
    final needsParent =
        key != parent && rules.containsKey(parent) && !grants.contains(parent);
    return available && !needsParent;
  }

  Widget _grant(String key, Json rule) {
    return CheckboxListTile(
      value: grants.contains(key),
      title: Text(_ruleTitle(context, rule)),
      subtitle: _canGrant(key, rule)
          ? null
          : Text(tr(context, 'Also grant access to the parent library.')),
      onChanged: (value) => setState(() {
        if (value == true) {
          grants.add(key);
        } else {
          grants.remove(key);
        }
      }),
    );
  }
}

import 'package:flutter/material.dart';

import '../../core/komga_accounts.dart';
import '../../core/models.dart';
import '../../core/repository.dart';
import '../../ui/common.dart';
import '../../ui/strings.dart';
import '../../ui/wheel_scroll.dart';
import 'settings_style.dart';

const _modes = {
  'lock': 'Require unlock',
  'hide': 'Hide completely',
  'free': 'Free access',
};

String _kind(String kind) => switch (kind) {
  'books' => 'Book',
  'series' => 'Series',
  _ => 'Library',
};

Future<void> editServerProtection(
  BuildContext context,
  Repository repository,
  CatalogItem item, [
  Json? data,
]) async {
  final accounts = KomgaAccounts(repository);
  try {
    final snapshot = data ?? await accounts.load();
    if (!context.mounted || repository.closed) return;
    if (snapshot['gateway'] != true) {
      final key = '${item.kind}:${item.id}';
      if (object(snapshot['rules']).containsKey(key)) {
        if (await confirm(
          context,
          'Remove server protection',
          'Readers will regain access within their Komga permissions.',
        )) {
          await accounts.change(snapshot, 'remove', {'key': key});
        }
        return;
      }
      showError(
        context,
        'Enable the client gateway in kmreader-admin and nginx first.',
      );
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => _RuleEditor(snapshot, accounts, item),
      ),
    );
  } catch (error) {
    if (context.mounted) showError(context, error);
  }
}

class ServerProtectionPage extends StatefulWidget {
  const ServerProtectionPage({super.key, required this.repository});
  final Repository repository;
  @override
  State<ServerProtectionPage> createState() => _ProtectionState();
}

class _ProtectionState extends State<ServerProtectionPage> {
  late final accounts = KomgaAccounts(widget.repository);
  late Future<Json> data = accounts.load();
  bool busy = false;

  void refresh() => setState(() {
    data = accounts.load();
  });

  Future<void> apply(Json snapshot) async {
    setState(() => busy = true);
    try {
      await accounts.change(snapshot, 'sync');
    } catch (error) {
      if (mounted) showError(context, error);
    } finally {
      busy = false;
      if (mounted) refresh();
    }
  }

  Future<void> edit(Json snapshot, CatalogItem target) async {
    await editServerProtection(context, widget.repository, target, snapshot);
    if (mounted) refresh();
  }

  Future<void> add(Json snapshot) async {
    final libraries = object(snapshot['libraries']);
    final item = await showDialog<CatalogItem>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: Text(tr(context, 'Choose library')),
        children: [
          for (final e in libraries.entries)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(
                dialog,
                CatalogItem('libraries', {'id': e.key, 'name': e.value}),
              ),
              child: Text(text(e.value)),
            ),
        ],
      ),
    );
    if (mounted && item != null) await edit(snapshot, item);
  }

  @override
  Widget build(BuildContext context) => SettingsScaffold(
    title: 'Server protection',
    actions: [
      IconButton(
        onPressed: busy ? null : refresh,
        icon: const Icon(Icons.refresh),
        tooltip: tr(context, 'Refresh'),
      ),
    ],
    body: FutureBuilder<Json>(
      future: data,
      builder: (context, state) {
        if (state.hasError) {
          return FailureView(error: state.error!, retry: refresh);
        }
        if (state.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator.adaptive());
        }
        final snapshot = state.requireData;
        final rules = object(snapshot['rules']);
        final active = snapshot['gateway'] == true;
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (busy) const LinearProgressIndicator(),
                if (!active)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.warning_amber_outlined),
                      title: Text(
                        tr(
                          context,
                          'Enable the client gateway in kmreader-admin and nginx first.',
                        ),
                      ),
                    ),
                  ),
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
                      onTap: busy ? null : () => apply(snapshot),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(
                    tr(
                      context,
                      'Set a rule for everyone, then choose exceptions. For a series or book, open its lock menu.',
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: !active || busy ? null : () => add(snapshot),
                  icon: const Icon(Icons.add),
                  label: Text(tr(context, 'Choose library')),
                ),
                const SizedBox(height: 16),
                if (rules.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      tr(context, 'No server rules'),
                      textAlign: TextAlign.center,
                    ),
                  ),
                for (final e in rules.entries) _tile(snapshot, object(e.value)),
                if (rules.isNotEmpty)
                  TextButton.icon(
                    icon: const Icon(Icons.sync),
                    onPressed: busy ? null : () => apply(snapshot),
                    label: Text(tr(context, 'Reapply permissions')),
                  ),
              ],
            ).withWheelScrolling(),
          ),
        );
      },
    ),
  );

  Widget _tile(Json snapshot, Json rule) {
    final item = CatalogItem(text(rule['kind']), rule);
    final exceptions = object(rule['exceptions']).length;
    return Card(
      child: ListTile(
        leading: Icon(
          rule['mode'] == 'lock'
              ? Icons.lock_outline
              : rule['mode'] == 'free'
              ? Icons.person_outline
              : Icons.visibility_off_outlined,
        ),
        title: Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          [
            tr(context, _kind(item.kind)),
            tr(context, _modes[rule['mode']] ?? 'Hide completely'),
            if (exceptions > 0)
              tr(context, '{count} exceptions', {'count': '$exceptions'}),
          ].join(' · '),
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: busy ? null : () => edit(snapshot, item),
      ),
    );
  }
}

class _RuleEditor extends StatefulWidget {
  const _RuleEditor(this.snapshot, this.accounts, this.item);
  final Json snapshot;
  final KomgaAccounts accounts;
  final CatalogItem item;
  @override
  State<_RuleEditor> createState() => _RuleState();
}

class _RuleState extends State<_RuleEditor> {
  late final item = widget.item;
  late final key = '${item.kind}:${item.id}';
  late final rule = object(object(widget.snapshot['rules'])[key]);
  late String mode = rule.isEmpty ? 'lock' : text(rule['mode'], 'hide');
  late final users = (widget.snapshot['users'] as List).map(object).toList();
  late final overrides = {
    if (rule.isNotEmpty && !rule.containsKey('mode'))
      for (final user in users)
        if (legacyAccess(user)) text(user['id']): 'free',
    ...object(rule['exceptions']),
  };
  bool busy = false;
  String search = '';

  bool legacyAccess(Json user) =>
      user['grants'] == '*' || (user['grants'] as List? ?? []).contains(key);

  Future<void> save({bool remove = false}) async {
    if (remove &&
        !await confirm(
          context,
          'Remove server protection',
          'Readers will regain access within their Komga permissions.',
        )) {
      return;
    }
    if (!mounted || busy) return;
    setState(() => busy = true);
    try {
      await widget.accounts.change(
        widget.snapshot,
        remove ? 'remove' : 'protect',
        remove
            ? {'key': key}
            : {
                'id': item.id,
                'kind': item.kind,
                'mode': mode,
                'exceptions': overrides,
              },
      );
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        setState(() => busy = false);
        showError(context, error);
      }
    }
  }

  Widget choice(
    String value,
    String label,
    ValueChanged<String> change, {
    bool individual = false,
  }) => DropdownButtonFormField<String>(
    initialValue: value,
    isExpanded: true,
    decoration: InputDecoration(labelText: label),
    items: [
      for (final option in {
        if (individual) 'default': 'Default',
        ..._modes,
      }.entries)
        DropdownMenuItem(
          value: option.key,
          child: Text(
            tr(context, option.value),
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ],
    onChanged: busy ? null : (v) => change(v!),
  );

  @override
  Widget build(BuildContext context) {
    final shown = users.where(
      (user) => text(user['email']).toLowerCase().contains(search),
    );
    return SettingsScaffold(
      title: 'Server protection',
      actions: [
        TextButton(
          onPressed: busy ? null : save,
          child: Text(tr(context, 'Save')),
        ),
      ],
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (busy) const LinearProgressIndicator(),
              Text(
                tr(context, _kind(item.kind)),
                style: Theme.of(context).textTheme.labelLarge,
              ),
              Text(item.title, style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 20),
              choice(
                mode,
                tr(context, 'Everyone'),
                (v) => setState(() => mode = v),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(6, 10, 6, 20),
                child: Text(
                  tr(context, switch (mode) {
                    'lock' => 'Device authentication in the port. Hidden in original clients.',
                    'hide' => 'Unavailable even after unlocking.',
                    _ => 'Komga permissions and personal locks still apply.',
                  }),
                ),
              ),
              Text(
                tr(context, 'Exceptions'),
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              if (users.length > 6)
                TextField(
                  decoration: InputDecoration(
                    hintText: tr(context, 'Search accounts'),
                    prefixIcon: const Icon(Icons.search),
                  ),
                  onChanged: (v) =>
                      setState(() => search = v.toLowerCase().trim()),
                ),
              for (final user in shown)
                Padding(
                  key: ValueKey(user['id']),
                  padding: const EdgeInsets.only(top: 14),
                  child: choice(
                    overrides[user['id']] ?? 'default',
                    text(user['email']),
                    (v) => setState(() {
                      if (v == 'default') {
                        overrides.remove(user['id']);
                      } else {
                        overrides[user['id']] = v;
                      }
                    }),
                    individual: true,
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  tr(
                    context,
                    'Free access allows original clients. Parent restrictions still apply.',
                  ),
                ),
              ),
              if (rule.isNotEmpty)
                TextButton.icon(
                  onPressed: busy ? null : () => save(remove: true),
                  icon: const Icon(Icons.delete_outline),
                  label: Text(tr(context, 'Remove server protection')),
                ),
            ],
          ).withWheelScrolling(),
        ),
      ),
    );
  }
}

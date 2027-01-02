import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api.dart';
import '../../core/komga_library_admin.dart';
import '../../core/models.dart';
import '../../core/repository.dart';
import '../../ui/strings.dart';

class CompanionUpdateTab extends StatefulWidget {
  const CompanionUpdateTab({super.key, required this.repository});
  final Repository repository;

  @override
  State<CompanionUpdateTab> createState() => _CompanionUpdateTabState();
}

class _CompanionUpdateTabState extends State<CompanionUpdateTab> {
  static const _path = '$komgaUploadPrefix/update';
  int? _installed, _available;
  bool _busy = false, _setup = false, _installing = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check({bool install = false}) async {
    if (_busy) return;
    final repository = widget.repository;
    setState(() {
      _busy = true;
      _installing = install;
      _message = null;
      _installed = null;
      _setup = false;
    });
    try {
      final admin = KomgaLibraryAdmin(repository)..requireAdmin();
      if (repository.api.base.scheme != 'https') {
        _message = 'Connect to Komga over HTTPS to manage updates.';
        return;
      }
      if (install) {
        final revision = _available!;
        final response = object(
          await repository.api.request(
            _path,
            method: 'POST',
            body: {'revision': revision},
          ),
        );
        if (response['restarting'] != true) throw const FormatException();
        // Only poll status after acceptance. Never repeat an uncertain POST.
        for (var attempt = 0; attempt < 12; attempt++) {
          await Future<void>.delayed(const Duration(seconds: 1));
          if (!mounted || repository.closed) return;
          admin.requireAdmin();
          try {
            final status = object(await repository.api.request(_path));
            _installed = status['revision'] as int;
            if (_installed! >= revision) return;
            _message = 'The previous version is still active. The update was not applied.';
            return;
          } on ApiFailure catch (error) {
            if (!error.offline &&
                !const {502, 503, 504}.contains(error.status)) {
              rethrow;
            }
          }
        }
        _message = 'Update not confirmed. Check the installed version again.';
        return;
      }
      final status = object(
        await repository.api.request(_path, query: {'check': '1'}),
      );
      if (status['managed'] == false) {
        _setup = true;
        return;
      }
      if (status['managed'] != true) throw const FormatException();
      _installed = status['revision'] as int;
      _available = status['available'] as int?;
      if (_available == null) {
        _message = 'Unable to check GitHub Releases. Try again later.';
      }
    } on ApiFailure catch (error) {
      if (error.offline && !install) {
        _message = 'Reconnect to manage the server.';
      } else if (!install && error.status == 404) {
        _setup = true;
      } else {
        _message = switch (error.status) {
          401 || 403 => 'Komga administrator access is required.',
          409 => 'Service busy or already updated. Check again in a moment.',
          _ =>
            install
                ? 'Update not confirmed. Check the installed version again.'
                : 'Unable to check the service version.',
        };
      }
    } catch (_) {
      _message = 'Update information could not be verified. Retry later.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirm() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr(context, 'Update kmreader-admin?')),
        content: Text(
          tr(
            context,
            'The server {server} will download r{version} from GitHub and restart. Settings and libraries will be preserved.',
            {'server': widget.repository.api.base.host, 'version': _available!},
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr(context, 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr(context, 'Install update')),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) await _check(install: true);
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 620),
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 16,
                children: [
                  Text(
                    tr(context, 'Service updates'),
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  if (_busy) ...[
                    const LinearProgressIndicator(),
                    if (_installing)
                      Text(
                        tr(
                          context,
                          'Downloading, verifying and restarting the service…',
                        ),
                      ),
                  ] else if (_installed != null)
                    Text(
                      tr(context, 'Installed on server · r{version}', {
                        'version': _installed!,
                      }),
                    ),
                  if (_message != null)
                    Text(tr(context, _message!))
                  else if (_setup) ...[
                    Text(
                      tr(
                        context,
                        'Enable updates once on the server. You can then install new versions here.',
                      ),
                    ),
                    TextButton.icon(
                      icon: const Icon(Icons.open_in_new),
                      label: Text(tr(context, 'Server setup instructions')),
                      onPressed: () => launchUrl(
                        Uri.parse(
                          'https://github.com/LeValue/KMReader-Porting/blob/main/docs/KOMGA_LIBRARY_MANAGEMENT.md#aggiornamenti-dallapp',
                        ),
                        mode: LaunchMode.externalApplication,
                      ),
                    ),
                  ] else if (_installed != null && _available != null) ...[
                    Text(
                      tr(context, 'Available on GitHub · r{version}', {
                        'version': _available!,
                      }),
                    ),
                    if (_installed! < _available!)
                      FilledButton.icon(
                        onPressed: _confirm,
                        icon: const Icon(Icons.system_update_alt),
                        label: Text(tr(context, 'Install update')),
                      )
                    else
                      Text(tr(context, 'The service is up to date.')),
                  ],
                  if (!_busy)
                    OutlinedButton.icon(
                      onPressed: _check,
                      icon: const Icon(Icons.refresh),
                      label: Text(tr(context, 'Check again')),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

import 'dart:async';
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api.dart';
import '../../core/komga_library_admin.dart';
import '../../core/models.dart';
import '../../core/repository.dart';
import '../../ui/common.dart';
import '../../ui/strings.dart';
import '../../ui/wheel_scroll.dart';
import 'komga_name_dialog.dart';

class KomgaUploadPage extends StatefulWidget {
  const KomgaUploadPage({
    super.key,
    required this.repository,
    this.initialLibrary,
  });
  final Repository repository;
  final String? initialLibrary;

  @override
  State<KomgaUploadPage> createState() => _State();
}

class _Upload {
  _Upload({
    this.file,
    required this.name,
    this.size,
    this.operation,
    this.receipt,
  });
  XFile? file;
  String name;
  int? size;
  Json? operation, receipt;
  String? error;
  double? progress;
  bool canRename = false;

  bool get uploaded => receipt?['status'] == 'uploaded';
  bool get scanned => receipt?['scan_requested'] == true;
  Json get journal => {'operation': operation, 'receipt': ?receipt};
}

class _State extends State<KomgaUploadPage> {
  late final admin = KomgaLibraryAdmin(widget.repository);
  String get journalKey => 'komgaUpload:${widget.repository.profile.id}';
  final _manualFolder = TextEditingController();
  final _folderScroll = AppScrollController(),
      _queueScroll = AppScrollController();
  final _queue = <_Upload>[];
  final _protectedJournal = <Json>[];
  List<Json> _libraries = [];
  List<String> _folders = [];
  Json _capabilities = {};
  String? _library, _folderNext, _message, _folderError, _folderToCreate;
  String _folder = '';
  int _maxBytes = 0, _folderRevision = 0;
  bool _busy = false, _loadingFolders = false, _configured = false;
  Completer<void>? _cancel;

  static const _setupHint =
      'Update kmreader-admin and configure the shared library folder to enable automatic uploads.';
  bool get _canCreateFolder => _capabilities['folders'] == true;
  bool get _batchScan => _capabilities['batch_scan'] == true;
  String get _destination =>
      _folderToCreate ??
      (_folderError == null ? _folder : _manualFolder.text.trim());

  @override
  void initState() {
    super.initState();
    final saved = widget.repository.store.setting<dynamic>(journalKey);
    final values = saved is List
        ? saved.map(object)
        : saved is Map
        ? [
            {'operation': object(saved)},
          ]
        : <Json>[];
    for (final row in values) {
      final operation = object(row['operation']);
      if (text(operation['id']).isEmpty) continue;
      if (!widget.repository.locks.accessible(
        CatalogItem('libraries', {'id': operation['library']}),
      )) {
        _protectedJournal.add(row);
        continue;
      }
      _queue.add(
        _Upload(
          name: text(operation['filename']),
          size: integer(operation['size']),
          operation: operation,
          receipt: object(row['receipt']),
        ),
      );
    }
    _library =
        widget.initialLibrary ??
        text(_queue.firstOrNull?.operation?['library']);
    final previous = _queue.firstOrNull?.operation;
    if (previous?['library'] == _library) {
      _folder = text(previous?['folder']);
      _manualFolder.text = _folder;
    }
    unawaited(_load());
  }

  @override
  void dispose() {
    if (_cancel?.isCompleted == false) _cancel!.complete();
    _manualFolder.dispose();
    _folderScroll.dispose();
    _queueScroll.dispose();
    super.dispose();
  }

  void _persist() => widget.repository.store.setSetting(journalKey, [
    ..._protectedJournal,
    for (final row in _queue)
      if (row.operation != null) row.journal,
  ]);

  Future<void> _load() async {
    setState(() => _busy = true);
    try {
      final dto = await admin.uploadLibraries(reconcileLegacy: true);
      if (!mounted) return;
      _libraries = (dto['libraries'] as List)
          .map(object)
          .where(
            (library) => widget.repository.locks.accessible(
              CatalogItem('libraries', library),
            ),
          )
          .toList();
      _capabilities = object(dto['capabilities']);
      _maxBytes = integer(dto['max_upload_bytes']);
      _configured = true;
      _message = null;
      _library ??= widget.initialLibrary;
      if (!_libraries.any((entry) => entry['id'] == _library)) {
        final missing = text(_library).isNotEmpty;
        _library = missing ? null : _libraries.firstOrNull?['id'] as String?;
        if (missing || _libraries.isEmpty) {
          _message = _capabilities['automatic_libraries'] == true
              ? 'Check that the library folder is writable and inside an authorized location.'
              : _setupHint;
        }
        _folder = '';
        _folderToCreate = null;
        _manualFolder.clear();
      }
      await _loadFolders();
      for (final row in _queue.where(
        (row) => row.operation != null && !row.uploaded,
      )) {
        if (!mounted) break;
        await _status(row);
      }
    } catch (error) {
      if (mounted) {
        _configured = false;
        _message = error is ApiFailure && error.status == 404
            ? 'Remote upload is not configured on this server.'
            : '$error';
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadFolders({bool more = false}) async {
    final library = _library;
    final request = ++_folderRevision, parent = _folder;
    if (library == null || library.isEmpty) {
      _folders = [];
      _folderNext = _folderError = null;
      _loadingFolders = false;
      return;
    }
    setState(() {
      _loadingFolders = true;
      _folderError = null;
      if (!more) {
        _folders = [];
        _folderNext = null;
        if (_folderScroll.hasClients) _folderScroll.jumpTo(0);
      }
    });
    try {
      final page = _canCreateFolder
          ? await admin.folders(
              library,
              parent,
              after: more ? _folderNext : null,
            )
          : await admin.komgaFolders(library, parent);
      if (!mounted || request != _folderRevision) return;
      _folders.addAll((page['folders'] as List).cast<String>());
      _folderNext = page['next'] as String?;
    } catch (error) {
      if (mounted && request == _folderRevision) {
        _folderError = '$error';
        _manualFolder.text = _folder;
      }
    } finally {
      if (mounted && request == _folderRevision) {
        setState(() => _loadingFolders = false);
      }
    }
  }

  Future<void> _openFolder(String path) async {
    _folder = path;
    _folderToCreate = null;
    await _loadFolders();
  }

  Future<void> _createFolder() async {
    final library = _library;
    if (library == null || library.isEmpty) return;
    final result = await komgaNameDialog(context, 'New folder', '');
    if (!mounted || result == null) return;
    try {
      KomgaLibraryAdmin.validateComponent(result);
      final parent = _folder;
      if (!_canCreateFolder) {
        if (_folders.contains(result)) {
          await _openFolder(parent.isEmpty ? result : '$parent/$result');
          return;
        }
        setState(
          () => _folderToCreate = parent.isEmpty ? result : '$parent/$result',
        );
        return;
      }
      setState(() => _busy = true);
      final dto = await admin.createFolder(library, parent, result);
      if (!mounted) return;
      final created = text(dto['folder']);
      if (created != (parent.isEmpty ? result : '$parent/$result')) {
        throw const ApiFailure('The server returned an unexpected response.');
      }
      await _openFolder(created);
    } catch (error) {
      if (mounted) showError(context, error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pick({_Upload? original}) async {
    final files = await openFiles(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: 'Books and comics',
          extensions: ['cbz', 'cbr', 'epub', 'pdf'],
        ),
      ],
    );
    if (files.isEmpty || !mounted) return;
    try {
      if (original != null) {
        // A restored row is matched using its digest before any retransmission.
        if (files.length != 1) {
          throw const ApiFailure(
            'Select the original file to retry this upload.',
          );
        }
        setState(() => original.file = files.single);
        return;
      }
      final rows = <_Upload>[];
      for (final file in files) {
        rows.add(
          _Upload(file: file, name: file.name, size: await file.length()),
        );
      }
      if (mounted) setState(() => _queue.addAll(rows));
    } catch (error) {
      if (mounted) showError(context, error);
    }
  }

  Future<void> _rename(_Upload row) async {
    final name = await komgaNameDialog(context, 'Filename', row.name);
    if (!mounted || name == null || name == row.name) return;
    try {
      KomgaLibraryAdmin.validateDestination('series', name);
      setState(() {
        final previous = row.operation;
        if (previous != null && row.canRename) {
          row.operation = {...previous, 'id': _newId(), 'filename': name};
          row.receipt = null;
        }
        row.name = name;
        row.error = null;
        row.canRename = false;
      });
      _persist();
    } catch (error) {
      showError(context, error);
    }
  }

  static String _newId() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  Future<void> _status(_Upload row) async {
    try {
      final receipt = await admin.uploadStatus(text(row.operation?['id']));
      if (!mounted) return;
      setState(() {
        row.receipt = receipt;
        row.error = null;
      });
      _persist();
    } on ApiFailure catch (error) {
      if (!mounted) return;
      if (error.status != 404) rethrow;
      setState(
        () => row.error = 'The server has not recorded this upload. You can retry with the same file.',
      );
    }
  }

  Future<void> _upload(
    _Upload row,
    String library,
    String folder,
    Completer<void> cancel,
  ) async {
    final file = row.file!;
    final size = await file.length();
    final operation = row.operation;
    final name = row.name.trim();
    if (size <= 0 || size > _maxBytes) {
      throw const ApiFailure('File exceeds the configured upload limit');
    }
    KomgaLibraryAdmin.validateDestination(
      text(operation?['folder'], folder),
      name,
    );
    if (operation != null) {
      await _status(row);
      if (row.uploaded || !mounted || cancel.isCompleted) return;
    }
    final digest = await KomgaLibraryAdmin.digest(file);
    if (!mounted || cancel.isCompleted) return;
    if (operation != null &&
        (operation['sha256'] != digest || operation['size'] != size)) {
      throw const ApiFailure('Select the original file to retry this upload.');
    }
    row.operation ??= {
      'id': _newId(),
      'library': library,
      'folder': folder,
      'filename': name,
      'size': size,
      'sha256': digest,
      'deferScan': _batchScan,
    };
    _persist();
    final clock = Stopwatch()..start();
    var update = -100;
    final receipt = await admin.upload(file, row.operation!, (sent) {
      if (mounted &&
          (sent == size || clock.elapsedMilliseconds - update >= 100)) {
        update = clock.elapsedMilliseconds;
        setState(() => row.progress = sent / size);
      }
    }, cancel.future);
    if (!mounted) return;
    setState(() {
      row.receipt = receipt;
      row.error = null;
      row.progress = null;
    });
    _persist();
  }

  bool get _canSend => _queue.any(
    (row) =>
        row.file != null &&
        !row.uploaded &&
        (row.operation != null ||
            (text(_library).isNotEmpty && _destination.isNotEmpty)),
  );

  Future<void> _send() async {
    if (_busy || !_canSend) return;
    final library = text(_library), folder = _destination;
    final cancel = Completer<void>();
    setState(() {
      _cancel = cancel;
      _busy = true;
      _message = null;
    });
    try {
      for (final row in _queue.where(
        (row) => row.file != null && !row.uploaded,
      )) {
        if (!mounted || cancel.isCompleted) break;
        if (row.operation == null && (library.isEmpty || folder.isEmpty)) {
          continue;
        }
        setState(() {
          row.error = null;
          row.progress = 0;
        });
        try {
          await _upload(row, library, folder, cancel);
        } catch (error) {
          if (!mounted) return;
          setState(() {
            row.error = '$error';
            row.canRename =
                error is ApiFailure &&
                error.status == 409 &&
                error.message.contains('file with this name');
          });
        } finally {
          if (mounted) setState(() => row.progress = null);
        }
      }
      if (mounted && !cancel.isCompleted) await _scanCompleted();
      if (mounted &&
          _folderToCreate == folder &&
          _queue.any(
            (row) =>
                row.uploaded &&
                row.operation?['library'] == library &&
                row.operation?['folder'] == folder,
          )) {
        await _openFolder(folder);
      }
    } catch (error) {
      if (mounted) setState(() => _message = '$error');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _cancel = null;
        });
      }
    }
  }

  Future<void> _scanCompleted() async {
    final groups = <String, List<_Upload>>{};
    for (final row in _queue.where((row) => row.uploaded && !row.scanned)) {
      (groups[text(row.operation?['library'])] ??= []).add(row);
    }
    for (final entry in groups.entries) {
      if (_batchScan) {
        for (var start = 0; start < entry.value.length; start += 100) {
          final batch = entry.value.skip(start).take(100);
          await admin.scanBatch(entry.key, [
            for (final row in batch) text(row.operation?['id']),
          ]);
          for (final row in batch) {
            row.receipt = {...object(row.receipt), 'scan_requested': true};
          }
          _persist();
        }
      } else {
        for (final row in entry.value) {
          row.receipt = await admin.scanUpload(text(row.operation?['id']));
          _persist();
        }
      }
    }
    if (groups.isNotEmpty || _queue.any((row) => row.uploaded)) {
      widget.repository.refreshContent();
    }
  }

  Future<void> _action(Future<void> Function() run) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await run();
    } catch (error) {
      if (mounted) _message = '$error';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _size(int size) => '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';

  Widget _folderBrowser(List<String> parts) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final root = tr(context, 'Library root');
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ColoredBox(
            color: colors.surfaceContainerHighest,
            child: Row(
              children: [
                if (parts.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(14),
                    child: Icon(Icons.home_outlined, size: 20),
                  )
                else ...[
                  IconButton(
                    tooltip: root,
                    onPressed: _busy ? null : () => _openFolder(''),
                    icon: const Icon(Icons.home_outlined, size: 20),
                  ),
                  Icon(
                    Icons.chevron_right,
                    size: 18,
                    color: colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Tooltip(
                    message: parts.isEmpty ? root : _folder,
                    child: Text(
                      parts.isEmpty ? root : parts.last,
                      style: theme.textTheme.titleSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                if (parts.length > 1)
                  IconButton(
                    tooltip: tr(context, 'Parent Folder'),
                    onPressed: _busy
                        ? null
                        : () => _openFolder(
                            parts.take(parts.length - 1).join('/'),
                          ),
                    icon: const Icon(Icons.arrow_upward, size: 20),
                  )
                else
                  const SizedBox(width: 12),
              ],
            ),
          ),
          if (_loadingFolders) const LinearProgressIndicator(),
          if (!_loadingFolders && _folders.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 22),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.folder_open_outlined,
                    size: 20,
                    color: colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      tr(context, 'No subfolders'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (_folders.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: Scrollbar(
                controller: _folderScroll,
                child: ListView.builder(
                  controller: _folderScroll,
                  shrinkWrap: true,
                  itemCount: _folders.length,
                  itemBuilder: (context, index) {
                    final folder = _folders[index];
                    return ListTile(
                      dense: true,
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(
                        folder,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _busy
                          ? null
                          : () => _openFolder([...parts, folder].join('/')),
                    );
                  },
                ),
              ),
            ),
          if (_folderNext != null)
            TextButton(
              onPressed: _busy || _loadingFolders
                  ? null
                  : () => _loadFolders(more: true),
              child: Text(tr(context, 'Load more')),
            ),
        ],
      ),
    );
  }

  Widget _destinationCard() {
    final parts = _folder.isEmpty ? <String>[] : _folder.split('/');
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    tr(context, 'Destination'),
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: tr(context, 'Refresh libraries'),
                  icon: const Icon(Icons.refresh, size: 21),
                  onPressed: _busy ? null : _load,
                ),
              ],
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              key: ValueKey(_library),
              initialValue: _libraries.any((l) => l['id'] == _library)
                  ? _library
                  : null,
              isExpanded: true,
              borderRadius: BorderRadius.circular(14),
              menuMaxHeight: 360,
              decoration: InputDecoration(
                helperMaxLines: 5,
                helperText:
                    _capabilities['enrollment'] == true ||
                        _libraries.isEmpty ||
                        _message != null
                    ? null
                    : tr(context, _setupHint),
                prefixIcon: const Icon(Icons.menu_book_outlined, size: 20),
                labelText: tr(context, 'Library'),
              ),
              items: [
                for (final entry in _libraries)
                  DropdownMenuItem(
                    value: text(entry['id']),
                    child: Text(
                      text(entry['name']),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      setState(() {
                        _library = value;
                        _message = null;
                        _folder = '';
                        _folderToCreate = null;
                        _manualFolder.clear();
                      });
                      unawaited(_loadFolders());
                    },
            ),
            if (_library != null) ...[
              const SizedBox(height: 20),
              if (_folderError == null) ...[
                Text(
                  tr(context, 'Series folder'),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 10),
                _folderBrowser(parts),
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 44),
                  ),
                  icon: const Icon(Icons.create_new_folder_outlined),
                  label: Text(tr(context, 'New folder')),
                  onPressed: _busy || _loadingFolders || text(_library).isEmpty
                      ? null
                      : _createFolder,
                ),
                if (_folderToCreate case final String folder)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.create_new_folder_outlined),
                    title: Text(folder),
                    subtitle: Text(
                      tr(
                        context,
                        'Folder will be created with the first upload.',
                      ),
                    ),
                    trailing: IconButton(
                      tooltip: tr(context, 'Cancel'),
                      icon: const Icon(Icons.close),
                      onPressed: _busy
                          ? null
                          : () => setState(() => _folderToCreate = null),
                    ),
                  ),
              ] else ...[
                TextField(
                  controller: _manualFolder,
                  enabled: !_busy,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: tr(context, 'Series folder'),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  tr(
                    context,
                    'Folder listing is unavailable. You can enter a relative path.',
                  ),
                ),
                TextButton(
                  onPressed: _busy ? null : _loadFolders,
                  child: Text(tr(context, 'Retry')),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _queueCard(double maxListHeight) => Card(
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(
                tr(context, 'Files to upload'),
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
          ),
          if (_maxBytes > 0)
            Text(
              '${tr(context, 'Maximum per file')} · ${_size(_maxBytes)}',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
            onPressed: _busy ? null : _pick,
            icon: const Icon(Icons.upload_file),
            label: Text(tr(context, 'Choose files')),
          ),
          if (_queue.isNotEmpty)
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxListHeight),
              child: Scrollbar(
                controller: _queueScroll,
                child: ListView.builder(
                  key: const ValueKey('komga-upload-queue'),
                  controller: _queueScroll,
                  shrinkWrap: true,
                  itemCount: _queue.length,
                  itemBuilder: (context, index) => _queueRow(_queue[index]),
                ),
              ),
            ),
        ],
      ),
    ),
  );

  Widget _queueRow(_Upload row) => Column(
    children: [
      const Divider(),
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(
          row.uploaded
              ? Icons.check_circle_outline
              : Icons.description_outlined,
        ),
        title: Text(row.name),
        subtitle: Text(
          [
            if (row.size != null) _size(row.size!),
            if (row.operation != null) text(row.operation?['folder']),
            if (row.uploaded)
              tr(context, row.scanned ? 'Scan requested' : 'File uploaded'),
            if (row.error != null) tr(context, row.error!),
          ].join(' · '),
        ),
        trailing: PopupMenuButton<String>(
          enabled: !_busy,
          onSelected: (action) async {
            if (action == 'rename') await _rename(row);
            if (action == 'pick') await _pick(original: row);
            if (action == 'status') await _action(() => _status(row));
            if (action == 'remove' && mounted) {
              setState(() => _queue.remove(row));
              _persist();
            }
          },
          itemBuilder: (_) => [
            if (row.operation == null || row.canRename)
              PopupMenuItem(
                value: 'rename',
                child: Text(tr(context, 'Filename')),
              ),
            if (!row.uploaded && row.operation != null)
              PopupMenuItem(
                value: 'pick',
                child: Text(tr(context, 'Select original file')),
              ),
            if (!row.uploaded && row.operation != null)
              PopupMenuItem(
                value: 'status',
                child: Text(tr(context, 'Check upload status')),
              ),
            if (row.operation == null || row.scanned)
              PopupMenuItem(
                value: 'remove',
                child: Text(tr(context, 'Remove from queue')),
              ),
          ],
        ),
      ),
      if (row.progress != null) LinearProgressIndicator(value: row.progress),
    ],
  );

  Widget _footer() => SafeArea(
    top: false,
    minimum: const EdgeInsets.fromLTRB(16, 8, 16, 12),
    child: Align(
      heightFactor: 1,
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1098),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FilledButton.icon(
              onPressed: _busy || !_canSend ? null : _send,
              icon: const Icon(Icons.cloud_upload_outlined),
              label: Text(tr(context, 'Upload to Komga')),
            ),
            if (_cancel?.isCompleted == false)
              TextButton(
                onPressed: () => setState(() => _cancel!.complete()),
                child: Text(tr(context, 'Cancel upload')),
              ),
            if (_queue.any((row) => row.uploaded && !row.scanned))
              TextButton(
                onPressed: _busy ? null : () => _action(_scanCompleted),
                child: Text(tr(context, 'Scan library')),
              ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(tr(context, 'Add to Komga'))),
    bottomNavigationBar: _configured ? _footer() : null,
    body: LayoutBuilder(
      builder: (context, box) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1130),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_busy && _cancel == null) const LinearProgressIndicator(),
              if (_message != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(tr(context, _message!)),
                ),
              if (!_configured) ...[
                FilledButton(
                  onPressed: _busy ? null : _load,
                  child: Text(tr(context, 'Retry')),
                ),
                TextButton(
                  onPressed: () => launchUrl(
                    Uri.parse(
                      'https://github.com/LeValue/KMReader-Porting/blob/main/docs/KOMGA_LIBRARY_MANAGEMENT.md',
                    ),
                    mode: LaunchMode.externalApplication,
                  ),
                  child: Text(tr(context, 'Server setup instructions')),
                ),
              ] else if (box.maxWidth >= 800)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: (box.maxWidth * .36).clamp(320.0, 390.0),
                      child: _destinationCard(),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _queueCard(min(420, max(96, box.maxHeight - 165))),
                    ),
                  ],
                )
              else ...[
                _destinationCard(),
                const SizedBox(height: 12),
                _queueCard(min(300, max(96, box.maxHeight * .45))),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}

import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../core/api.dart';
import '../../core/komga_library_admin.dart';
import '../../core/models.dart';
import '../../core/repository.dart';
import '../../ui/common.dart';
import '../../ui/strings.dart';
import '../../ui/wheel_scroll.dart';
import 'komga_name_dialog.dart';

const libraryFlags = {
  'scanCbx': 'Scan Comic Archives',
  'scanPdf': 'Scan PDF',
  'scanEpub': 'Scan EPUB',
  'scanOnStartup': 'Scan on Startup',
  'scanForceModifiedTime': 'Force Modified Time',
  'emptyTrashAfterScan': 'Empty Trash after Scan',
  'hashFiles': 'Hash Files',
  'hashPages': 'Hash Pages',
  'hashKoreader': 'Hash for KOReader',
  'analyzeDimensions': 'Analyze Page Dimensions',
  'repairExtensions': 'Repair Extensions',
  'convertToCbz': 'Convert to CBZ',
  'importComicInfoBook': 'Import ComicInfo Book Metadata',
  'importComicInfoSeries': 'Import ComicInfo Series Metadata',
  'importComicInfoCollection': 'Import ComicInfo Collections',
  'importComicInfoReadList': 'Import ComicInfo Read Lists',
  'importComicInfoSeriesAppendVolume': 'Append ComicInfo Volume',
  'importEpubBook': 'Import EPUB Book Metadata',
  'importEpubSeries': 'Import EPUB Series Metadata',
  'importMylarSeries': 'Import Mylar Series Metadata',
  'importLocalArtwork': 'Import Local Artwork',
  'importBarcodeIsbn': 'Import Barcode ISBN',
};
Json defaultLibrary() => {
  'name': '',
  'root': '',
  'oneshotsDirectory': '',
  'scanInterval': 'EVERY_6H',
  'seriesCover': 'FIRST',
  'scanDirectoryExclusions': ['#recycle', '@eaDir', '@Recycle'],
  for (final key in libraryFlags.keys)
    key: ![
      'scanOnStartup',
      'scanForceModifiedTime',
      'emptyTrashAfterScan',
      'hashPages',
      'hashKoreader',
      'repairExtensions',
      'convertToCbz',
      'importBarcodeIsbn',
    ].contains(key),
};
Json libraryPatch(Json values, Json? original) {
  final all = <String, dynamic>{};
  for (final key in defaultLibrary().keys) {
    final dynamic value = values[key];
    if (key == 'name' || key == 'root') {
      if (text(value).trim().isEmpty) {
        throw const FormatException('Name and root folder are required.');
      }
      all[key] = text(value).trim();
    } else if (key == 'scanDirectoryExclusions') {
      all[key] = (value as List? ?? [])
          .map((v) => '$v'.trim())
          .where((v) => v.isNotEmpty)
          .toSet()
          .toList();
    } else {
      all[key] = value;
    }
  }
  if (![
        'DISABLED',
        'HOURLY',
        'EVERY_6H',
        'EVERY_12H',
        'DAILY',
        'WEEKLY',
      ].contains(all['scanInterval']) ||
      ![
        'FIRST',
        'FIRST_UNREAD_OR_FIRST',
        'FIRST_UNREAD_OR_LAST',
        'LAST',
      ].contains(all['seriesCover'])) {
    throw const FormatException('Choose valid library settings.');
  }
  return {
    for (final e in all.entries)
      if (original == null ||
          jsonEncode(original[e.key]) != jsonEncode(e.value))
        e.key: e.value,
  };
}

class LibraryEditor extends StatefulWidget {
  const LibraryEditor({super.key, required this.repository, this.library});
  final Repository repository;
  final Json? library;
  @override
  State<LibraryEditor> createState() => _LibraryEditorState();
}

class _LibraryEditorState extends State<LibraryEditor> {
  late Json _values;
  late final Map<String, TextEditingController> _inputs;
  bool _busy = false, _saved = false;
  bool _legacyEnrollment = false, _rootEdited = false;
  List<String> _roots = const [];
  Future<void>? _companion;
  bool _underRoot(String path) => _roots.any(
    (root) => path.startsWith('$root/') && path.length > root.length + 1,
  );
  String? _pendingEnrollment;
  String? _enrollmentError;
  late final _admin = KomgaLibraryAdmin(widget.repository);
  String _enrollmentKey(String id) =>
      'komgaEnroll:${widget.repository.profile.id}:$id';
  bool get _dirty =>
      jsonEncode(_values) !=
      jsonEncode({...defaultLibrary(), ...?widget.library});
  @override
  void initState() {
    super.initState();
    _values = {...defaultLibrary(), ...?widget.library};
    _inputs = {
      for (final key in [
        'name',
        'root',
        'oneshotsDirectory',
        'scanDirectoryExclusions',
      ])
        key: TextEditingController(
          text: key == 'scanDirectoryExclusions'
              ? (_values[key] as List).join('\n')
              : text(_values[key]),
        ),
    };
    final id = widget.library?['id'];
    if (id is String &&
        widget.repository.store.setting<bool>(_enrollmentKey(id)) == true) {
      _pendingEnrollment = id;
    }
    if (id == null) _companion = _loadCompanion();
  }

  Future<void> _loadCompanion() async {
    try {
      final service = await _admin.uploadLibraries();
      if (mounted) {
        final capabilities = object(service['capabilities']);
        setState(() {
          _legacyEnrollment =
              capabilities['enrollment'] == true &&
              capabilities['automatic_libraries'] != true;
          _roots = (capabilities['library_roots'] as List? ?? const [])
              .whereType<String>()
              .where((root) => root.startsWith('/') && root != '/')
              .toList();
          _suggestFolder();
        });
      }
    } on ApiFailure {
      // The stock Komga editor is usable with or without its companion.
    }
  }

  void _suggestFolder() {
    if (_rootEdited || _roots.length != 1) return;
    final name = text(_values['name']).trim();
    var path = '';
    try {
      KomgaLibraryAdmin.validateComponent(name);
      path = '${_roots.single}/$name';
    } on ApiFailure {
      // The display name need not be a valid folder name.
    }
    _inputs['root']!.text = path;
    _values['root'] = path;
  }

  Future<void> _register(String id) async {
    try {
      await _admin.enrollLibrary(id);
      widget.repository.store.setSetting(_enrollmentKey(id), null);
      if (mounted) {
        setState(() {
          _saved = true;
          _pendingEnrollment = null;
        });
        Navigator.pop(context, true);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _enrollmentError = '$error';
        });
      }
    }
  }

  @override
  void dispose() {
    for (final input in _inputs.values) {
      input.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    if (_pendingEnrollment case final id?) {
      setState(() => _busy = true);
      await _register(id);
      return;
    }
    try {
      if (!widget.repository.profile.admin) {
        throw const ApiFailure('Admin access required.', status: 403);
      }
      if (widget.repository.offline) {
        throw const ApiFailure(
          'Reconnect to edit server content.',
          offline: true,
        );
      }
      setState(() => _busy = true);
      await _companion;
      if (!mounted) return;
      final patch = libraryPatch(_values, widget.library);
      if (patch.isEmpty) {
        Navigator.pop(context);
        return;
      }
      final id = widget.library?['id'];
      if (id == null && _underRoot(text(patch['root']))) {
        final root = text(patch['root']).replaceFirst(RegExp(r'/+$'), '');
        await _admin.ensureLibraryFolder(root);
        patch['root'] = root;
      } else if (id != null) {
        final latest = object(
          await widget.repository.api.request(
            '/api/v1/libraries/${Uri.encodeComponent(id)}',
          ),
        );
        for (final key in patch.keys) {
          if (jsonEncode(latest[key]) != jsonEncode(widget.library![key])) {
            throw const ApiFailure(
              'This library changed on another device. Reload it before saving.',
            );
          }
        }
      }
      final response = await widget.repository.api.request(
        id == null
            ? '/api/v1/libraries'
            : '/api/v1/libraries/${Uri.encodeComponent(id)}',
        method: id == null ? 'POST' : 'PATCH',
        body: patch,
      );
      widget.repository.refreshContent();
      if (id == null && _legacyEnrollment) {
        _saved = true;
        final created = text(object(response)['id']);
        if (created.isEmpty) {
          if (mounted) {
            setState(() => _busy = false);
            showError(
              context,
              const ApiFailure(
                'Library created. The server did not return its ID for registration.',
              ),
            );
            Navigator.pop(context, true);
          }
          return;
        }
        widget.repository.store.setSetting(_enrollmentKey(created), true);
        if (mounted) setState(() => _pendingEnrollment = created);
        await _register(created);
        return;
      }
      if (mounted) {
        setState(() => _saved = true);
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        showError(context, e);
      }
    }
  }

  Future<void> _browse() async {
    final value = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) => ServerFolderPicker(
          roots: _roots,
          repository: widget.repository,
          initial: !_rootEdited && _roots.length == 1
              ? _roots.single
              : _inputs['root']!.text,
        ),
      ),
    );
    if (value == null || !mounted) return;
    setState(() {
      _rootEdited = true;
      _values['root'] = value;
      _inputs['root']!.text = value;
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _saved || !_busy && !_dirty,
    onPopInvokedWithResult: (popped, _) async {
      if (popped || _busy) return;
      if (await confirm(
            context,
            'Discard Changes',
            'Discard your unsaved changes?',
          ) &&
          context.mounted) {
        setState(() => _saved = true);
        Navigator.pop(context);
      }
    },
    child: Scaffold(
      appBar: AppBar(
        title: Text(
          tr(context, widget.library == null ? 'Add Library' : 'Edit Library'),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : _save,
            child: Text(
              tr(
                context,
                _pendingEnrollment == null ? 'Save' : 'Retry registration',
              ),
            ),
          ),
        ],
      ),
      body: AbsorbPointer(
        absorbing: _busy || _pendingEnrollment != null,
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            if (_busy) const LinearProgressIndicator(),
            if (_pendingEnrollment != null)
              ListTile(
                leading: const Icon(Icons.info_outline),
                title: Text(
                  tr(
                    context,
                    'Library created. Upload registration is pending.',
                  ),
                ),
                subtitle: _enrollmentError == null
                    ? null
                    : Text(_enrollmentError!),
              ),
            for (final key in [
              'name',
              'root',
              'oneshotsDirectory',
              'scanDirectoryExclusions',
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: TextField(
                  controller: _inputs[key],
                  minLines: key == 'scanDirectoryExclusions' ? 3 : 1,
                  maxLines: key == 'scanDirectoryExclusions' ? 6 : 1,
                  decoration: InputDecoration(
                    labelText: tr(
                      context,
                      {
                        'name': 'Name',
                        'root': 'Root Folder',
                        'oneshotsDirectory': 'One Shot Folder',
                        'scanDirectoryExclusions':
                            'Excluded Folders (one per line)',
                      }[key]!,
                    ),
                    helperMaxLines: 5,
                    helperText: key != 'root' || _roots.isEmpty
                        ? null
                        : _underRoot(text(_values['root']).trim())
                        ? tr(
                            context,
                            'Missing folders are created on save. Uploads are enabled automatically.',
                          )
                        : '${tr(context, 'Automatic uploads in')} ${_roots.join(', ')}',
                    suffixIcon: key == 'root'
                        ? IconButton(
                            tooltip: tr(context, 'Browse'),
                            onPressed: _browse,
                            icon: const Icon(CupertinoIcons.folder),
                          )
                        : null,
                  ),
                  onChanged: (v) => setState(() {
                    _values[key] = key == 'scanDirectoryExclusions'
                        ? v.split('\n')
                        : v;
                    if (key == 'root') _rootEdited = true;
                    if (key == 'name') _suggestFolder();
                  }),
                ),
              ),
            for (final key in ['scanInterval', 'seriesCover'])
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  tr(
                    context,
                    key == 'scanInterval' ? 'Scan Interval' : 'Series Cover',
                  ),
                ),
                subtitle: Text(text(_values[key]).replaceAll('_', ' ')),
                onTap: () async {
                  final values = key == 'scanInterval'
                      ? [
                          'DISABLED',
                          'HOURLY',
                          'EVERY_6H',
                          'EVERY_12H',
                          'DAILY',
                          'WEEKLY',
                        ]
                      : [
                          'FIRST',
                          'FIRST_UNREAD_OR_FIRST',
                          'FIRST_UNREAD_OR_LAST',
                          'LAST',
                        ];
                  final selected = await chooseValue(
                    context,
                    title: key == 'scanInterval'
                        ? 'Scan Interval'
                        : 'Series Cover',
                    selected: text(_values[key]),
                    choices: {
                      for (final v in values) v: v.replaceAll('_', ' '),
                    },
                  );
                  if (selected != null && mounted) {
                    setState(() => _values[key] = selected);
                  }
                },
              ),
            for (final flag in libraryFlags.entries)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(tr(context, flag.value)),
                value: _values[flag.key] == true,
                onChanged: (v) => setState(() => _values[flag.key] = v),
              ),
          ],
        ).withWheelScrolling(),
      ),
    ),
  );
}

class ServerFolderPicker extends StatefulWidget {
  const ServerFolderPicker({
    super.key,
    required this.repository,
    this.initial = '',
    this.roots = const [],
  });
  final Repository repository;
  final String initial;
  final List<String> roots;
  @override
  State<ServerFolderPicker> createState() => _ServerFolderPickerState();
}

class _ServerFolderPickerState extends State<ServerFolderPicker> {
  late String _path;
  late Future<Json> _future;
  @override
  void initState() {
    super.initState();
    _path = widget.initial;
    _load();
  }

  void _load() {
    _future = widget.repository.api
        .request(
          '/api/v1/filesystem',
          method: 'POST',
          body: {'path': _path, 'showFiles': false},
        )
        .then(object);
  }

  Future<void> _newFolder() async {
    final name = await komgaNameDialog(context, 'New folder', '');
    if (name == null || !mounted) return;
    try {
      KomgaLibraryAdmin.validateComponent(name);
      // Defer all filesystem changes until the library itself is saved.
      Navigator.pop(context, '$_path/$name');
    } on ApiFailure catch (error) {
      showError(context, error);
    }
  }

  void _go(String path) => setState(() {
    _path = path;
    _load();
  });
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(tr(context, 'Root Folder')),
      actions: [
        TextButton(
          onPressed: _path.isEmpty ? null : () => Navigator.pop(context, _path),
          child: Text(tr(context, 'Choose')),
        ),
      ],
    ),
    body: FutureBuilder<Json>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return FailureView(error: snapshot.error!, retry: () => _go(_path));
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator.adaptive());
        }
        final data = snapshot.data!;
        return ListView(
          children: [
            ListTile(
              title: SelectableText(
                _path.isEmpty ? tr(context, 'Server Folders') : _path,
              ),
            ),
            if (widget.roots.any(
              (root) => _path == root || _path.startsWith('$root/'),
            ))
              ListTile(
                leading: const Icon(Icons.create_new_folder_outlined),
                title: Text(tr(context, 'New folder')),
                onTap: _newFolder,
              ),
            if (data['parent'] != null)
              ListTile(
                leading: const Icon(CupertinoIcons.arrow_up),
                title: Text(tr(context, 'Parent Folder')),
                onTap: () => _go(text(data['parent'])),
              ),
            for (final item in (data['directories'] as List? ?? []).map(object))
              ListTile(
                leading: const Icon(CupertinoIcons.folder),
                title: Text(text(item['name'])),
                onTap: () => _go(text(item['path'])),
              ),
          ],
        ).withWheelScrolling();
      },
    ),
  );
}

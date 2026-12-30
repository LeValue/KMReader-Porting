import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../../core/app_controller.dart';
import '../../core/local_library.dart';
import '../../core/models.dart';
import '../../core/reader_launch.dart';
import '../../ui/common.dart';
import '../../ui/content_lock.dart';
import '../../ui/strings.dart';
import '../reader/document_readers.dart';
import '../reader/reader_page.dart';

class LocalLibraryPage extends StatefulWidget {
  const LocalLibraryPage({
    super.key,
    required this.app,
    this.standalone = false,
  });
  final AppController app;
  final bool standalone;
  @override
  State<LocalLibraryPage> createState() => _LocalLibraryPageState();
}

class _LocalLibraryPageState extends State<LocalLibraryPage> {
  bool _importing = false;
  bool _choosingFolder = false;
  LocalLibrary get library => widget.app.localLibrary;
  @override
  void initState() {
    super.initState();
    widget.app.localFolders.start();
  }

  Future<void> _manageFolders() async {
    final sources = widget.app.localFolders;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, updateDialog) => ListenableBuilder(
          listenable: sources,
          builder: (context, _) => AlertDialog(
            title: Text(tr(context, 'Watched Folders')),
            content: SizedBox(
              width: 420,
              height: sources.folders.isEmpty
                  ? 72
                  : MediaQuery.sizeOf(context).height * .30,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (sources.folders.isEmpty)
                    Text(
                      tr(
                        context,
                        'Choose a folder to import its books automatically.',
                      ),
                    ),
                  if (sources.scanning) const LinearProgressIndicator(),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final source in sources.folders)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(source.name),
                            subtitle: sources.failures.containsKey(source.id)
                                ? Text(
                                    tr(
                                      context,
                                      'Some files could not be imported.',
                                    ),
                                  )
                                : null,
                            trailing: IconButton(
                              tooltip: tr(context, 'Stop Watching'),
                              onPressed: () async {
                                try {
                                  await sources.remove(source);
                                } catch (error) {
                                  if (context.mounted) {
                                    showError(context, error);
                                  }
                                }
                              },
                              icon: const Icon(Icons.remove_circle_outline),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              if (sources.folders.isNotEmpty)
                TextButton(
                  onPressed: sources.scanning ? null : sources.refresh,
                  child: Text(tr(context, 'Refresh')),
                ),
              TextButton(
                onPressed: _choosingFolder
                    ? null
                    : () async {
                        updateDialog(() => _choosingFolder = true);
                        try {
                          await sources.add();
                        } catch (error) {
                          if (context.mounted) showError(context, error);
                        } finally {
                          _choosingFolder = false;
                          if (context.mounted) updateDialog(() {});
                        }
                      },
                child: Text(tr(context, 'Add Folder')),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(tr(context, 'Done')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _import() async {
    if (_importing) return;
    setState(() => _importing = true);
    final errors = <String>[];
    try {
      final files = await openFiles(
        // Android providers can label CB7/CBR as generic binary files.
        acceptedTypeGroups: Platform.isAndroid
            ? const []
            : const [
                XTypeGroup(
                  label: 'EPUB / PDF / Comics',
                  extensions: LocalLibrary.extensions,
                ),
              ],
      );
      if (!mounted) return;
      for (final file in files) {
        try {
          await library.importFile(file);
        } on FormatException catch (error) {
          if (mounted) {
            errors.add('${file.name}: ${tr(context, error.message)}');
          }
        } catch (_) {
          if (mounted) {
            errors.add(
              '${file.name}: ${tr(context, 'Could not import this file.')}',
            );
          }
        }
      }
      if (mounted && errors.isNotEmpty) showError(context, errors.join('\n'));
    } catch (_) {
      if (mounted) showError(context, 'Could not open the file picker.');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _open(Book book) async {
    if (!await unlockItem(context, library, CatalogItem('books', book.json)) ||
        !mounted) {
      return;
    }
    final file = library.bookFile(book);
    if (!await file.exists()) {
      if (mounted) {
        showError(
          context,
          'The imported copy is missing. Select the original file to restore it.',
        );
      }
      return;
    }
    if (!mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => book.format == 'comic'
            ? ReaderPage(
                repository: library,
                book: book,
                rasterPages: LocalComicPages(file),
              )
            : DocumentReader(
                repository: library,
                book: book,
                load: () async => file,
                incognito: false,
              ),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _remove(Book book) async {
    final remove = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr(context, 'Remove Local Book')),
        content: Text(
          tr(
            context,
            'Only the imported copy is removed. The original file stays on your device.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr(context, 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr(context, 'Remove')),
          ),
        ],
      ),
    );
    if (remove != true) return;
    try {
      await library.remove(book);
    } catch (error) {
      if (mounted) showError(context, error);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: widget.standalone
        ? AppBar(
            title: Text(tr(context, 'Local Books')),
            actions: [
              IconButton(
                tooltip: tr(context, 'Protected content'),
                icon: const Icon(Icons.admin_panel_settings_outlined),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => ContentLockSettings(repository: library),
                  ),
                ),
              ),
            ],
          )
        : null,
    body: ListenableBuilder(
      listenable: Listenable.merge([library, library.store.contentPrivacy]),
      builder: (context, _) {
        final books = library.books
            .where(
              (book) => library.locks.visible(CatalogItem('books', book.json)),
            )
            .toList();
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(20),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final label = Text(
                    tr(
                      context,
                      'Import EPUB, PDF or comic archives (CBZ, CBR, CB7, CBT).',
                    ),
                  );
                  final actions = Wrap(
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ContentAccessButton(repository: library),
                      if (widget.app.localFolders.supported)
                        IconButton(
                          tooltip: tr(context, 'Watched Folders'),
                          onPressed: _manageFolders,
                          icon: const Icon(Icons.folder_open),
                        ),
                      FilledButton.icon(
                        onPressed: _importing ? null : _import,
                        icon: const Icon(Icons.add),
                        label: Text(tr(context, 'Import Files')),
                      ),
                    ],
                  );
                  return constraints.maxWidth < 480
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [label, const SizedBox(height: 8), actions],
                        )
                      : Row(
                          children: [
                            Expanded(child: label),
                            const SizedBox(width: 12),
                            actions,
                          ],
                        );
                },
              ),
            ),
            if (_importing) const LinearProgressIndicator(),
            Expanded(
              child: books.isEmpty
                  ? Center(child: Text(tr(context, 'No local books yet')))
                  : ListView.builder(
                      itemCount: books.length,
                      itemBuilder: (context, index) {
                        final book = books[index];
                        final item = CatalogItem('books', book.json);
                        final locked = !library.locks.accessible(item);
                        return ListTile(
                          leading: Icon(
                            locked
                                ? Icons.lock_outline
                                : book.format == 'comic'
                                ? Icons.collections_bookmark_outlined
                                : Icons.menu_book_outlined,
                          ),
                          title: Text(catalogTitle(context, library, item)),
                          subtitle: Text(
                            '${book.format.toUpperCase()}${book.page > 0 ? ' · ${book.page} / ${book.pages}' : ''}',
                          ),
                          onTap: () => _open(book),
                          trailing: PopupMenuButton<String>(
                            onSelected: (action) async {
                              if (action == 'lock') {
                                await editContentLock(context, library, item);
                              } else if (action == 'remove') {
                                await _remove(book);
                              } else {
                                try {
                                  await ReaderLaunch(
                                    library.profile.id,
                                    book.id,
                                  ).openWindow();
                                } catch (failure) {
                                  if (context.mounted) {
                                    showError(context, failure);
                                  }
                                }
                              }
                            },
                            itemBuilder: (context) => [
                              PopupMenuItem(
                                value: 'lock',
                                child: Text(
                                  tr(
                                    context,
                                    library.locks.direct(item) == null
                                        ? 'Lock content'
                                        : 'Edit content lock',
                                  ),
                                ),
                              ),
                              if (!locked && ReaderLaunch.supported)
                                PopupMenuItem(
                                  value: 'window',
                                  child: Text(
                                    tr(context, 'Open in New Window'),
                                  ),
                                ),
                              if (!locked)
                                PopupMenuItem(
                                  value: 'remove',
                                  child: Text(tr(context, 'Remove')),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    ),
  );
}

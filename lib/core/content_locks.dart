import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'models.dart';
import 'store.dart';

/// Null means inherit. An explicit all-false style still requires authentication.
@immutable
class LockAppearance {
  const LockAppearance({
    this.blur = true,
    this.maskTitle = true,
    this.hide = false,
  });
  final bool blur, maskTitle, hide;
  factory LockAppearance.fromJson(Json json) => LockAppearance(
    blur: json['blur'] != false,
    maskTitle: json['maskTitle'] != false,
    hide: json['hide'] == true,
  );
  Json get json => {'blur': blur, 'maskTitle': maskTitle, 'hide': hide};
}

class ContentRule {
  ContentRule(CatalogItem item, this.appearance)
    : item = CatalogItem(item.kind, {
        'id': item.id,
        'name': item.title,
        if (item.book.libraryId.isNotEmpty) 'libraryId': item.book.libraryId,
        if (item.book.seriesId.isNotEmpty) 'seriesId': item.book.seriesId,
      });
  final CatalogItem item;
  final LockAppearance? appearance;
  String get key => '${item.kind}:${item.id}';
  Json get json => {
    'kind': item.kind,
    ...item.json,
    if (appearance != null) 'appearance': appearance!.json,
  };
}

/// Local files and profiles without a custom default use the app setting.
/// Never persist a grant, including for a separately launched Windows reader.
class ContentPrivacy extends ChangeNotifier {
  ContentPrivacy(this.store)
    : defaults = LockAppearance.fromJson(
        object(store.setting<dynamic>('contentLockDefaults')),
      );
  final LocalStore store;
  LockAppearance defaults;
  final _profiles = <String, ContentLocks>{};
  ContentLocks forProfile(String id) =>
      _profiles.putIfAbsent(id, () => ContentLocks._(this, id));
  int _privateDialogs = 0;
  bool get hasGrants => _profiles.values.any((p) => p.hasGrants);
  // Opening the authenticated manager must protect the window without
  // rebuilding the catalogs or rescheduling the download worker.
  final _protection = ValueNotifier(false);
  ValueListenable<bool> get protection => _protection;
  bool get sensitive => _protection.value;
  void _updateProtection() =>
      _protection.value = _privateDialogs > 0 || hasGrants;

  Future<void> privateDialog(Future<void> Function() open) async {
    _privateDialogs++;
    _updateProtection();
    try {
      await open();
    } finally {
      _privateDialogs--;
      _updateProtection();
    }
  }

  void setDefaults(LockAppearance value) {
    store.setSetting('contentLockDefaults', value.json);
    defaults = value;
    notifyListeners();
  }

  void relock() {
    if (!hasGrants) return;
    for (final profile in _profiles.values) {
      profile._grants.clear();
    }
    _changed();
  }

  void _changed() {
    _updateProtection();
    notifyListeners();
  }

  void forget(String profile) {
    final removed = _profiles.remove(profile);
    if (removed != null && removed.hasGrants) {
      removed._grants.clear();
      _changed();
    }
  }
}

class ContentLocks {
  ContentLocks._(this.privacy, this.profile) {
    final saved = privacy.store.setting<dynamic>(_setting);
    final state = object(saved);
    if (saved is List) {
      // Import locks created by earlier releases individually.
      for (final entry in saved) {
        final rule = _parse(object(entry));
        _personal[rule.key] = rule;
        _pending[rule.key] = rule.json;
      }
    } else {
      _pending.addAll(object(state['pending']));
      _load(state);
    }
    _indexParents();
  }

  final ContentPrivacy privacy;
  final String profile;
  String get _setting => 'contentLocks:$profile';
  final _personal = <String, ContentRule>{};
  final _managed = <String, ContentRule>{};
  final _rules = <String, ContentRule>{};
  final _grants = <String>{};
  final _pending = <String, dynamic>{};
  LockAppearance? _defaults;
  LockAppearance get defaults => _defaults ?? privacy.defaults;
  int _managedRevision = 0;
  int get managedRevision => _managedRevision;
  bool get hasMandatory =>
      _managed.values.any((r) => r.appearance?.hide == false);
  bool get canManage =>
      hasMandatory || _personal.values.any((r) => !denied(r.item));
  bool get hasPending => _pending.isNotEmpty;
  Iterable<ContentRule> get rules => _rules.values;
  Iterable<ContentRule> get personalRules => _personal.values;
  bool get hasGrants => _grants.isNotEmpty;
  ContentRule? direct(CatalogItem item) => _personal['${item.kind}:${item.id}'];
  bool managed(CatalogItem item) =>
      _applicable(item).any((r) => _managed.containsKey(r.key));
  bool denied(CatalogItem item) =>
      _applicable(item).any((r) => _managed[r.key]?.appearance?.hide == true);

  ContentRule _parse(Json row) => ContentRule(
    CatalogItem(text(row['kind']), row),
    row['appearance'] == null
        ? null
        : LockAppearance.fromJson(object(row['appearance'])),
  );

  void _load(Json state) {
    _defaults = state['defaults'] == null
        ? null
        : LockAppearance.fromJson(object(state['defaults']));
    _personal.clear();
    for (final value in object(state['rules']).values) {
      final rule = _parse(object(value));
      _personal[rule.key] = rule;
    }
    _managed.clear();
    for (final value in object(state['managed']).values) {
      final row = object(value);
      final rule = ContentRule(
        CatalogItem(text(row['kind']), row),
        LockAppearance(hide: row['mode'] != 'lock'),
      );
      _managed[rule.key] = rule;
    }
  }

  Json get _state => {
    'rules': {for (final e in _personal.entries) e.key: e.value.json},
    'managed': {
      for (final e in _managed.entries)
        e.key: {
          'kind': e.value.item.kind,
          'id': e.value.item.id,
          'mode': e.value.appearance!.hide ? 'hide' : 'lock',
        },
    },
    'defaults': _defaults?.json,
    'pending': _pending,
  };

  Json get changes {
    final batch = <String, dynamic>{};
    var bytes = 0;
    for (final entry in _pending.entries) {
      bytes += utf8.encode(jsonEncode({entry.key: entry.value})).length;
      if (batch.isNotEmpty && (bytes > 15000 || batch.length >= 64)) break;
      batch[entry.key] = entry.value;
    }
    return batch;
  }

  // Validate a whole response before acknowledging an offline edit or
  // replacing any cached restrictions.
  void _validate(Json snapshot) {
    for (final section in ['rules', 'managed']) {
      if (snapshot[section] is! Map) {
        throw const FormatException('Missing content rules');
      }
      for (final entry in object(snapshot[section]).entries) {
        final row = object(entry.value);
        if (!const {'libraries', 'series', 'books'}.contains(row['kind']) ||
            text(row['id']).isEmpty ||
            entry.key != "${row['kind']}:${row['id']}" ||
            (section == 'managed' &&
                !const {'hide', 'lock'}.contains(row['mode']))) {
          throw const FormatException('Invalid content rule');
        }
      }
    }
  }

  void accept(Json snapshot, Json sent) {
    _validate(snapshot);
    final previous = _state..remove('pending');
    final before = jsonEncode(previous);
    final previousManaged = jsonEncode(previous['managed']);
    final wasPending = _pending.isNotEmpty;
    for (final e in sent.entries) {
      if (identical(_pending[e.key], e.value)) _pending.remove(e.key);
    }
    final rules = Map<String, dynamic>.of(object(snapshot['rules']));
    for (final e in _pending.entries) {
      if (e.key == 'defaults') continue;
      if (e.value == null) {
        rules.remove(e.key);
      } else {
        rules[e.key] = e.value;
      }
    }
    _load({
      ...snapshot,
      'rules': rules,
      'defaults': _pending['defaults'] ?? snapshot['defaults'],
    });
    final updated = _state..remove('pending');
    if (previousManaged != jsonEncode(updated['managed'])) _managedRevision++;
    if (jsonEncode(updated) == before) {
      _indexParents();
      // A server acknowledgement must not close a reader that was just unlocked.
      if (wasPending && sent.isNotEmpty) _write();
      return;
    }
    _grants.clear();
    _write();
  }

  void setDefaults(LockAppearance value) {
    _defaults = value;
    _pending['defaults'] = value.json;
    _write();
  }

  bool _libraries = false, _series = false;
  void _indexParents() {
    _rules
      ..clear()
      ..addAll(_managed)
      ..addAll(_personal);
    _libraries = rules.any((rule) => rule.item.kind == 'libraries');
    _series = rules.any((rule) => rule.item.kind == 'series');
  }

  Iterable<ContentRule> _applicable(CatalogItem item) sync* {
    if (_rules.isEmpty) return;
    final own = _rules['${item.kind}:${item.id}'];
    final isBook = item.kind == 'books';
    if ((isBook && (_libraries || _series)) ||
        (item.kind == 'series' && _libraries)) {
      var seriesId = isBook ? item.book.seriesId : item.id;
      var libraryId = item.book.libraryId;
      // Some links and offline entries only have an ID. Prefer current
      // catalog data over the snapshot taken when the rule was created.
      if (isBook &&
          ((_libraries && libraryId.isEmpty) ||
              (_series && seriesId.isEmpty))) {
        final cached = Book(
          object(privacy.store.cached(profile, 'book:${item.id}')),
        );
        if (seriesId.isEmpty) seriesId = cached.seriesId;
        if (libraryId.isEmpty) libraryId = cached.libraryId;
      }
      if (seriesId.isEmpty) seriesId = own?.item.book.seriesId ?? '';
      final series = seriesId.isEmpty ? null : _rules['series:$seriesId'];
      if (_libraries && libraryId.isEmpty && seriesId.isNotEmpty) {
        libraryId = text(
          object(
            privacy.store.cached(profile, 'detail:series:$seriesId'),
          )['libraryId'],
        );
        if (libraryId.isEmpty) libraryId = series?.item.book.libraryId ?? '';
      }
      if (libraryId.isEmpty) libraryId = own?.item.book.libraryId ?? '';
      final library = _rules['libraries:$libraryId'];
      if (library != null) yield library;
      if (isBook && series != null) yield series;
    }
    if (own != null) yield own;
  }

  bool protected(CatalogItem item) =>
      _rules.isNotEmpty && _applicable(item).isNotEmpty;
  LockAppearance? appearance(CatalogItem item) {
    if (_rules.isEmpty) return null;
    var locked = false;
    var result = defaults;
    for (final rule in _applicable(item)) {
      if (_managed[rule.key]?.appearance?.hide == true) {
        return const LockAppearance(hide: true);
      }
      if (!_grants.contains(rule.key)) locked = true;
      result = _personal[rule.key]?.appearance ?? result;
    }
    return locked ? result : null;
  }

  bool visible(CatalogItem item) => appearance(item)?.hide != true;
  bool accessible(CatalogItem item) => appearance(item) == null;

  void save(CatalogItem item, LockAppearance? appearance) {
    if (item.id.isEmpty ||
        !const {'books', 'series', 'libraries'}.contains(item.kind)) {
      throw ArgumentError('Invalid content lock target');
    }
    final rule = ContentRule(item, appearance);
    _personal[rule.key] = rule;
    _pending[rule.key] = rule.json;
    _grants.remove(rule.key);
    _write();
  }

  void remove(CatalogItem item) {
    final key = '${item.kind}:${item.id}';
    _personal.remove(key);
    _pending[key] = null;
    _grants.remove(key);
    _write();
  }

  void _write() {
    privacy.store.setSetting(_setting, _state);
    _indexParents();
    privacy._changed();
  }

  void relock(CatalogItem item) {
    if (_grants.remove('${item.kind}:${item.id}')) privacy._changed();
  }

  LockAppearance inherited(CatalogItem item) {
    var result = defaults;
    for (final rule in _applicable(item)) {
      if (rule.key != '${item.kind}:${item.id}') {
        result = _personal[rule.key]?.appearance ?? result;
      }
    }
    return result;
  }

  void grant(CatalogItem item) {
    if (denied(item)) return;
    _grants.addAll(_applicable(item).map((rule) => rule.key));
    privacy._changed();
  }

  void grantManaged() {
    _grants.addAll(
      _managed.keys.where((key) => _managed[key]!.appearance?.hide == false),
    );
    privacy._changed();
  }

  void grantAll() {
    _grants.addAll(
      _rules.keys.where((key) => _managed[key]?.appearance?.hide != true),
    );
    privacy._changed();
  }
}

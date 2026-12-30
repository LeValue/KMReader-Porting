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

/// Rules are local to the account. Only display defaults are app-wide.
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
    final entries = privacy.store.setting<List<dynamic>>(_setting) ?? const [];
    for (final value in entries) {
      final row = object(value);
      final rule = ContentRule(
        CatalogItem(text(row['kind']), row),
        row['appearance'] == null
            ? null
            : LockAppearance.fromJson(object(row['appearance'])),
      );
      _rules[rule.key] = rule;
    }
    _indexParents();
  }

  final ContentPrivacy privacy;
  final String profile;
  String get _setting => 'contentLocks:$profile';
  final _rules = <String, ContentRule>{};
  final _grants = <String>{};
  Iterable<ContentRule> get rules => _rules.values;
  bool get hasGrants => _grants.isNotEmpty;
  ContentRule? direct(CatalogItem item) => _rules['${item.kind}:${item.id}'];

  bool _libraries = false, _series = false;
  void _indexParents() {
    _libraries = rules.any((rule) => rule.item.kind == 'libraries');
    _series = rules.any((rule) => rule.item.kind == 'series');
  }

  Iterable<ContentRule> _applicable(CatalogItem item) sync* {
    if (_rules.isEmpty) return;
    final own = direct(item);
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
    var result = privacy.defaults;
    for (final rule in _applicable(item)) {
      if (!_grants.contains(rule.key)) locked = true;
      result = rule.appearance ?? result;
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
    _persist({..._rules, rule.key: rule}, rule.key);
  }

  void remove(CatalogItem item) {
    final key = '${item.kind}:${item.id}';
    _persist({..._rules}..remove(key), key);
  }

  void _persist(Map<String, ContentRule> next, String key) {
    privacy.store.setSetting(_setting, [
      for (final rule in next.values) rule.json,
    ]);
    _rules
      ..clear()
      ..addAll(next);
    _indexParents();
    _grants.remove(key);
    privacy._changed();
  }

  void relock(CatalogItem item) {
    if (_grants.remove('${item.kind}:${item.id}')) privacy._changed();
  }

  LockAppearance inherited(CatalogItem item) {
    var result = privacy.defaults;
    for (final rule in _applicable(item)) {
      if (rule != direct(item)) result = rule.appearance ?? result;
    }
    return result;
  }

  void grant(CatalogItem item) {
    _grants.addAll(_applicable(item).map((rule) => rule.key));
    privacy._changed();
  }

  void grantAll() {
    _grants.addAll(_rules.keys);
    privacy._changed();
  }
}

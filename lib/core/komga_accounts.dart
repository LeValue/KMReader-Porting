import 'api.dart';
import 'komga_library_admin.dart';
import 'models.dart';
import 'repository.dart';

/// Admin-only requests are never added to the catalog or offline cache.
class KomgaAccounts {
  KomgaAccounts(this.repository);
  final Repository repository;
  static const _path = '$komgaUploadPrefix/access';

  Future<Json> _request([Json? body]) async {
    KomgaLibraryAdmin(repository).requireAdmin();
    try {
      return object(
        await repository.api.request(
          _path,
          method: body == null ? 'GET' : 'POST',
          body: body,
        ),
      );
    } on ApiFailure catch (error) {
      if (body == null && error.status == 404) {
        throw const ApiFailure(
          'Update kmreader-admin to manage server accounts.',
        );
      }
      if (error.status == 409) {
        throw const ApiFailure(
          'Access settings changed. Refresh and try again.',
        );
      }
      if (body != null &&
          const ['protect', 'remove', 'sync'].contains(body['action']) &&
          (error.offline || (error.status ?? 0) >= 500)) {
        throw const ApiFailure(
          'Review the rules in Server protection before considering the content protected.',
        );
      }
      rethrow;
    }
  }

  Future<Json> load() async {
    final data = await _request();
    if (text(data['revision']).isEmpty ||
        data['users'] is! List ||
        data['rules'] is! Map ||
        data['libraries'] is! Map ||
        text(data['owner']).isEmpty) {
      throw const ApiFailure('The server returned an unexpected response.');
    }
    return data;
  }

  Future<void> change(
    Json snapshot,
    String action, [
    Json fields = const {},
  ]) async {
    final result = await _request({
      ...fields,
      'revision': snapshot['revision'],
      'action': action,
    });
    if (result['ok'] != true) {
      throw const ApiFailure('The server returned an unexpected response.');
    }
    if (!repository.closed) {
      final previous = repository.locks.managedRevision;
      await repository.syncLocks();
      if (!repository.closed && previous == repository.locks.managedRevision) {
        repository.refreshContent();
      }
    }
  }

  Future<void> password(String id, String password) async {
    KomgaLibraryAdmin(repository).requireAdmin();
    await repository.api.request(
      '/api/v2/users/${Uri.encodeComponent(id)}/password',
      method: 'PATCH',
      body: {'password': password},
    );
  }
}

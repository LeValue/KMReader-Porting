import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show compute;

import 'server_dns.dart';
import 'models.dart';
import 'komga_lan.dart';
import 'app_version.dart';
import 'network_preferences.dart';
import 'client_log.dart';
import 'server_event.dart';

class ApiFailure implements Exception {
  const ApiFailure(
    this.message, {
    this.status,
    this.offline = false,
    this.path,
    this.retryable = false,
  });
  final String? path;
  final String message;
  final int? status;
  final bool offline, retryable;
  @override
  String toString() => message;
}

class KomgaApi {
  KomgaApi(
    this.base, {
    required this.authentication,
    required this._credential,
    http.Client? client,
    ServerDns dns = systemDns,
  }) : _client = client ?? komgaClient(base, dns);
  final Uri base;
  final Authentication authentication;
  final String _credential;
  final http.Client _client;
  bool _closed = false;
  bool authenticating = false;
  String? policySession;
  NetworkPreferences Function()? readNetworkPreferences;
  NetworkPreferences get network =>
      readNetworkPreferences?.call() ??
      const NetworkPreferences(
        request: 25,
        download: 60,
        authentication: 25,
        retries: 1,
      );
  final _transfers = <String, ({String path, Future<void> future})>{};

  Uri uri(String path, [Map<String, dynamic>? query]) {
    if (!path.startsWith('/') || path.startsWith('//')) {
      throw ArgumentError('API path must be absolute');
    }
    final result = Uri.parse('${base.toString()}$path');
    if (result.origin != base.origin ||
        !result.path.startsWith('${base.path}/')) {
      throw ArgumentError('Request outside configured server');
    }
    return query == null
        ? result
        : result.replace(
            queryParameters: {
              for (final e in query.entries)
                if (e.value != null)
                  e.key: e.value is Iterable
                      ? (e.value as Iterable).map((v) => '$v').toList()
                      : '${e.value}',
            },
          );
  }

  Map<String, String> get headers => {
    'Accept': 'application/json',
    'X-KMReader-Session': ?policySession,
    'User-Agent': 'KMReader-Porting/$appVersion',
    if (_credential.isNotEmpty)
      if (authentication == Authentication.apiKey)
        'X-API-Key': _credential
      else
        'Authorization': 'Basic $_credential',
  };

  Future<http.StreamedResponse> send(
    String path, {
    String method = 'GET',
    dynamic body,
    Map<String, dynamic>? query,
    Map<String, String>? extra,
    Future<void>? abortTrigger,
    Set<int> acceptedStatuses = const {},
    Duration? responseTimeout,
  }) async {
    if (_closed) throw const ApiFailure('The server connection was closed.');
    final timeoutAbort = Completer<void>();
    final request = http.AbortableRequest(
      method,
      uri(path, query),
      abortTrigger: abortTrigger == null
          ? timeoutAbort.future
          : Future.any([abortTrigger, timeoutAbort.future]),
    )..followRedirects = false;
    request.headers.addAll({...headers, ...?extra});
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    try {
      final response = await _client
          .send(request)
          .timeout(
            responseTimeout ??
                Duration(
                  seconds: authenticating
                      ? network.authentication
                      : network.request,
                ),
          );
      ClientLog.instance.add(
        response.statusCode >= 400 ? 'error' : 'debug',
        authenticating
            ? 'authentication'
            : path.contains('/pages/') || path.contains('/thumbnail')
            ? 'media'
            : 'api',
        '$method HTTP ${response.statusCode}',
      );
      if ((response.statusCode < 200 || response.statusCode >= 300) &&
          !acceptedStatuses.contains(response.statusCode)) {
        // Error payloads are not used; do not keep reading an unbounded body.
        await response.stream
            .listen((_) {})
            .cancel()
            .timeout(responseTimeout ?? Duration(seconds: network.request));
        final status = response.statusCode;
        throw ApiFailure(
          switch (status) {
            401 => 'Authentication failed. Check your credentials.',
            403 => 'This account does not have permission for this action.',
            404 => 'This content is unavailable or the server does not support this feature.',
            >= 300 && < 400 =>
              'The server redirected the request. Use its final address.',
            _ => 'The server returned HTTP $status. Please try again.',
          },
          status: status,
          retryable: status == 429 || status >= 500,
          path: path,
        );
      }
      return response;
    } on HandshakeException {
      throw ApiFailure(
        'HTTPS verification failed. Check the server name and certificate.',
        path: path,
      );
    } on http.RequestAbortedException {
      throw const ApiFailure('Download cancelled.');
    } on TimeoutException {
      if (!timeoutAbort.isCompleted) timeoutAbort.complete();
      ClientLog.instance.add('warning', 'network', 'Request timed out');
      throw ApiFailure(
        'The server took too long to respond.',
        offline: true,
        path: path,
      );
    } on SocketException {
      throw ApiFailure(
        'Unable to reach the server.',
        offline: true,
        path: path,
      );
    } on http.ClientException {
      throw ApiFailure(
        'The connection to the server was interrupted.',
        offline: true,
        retryable: true,
        path: path,
      );
    }
  }

  /// Streams administrator files to this configured server only. Mutations are
  /// never retried automatically, including redirects and lost responses.
  Future<Json> uploadFile(
    String path, {
    required Stream<List<int>> bytes,
    required int length,
    required void Function(int) progress,
    Map<String, dynamic>? query,
    Map<String, String>? extra,
    Future<void>? abortTrigger,
    String? multipartFilename,
  }) async {
    if (_closed) throw const ApiFailure('The server connection was closed.');
    final abort = Completer<void>();
    final cancellation = abortTrigger == null
        ? abort.future
        : Future.any([abortTrigger, abort.future]);
    var sent = 0;
    final source = bytes.map((block) {
      sent += block.length;
      progress(sent);
      return block;
    });
    final http.BaseRequest request;
    if (multipartFilename != null) {
      request = _MultipartUpload(uri(path, query), cancellation)
        ..files.add(
          http.MultipartFile(
            'file',
            source,
            length,
            filename: multipartFilename,
          ),
        );
    } else {
      request = _StreamUpload(uri(path, query), source, cancellation)
        ..contentLength = length
        ..headers['Content-Type'] = 'application/octet-stream';
    }
    request.followRedirects = false;
    request.headers.addAll({...headers, ...?extra});
    try {
      final response = await _client
          .send(request)
          .timeout(const Duration(minutes: 30));
      final output = <int>[];
      await for (final block in response.stream.timeout(
        Duration(seconds: network.request),
      )) {
        if (output.length + block.length > 1024 * 1024) {
          throw const ApiFailure('The server returned an unexpected response.');
        }
        output.addAll(block);
      }
      Json value = {};
      if (output.isNotEmpty) {
        try {
          value = object(jsonDecode(utf8.decode(output)));
        } on FormatException {
          if (response.statusCode < 400) {
            throw const ApiFailure(
              'The server returned an unexpected response.',
            );
          }
        }
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ApiFailure(
          response.statusCode == 401
              ? 'Authentication failed. Check your credentials.'
              : response.statusCode == 403
              ? 'Admin access required.'
              : response.statusCode == 413
              ? 'The file exceeds the server upload limit.'
              : response.statusCode == 404
              ? 'Remote upload is not configured on this server.'
              : text(value['error']).isNotEmpty
              ? text(value['error'])
              : 'The server rejected the upload.',
          status: response.statusCode,
          path: path,
        );
      }
      return value;
    } on HandshakeException {
      throw ApiFailure(
        'HTTPS verification failed. Check the server name and certificate.',
        path: path,
      );
    } on http.RequestAbortedException {
      throw const ApiFailure(
        'Upload interrupted. Check its status before retrying.',
      );
    } on TimeoutException {
      throw const ApiFailure(
        'Upload interrupted. Check its status before retrying.',
      );
    } on IOException {
      throw const ApiFailure(
        'Upload interrupted. Check its status before retrying.',
      );
    } on http.ClientException {
      throw const ApiFailure(
        'Upload interrupted. Check its status before retrying.',
      );
    } finally {
      if (!abort.isCompleted) abort.complete();
    }
  }

  Future<dynamic> request(
    String path, {
    String method = 'GET',
    dynamic body,
    Map<String, dynamic>? query,
    Map<String, String>? extra,
  }) async {
    final response = await _response(
      path,
      method: method,
      body: body,
      query: query,
      extra: extra,
    );
    final bytes = response.bodyBytes;
    if (bytes.isEmpty) return null;
    try {
      return bytes.length > 256 * 1024
          ? await compute(_decodeJson, bytes)
          : _decodeJson(bytes);
    } on FormatException {
      throw ApiFailure(
        'The server returned an unexpected response.',
        path: path,
      );
    }
  }

  Future<http.Response> head(
    String path, {
    Map<String, String>? extra,
    Set<int> acceptedStatuses = const {},
  }) => _response(
    path,
    method: 'HEAD',
    extra: extra,
    acceptedStatuses: acceptedStatuses,
  );

  Future<http.Response> _response(
    String path, {
    required String method,
    dynamic body,
    Map<String, dynamic>? query,
    Map<String, String>? extra,
    Set<int> acceptedStatuses = const {},
  }) async {
    final retryable =
        method == 'GET' ||
        method == 'HEAD' ||
        method == 'POST' &&
            RegExp(r'^/api/v1/(books|series)/list$').hasMatch(path);
    for (var attempt = 0; ; attempt++) {
      final abort = Completer<void>();
      try {
        final response = await send(
          path,
          method: method,
          body: body,
          query: query,
          extra: extra,
          acceptedStatuses: acceptedStatuses,
          abortTrigger: abort.future,
        );
        return await http.Response.fromStream(response).timeout(
          Duration(
            seconds: authenticating ? network.authentication : network.request,
          ),
        );
      } on ApiFailure catch (error) {
        if (attempt < network.retries &&
            retryable &&
            (error.retryable || error.offline) &&
            !_closed) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          continue;
        }
        rethrow;
      } on http.ClientException {
        if (attempt < network.retries && retryable && !_closed) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          continue;
        }
        throw ApiFailure(
          'The connection to the server was interrupted.',
          offline: true,
          path: path,
        );
      } on SocketException {
        if (attempt < network.retries && retryable && !_closed) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          continue;
        }
        throw ApiFailure(
          'Unable to reach the server.',
          offline: true,
          path: path,
        );
      } on TimeoutException {
        throw ApiFailure(
          'The server took too long to respond.',
          offline: true,
          path: path,
        );
      } finally {
        if (!abort.isCompleted) abort.complete();
      }
    }
  }

  Future<Uint8List> bytes(String path) async {
    final result = await mediaBytes(path);
    if (result.bytes == null) {
      throw const ApiFailure('Unexpected empty image response.');
    }
    return result.bytes!;
  }

  Future<({Uint8List? bytes, String? etag, String? modified, bool notModified})>
  mediaBytes(String path, {String? etag, String? modified}) async {
    for (var attempt = 0; ; attempt++) {
      final abort = Completer<void>();
      try {
        final response = await send(
          path,
          acceptedStatuses: const {304},
          responseTimeout: Duration(seconds: network.download),
          abortTrigger: abort.future,
          extra: {
            'Accept': '*/*',
            if (etag != null && etag.isNotEmpty)
              'If-None-Match': etag
            else if (modified != null && modified.isNotEmpty)
              'If-Modified-Since': modified,
          },
        );
        if (response.statusCode == 304) {
          await response.stream.drain<void>();
          return (
            bytes: null,
            etag: response.headers['etag'] ?? etag,
            modified: response.headers['last-modified'] ?? modified,
            notModified: true,
          );
        }
        final bytes = await response.stream.toBytes().timeout(
          Duration(seconds: network.download),
        );
        return (
          bytes: bytes,
          etag: response.headers['etag'],
          modified: response.headers['last-modified'],
          notModified: false,
        );
      } catch (error) {
        final transient =
            error is SocketException ||
            error is HttpException ||
            error is TimeoutException ||
            (error is http.ClientException &&
                error is! http.RequestAbortedException) ||
            (error is ApiFailure &&
                (error.retryable ||
                    error.offline ||
                    (error.status ?? 0) >= 500));
        if (attempt >= network.retries || _closed || !transient) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 150));
      } finally {
        if (!abort.isCompleted) abort.complete();
      }
    }
  }

  Future<void> download(
    String path,
    File target, {
    void Function(int, int?)? progress,
    bool Function()? cancelled,
    Future<void>? abortTrigger,
  }) {
    final key = target.absolute.path;
    final existing = _transfers[key];
    if (existing != null) {
      if (existing.path != path) {
        return Future.error(
          const ApiFailure(
            'Another resource is already being saved to this file.',
          ),
        );
      }
      return existing.future;
    }
    final future = _retryTransfer(
      path,
      target,
      progress: progress,
      cancelled: cancelled,
      abortTrigger: abortTrigger,
    ).whenComplete(() => _transfers.remove(key));
    _transfers[key] = (path: path, future: future);
    return future;
  }

  Future<void> _retryTransfer(
    String path,
    File target, {
    void Function(int, int?)? progress,
    bool Function()? cancelled,
    Future<void>? abortTrigger,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        await _transfer(
          path,
          target,
          progress: progress,
          cancelled: cancelled,
          abortTrigger: abortTrigger,
        );
        return;
      } catch (error) {
        final transient =
            error is SocketException ||
            error is HttpException ||
            error is TimeoutException ||
            (error is http.ClientException &&
                error is! http.RequestAbortedException) ||
            (error is ApiFailure &&
                (error.retryable ||
                    error.offline ||
                    error.status == 408 ||
                    error.status == 429 ||
                    (error.status ?? 0) >= 500));
        if (!transient ||
            attempt >= (readNetworkPreferences == null ? 2 : network.retries) ||
            _closed ||
            cancelled?.call() == true) {
          rethrow;
        }
        // Only immutable GET transfers are retried. Their journal validates
        // retained bytes with Range/If-Range before any append.
        await Future<void>.delayed(
          Duration(milliseconds: attempt == 0 ? 200 : 800),
        );
      }
    }
  }

  Future<void> _transfer(
    String path,
    File target, {
    void Function(int, int?)? progress,
    bool Function()? cancelled,
    Future<void>? abortTrigger,
  }) async {
    if (cancelled?.call() == true || _closed) {
      throw const ApiFailure('Download cancelled.');
    }
    await target.parent.create(recursive: true);
    final partial = File('${target.path}.part'),
        metadata = File('${target.path}.part.json');
    final address = uri(path).toString();
    Json previous = {};
    try {
      if (await metadata.exists()) {
        previous = object(jsonDecode(await metadata.readAsString()));
      }
    } on FormatException {
      /* A torn journal is safely replaced by a full transfer. */
    }
    var offset = await partial.exists() ? await partial.length() : 0;
    var validator = text(previous['validator']);
    if (previous['url'] != address || validator.isEmpty) offset = 0;
    http.StreamedResponse response;
    try {
      response = await send(
        path,
        abortTrigger: abortTrigger,
        responseTimeout: Duration(seconds: network.download),
        extra: {
          'Accept': '*/*',
          if (offset > 0) 'Range': 'bytes=$offset-',
          if (offset > 0) 'If-Range': validator,
        },
      );
    } on ApiFailure catch (e) {
      if (e.status != 416 || offset == 0) rethrow;
      // A changed or shortened resource invalidates the old range.
      if (await partial.exists()) await partial.delete();
      if (await metadata.exists()) await metadata.delete();
      return _transfer(
        path,
        target,
        progress: progress,
        cancelled: cancelled,
        abortTrigger: abortTrigger,
      );
    }
    final etag = response.headers['etag'];
    final modified = response.headers['last-modified'];
    final currentValidator = etag != null && !etag.startsWith('W/')
        ? etag
        : modified ?? '';
    int? total = response.contentLength;
    if (response.statusCode == 206) {
      final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
          .firstMatch(response.headers['content-range'] ?? '');
      if (offset == 0 ||
          range == null ||
          int.parse(range[1]!) != offset ||
          int.parse(range[2]!) < offset ||
          int.parse(range[3]!) <= int.parse(range[2]!) ||
          response.contentLength != null &&
              response.contentLength != int.parse(range[2]!) - offset + 1 ||
          currentValidator.isNotEmpty && currentValidator != validator) {
        await response.stream.drain<void>();
        if (await partial.exists()) await partial.delete();
        if (await metadata.exists()) await metadata.delete();
        throw const ApiFailure(
          'The server returned an invalid download range. Retry the download.',
          retryable: true,
        );
      }
      total = int.parse(range[3]!);
    } else {
      // If-Range returning 200 means the resource changed or range is unsupported.
      offset = 0;
    }
    validator = currentValidator;
    await metadata.writeAsString(
      jsonEncode({'url': address, 'validator': validator}),
      flush: true,
    );
    final sink = partial.openWrite(
      mode: offset > 0 ? FileMode.append : FileMode.write,
    );
    var received = offset;
    var transferred = 0;
    var lastNotification = DateTime.fromMillisecondsSinceEpoch(0);
    var closed = false;
    try {
      await for (final chunk in response.stream.timeout(
        Duration(seconds: network.download),
      )) {
        if (cancelled?.call() == true || _closed) {
          throw const ApiFailure('Download cancelled.');
        }
        sink.add(chunk);
        received += chunk.length;
        transferred += chunk.length;
        if (DateTime.now().difference(lastNotification).inMilliseconds >= 100) {
          progress?.call(received, total);
          lastNotification = DateTime.now();
        }
      }
      await sink.flush();
      await sink.close();
      closed = true;
      if (cancelled?.call() == true || _closed) {
        throw const ApiFailure('Download cancelled.');
      }
      if (response.contentLength != null &&
              transferred != response.contentLength ||
          total != null && received != total) {
        throw const ApiFailure(
          'The download was incomplete. Please retry.',
          retryable: true,
        );
      }
      await partial.rename(target.path);
      if (await metadata.exists()) await metadata.delete();
      progress?.call(received, total);
    } catch (error) {
      if (!closed) await sink.close();
      // Keep the journal and partial bytes. Future retries resume only when a
      // strong ETag or Last-Modified validator makes the range safe.
      if (error is http.RequestAbortedException) {
        throw const ApiFailure('Download cancelled.');
      }
      rethrow;
    }
  }

  Stream<String> events() => serverEvents().map((event) => event.type);
  Stream<ServerEvent> serverEvents({String? lastEventId}) {
    final abort = Completer<void>();
    StreamSubscription<ServerEvent>? body;
    late StreamController<ServerEvent> controller;
    var cancelled = false, paused = false;
    Future<void> start() async {
      try {
        if (_closed) {
          await controller.close();
          return;
        }
        final response = await send(
          '/sse/v1/events',
          abortTrigger: abort.future,
          extra: {
            'Accept': 'text/event-stream',
            if (lastEventId != null &&
                lastEventId.isNotEmpty &&
                !lastEventId.contains(RegExp(r'[\r\n\x00]')))
              'Last-Event-ID': lastEventId,
          },
        );
        if (cancelled) {
          await response.stream.listen((_) {}).cancel();
          return;
        }
        body = decodeServerEvents(response.stream).listen(
          (event) {
            if (!cancelled) controller.add(event);
          },
          onError: (Object error, StackTrace stack) {
            if (!cancelled && !controller.isClosed) {
              controller.addError(error, stack);
              unawaited(controller.close());
            }
          },
          onDone: () {
            if (!cancelled && !controller.isClosed) {
              unawaited(controller.close());
            }
          },
        );
        if (paused) body!.pause();
      } catch (error, stack) {
        if (!cancelled && !controller.isClosed) {
          controller.addError(error, stack);
          await controller.close();
        }
      }
    }

    controller = StreamController<ServerEvent>(
      onListen: () => unawaited(start()),
      onPause: () {
        paused = true;
        body?.pause();
      },
      onResume: () {
        paused = false;
        body?.resume();
      },
      onCancel: () async {
        cancelled = true;
        if (!abort.isCompleted) abort.complete();
        await body?.cancel();
      },
    );
    return controller.stream;
  }

  Future<Json> user() async => object(await request('/api/v2/users/me'));
  Future<CatalogPage> catalog(
    String kind, {
    int page = 0,
    int size = 40,
    String? search,
    String sort = 'metadata.titleSort,asc',
    Json? condition,
    String? path,
  }) async {
    final response = await request(
      path ?? '/api/v1/$kind/list',
      method: path == null ? 'POST' : 'GET',
      body: path == null
          ? {
              'condition': ?condition,
              if (search != null && search.isNotEmpty) 'fullTextSearch': search,
            }
          : null,
      query: {'page': page, 'size': size, 'sort': sortQuery(kind, sort)},
    );
    if (response is! List &&
        !(response is Map &&
            response['content'] is List &&
            response['last'] is bool &&
            response['totalElements'] is int)) {
      throw const FormatException('Invalid catalog page');
    }
    return CatalogPage.parse(kind, response);
  }

  Future<Book> book(String id) async =>
      Book(object(await request('/api/v1/books/${Uri.encodeComponent(id)}')));
  void close() {
    _closed = true;
    _client.close();
  }
}

dynamic _decodeJson(Uint8List bytes) => jsonDecode(utf8.decode(bytes));

class _StreamUpload extends http.BaseRequest with http.Abortable {
  _StreamUpload(Uri url, this.source, this.abortTrigger) : super('PUT', url);
  final Stream<List<int>> source;
  @override
  final Future<void>? abortTrigger;
  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(source);
  }
}

class _MultipartUpload extends http.MultipartRequest with http.Abortable {
  _MultipartUpload(Uri url, this.abortTrigger) : super('POST', url);
  @override
  final Future<void>? abortTrigger;
}

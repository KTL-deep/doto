import 'dart:convert';
import 'dart:io';

// Before enabling sync, verify CAS against a disposable Nextcloud fixture:
// race two creates, race two updates with the same strong ETag, and verify
// that each loser gets 412 and the winner's bytes remain unchanged. Verify
// GET ETag fidelity and missing-resource behavior through the deployed proxy.

enum WebDavFailure {
  authDenied,
  conflict,
  missing,
  retryable,
  timeout,
  tooLarge,
  invalidEtag,
  verificationRequired,
  unexpectedStatus,
  network,
  closed,
}

final class WebDavException implements Exception {
  const WebDavException(this.kind, [this.status]);

  final WebDavFailure kind;
  final int? status;

  @override
  String toString() => 'WebDavException(${kind.name}, $status)';
}

final class WebDavDocument {
  const WebDavDocument(this.bytes, this.etag);

  final List<int> bytes;
  final String etag;
}

final class WebDavTransport {
  static const int maxBytes = 8 * 1024 * 1024;
  static const String _filename = 'sync-v1.json';
  static final _strong = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$');

  factory WebDavTransport(
    Uri collectionUri,
    String username,
    String appPassword, {
    HttpClient? client,
    Duration connectTimeout = const Duration(seconds: 15),
    Duration requestTimeout = const Duration(seconds: 45),
  }) {
    _validateCollection(collectionUri);
    if (username.isEmpty ||
        username.contains(':') ||
        appPassword.isEmpty ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(username + appPassword)) {
      throw ArgumentError('Invalid WebDAV credentials');
    }
    if (connectTimeout <= Duration.zero || requestTimeout <= Duration.zero) {
      throw ArgumentError('Timeouts must be positive');
    }
    final document = collectionUri.resolve(_filename);
    if (document.origin != collectionUri.origin ||
        document.path != '${collectionUri.path}$_filename') {
      throw ArgumentError('Invalid WebDAV document location');
    }
    final http = client ?? HttpClient();
    http.connectionTimeout = connectTimeout;
    http.autoUncompress = false;
    return WebDavTransport._(
      collectionUri,
      document,
      'Basic ${base64Encode(utf8.encode('$username:$appPassword'))}',
      http,
      requestTimeout,
    );
  }

  WebDavTransport._(
    this._collection,
    this._document,
    this._authorization,
    this._client,
    this._timeout,
  );

  final Uri _collection;
  final Uri _document;
  final String _authorization;
  final HttpClient _client;
  final Duration _timeout;
  bool _closed = false;

  static void _validateCollection(Uri uri) {
    if (uri.scheme != 'https' ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.authority.contains('@') ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535 ||
        !uri.path.startsWith('/') ||
        !uri.path.endsWith('/')) {
      throw ArgumentError('Expected an HTTPS collection folder');
    }
    final parts = uri.pathSegments;
    if (parts.length < 2 || parts.last.isNotEmpty) {
      throw ArgumentError('Expected a non-root collection folder');
    }
    for (final part in parts.take(parts.length - 1)) {
      if (part.isEmpty ||
          part == '.' ||
          part == '..' ||
          part.trim() != part ||
          RegExp(r'[/\\%\x00-\x1f\x7f]').hasMatch(part)) {
        throw ArgumentError('Invalid WebDAV collection segment');
      }
    }
  }

  static void _validateEtag(String value) {
    final match = _strong.firstMatch(value);
    if (match == null || match.end != value.length) {
      throw const WebDavException(WebDavFailure.invalidEtag);
    }
  }

  Future<WebDavDocument?> read() => _perform('GET');

  Future<void> create(List<int> body) async {
    await _perform('PUT', body: body);
  }

  Future<void> update(List<int> body, String etag) async {
    _validateEtag(etag);
    await _perform('PUT', body: body, etag: etag);
  }

  /// Creates only the configured folder. A 405 requires independent PROPFIND
  /// verification of the resource type before treating the folder as present.
  Future<void> mkdir() async {
    await _perform('MKCOL');
  }

  Future<WebDavDocument?> _perform(
    String method, {
    List<int>? body,
    String? etag,
  }) async {
    if (_closed) throw const WebDavException(WebDavFailure.closed);
    if (body != null && body.length > maxBytes) {
      throw const WebDavException(WebDavFailure.tooLarge);
    }
    final data = body == null ? null : List<int>.of(body, growable: false);
    if (data != null && data.any((byte) => byte < 0 || byte > 255)) {
      throw ArgumentError('Expected document bytes');
    }
    HttpClientRequest? pending;
    bool expired = false;
    Future<WebDavDocument?> send() async {
      final target = method == 'MKCOL' ? _collection : _document;
      final request = await _client.openUrl(method, target);
      pending = request;
      if (expired || _closed) {
        request.abort();
        throw const WebDavException(WebDavFailure.closed);
      }
      request.followRedirects = false;
      request.maxRedirects = 0;
      request.headers.set(HttpHeaders.authorizationHeader, _authorization);
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (method == 'PUT') {
        request.headers.set(
          etag == null
              ? HttpHeaders.ifNoneMatchHeader
              : HttpHeaders.ifMatchHeader,
          etag ?? '*',
        );
        request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        request.contentLength = data!.length;
        request.add(data);
      } else if (method == 'MKCOL') {
        request.contentLength = 0;
      }
      final response = await request.close();
      final status = response.statusCode;
      final bytes = <int>[];
      var count = 0;
      if (response.contentLength > maxBytes) {
        request.abort();
        await response.take(0).drain<void>();
        throw const WebDavException(WebDavFailure.tooLarge);
      }
      await response.forEach((chunk) {
        count += chunk.length;
        if (count > maxBytes) {
          throw const WebDavException(WebDavFailure.tooLarge);
        }
        if (method == 'GET' && status == 200) bytes.addAll(chunk);
      });
      if (status == 401 || status == 403) {
        throw WebDavException(WebDavFailure.authDenied, status);
      }
      if (status == 423 || status == 429 || (status >= 500 && status <= 599)) {
        throw WebDavException(WebDavFailure.retryable, status);
      }
      if (status == 412) {
        throw WebDavException(WebDavFailure.conflict, status);
      }
      if (status == 404) {
        if (method == 'GET') return null;
        throw WebDavException(WebDavFailure.missing, status);
      }
      if (method == 'GET' && status == 200) {
        final encoding = response.headers[HttpHeaders.contentEncodingHeader];
        if (encoding != null &&
            (encoding.length != 1 ||
                encoding.single.toLowerCase() != 'identity')) {
          throw WebDavException(WebDavFailure.unexpectedStatus, status);
        }
        final tags = response.headers[HttpHeaders.etagHeader];
        if (tags == null || tags.length != 1) {
          throw const WebDavException(WebDavFailure.invalidEtag);
        }
        _validateEtag(tags.single);
        return WebDavDocument(List<int>.unmodifiable(bytes), tags.single);
      }
      if (method == 'PUT' &&
          (etag == null ? status == 201 : status == 200 || status == 204)) {
        return null;
      }
      if (method == 'MKCOL') {
        if (status == 201) return null;
        if (status == 405) {
          throw WebDavException(WebDavFailure.verificationRequired, status);
        }
      }
      throw WebDavException(WebDavFailure.unexpectedStatus, status);
    }

    try {
      return await send().timeout(
        _timeout,
        onTimeout: () {
          expired = true;
          pending?.abort();
          close();
          throw const WebDavException(WebDavFailure.timeout);
        },
      );
    } on WebDavException {
      rethrow;
    } on SocketException catch (error) {
      final code = error.osError?.errorCode;
      if (code == 60 ||
          code == 110 ||
          code == 10060 ||
          error.message.toLowerCase().contains('timed out')) {
        throw const WebDavException(WebDavFailure.timeout);
      }
      throw const WebDavException(WebDavFailure.network);
    } catch (_) {
      pending?.abort();
      throw const WebDavException(WebDavFailure.network);
    }
  }

  /// Owns the injected client as well. A request deadline closes the transport
  /// to terminate outstanding I/O. Use a fresh instance after a timeout.
  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
  }
}

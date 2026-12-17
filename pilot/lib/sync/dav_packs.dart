import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:xml/xml.dart';

enum DavPackError {
  invalidConfiguration,
  invalidDataset,
  invalidName,
  invalidBytes,
  invalidListing,
  tooLarge,
  missing,
  unauthorized,
  forbidden,
  redirect,
  locked,
  rateLimited,
  server,
  transient,
  alreadyExists,
  protocol,
  closed,
}

class DavPackException implements Exception {
  final DavPackError kind;
  final int? statusCode;

  const DavPackException(this.kind, {this.statusCode});

  bool get retryable =>
      kind == DavPackError.locked ||
      kind == DavPackError.rateLimited ||
      kind == DavPackError.server ||
      kind == DavPackError.transient;

  @override
  String toString() => statusCode == null
      ? 'DavPackException(${kind.name})'
      : 'DavPackException(${kind.name}, HTTP $statusCode)';
}

/// An append-only WebDAV collection of opaque, content-addressed packs.
///
/// The collection must already have an existing parent. An injected client
/// remains caller-owned and must use normal TLS certificate validation.
class DavPacks {
  static const int maxPackBytes = 2 * 1024 * 1024;
  static const int maxListBytes = 4 * 1024 * 1024;
  static const int maxNames = 2048;

  static const String _uuidPattern =
      r'[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';
  static final RegExp _uuid = RegExp('^$_uuidPattern\$');
  static final RegExp _name = RegExp(
    '^pack-($_uuidPattern)-([0-9a-f]{64})\\.json\$',
  );
  static final RegExp _unsafe = RegExp(r'[\x00-\x1f\x7f\\/%%?#]');
  static final RegExp _badEscape = RegExp(r'%(?![0-9a-fA-F]{2})');
  static final RegExp _statusLine = RegExp(
    r'^HTTP/[0-9]+(?:\.[0-9]+)?[ \t]+([1-5][0-9]{2})(?:[ \t]+[^\r\n]*)?$',
  );

  static final Uint8List _propfindBody = Uint8List.fromList(
    utf8.encode(
      '<?xml version="1.0" encoding="utf-8"?>'
      '<d:propfind xmlns:d="DAV:"><d:prop>'
      '<d:resourcetype/></d:prop></d:propfind>',
    ),
  );

  final Uri _collection;
  final List<String> _segments;
  final String _authorization;
  final HttpClient _client;
  final bool _ownsClient;
  final Duration _timeout;
  bool _closed = false;

  factory DavPacks(
    Uri collection,
    String username,
    String password, {
    HttpClient? client,
    Duration timeout = const Duration(seconds: 20),
  }) {
    const invalid = DavPackException(DavPackError.invalidConfiguration);
    if (collection.scheme != 'https' ||
        !collection.hasAuthority ||
        collection.host.isEmpty ||
        collection.userInfo.isNotEmpty ||
        collection.authority.contains('@') ||
        collection.hasQuery ||
        collection.hasFragment ||
        collection.port < 1 ||
        collection.port > 65535 ||
        username.isEmpty ||
        username.contains(':') ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(username) ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(password) ||
        timeout <= Duration.zero ||
        timeout > const Duration(seconds: 60)) {
      throw invalid;
    }
    late final List<String> segments;
    try {
      segments = _decodePath(collection.path.isEmpty ? '/' : collection.path);
    } catch (_) {
      throw invalid;
    }
    final normalized = collection.replace(pathSegments: [...segments, '']);
    final http = client ?? HttpClient();
    if (client == null) {
      http.autoUncompress = false;
      http.connectionTimeout = timeout;
    }
    return DavPacks._(
      normalized,
      List<String>.unmodifiable(segments),
      'Basic ${base64Encode(utf8.encode('$username:$password'))}',
      http,
      client == null,
      timeout,
    );
  }

  DavPacks._(
    this._collection,
    this._segments,
    this._authorization,
    this._client,
    this._ownsClient,
    this._timeout,
  );

  static bool isValidName(String name) {
    final match = _name.firstMatch(name);
    return match != null && match.end == name.length;
  }

  static String nameFor(String datasetId, Uint8List content) {
    final id = datasetId.toLowerCase();
    final match = _uuid.firstMatch(id);
    if (match == null || match.end != id.length) {
      throw const DavPackException(DavPackError.invalidDataset);
    }
    _checkSize(content.length);
    return 'pack-$id-${sha256.convert(content)}.json';
  }

  static void _checkSize(int size) {
    if (size > maxPackBytes) {
      throw const DavPackException(DavPackError.tooLarge);
    }
  }

  void _ensureOpen() {
    if (_closed) throw const DavPackException(DavPackError.closed);
  }

  Uri _packUri(String name) {
    if (!isValidName(name)) {
      throw const DavPackException(DavPackError.invalidName);
    }
    return _collection.replace(pathSegments: [..._segments, name]);
  }

  /// Creates only the configured collection. No recursive parent creation.
  Future<void> mkdir() async {
    _ensureOpen();
    if (_segments.isEmpty) {
      throw const DavPackException(DavPackError.invalidConfiguration);
    }
    final reply = await _request('MKCOL', _collection);
    if (reply.status == 201) return;
    if (reply.status == 405) {
      throw const DavPackException(DavPackError.alreadyExists, statusCode: 405);
    }
    throw _httpError(reply.status);
  }

  /// Returns sorted, unique pack names. Response hrefs are never requested.
  Future<List<String>> list() async {
    _ensureOpen();
    final reply = await _request(
      'PROPFIND',
      _collection,
      body: _propfindBody,
      limit: maxListBytes,
      bodyStatus: 207,
    );
    if (reply.status != 207) throw _httpError(reply.status);
    return _parseListing(reply.body);
  }

  Future<Uint8List> get(String name) async {
    _ensureOpen();
    final uri = _packUri(name);
    final reply = await _request(
      'GET',
      uri,
      limit: maxPackBytes,
      bodyStatus: 200,
    );
    if (reply.status != 200) throw _httpError(reply.status);
    final expected = _name.firstMatch(name)!.group(2)!;
    if (sha256.convert(reply.body).toString() != expected) {
      throw const DavPackException(DavPackError.invalidBytes);
    }
    return reply.body;
  }

  /// Performs exactly one conditional creation attempt and verifies by GET.
  /// No failure path issues an unconditional or replacement PUT.
  Future<String> put(String datasetId, Uint8List content) async {
    _ensureOpen();
    _checkSize(content.length);
    final snapshot = Uint8List.fromList(content);
    final name = nameFor(datasetId, snapshot);
    final uri = _packUri(name);
    DavPackException? ambiguous;
    try {
      final reply = await _request('PUT', uri, body: snapshot);
      final code = reply.status;
      if (code != 412 && (code < 200 || code >= 300)) {
        final error = _httpError(code);
        if (!error.retryable) throw error;
        ambiguous = error;
      }
    } on DavPackException catch (error) {
      if (!error.retryable) rethrow;
      ambiguous = error;
    }

    try {
      final stored = await get(name);
      if (stored.length != snapshot.length) {
        throw const DavPackException(DavPackError.invalidBytes);
      }
      for (var i = 0; i < snapshot.length; i++) {
        if (stored[i] != snapshot[i]) {
          throw const DavPackException(DavPackError.invalidBytes);
        }
      }
      return name;
    } on DavPackException catch (error) {
      if (error.kind == DavPackError.missing) {
        throw ambiguous ??
            const DavPackException(DavPackError.transient, statusCode: 404);
      }
      rethrow;
    }
  }

  static DavPackException _httpError(int code) {
    final DavPackError kind;
    if (code >= 300 && code < 400) {
      kind = DavPackError.redirect;
    } else if (code == 401) {
      kind = DavPackError.unauthorized;
    } else if (code == 403) {
      kind = DavPackError.forbidden;
    } else if (code == 404) {
      kind = DavPackError.missing;
    } else if (code == 423) {
      kind = DavPackError.locked;
    } else if (code == 429) {
      kind = DavPackError.rateLimited;
    } else if (code >= 500 && code < 600) {
      kind = DavPackError.server;
    } else if (code == 408 || code == 409 || code == 425) {
      kind = DavPackError.transient;
    } else {
      kind = DavPackError.protocol;
    }
    return DavPackException(kind, statusCode: code);
  }

  Future<_DavReply> _request(
    String method,
    Uri uri, {
    Uint8List? body,
    int limit = 0,
    int? bodyStatus,
  }) async {
    _ensureOpen();
    HttpClientRequest? pending;
    StreamIterator<List<int>>? reader;
    var expired = false;

    void cancel() {
      try {
        pending?.abort(const DavPackException(DavPackError.transient));
      } catch (_) {}
      final current = reader;
      if (current != null) {
        unawaited(current.cancel().catchError((Object _) {}));
      }
    }

    Future<_DavReply> exchange() async {
      final request = await _client.openUrl(method, uri);
      pending = request;
      if (expired || _closed) {
        request.abort();
        throw DavPackException(
          _closed ? DavPackError.closed : DavPackError.transient,
        );
      }
      request.followRedirects = false;
      request.maxRedirects = 0;
      request.persistentConnection = false;
      request.headers.set(HttpHeaders.authorizationHeader, _authorization);
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (method == 'PROPFIND') {
        request.headers.set('Depth', '1');
        request.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/xml; charset=utf-8',
        );
      } else if (method == 'PUT') {
        request.headers.set(HttpHeaders.ifNoneMatchHeader, '*');
        request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      }
      request.contentLength = body?.length ?? 0;
      if (body != null) request.add(body);
      final response = await request.close();
      final iterator = StreamIterator<List<int>>(response);
      reader = iterator;
      if (expired) {
        await iterator.cancel();
        throw const DavPackException(DavPackError.transient);
      }
      final status = response.statusCode;
      if (status != bodyStatus) {
        await iterator.cancel();
        return _DavReply(status, Uint8List(0));
      }
      try {
        final encoding = response.headers.value(
          HttpHeaders.contentEncodingHeader,
        );
        if (encoding != null && encoding.trim().toLowerCase() != 'identity') {
          throw const DavPackException(DavPackError.protocol);
        }
        if (response.contentLength > limit) {
          throw const DavPackException(DavPackError.tooLarge);
        }
        final bytes = BytesBuilder(copy: true);
        while (await iterator.moveNext()) {
          final chunk = iterator.current;
          if (chunk.length > limit - bytes.length) {
            throw const DavPackException(DavPackError.tooLarge);
          }
          bytes.add(chunk);
        }
        if (response.contentLength >= 0 &&
            response.contentLength != bytes.length) {
          throw const DavPackException(DavPackError.transient);
        }
        return _DavReply(status, bytes.takeBytes());
      } finally {
        await iterator.cancel();
      }
    }

    try {
      return await exchange().timeout(
        _timeout,
        onTimeout: () {
          expired = true;
          cancel();
          throw const DavPackException(DavPackError.transient);
        },
      );
    } on DavPackException {
      rethrow;
    } catch (_) {
      cancel();
      throw const DavPackException(DavPackError.transient);
    }
  }

  static Never _badList() =>
      throw const DavPackException(DavPackError.invalidListing);

  static List<String> _decodePath(String path) {
    if (!path.startsWith('/') ||
        path.startsWith('//') ||
        path.contains('\\') ||
        _badEscape.hasMatch(path)) {
      _badList();
    }
    if (path == '/') return <String>[];
    final pieces = path.substring(1).split('/');
    if (pieces.last.isEmpty) pieces.removeLast();
    final result = <String>[];
    for (final raw in pieces) {
      final part = Uri.decodeComponent(raw);
      if (part.isEmpty ||
          part == '.' ||
          part == '..' ||
          _unsafe.hasMatch(part)) {
        _badList();
      }
      result.add(part);
    }
    return result;
  }

  String? _nameFromHref(String href) {
    if (href.isEmpty ||
        href.trim() != href ||
        RegExp(r'[\x00-\x20\x7f\\?#]').hasMatch(href)) {
      _badList();
    }
    var path = href;
    if (!href.startsWith('/')) {
      final absolute = RegExp(
        r'^https://([^/]+)(/.*)$',
        caseSensitive: false,
      ).firstMatch(href);
      if (absolute == null ||
          absolute.group(1)!.contains('@') ||
          absolute.group(1)!.contains('%')) {
        _badList();
      }
      final origin = Uri.parse('https://${absolute.group(1)!}/');
      if (origin.host != _collection.host ||
          origin.port != _collection.port ||
          origin.userInfo.isNotEmpty) {
        _badList();
      }
      path = absolute.group(2)!;
    }
    final parts = _decodePath(path);
    if (parts.length < _segments.length ||
        parts.length > _segments.length + 1) {
      _badList();
    }
    for (var i = 0; i < _segments.length; i++) {
      if (parts[i] != _segments[i]) _badList();
    }
    if (parts.length == _segments.length) return null;
    final leaf = parts.last;
    if (path.endsWith('/') ||
        path.split('/').last != leaf ||
        !isValidName(leaf)) {
      _badList();
    }
    return leaf;
  }

  static bool _dav(XmlElement element, String local) {
    if (element.name.local != local) return false;
    final prefix = element.name.prefix;
    final declaration = prefix == null ? 'xmlns' : 'xmlns:$prefix';
    XmlNode? node = element;
    while (node is XmlElement) {
      for (final attribute in node.attributes) {
        if (attribute.name.qualified == declaration) {
          return attribute.value == 'DAV:';
        }
      }
      node = node.parent;
    }
    return false;
  }

  static int _readStatus(XmlElement element) {
    if (element.childElements.isNotEmpty) _badList();
    final match = _statusLine.firstMatch(element.innerText.trim());
    if (match == null) _badList();
    return int.parse(match.group(1)!);
  }

  List<String> _parseListing(Uint8List bytes) {
    try {
      final source = utf8.decode(bytes, allowMalformed: false);
      // Reject all declarations, DTDs, entity references and CDATA before XML
      // parsing. Hrefs must use URI percent encoding for reserved characters.
      if (source.contains('<!') || source.contains('&')) _badList();
      final document = XmlDocument.parse(source);
      final root = document.rootElement;
      if (!_dav(root, 'multistatus')) _badList();
      final names = <String>{};
      var responseCount = 0;
      var sawSelf = false;
      for (final response in root.childElements) {
        if (!_dav(response, 'response')) _badList();
        if (++responseCount > maxNames + 1) {
          throw const DavPackException(DavPackError.tooLarge);
        }
        final hrefs = response.childElements.where((e) => _dav(e, 'href'));
        if (hrefs.length != 1 || hrefs.single.childElements.isNotEmpty) {
          _badList();
        }
        final name = _nameFromHref(hrefs.single.innerText);
        final statuses = response.childElements.where((e) => _dav(e, 'status'));
        if (statuses.length > 1) _badList();
        if (statuses.isNotEmpty) {
          final code = _readStatus(statuses.single);
          if (code < 200 || code >= 300) throw _httpError(code);
        }
        final props = response.childElements.where((e) => _dav(e, 'propstat'));
        var successfulProperty = false;
        int? propertyFailure;
        for (final prop in props) {
          final status = prop.childElements.where((e) => _dav(e, 'status'));
          if (status.length != 1) _badList();
          final code = _readStatus(status.single);
          if (code >= 200 && code < 300) {
            successfulProperty = true;
            if (name != null) {
              for (final properties in prop.childElements.where(
                (e) => _dav(e, 'prop'),
              )) {
                for (final type in properties.childElements.where(
                  (e) => _dav(e, 'resourcetype'),
                )) {
                  if (type.childElements.any((e) => _dav(e, 'collection'))) {
                    _badList();
                  }
                }
              }
            }
          } else {
            propertyFailure ??= code;
          }
        }
        if (!successfulProperty && propertyFailure != null) {
          throw _httpError(propertyFailure);
        }
        if (name == null) {
          if (sawSelf) _badList();
          sawSelf = true;
        } else {
          if (!names.add(name)) _badList();
          if (names.length > maxNames) {
            throw const DavPackException(DavPackError.tooLarge);
          }
        }
      }
      final sorted = names.toList()..sort();
      return List<String>.unmodifiable(sorted);
    } on DavPackException {
      rethrow;
    } catch (_) {
      _badList();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    if (_ownsClient) _client.close(force: true);
  }
}

class _DavReply {
  final int status;
  final Uint8List body;
  const _DavReply(this.status, this.body);
}

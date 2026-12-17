import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:doto/sync/dav_packs.dart';

const _id = '550e8400-e29b-41d4-a716-446655440000';
const _base = 'https://dav.example.test/remote.php/dav/files/test/packs/';
const _path = '/remote.php/dav/files/test/packs/';

Uint8List _bytes(String value) => Uint8List.fromList(utf8.encode(value));

TypeMatcher<DavPackException> _error(DavPackError kind) =>
    isA<DavPackException>().having((error) => error.kind, 'kind', kind);

String _listing(Iterable<String> hrefs) =>
    '<?xml version="1.0" encoding="utf-8"?>'
    '<d:multistatus xmlns:d="DAV:">'
    '${hrefs.map((href) => '<d:response><d:href>$href</d:href>'
        '<d:propstat><d:prop><d:resourcetype/></d:prop>'
        '<d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
        '</d:response>').join()}'
    '</d:multistatus>';

DavPacks _store(
  _Client client, {
  Duration timeout = const Duration(seconds: 2),
}) => DavPacks(
  Uri.parse(_base),
  'test-user',
  'test-secret',
  client: client,
  timeout: timeout,
);

void main() {
  final content = _bytes('{"example":1}');
  final name = 'pack-$_id-${sha256.convert(content)}.json';
  final other = DavPacks.nameFor(_id, _bytes('{"example":2}'));

  group('immutable names and configuration', () {
    test('canonical UUID and SHA-256 of exact bytes', () {
      expect(DavPacks.nameFor(_id.toUpperCase(), content), name);
      expect(DavPacks.isValidName(name), isTrue);
      expect(DavPacks.nameFor(_id, _bytes('{"example":1}\n')), isNot(name));
      expect(DavPacks.isValidName(name.toUpperCase()), isFalse);
      expect(DavPacks.isValidName('$name\n'), isFalse);
      expect(DavPacks.isValidName('../$name'), isFalse);
      expect(DavPacks.isValidName('$name?x=1'), isFalse);
    });

    test('invalid datasets and names do not reach HTTP', () async {
      final client = _Client();
      final store = _store(client);
      for (final id in [
        '',
        '../$_id',
        '$_id/',
        '$_id\n',
        'not-a-uuid',
        '550e8400-e29b-01d4-a716-446655440000',
        '550e8400-e29b-41d4-0716-446655440000',
      ]) {
        await expectLater(
          store.put(id, content),
          throwsA(_error(DavPackError.invalidDataset)),
        );
      }
      for (final bad in [
        'manifest.json',
        '../$name',
        '/$name',
        '$name#fragment',
        '$name%2f',
        'https://other.test/$name',
      ]) {
        await expectLater(
          store.get(bad),
          throwsA(_error(DavPackError.invalidName)),
        );
      }
      await expectLater(
        store.put(_id, Uint8List(DavPacks.maxPackBytes + 1)),
        throwsA(_error(DavPackError.tooLarge)),
      );
      expect(client.requests, isEmpty);
    });

    test('rejects insecure or ambiguous collection URIs', () {
      for (final value in [
        'http://example.test/packs/',
        'https://user:password@example.test/packs/',
        'https://example.test/packs/?token=x',
        'https://example.test/packs/#fragment',
        'https://example.test/a%2Fb/',
        'https://example.test/a//b/',
        '/relative/',
      ]) {
        expect(
          () => DavPacks(Uri.parse(value), 'u', 'p', client: _Client()),
          throwsA(_error(DavPackError.invalidConfiguration)),
        );
      }
      expect(
        () => DavPacks(Uri.parse(_base), 'a:b', 'p', client: _Client()),
        throwsA(_error(DavPackError.invalidConfiguration)),
      );
      expect(
        () => _store(_Client(), timeout: Duration.zero),
        throwsA(_error(DavPackError.invalidConfiguration)),
      );
    });
  });

  group('bounded DAV discovery', () {
    test('Depth 1 lists direct children and never follows hrefs', () async {
      final client = _Client()
        ..respond(
          207,
          _bytes(_listing([_path, '$_base$other', '$_path$name'])),
        );
      final result = await _store(client).list();
      expect(result, [name, other]..sort());
      final request = client.requests.single;
      expect(request.method, 'PROPFIND');
      expect(request.uri, Uri.parse(_base));
      expect(request.headers.value('depth'), '1');
      expect(utf8.decode(request.body), contains('resourcetype'));
      expect(request.followRedirects, isFalse);
      expect(request.maxRedirects, 0);
    });

    test('accepts default DAV namespace and an empty collection', () async {
      final client = _Client()
        ..respond(
          207,
          _bytes(
            '<multistatus xmlns="DAV:"><response><href>$_path</href>'
            '<status>HTTP/1.1 200 OK</status></response></multistatus>',
          ),
        );
      expect(await _store(client).list(), isEmpty);
    });

    test(
      'normalizes encoded collection segments without decoding filenames',
      () async {
        final client = _Client()
          ..respond(
            207,
            _bytes(
              _listing(['/folder%20one/packs/', '/folder%20one/packs/$name']),
            ),
          );
        final store = DavPacks(
          Uri.parse('https://dav.example.test/folder%20one/packs'),
          'u',
          'p',
          client: client,
        );
        expect(await store.list(), [name]);
        expect(
          client.requests.single.uri.toString(),
          'https://dav.example.test/folder%20one/packs/',
        );
      },
    );

    test('rejects unrelated, nested, encoded and malformed hrefs', () async {
      for (final href in [
        'https://foreign.test$_path$name',
        'http://dav.example.test$_path$name',
        'https://dav.example.test:8443$_path$name',
        'https://user@dav.example.test$_path$name',
        '//dav.example.test$_path$name',
        '/other/$name',
        '${_path}sub/$name',
        '$_path../packs/$name',
        '$_path%2e%2e/packs/$name',
        '$_path%2F$name',
        '$_path%70${name.substring(1)}',
        '$_path$name/',
        '$_path$name?query',
        '$_path$name#fragment',
        '${_path}manifest.json',
        name,
      ]) {
        final client = _Client()..respond(207, _bytes(_listing([href])));
        await expectLater(
          _store(client).list(),
          throwsA(_error(DavPackError.invalidListing)),
          reason: href,
        );
        expect(client.requests, hasLength(1));
      }
    });

    test(
      'rejects DTD, entities, invalid XML and unrelated namespaces',
      () async {
        for (final xml in [
          '<!DOCTYPE x [<!ENTITY x "bad">]><multistatus xmlns="DAV:"/>',
          '<!DOCTYPE x SYSTEM "https://foreign.test/dtd"><x/>',
          _listing(['$_path&amp;']),
          '<d:multistatus xmlns:d="DAV:">',
          '<multistatus xmlns="urn:other"/>',
          '<multistatus xmlns="DAV:"><response><href>$_path$name</href>'
              '<href>$_path$other</href></response></multistatus>',
          _listing(['$_path$name', '$_path$name']),
        ]) {
          final client = _Client()..respond(207, _bytes(xml));
          await expectLater(
            _store(client).list(),
            throwsA(_error(DavPackError.invalidListing)),
          );
          expect(client.requests, hasLength(1));
        }
        final invalidUtf8 = _Client()..respond(207, Uint8List.fromList([0xff]));
        await expectLater(
          _store(invalidUtf8).list(),
          throwsA(_error(DavPackError.invalidListing)),
        );
      },
    );

    test('bounds listing bytes and number of packs', () async {
      final oversized = _Client()
        ..respond(207, Uint8List(0), declaredLength: DavPacks.maxListBytes + 1);
      await expectLater(
        _store(oversized).list(),
        throwsA(_error(DavPackError.tooLarge)),
      );
      final hrefs = List.generate(
        DavPacks.maxNames + 1,
        (i) => '$_path${DavPacks.nameFor(_id, _bytes('$i'))}',
      );
      final many = _Client()..respond(207, _bytes(_listing(hrefs)));
      await expectLater(
        _store(many).list(),
        throwsA(_error(DavPackError.tooLarge)),
      );
    });

    test('missing collection is distinct from an empty collection', () async {
      final client = _Client()..respond(404, null);
      await expectLater(
        _store(client).list(),
        throwsA(_error(DavPackError.missing)),
      );
    });

    test('mkdir creates only the configured collection explicitly', () async {
      final client = _Client()..respond(201, null);
      await _store(client).mkdir();
      expect(client.requests.single.method, 'MKCOL');
      expect(client.requests.single.uri, Uri.parse(_base));
      expect(client.requests.single.followRedirects, isFalse);
    });
  });

  group('conditional creation and verification', () {
    for (final status in [200, 201, 204, 412]) {
      test('HTTP $status requires exact GET verification', () async {
        final client = _Client()
          ..respond(status, null)
          ..respond(200, content);
        expect(await _store(client).put(_id, content), name);
        expect(client.requests.map((r) => r.method), ['PUT', 'GET']);
        final put = client.requests.first;
        expect(put.headers.value('if-none-match'), '*');
        expect(put.headers.value('if-match'), isNull);
        expect(put.body, orderedEquals(content));
        expect(put.contentLength, content.length);
        for (final request in client.requests) {
          expect(request.uri.toString(), '$_base$name');
          expect(request.followRedirects, isFalse);
          expect(request.maxRedirects, 0);
          expect(request.headers.value('accept-encoding'), 'identity');
        }
      });
    }

    test('snapshots caller bytes before asynchronous work', () async {
      final input = Uint8List.fromList(content);
      final client = _Client()
        ..respond(201, null)
        ..respond(200, content);
      final operation = _store(client).put(_id, input);
      input.fillRange(0, input.length, 0);
      expect(await operation, name);
      expect(client.requests.first.body, orderedEquals(content));
    });

    test('parallel same-content creation is idempotent', () async {
      final client = _Client();
      var puts = 0;
      final bothStarted = Completer<void>();
      client.handler = (request) async {
        if (request.method == 'PUT') {
          expect(request.headers.value('if-none-match'), '*');
          final ordinal = ++puts;
          if (puts == 2) bothStarted.complete();
          await bothStarted.future;
          return _Response(ordinal == 1 ? 201 : 412, Uint8List(0));
        }
        expect(request.method, 'GET');
        return _Response(200, content);
      };
      final store = _store(client);
      expect(
        await Future.wait([store.put(_id, content), store.put(_id, content)]),
        [name, name],
      );
      expect(puts, 2);
      expect(client.requests.where((r) => r.method == 'GET'), hasLength(2));
      expect(client.requests.map((r) => r.uri).toSet(), {
        Uri.parse('$_base$name'),
      });
    });

    test('different concurrent payloads never share a destination', () async {
      final second = _bytes('{"example":2}');
      final client = _Client();
      final stored = <Uri, Uint8List>{};
      client.handler = (request) async {
        if (request.method == 'PUT') {
          expect(request.headers.value('if-none-match'), '*');
          expect(stored.containsKey(request.uri), isFalse);
          stored[request.uri] = request.body;
          return _Response(201, Uint8List(0));
        }
        expect(request.method, 'GET');
        return _Response(200, stored[request.uri]!);
      };
      final store = _store(client);
      expect(
        await Future.wait([store.put(_id, content), store.put(_id, second)]),
        [name, other],
      );
      expect(stored.keys.toSet(), {
        Uri.parse('$_base$name'),
        Uri.parse('$_base$other'),
      });
    });

    for (final status in [201, 412, 423, 503]) {
      test(
        'corrupt bytes after HTTP $status never trigger replacement',
        () async {
          final client = _Client()
            ..respond(status, null)
            ..respond(200, _bytes('corrupt'));
          await expectLater(
            _store(client).put(_id, content),
            throwsA(_error(DavPackError.invalidBytes)),
          );
          expect(client.requests.map((r) => r.method), ['PUT', 'GET']);
        },
      );
    }

    for (final entry in <int, DavPackError>{
      423: DavPackError.locked,
      429: DavPackError.rateLimited,
      500: DavPackError.server,
      503: DavPackError.server,
      409: DavPackError.transient,
    }.entries) {
      test(
        '${entry.key} reconciles by reading before reporting failure',
        () async {
          final present = _Client()
            ..respond(entry.key, null)
            ..respond(200, content);
          expect(await _store(present).put(_id, content), name);
          final absent = _Client()
            ..respond(entry.key, null)
            ..respond(404, null);
          await expectLater(
            _store(absent).put(_id, content),
            throwsA(
              _error(entry.value)
                  .having((e) => e.retryable, 'retryable', isTrue)
                  .having((e) => e.statusCode, 'status', entry.key),
            ),
          );
          expect(absent.requests.map((r) => r.method), ['PUT', 'GET']);
        },
      );
    }

    test(
      'ambiguous connection failure reconciles without another PUT',
      () async {
        final client = _Client();
        client.handler = (request) async {
          if (request.method == 'PUT') {
            throw const SocketException('test-secret');
          }
          return _Response(200, content);
        };
        expect(await _store(client).put(_id, content), name);
        expect(client.requests.map((r) => r.method), ['PUT', 'GET']);
      },
    );

    test(
      'positive or precondition status with missing bytes is transient',
      () async {
        for (final status in [201, 412]) {
          final client = _Client()
            ..respond(status, null)
            ..respond(404, null);
          await expectLater(
            _store(client).put(_id, content),
            throwsA(_error(DavPackError.transient)),
          );
          expect(client.requests.map((r) => r.method), ['PUT', 'GET']);
        }
      },
    );
  });

  group('read and transport guards', () {
    test(
      'GET validates digest and distinguishes missing from corruption',
      () async {
        final client = _Client()
          ..respond(200, content)
          ..respond(404, null)
          ..respond(200, _bytes('wrong'));
        final store = _store(client);
        expect(await store.get(name), orderedEquals(content));
        await expectLater(
          store.get(name),
          throwsA(_error(DavPackError.missing)),
        );
        await expectLater(
          store.get(name),
          throwsA(_error(DavPackError.invalidBytes)),
        );
      },
    );

    test('GET enforces declared and streamed byte limits', () async {
      final client = _Client()
        ..respond(200, Uint8List(0), declaredLength: DavPacks.maxPackBytes + 1)
        ..respond(
          200,
          Uint8List(DavPacks.maxPackBytes + 1),
          declaredLength: -1,
        );
      final store = _store(client);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          store.get(name),
          throwsA(_error(DavPackError.tooLarge)),
        );
      }
    });

    test(
      'redirects are terminal even when the location is same-origin',
      () async {
        for (final status in [301, 302, 303, 307, 308]) {
          for (final method in ['GET', 'PUT', 'PROPFIND', 'MKCOL']) {
            final client = _Client()
              ..respond(status, Uint8List(0), location: '${_base}redirected');
            final store = _store(client);
            final Future<dynamic> operation;
            switch (method) {
              case 'PUT':
                operation = store.put(_id, content);
                break;
              case 'PROPFIND':
                operation = store.list();
                break;
              case 'MKCOL':
                operation = store.mkdir();
                break;
              default:
                operation = store.get(name);
            }
            await expectLater(
              operation,
              throwsA(_error(DavPackError.redirect)),
            );
            expect(client.requests.single.followRedirects, isFalse);
            expect(client.requests.single.method, method);
          }
        }
      },
    );

    test('authorization failures never retry or expose credentials', () async {
      for (final code in [401, 403]) {
        final client = _Client()..respond(code, _bytes('test-secret'));
        try {
          await _store(client).put(_id, content);
          fail('Expected authentication error');
        } on DavPackException catch (error) {
          expect(
            error.kind,
            code == 401 ? DavPackError.unauthorized : DavPackError.forbidden,
          );
          expect(error.toString(), isNot(contains('test-secret')));
          expect(error.toString(), isNot(contains('test-user')));
          expect(error.toString(), isNot(contains('dav.example.test')));
        }
        expect(client.requests, hasLength(1));
      }
    });

    test('transport exceptions are sanitized and requests time out', () async {
      final client = _Client();
      client.handler = (_) async => throw const SocketException('test-secret');
      await expectLater(
        _store(client).get(name),
        throwsA(
          _error(DavPackError.transient).having(
            (e) => e.toString(),
            'safe message',
            isNot(contains('test-secret')),
          ),
        ),
      );
      final stalled = _Client();
      stalled.handler = (_) => Completer<HttpClientResponse>().future;
      await expectLater(
        _store(stalled, timeout: const Duration(milliseconds: 50)).get(name),
        throwsA(_error(DavPackError.transient)),
      );
      expect(stalled.requests.single.aborted, isTrue);
    });

    test('closing a store leaves the injected client caller-owned', () async {
      final client = _Client();
      final store = _store(client)..close();
      expect(client.closed, isFalse);
      await expectLater(store.list(), throwsA(_error(DavPackError.closed)));
      expect(client.requests, isEmpty);
    });
  });
}

class _Client implements HttpClient {
  final requests = <_Request>[];
  final _responses = Queue<_Response>();
  Future<HttpClientResponse> Function(_Request request)? handler;
  bool closed = false;

  void respond(
    int status,
    Uint8List? bytes, {
    int? declaredLength,
    String? location,
  }) {
    _responses.add(
      _Response(
        status,
        bytes ?? Uint8List(0),
        declaredLength: declaredLength,
        location: location,
      ),
    );
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = _Request(this, method, url);
    requests.add(request);
    return request;
  }

  Future<HttpClientResponse> finish(_Request request) async {
    final custom = handler;
    if (custom != null) return custom(request);
    return _responses.removeFirst();
  }

  @override
  void close({bool force = false}) {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request implements HttpClientRequest {
  final _Client client;
  @override
  final String method;
  @override
  final Uri uri;
  @override
  final _Headers headers = _Headers();
  final _data = BytesBuilder(copy: true);
  bool aborted = false;

  _Request(this.client, this.method, this.uri);

  Uint8List get body => _data.toBytes();

  @override
  bool followRedirects = true;
  @override
  int maxRedirects = 5;
  @override
  bool persistentConnection = true;
  @override
  int contentLength = -1;

  @override
  void add(List<int> data) => _data.add(data);

  @override
  Future<HttpClientResponse> close() => client.finish(this);

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    aborted = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Headers implements HttpHeaders {
  final _values = <String, String>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => _values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  @override
  final int statusCode;
  final Uint8List bytes;
  @override
  final int contentLength;
  @override
  final _Headers headers = _Headers();

  _Response(
    this.statusCode,
    this.bytes, {
    int? declaredLength,
    String? location,
  }) : contentLength = declaredLength ?? bytes.length {
    if (location != null) headers.set('location', location);
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.fromIterable([
        if (bytes.isNotEmpty)
          Uint8List.sublistView(bytes, 0, bytes.length ~/ 2),
        if (bytes.isNotEmpty) Uint8List.sublistView(bytes, bytes.length ~/ 2),
      ]).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

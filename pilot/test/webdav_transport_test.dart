import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:doto/sync/webdav_transport.dart';

final class _Headers implements HttpHeaders {
  final values = <String, List<String>>{};

  @override
  List<String>? operator [](String name) => values[name.toLowerCase()];

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = [value.toString()];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Response implements HttpClientResponse {
  _Response(
    this.statusCode, {
    List<String>? tags,
    this.chunks = const [],
    this.contentLength = -1,
  }) {
    if (tags != null) headers.values['etag'] = tags;
  }

  @override
  final int statusCode;
  @override
  final int contentLength;
  @override
  final _Headers headers = _Headers();
  final List<List<int>> chunks;

  @override
  Future<void> forEach(void Function(List<int>) action) async {
    for (final chunk in chunks) {
      action(chunk);
    }
  }

  @override
  Stream<List<int>> take(int count) => Stream.fromIterable(chunks).take(count);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Request implements HttpClientRequest {
  _Request(this.method, this.uri, this.reply);

  @override
  final String method;
  @override
  final Uri uri;
  final Future<HttpClientResponse> Function() reply;
  @override
  final _Headers headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  int maxRedirects = 5;
  @override
  int contentLength = -1;
  final bytes = <int>[];
  bool aborted = false;

  @override
  void add(List<int> data) => bytes.addAll(data);

  @override
  Future<HttpClientResponse> close() => reply();

  @override
  void abort([Object? exception, StackTrace? stackTrace]) => aborted = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Client implements HttpClient {
  final requests = <_Request>[];
  final replies = <Future<HttpClientResponse> Function()>[];
  bool closed = false;
  @override
  Duration? connectionTimeout;
  @override
  bool autoUncompress = true;

  void respond(_Response response) => replies.add(() async => response);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = _Request(method, url, replies.removeAt(0));
    requests.add(request);
    return request;
  }

  @override
  void close({bool force = false}) => closed = force;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Matcher _fails(WebDavFailure kind) =>
    throwsA(isA<WebDavException>().having((e) => e.kind, 'kind', kind));

void main() {
  final folder = Uri.parse('https://dav.invalid/files/test/folder/');
  late _Client client;
  late WebDavTransport transport;

  setUp(() {
    client = _Client();
    transport = WebDavTransport(folder, 'test', 'dummy', client: client);
  });
  tearDown(() => transport.close());

  test('invalid collection paths fail before network access', () {
    for (final value in [
      'http://dav.invalid/files/',
      'https://dav.invalid/',
      'https://dav.invalid/files',
      'https://dav.invalid/files//folder/',
      'https://dav.invalid/files/a%2Fb/',
      'https://dav.invalid/files/a%5Cb/',
      'https://dav.invalid/files/%252e%252e/',
      'https://dav.invalid/files/%20/',
      'https://dav.invalid/files/?x=1',
      'https://dav.invalid/files/#x',
      'https://test@dav.invalid/files/',
    ]) {
      expect(
        () =>
            WebDavTransport(Uri.parse(value), 'test', 'dummy', client: client),
        throwsArgumentError,
        reason: value,
      );
    }
    expect(client.requests, isEmpty);
  });

  test(
    'GET preserves bytes and exact strong tag, authenticates without URL credentials',
    () async {
      client.respond(
        _Response(
          200,
          tags: ['"a,b"'],
          chunks: [
            [0, 255],
            [3],
          ],
        ),
      );
      final result = await transport.read();
      expect(result!.bytes, [0, 255, 3]);
      expect(result.etag, '"a,b"');
      final request = client.requests.single;
      expect(request.method, 'GET');
      expect(request.uri, folder.resolve('sync-v1.json'));
      expect(request.uri.userInfo, isEmpty);
      expect(request.headers['authorization'], [
        'Basic ${base64Encode(utf8.encode('test:dummy'))}',
      ]);
      expect(request.followRedirects, isFalse);
      expect(request.maxRedirects, 0);
      expect(client.autoUncompress, isFalse);
    },
  );

  test('only GET 404 returns absence', () async {
    client.respond(_Response(404));
    expect(await transport.read(), isNull);
    for (final status in [204, 301, 302, 307, 308, 410]) {
      client.respond(_Response(status));
      await expectLater(
        transport.read(),
        _fails(WebDavFailure.unexpectedStatus),
      );
    }
    expect(client.requests, hasLength(7));
    expect(
      client.requests.every(
        (r) =>
            !r.followRedirects &&
            r.maxRedirects == 0 &&
            r.uri.origin == folder.origin,
      ),
      isTrue,
    );
  });

  test('missing, weak, malformed and multiple ETags fail closed', () async {
    for (final tags in <List<String>?>[
      null,
      [],
      ['W/"v"'],
      ['v'],
      ['*'],
      ['"a b"'],
      ['"a"', '"b"'],
      ['"a", "b"'],
      ['"v"\n'],
      ['"v" '],
      ['"\u007f"'],
    ]) {
      client.respond(_Response(200, tags: tags));
      await expectLater(transport.read(), _fails(WebDavFailure.invalidEtag));
    }
  });

  test(
    'create and update always use mutually exclusive preconditions',
    () async {
      client.respond(_Response(201));
      client.respond(_Response(204));
      await transport.create([1, 2]);
      await transport.update([3], '"v1"');
      final create = client.requests.first;
      final update = client.requests.last;
      expect(create.headers['if-none-match'], ['*']);
      expect(create.headers['if-match'], isNull);
      expect(update.headers['if-match'], ['"v1"']);
      expect(update.headers['if-none-match'], isNull);
      expect(create.bytes, [1, 2]);
      expect(update.bytes, [3]);
      expect(create.contentLength, 2);
      for (final request in client.requests) {
        expect(request.method, 'PUT');
        expect(request.uri, folder.resolve('sync-v1.json'));
        expect(request.followRedirects, isFalse);
        expect(request.maxRedirects, 0);
      }
    },
  );

  test('invalid update tags never reach the network', () async {
    for (final tag in ['*', '', 'W/"v"', '"a", "b"', '"v"\r\nX: y']) {
      await expectLater(
        transport.update([1], tag),
        _fails(WebDavFailure.invalidEtag),
      );
    }
    expect(client.requests, isEmpty);
  });

  test('stale writes and missing updates never retry or create', () async {
    client.respond(_Response(412));
    client.respond(_Response(412));
    client.respond(_Response(404));
    await expectLater(transport.create([1]), _fails(WebDavFailure.conflict));
    await expectLater(
      transport.update([2], '"old"'),
      _fails(WebDavFailure.conflict),
    );
    await expectLater(
      transport.update([3], '"old"'),
      _fails(WebDavFailure.missing),
    );
    expect(client.requests, hasLength(3));
    expect(client.requests.last.headers['if-match'], ['"old"']);
    expect(client.requests.last.headers['if-none-match'], isNull);
  });

  test(
    'auth failures and retryable statuses surface without retries',
    () async {
      for (final status in [401, 403, 429, 500, 503, 599]) {
        client.respond(_Response(status));
        await expectLater(
          transport.create([1]),
          _fails(
            status < 429 ? WebDavFailure.authDenied : WebDavFailure.retryable,
          ),
        );
      }
      expect(client.requests, hasLength(6));
    },
  );

  test('redirected PUT is never followed', () async {
    final response = _Response(307);
    response.headers.set('location', 'https://other.invalid/destination');
    client.respond(response);
    await expectLater(
      transport.create([1]),
      _fails(WebDavFailure.unexpectedStatus),
    );
    expect(client.requests.single.followRedirects, isFalse);
    expect(client.requests.single.uri.origin, folder.origin);
  });

  test('oversized documents fail locally and responses are bounded', () async {
    final limit = WebDavTransport.maxBytes;
    final large = List<int>.filled(limit + 1, 0);
    await expectLater(transport.create(large), _fails(WebDavFailure.tooLarge));
    await expectLater(
      transport.update(large, '"v"'),
      _fails(WebDavFailure.tooLarge),
    );
    expect(client.requests, isEmpty);
    client.respond(_Response(200, contentLength: limit + 1));
    await expectLater(transport.read(), _fails(WebDavFailure.tooLarge));
    client.respond(_Response(200, tags: ['"v"'], chunks: [large]));
    await expectLater(transport.read(), _fails(WebDavFailure.tooLarge));
    client.respond(_Response(204, chunks: [large]));
    await expectLater(transport.create([1]), _fails(WebDavFailure.tooLarge));
  });

  test(
    'MKCOL is explicit, nonrecursive and 405 requires verification',
    () async {
      client.respond(_Response(201));
      client.respond(_Response(405));
      await transport.mkdir();
      await expectLater(
        transport.mkdir(),
        _fails(WebDavFailure.verificationRequired),
      );
      expect(client.requests, hasLength(2));
      for (final request in client.requests) {
        expect(request.method, 'MKCOL');
        expect(request.uri, folder);
        expect(request.followRedirects, isFalse);
      }
    },
  );

  test('deadline aborts the request and closes the owned client', () async {
    final fake = _Client();
    final timed = WebDavTransport(
      folder,
      'test',
      'dummy',
      client: fake,
      connectTimeout: const Duration(seconds: 2),
      requestTimeout: const Duration(milliseconds: 5),
    );
    fake.replies.add(
      () => Future<HttpClientResponse>.delayed(
        const Duration(milliseconds: 50),
        () => _Response(404),
      ),
    );
    await expectLater(timed.read(), _fails(WebDavFailure.timeout));
    expect(fake.connectionTimeout, const Duration(seconds: 2));
    expect(fake.requests.single.aborted, isTrue);
    expect(fake.closed, isTrue);
    await expectLater(timed.read(), _fails(WebDavFailure.closed));
    expect(fake.requests, hasLength(1));
  });

  test('network errors are sanitized and close is idempotent', () async {
    client.replies.add(() async => throw const SocketException('dummy'));
    await expectLater(
      transport.read(),
      throwsA(
        isA<WebDavException>()
            .having((e) => e.kind, 'kind', WebDavFailure.network)
            .having((e) => e.toString(), 'message', isNot(contains('dummy'))),
      ),
    );
    transport.close();
    transport.close();
    expect(client.closed, isTrue);
    await expectLater(transport.read(), _fails(WebDavFailure.closed));
    expect(client.requests, hasLength(1));
  });
}

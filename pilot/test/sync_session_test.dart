import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:doto/data/task_store.dart';

import 'package:doto/sync/dav_packs.dart';
import 'package:doto/sync/pack_coordinator.dart';
import 'package:doto/sync/session.dart';

const base = 'https://cloud.example.org/nextcloud';
const user = 'Alice Smith@example.org';
const password = 'private-test-app-password';
const first = '11111111-1111-4111-8111-111111111111';
const second = '22222222-2222-4222-8222-222222222222';
const device = '33333333-3333-4333-8333-333333333333';

String pack(String id, [String digit = 'a']) =>
    'pack-$id-${List.filled(64, digit).join()}.json';

final class FakeRemote implements SessionRemote {
  final List<String> names = [];
  int listings = 0;
  int creations = 0;
  int closes = 0;
  int transports = 0;
  bool missing = false;
  bool mkdirRace = false;
  bool remainMissing = false;
  Object? failure;
  Completer<void>? gate;
  void Function()? onMkdir;

  @override
  Future<Iterable<String>> listNames() async {
    listings++;
    if (gate != null) await gate!.future;
    if (failure != null) throw failure!;
    if (missing) {
      throw const DavPackException(DavPackError.missing, statusCode: 404);
    }
    return List<String>.of(names);
  }

  @override
  Future<void> mkdir() async {
    creations++;
    missing = remainMissing;
    onMkdir?.call();
    if (mkdirRace) {
      throw const DavPackException(DavPackError.alreadyExists, statusCode: 405);
    }
  }

  @override
  PackTransport get transport {
    transports++;
    throw StateError('Unexpected coordinator access');
  }

  @override
  void close() => closes++;
}

void main() {
  late Directory directory;
  late FakeRemote remote;
  late SyncSession session;
  late TaskStore store;
  late int opens;
  late int reads;
  String? binding;

  SyncSession makeSession() => SyncSession(
    // These are preflight tests. No fake object reaches SqliteAdapter on a
    // successful preflight. Coordinator integration needs the actual store.
    store: store,
    privateDirectory: directory,
    readBoundDataset: () async {
      reads++;
      return binding;
    },
    openRemote: (collection, username, secret) {
      opens++;
      expect(collection.scheme, 'https');
      expect(collection.pathSegments, [
        'nextcloud',
        'remote.php',
        'dav',
        'files',
        user,
        'DoTo',
        '',
      ]);
      expect(username, user);
      expect(secret, password);
      return remote;
    },
  );

  Future<SyncSessionResult> create({bool mkdir = false}) => session.create(
    baseUrl: base,
    username: user,
    appPassword: password,
    createMissingCollection: mkdir,
  );

  Future<SyncSessionResult> discover() =>
      session.discover(baseUrl: base, username: user, appPassword: password);

  Future<SyncSessionResult> join(String? id) => session.join(
    baseUrl: base,
    username: user,
    appPassword: password,
    datasetId: id,
  );

  File configFile([String name = 'sync-config.json']) =>
      File('${directory.path}${Platform.pathSeparator}$name');

  Future<void> seed({String? id = first}) async {
    await configFile().writeAsString(
      jsonEncode({
        'baseUrl': base,
        'username': user,
        'datasetId': id,
        'deviceId': device,
      }),
    );
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('doto-session-test-');
    sqfliteFfiInit();
    store = await TaskStore.open(databaseFactoryFfi, inMemoryDatabasePath);
    remote = FakeRemote();
    opens = 0;
    reads = 0;
    binding = null;
    session = makeSession();
  });

  tearDown(() async {
    await store.close();
    final target = directory.absolute.path;
    final root = Directory.systemTemp.absolute.path;
    if (!target.startsWith(
      "$root${Platform.pathSeparator}doto-session-test-",
    )) {
      throw StateError("Test temporary path mismatch");
    }
    await directory.delete(recursive: true);
  });

  test('construction and config reads perform no network requests', () async {
    expect(opens, 0);
    expect(reads, 0);
    expect(await session.readConfig(), isNull);
    expect(opens, 0);
    expect(await directory.list().toList(), isEmpty);
  });

  test('installation prefix and username are encoded as path segments', () {
    final endpoint = SyncEndpoint.parse('$base/', user)!;
    expect(endpoint.baseUrl, base);
    expect(
      endpoint.collection.toString(),
      'https://cloud.example.org/nextcloud/remote.php/dav/files/'
      'Alice%20Smith@example.org/DoTo/',
    );
    expect(endpoint.collection.userInfo, isEmpty);
    expect(endpoint.collection.hasQuery, isFalse);
    expect(endpoint.collection.hasFragment, isFalse);
    final unusual = SyncEndpoint.parse(base, 'a#b?c%20')!;
    expect(unusual.collection.pathSegments[4], 'a#b?c%20');
    expect(unusual.collection.toString(), contains('a%23b%3Fc%2520'));
  });

  test('invalid endpoints and invalid users fail without I/O', () async {
    for (final value in [
      'http://cloud.example.org',
      'https://',
      'https://@cloud.example.org',
      'https://alice:secret@cloud.example.org',
      '$base?',
      '$base#',
      '$base?x=y',
      '$base#fragment',
      '$base/../other',
      '$base/%2e%2e/other',
      '$base/%2Fother',
      '$base/%5Cother',
      '$base//nested',
      '$base/%252e%252e',
      'https://cloud.example.org:0',
      'https://cloud.example.org:65536',
      ' https://cloud.example.org',
    ]) {
      final result = await session.create(
        baseUrl: value,
        username: user,
        appPassword: password,
        createMissingCollection: true,
      );
      expect(
        result.status,
        SyncSessionStatus.invalidConfiguration,
        reason: value,
      );
    }
    for (final value in ['', '.', '..', 'a/b', 'a\\b', 'a:b', 'a\nb']) {
      expect(SyncEndpoint.parse(base, value), isNull);
    }
    expect(opens, 0);
    expect(reads, 0);
    expect(await directory.list().toList(), isEmpty);
  });

  test('cancelled requests never read local or remote state', () async {
    final results = await Future.wait([
      session.create(baseUrl: base, username: user, appPassword: null),
      session.discover(baseUrl: base, username: user, appPassword: null),
      session.join(
        baseUrl: base,
        username: user,
        appPassword: null,
        datasetId: first,
      ),
      session.syncNow(appPassword: null),
    ]);
    expect(
      results.map((r) => r.status),
      everyElement(SyncSessionStatus.cancelled),
    );
    expect(opens, 0);
    expect(reads, 0);
    expect(await directory.list().toList(), isEmpty);
  });

  test(
    'discovery deduplicates UUIDs and ignores malformed pack names',
    () async {
      remote.names.addAll([
        pack(second),
        pack(first),
        pack(first, 'b'),
        'notes.json',
        '${pack(first)}.bak',
        pack(second, 'X'),
        pack('00000000-0000-0000-0000-000000000000'),
        '${pack(second)}\n',
      ]);
      final result = await discover();
      expect(result.status, SyncSessionStatus.discovered);
      expect(result.datasets, [first, second]);
      expect(result.datasetId, isNull);
      expect(() => result.datasets.add(first), throwsUnsupportedError);
      expect(remote.creations, 0);
      expect(remote.transports, 0);
      expect(remote.closes, 1);
      expect(await session.readConfig(), isNull);
    },
  );

  test('join requires a selection even for a single candidate', () async {
    remote.names.add(pack(first));
    expect((await join(null)).status, SyncSessionStatus.selectionRequired);
    remote.names.add(pack(second));
    expect((await join(null)).status, SyncSessionStatus.selectionRequired);
    expect(
      (await join('not-a-uuid')).status,
      SyncSessionStatus.invalidConfiguration,
    );
    expect(opens, 0);
    expect(reads, 0);
  });

  test('chosen dataset must actually exist', () async {
    remote.names.add(pack(second));
    final result = await join(first);
    expect(result.status, SyncSessionStatus.missingDataset);
    expect(result.datasets, [second]);
    expect(remote.creations, 0);
    expect(remote.transports, 0);
    expect(await session.readConfig(), isNull);
  });

  test(
    'existing collections with datasets are never initialized again',
    () async {
      remote.names.addAll([pack(first), pack(second)]);
      final result = await create(mkdir: true);
      expect(result.status, SyncSessionStatus.existingDataset);
      expect(result.datasets, [first, second]);
      expect(remote.listings, 1);
      expect(remote.creations, 0);
      expect(remote.transports, 0);
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test('missing collection requires explicit creation', () async {
    remote.missing = true;
    expect((await create()).status, SyncSessionStatus.missingCollection);
    expect((await discover()).status, SyncSessionStatus.missingCollection);
    expect((await join(first)).status, SyncSessionStatus.missingCollection);
    expect(remote.creations, 0);
    expect(remote.closes, 3);
  });

  for (final race in [false, true]) {
    test('MKCOL ${race ? 405 : 201} is followed by a fresh listing', () async {
      remote.missing = true;
      remote.mkdirRace = race;
      remote.onMkdir = () => remote.names.add(pack(first));
      final result = await create(mkdir: true);
      expect(result.status, SyncSessionStatus.existingDataset);
      expect(remote.listings, 2);
      expect(remote.creations, 1);
      expect(remote.transports, 0);
    });
  }

  test('a 405 without a readable collection is not success', () async {
    remote.missing = true;
    remote.mkdirRace = true;
    remote.remainMissing = true;
    expect(
      (await create(mkdir: true)).status,
      SyncSessionStatus.missingCollection,
    );
    expect(remote.listings, 2);
    expect(remote.transports, 0);
  });

  test(
    'partial initialization cannot create or replace a local binding',
    () async {
      binding = first;
      expect(
        (await create(mkdir: true)).status,
        SyncSessionStatus.alreadyBound,
      );
      expect((await join(second)).status, SyncSessionStatus.alreadyBound);
      expect(opens, 0);
      remote.names.add(pack(second));
      expect((await join(first)).status, SyncSessionStatus.missingDataset);
      expect(opens, 1);
      expect(remote.creations, 0);
    },
  );

  test(
    'persisted binding prevents reassignment even before local load',
    () async {
      await seed();
      expect((await join(second)).status, SyncSessionStatus.alreadyBound);
      expect((await create()).status, SyncSessionStatus.alreadyBound);
      expect(opens, 0);
      expect((await session.readConfig())!.datasetId, first);
    },
  );

  test('manual sync never recreates missing collection or dataset', () async {
    await seed();
    binding = first;
    remote.missing = true;
    expect(
      (await session.syncNow(appPassword: password)).status,
      SyncSessionStatus.missingCollection,
    );
    remote.missing = false;
    expect(
      (await session.syncNow(appPassword: password)).status,
      SyncSessionStatus.missingDataset,
    );
    expect(remote.creations, 0);
    expect(remote.transports, 0);
    expect((await session.readConfig())!.deviceId, device);
  });

  test('manual sync without configuration does not connect', () async {
    expect(
      (await session.syncNow(appPassword: password)).status,
      SyncSessionStatus.notConfigured,
    );
    expect(opens, 0);
  });

  test('device ID survives failed setup and no password is persisted', () async {
    // Object() deliberately fails the actual SqliteAdapter store type check.
    // The device identity must already be durable at that point.
    expect((await create()).status, SyncSessionStatus.localFailure);
    final initial = (await session.readConfig())!;
    expect(initial.datasetId, isNull);
    expect(
      initial.deviceId,
      matches(
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ),
      ),
    );
    session = makeSession();
    expect((await create()).status, SyncSessionStatus.localFailure);
    expect((await session.readConfig())!.deviceId, initial.deviceId);
    await for (final entry in directory.list(recursive: true)) {
      if (entry is File) {
        final content = await entry.readAsString();
        expect(content, isNot(contains(password)));
        final data = jsonDecode(content) as Map<String, dynamic>;
        expect(
          data.keys,
          unorderedEquals(['baseUrl', 'username', 'datasetId', 'deviceId']),
        );
      }
    }
  });

  test('corrupt current config falls back to previous valid config', () async {
    await seed();
    await configFile().rename(configFile('sync-config.previous.json').path);
    await configFile().writeAsString('{broken');
    final config = (await session.readConfig())!;
    expect(config.datasetId, first);
    expect(config.deviceId, device);
    expect((await create()).status, SyncSessionStatus.alreadyBound);
    expect(opens, 0);
  });

  test('corrupt config fails closed when no previous copy exists', () async {
    await configFile().writeAsString('not-json');
    expect((await create()).status, SyncSessionStatus.localFailure);
    expect(opens, 0);
    expect(await configFile().readAsString(), 'not-json');
  });

  test('remote errors are sanitized and requests are closed', () async {
    remote.failure = StateError('Authorization: $password');
    final result = await discover();
    expect(result.status, SyncSessionStatus.transportFailure);
    expect(result.toString(), isNot(contains(password)));
    expect(result.datasets, isEmpty);
    expect(result.datasetId, isNull);
    expect(remote.closes, 1);
    remote.failure = const DavPackException(
      DavPackError.unauthorized,
      statusCode: 401,
    );
    expect((await discover()).status, SyncSessionStatus.unauthorized);
    expect(remote.closes, 2);
  });

  test('concurrent requests against the same directory are rejected', () async {
    remote.gate = Completer<void>();
    final pending = discover();
    try {
      expect(
        (await makeSession().discover(
          baseUrl: base,
          username: user,
          appPassword: password,
        )).status,
        SyncSessionStatus.contention,
      );
    } finally {
      remote.gate!.complete();
    }
    expect((await pending).status, SyncSessionStatus.discovered);
    expect(opens, 1);
    expect(remote.closes, 1);
  });

  test('recovery copies are unique and preserve exact UTF-8 bytes', () async {
    const source = '{"magic":"doto-backup","version":1,"text":"Задача 📝"}';
    await Future.wait([
      saveSyncRecovery(directory, source),
      saveSyncRecovery(directory, source),
    ]);
    final files = await directory
        .list(recursive: true)
        .where((entry) => entry is File)
        .cast<File>()
        .toList();
    expect(files, hasLength(2));
    expect(files.first.parent.path, isNot(files.last.parent.path));
    for (final file in files) {
      expect(await file.readAsBytes(), orderedEquals(utf8.encode(source)));
    }
  });

  test('a recovery write failure propagates to the adapter', () async {
    await configFile('sync-recovery').writeAsString('blocked');
    await expectLater(
      saveSyncRecovery(directory, '{}'),
      throwsA(isA<FileSystemException>()),
    );
  });
}

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/data/task_store.dart';
import 'package:doto/sync/pack_coordinator.dart';
import 'package:doto/sync/revisions.dart';
import 'package:doto/sync/session.dart';

const _baseUrl = 'https://replica-test.invalid';
const _username = 'replica-test';
const _password = 'in-memory-test-only';

String _child(Directory parent, String name) =>
    '${parent.path}${Platform.pathSeparator}$name';

final _packPattern = RegExp(
  r'^pack-([0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})-([0-9a-f]{64})\.json$',
);

String _packName(String datasetId, Uint8List bytes) =>
    'pack-$datasetId-${sha256.convert(bytes)}.json';

final class _MemoryCollection {
  final Map<String, Uint8List> _objects = {};
  int opened = 0;
  int closed = 0;
  int puts = 0;

  SessionRemote open(Uri collection, String username, String appPassword) {
    if (collection != SyncEndpoint.parse(_baseUrl, _username)!.collection ||
        username != _username ||
        appPassword.isEmpty) {
      throw StateError('Unexpected test endpoint');
    }
    opened++;
    return _MemoryRemote(this);
  }

  List<String> get names => _objects.keys.toList()..sort();

  Map<String, Uint8List> snapshot() => {
    for (final entry in _objects.entries)
      entry.key: Uint8List.fromList(entry.value),
  };

  Uint8List read(String name) {
    final match = _packPattern.firstMatch(name);
    final bytes = _objects[name];
    if (match == null ||
        match.end != name.length ||
        bytes == null ||
        _packName(match.group(1)!, bytes) != name) {
      throw StateError('Missing or invalid test pack');
    }
    return Uint8List.fromList(bytes);
  }

  String put(String datasetId, Uint8List bytes) {
    final name = _packName(datasetId, bytes);
    if (!_packPattern.hasMatch(name)) {
      throw StateError('Invalid test pack name');
    }
    puts++;
    // The check and insertion are synchronous, including during competing PUTs.
    _objects.putIfAbsent(name, () => Uint8List.fromList(bytes));
    final actual = read(name);
    if (actual.length != bytes.length) {
      throw StateError('Test pack verification failed');
    }
    for (var i = 0; i < actual.length; i++) {
      if (actual[i] != bytes[i]) {
        throw StateError('Test pack verification failed');
      }
    }
    return name;
  }

  // Fault injection is deliberately outside the SessionRemote interface.
  void retainOnly(Set<String> names) {
    _objects.removeWhere((name, _) => !names.contains(name));
  }
}

final class _MemoryRemote implements SessionRemote {
  final _MemoryCollection _collection;
  bool _closed = false;

  _MemoryRemote(this._collection);

  void _checkOpen() {
    if (_closed) throw StateError('Closed test remote');
  }

  @override
  Future<List<String>> listNames() async {
    _checkOpen();
    return _collection.names;
  }

  @override
  Future<void> mkdir() async {
    _checkOpen();
    throw StateError('Test collection already exists');
  }

  @override
  PackTransport get transport => PackTransport(
    listNames: listNames,
    getValidated: (name) async {
      _checkOpen();
      return _collection.read(name);
    },
    putVerified: (datasetId, bytes) async {
      _checkOpen();
      return _collection.put(datasetId, bytes);
    },
  );

  @override
  void close() {
    if (!_closed) {
      _closed = true;
      _collection.closed++;
    }
  }
}

Future<Directory> _ownedTempDirectory() async {
  final root = await Directory.systemTemp.createTemp('sync-session-replica-');
  final originalPath = await root.resolveSymbolicLinks();
  final tempPath = await Directory.systemTemp.resolveSymbolicLinks();
  final marker = File(_child(root, '.replica-test-owner'));
  final random = Random.secure();
  final token = base64Url.encode(
    List<int>.generate(32, (_) => random.nextInt(256)),
  );
  await marker.create(exclusive: true);
  await marker.writeAsString(token, flush: true);
  addTearDown(() async {
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        await root.resolveSymbolicLinks() != originalPath ||
        await root.parent.resolveSymbolicLinks() != tempPath ||
        !root.uri.pathSegments
            .where((s) => s.isNotEmpty)
            .last
            .startsWith('sync-session-replica-') ||
        await FileSystemEntity.type(marker.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await marker.readAsString() != token) {
      throw StateError('Refusing to remove an unverified test directory');
    }
    await root.delete(recursive: true);
  });
  return root;
}

final class _Replica {
  final TaskStore store;
  final Directory directory;
  final SyncSession session;

  _Replica._(this.store, this.directory, this.session);

  static Future<_Replica> open(
    Directory root,
    String name,
    _MemoryCollection remote,
  ) async {
    final directory = await Directory(_child(root, name)).create();
    final store = await TaskStore.open(
      databaseFactoryFfi,
      _child(directory, 'tasks.sqlite'),
    );
    // Registered after directory cleanup so SQLite closes first (LIFO).
    addTearDown(store.close);
    return _Replica._(
      store,
      directory,
      SyncSession(
        store: store,
        privateDirectory: directory,
        openRemote: remote.open,
      ),
    );
  }

  Future<SyncSessionResult> create() => session.create(
    baseUrl: _baseUrl,
    username: _username,
    appPassword: _password,
  );

  Future<SyncSessionResult> discover() => session.discover(
    baseUrl: _baseUrl,
    username: _username,
    appPassword: _password,
  );

  Future<SyncSessionResult> join(String datasetId) => session.join(
    baseUrl: _baseUrl,
    username: _username,
    appPassword: _password,
    datasetId: datasetId,
  );

  Future<SyncSessionResult> sync() => session.syncNow(appPassword: _password);

  Future<String> history(String datasetId) async {
    final history = (await store.captureSyncState()).history;
    expect(history, isNotNull);
    expect(RevisionGraph.read(history!).datasetId, datasetId);
    return history;
  }

  Future<Map<String, String>> recoveries() async {
    final parent = Directory(_child(directory, 'sync-recovery'));
    final result = <String, String>{};
    if (!await parent.exists()) return result;
    await for (final entity in parent.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final file = File(_child(entity, 'backup.json'));
      final source = await file.readAsString();
      // Validate every saved recovery through the real, non-applying decoder.
      await store.restoreBackup(source, apply: false);
      result[file.path] = source;
    }
    return result;
  }
}

void _expectSynced(SyncSessionResult result, String datasetId) {
  expect(result.status, SyncSessionStatus.synced);
  expect(result.datasetId, datasetId);
}

void _expectPreserved(Map<String, String> before, Map<String, String> after) {
  for (final entry in before.entries) {
    expect(after[entry.key], entry.value);
  }
}

void _expectImmutablePacks(
  Map<String, Uint8List> before,
  _MemoryCollection remote,
) {
  for (final entry in before.entries) {
    expect(remote.read(entry.key), orderedEquals(entry.value));
  }
}

bool _containsValue(Object? value, String target) {
  if (value is String) {
    if (value == target) return true;
    // Some revision payloads are themselves serialized JSON.
    final trimmed = value.trimLeft();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        return _containsValue(jsonDecode(value), target);
      } on FormatException {
        return false;
      }
    }
  }
  if (value is List) {
    return value.any((item) => _containsValue(item, target));
  }
  if (value is Map) {
    return value.values.any((item) => _containsValue(item, target));
  }
  return false;
}

Future<void> _expectVariants(
  _Replica replica,
  String datasetId,
  String first,
  String second,
) async {
  final graph = jsonDecode(await replica.history(datasetId));
  expect(
    _containsValue(graph, first),
    isTrue,
    reason: 'The first offline revision must survive in the graph',
  );
  expect(
    _containsValue(graph, second),
    isTrue,
    reason: 'The competing offline revision must survive in the graph',
  );
}

Future<void> _expectFailurePreservesLocal(
  _Replica replica,
  _MemoryCollection remote,
  String datasetId,
  SyncSessionStatus expected,
) async {
  final backup = await replica.store.exportBackup();
  final history = await replica.history(datasetId);
  final config = (await replica.session.readConfig())!.toJson();
  final recoveries = await replica.recoveries();
  final packs = remote.snapshot();
  final puts = remote.puts;
  final result = await replica.sync();
  expect(result.status, expected);
  expect(result.datasetId, datasetId);
  expect(await replica.store.exportBackup(), backup);
  expect(await replica.history(datasetId), history);
  expect((await replica.session.readConfig())!.toJson(), equals(config));
  expect(await replica.recoveries(), equals(recoveries));
  expect(remote.puts, puts);
  expect(remote.names, unorderedEquals(packs.keys));
  _expectImmutablePacks(packs, remote);
}

void main() {
  setUpAll(sqfliteFfiInit);

  test(
    'memory transport uses create-only SHA-256 names and defensive copies',
    () async {
      final remote = _MemoryCollection();
      final connection = remote.open(
        SyncEndpoint.parse(_baseUrl, _username)!.collection,
        _username,
        _password,
      );
      addTearDown(connection.close);
      final transport = connection.transport;
      const id = '12345678-1234-4234-8234-123456789abc';
      final input = Uint8List.fromList(utf8.encode('{"test":true}'));
      final expected = Uint8List.fromList(input);
      final name = await transport.putVerified(id, input);
      expect(name, 'pack-$id-${sha256.convert(expected)}.json');
      input[0] ^= 0xff;
      final downloaded = await transport.getValidated(name);
      expect(downloaded, orderedEquals(expected));
      downloaded[0] ^= 0xff;
      expect(await transport.getValidated(name), orderedEquals(expected));
      expect(await transport.putVerified(id, expected), name);
      expect(await transport.listNames(), [name]);
      final different = await transport.putVerified(id, input);
      expect(different, isNot(name));
      expect(await transport.getValidated(name), orderedEquals(expected));
      expect(await transport.listNames(), unorderedEquals([name, different]));
    },
  );

  test(
    'mixed duration and legacy rows synchronize in both directions',
    () async {
      final root = await _ownedTempDirectory();
      final remote = _MemoryCollection();
      final a = await _Replica.open(root, 'duration-a', remote);
      final b = await _Replica.open(root, 'duration-b', remote);
      final task = await a.store.createTask(
        title: 'Night',
        dueMinutes: 1430,
        dueDate: '2028-12-31',
      );
      await a.store.createTask(title: 'Plain');
      final id = (await a.create()).datasetId!;
      _expectSynced(await b.join(id), id);
      await a.store.saveTask(task.copyWith(durationMinutes: 80));
      _expectSynced(await a.sync(), id);
      _expectSynced(await b.sync(), id);
      final received = (await b.store.tasks()).singleWhere(
        (t) => t.id == task.id,
      );
      expect(received.durationMinutes, 80);
      expect(
        (await b.store.tasks())
            .singleWhere((t) => t.id != task.id)
            .durationMinutes,
        isNull,
      );
      await b.store.saveTask(received.copyWith(durationMinutes: null));
      _expectSynced(await b.sync(), id);
      _expectSynced(await a.sync(), id);
      expect(
        (await a.store.tasks())
            .singleWhere((t) => t.id == task.id)
            .durationMinutes,
        isNull,
      );
      expect(jsonDecode(await a.store.exportBackup())['version'], 2);
    },
  );
  for (final seeded in [false, true]) {
    test('real SQLite replicas round-trip from ${seeded ? 'nonempty' : 'empty'} '
        'creation, retain competing revisions and reject rollback', () async {
      final root = await _ownedTempDirectory();
      final remote = _MemoryCollection();
      final a = await _Replica.open(root, 'device-a', remote);
      final b = await _Replica.open(root, 'device-b', remote);
      expect(a.directory.path, isNot(b.directory.path));
      expect(await a.store.tasks(), isEmpty);
      expect(await b.store.tasks(), isEmpty);
      expect((await a.store.captureSyncState()).history, isNull);
      expect((await b.store.captureSyncState()).history, isNull);

      const original = 'Shared task before offline edits';
      const left = 'Name committed independently by device A';
      const right = 'Name committed independently by device B';
      if (seeded) {
        await a.store.addList('Initial list');
        await a.store.createTask(title: original, notes: 'Keep these notes');
      }
      final initialA = await a.store.exportBackup();
      final initialB = await b.store.exportBackup();
      expect(await b.store.tasks(), isEmpty);
      expect(await b.store.lists(), isEmpty);
      expect(remote.names, isEmpty);

      final created = await a.create();
      expect(created.status, SyncSessionStatus.synced);
      final datasetId = created.datasetId!;
      expect(remote.names, isNotEmpty);
      for (final name in remote.names) {
        expect(name, matches(_packPattern));
        expect(name, _packName(datasetId, remote.read(name)));
      }
      final creationPacks = remote.snapshot();
      expect((await a.session.readConfig())!.datasetId, datasetId);
      await a.history(datasetId);
      expect(
        jsonDecode(await a.store.exportBackup()),
        equals(jsonDecode(initialA)),
      );
      expect((await a.create()).status, SyncSessionStatus.alreadyBound);

      final discovered = await b.discover();
      expect(discovered.status, SyncSessionStatus.discovered);
      expect(discovered.datasets, [datasetId]);
      expect(discovered.datasetId, isNull);
      expect(await b.session.readConfig(), isNull);
      expect((await b.store.captureSyncState()).history, isNull);
      expect(await b.store.exportBackup(), initialB);
      expect((await b.create()).status, SyncSessionStatus.existingDataset);
      expect(remote.names, unorderedEquals(creationPacks.keys));
      _expectImmutablePacks(creationPacks, remote);

      _expectSynced(await b.join(datasetId), datasetId);
      await b.history(datasetId);
      final configA = (await a.session.readConfig())!;
      final configB = (await b.session.readConfig())!;
      expect(configB.datasetId, datasetId);
      expect(configB.deviceId, isNot(configA.deviceId));
      expect(
        jsonDecode(await b.store.exportBackup()),
        equals(jsonDecode(initialA)),
      );
      expect(
        (await b.store.lists()).map((entry) => entry.name),
        seeded ? ['Initial list'] : isEmpty,
      );
      final earlyA = await a.recoveries();
      final earlyB = await b.recoveries();
      expect(earlyA, isEmpty);
      if (seeded) {
        expect(earlyB.values, contains(initialB));
      } else {
        expect(earlyB, isEmpty);
      }

      if (!seeded) {
        await a.store.createTask(title: original, notes: 'Keep these notes');
        expect(await b.store.tasks(), isEmpty);
        _expectSynced(await a.sync(), datasetId);
        _expectSynced(await b.sync(), datasetId);
      }
      final sharedA = (await a.store.tasks()).single;
      final sharedB = (await b.store.tasks()).single;
      expect(sharedA.id, sharedB.id);
      expect(sharedA.title, original);
      expect(sharedB.title, original);
      final baseline = remote.snapshot();
      final beforeOfflinePuts = remote.puts;

      // Both edits descend from the same synchronized task revision.
      await a.store.saveTask(sharedA.copyWith(title: left));
      expect((await b.store.tasks()).single.title, original);
      await b.store.saveTask(sharedB.copyWith(title: right));
      expect((await a.store.tasks()).single.title, left);
      expect((await b.store.tasks()).single.title, right);
      expect(remote.puts, beforeOfflinePuts);
      expect(remote.names, unorderedEquals(baseline.keys));
      final offlineA = await a.store.exportBackup();
      final offlineB = await b.store.exportBackup();
      expect(offlineA, isNot(offlineB));

      final simultaneous = await Future.wait([a.sync(), b.sync()]);
      for (final result in simultaneous) {
        expect(
          result.status,
          isIn([
            SyncSessionStatus.synced,
            SyncSessionStatus.unconfirmed,
            SyncSessionStatus.contention,
          ]),
        );
        expect(result.datasetId, datasetId);
      }
      expect(remote.names.length, greaterThan(baseline.length));
      _expectImmutablePacks(baseline, remote);

      // Explicit manual retries allow a peer that listed first to see the
      // other peer's newly published immutable pack.
      for (var round = 0; round < 3; round++) {
        _expectSynced(await a.sync(), datasetId);
        _expectSynced(await b.sync(), datasetId);
      }
      await _expectVariants(a, datasetId, left, right);
      await _expectVariants(b, datasetId, left, right);
      final convergedA = await a.store.exportBackup();
      final convergedB = await b.store.exportBackup();
      expect(jsonDecode(convergedA), equals(jsonDecode(convergedB)));
      final visibleA = await a.store.tasks();
      final visibleB = await b.store.tasks();
      expect(visibleA, isNotEmpty);
      expect(visibleB, isNotEmpty);
      expect(visibleA.map((task) => task.id), contains(sharedA.id));
      expect(
        visibleA.map((task) => task.title),
        anyElement(isIn([left, right])),
      );
      expect(visibleA.map((task) => task.notes), contains('Keep these notes'));
      final recoveryA = await a.recoveries();
      final recoveryB = await b.recoveries();
      _expectPreserved(earlyA, recoveryA);
      _expectPreserved(earlyB, recoveryB);
      if (convergedA != offlineA) {
        expect(recoveryA.values, contains(offlineA));
      }
      if (convergedB != offlineB) {
        expect(recoveryB.values, contains(offlineB));
      }
      _expectImmutablePacks(creationPacks, remote);
      _expectImmutablePacks(baseline, remote);

      // An additional manual round must leave the converged projection intact.
      _expectSynced(await b.sync(), datasetId);
      _expectSynced(await a.sync(), datasetId);
      expect(
        jsonDecode(await a.store.exportBackup()),
        equals(jsonDecode(convergedA)),
      );
      expect(
        jsonDecode(await b.store.exportBackup()),
        equals(jsonDecode(convergedB)),
      );
      await _expectVariants(a, datasetId, left, right);
      await _expectVariants(b, datasetId, left, right);
      _expectPreserved(recoveryA, await a.recoveries());
      _expectPreserved(recoveryB, await b.recoveries());

      // Inspect and resolve locally before injecting remote rollback faults.
      final packsBeforeChoice = remote.snapshot();
      final putsBeforeChoice = remote.puts;
      final opensBeforeChoice = remote.opened;
      final historyBeforeChoice = await a.history(datasetId);
      final backupBeforeChoice = await a.store.exportBackup();
      final recoveriesBeforeChoice = await a.recoveries();
      final configBeforeChoice = (await a.session.readConfig())!.toJson();
      final inspection = await a.session.inspectConflicts();
      expect(inspection.status, ConflictInspectionStatus.ready);
      final conflict = inspection.conflicts.singleWhere(
        (item) => item.entityType == 'task' && item.entityId == sharedA.id,
      );
      expect(conflict.datasetId, datasetId);
      expect(conflict.heads, hasLength(2));
      expect(
        conflict.headIds,
        unorderedEquals(conflict.heads.map((head) => head.id)),
      );
      expect(
        conflict.heads.map((head) => head.payload['title']),
        unorderedEquals([left, right]),
      );
      expect(await a.store.exportBackup(), backupBeforeChoice);
      expect(await a.history(datasetId), historyBeforeChoice);
      expect(await a.recoveries(), equals(recoveriesBeforeChoice));
      expect(remote.opened, opensBeforeChoice);
      expect(remote.puts, putsBeforeChoice);

      // Choose the competing version so the projection must actually change.
      final currentTitle = visibleA
          .singleWhere((task) => task.id == sharedA.id)
          .title;
      expect(currentTitle, isIn([left, right]));
      final chosenTitle = currentTitle == left ? right : left;
      final chosen = conflict.heads.singleWhere(
        (head) => head.payload['title'] == chosenTitle,
      );
      final originalHeadIds = conflict.headIds.toSet();

      // Omit a real head while keeping the selected revision in the set.
      T incompleteHeads<T extends Iterable<String>>(T ids) {
        final retained = ids.where((id) => id == chosen.id);
        if (ids is Set<String>) return retained.toSet() as T;
        return retained.toList() as T;
      }

      final stale = await a.session.chooseConflict(
        datasetId: conflict.datasetId,
        entityType: conflict.entityType,
        entityId: conflict.entityId,
        selectedRevisionId: chosen.id,
        expectedHeadIds: incompleteHeads(conflict.headIds),
      );
      expect(stale, ConflictChoiceResult.stale);
      expect(await a.store.exportBackup(), backupBeforeChoice);
      expect(await a.history(datasetId), historyBeforeChoice);
      expect(await a.recoveries(), equals(recoveriesBeforeChoice));
      expect(
        (await a.session.readConfig())!.toJson(),
        equals(configBeforeChoice),
      );
      final afterStale = await a.session.inspectConflicts();
      expect(afterStale.status, ConflictInspectionStatus.ready);
      expect(
        afterStale.conflicts
            .singleWhere(
              (item) =>
                  item.entityType == 'task' && item.entityId == sharedA.id,
            )
            .headIds,
        unorderedEquals(originalHeadIds),
      );
      expect(remote.opened, opensBeforeChoice);
      expect(remote.puts, putsBeforeChoice);
      expect(remote.names, unorderedEquals(packsBeforeChoice.keys));
      _expectImmutablePacks(packsBeforeChoice, remote);

      final resolved = await a.session.chooseConflict(
        datasetId: conflict.datasetId,
        entityType: conflict.entityType,
        entityId: conflict.entityId,
        selectedRevisionId: chosen.id,
        expectedHeadIds: conflict.headIds,
      );
      expect(resolved, ConflictChoiceResult.resolved);
      expect(
        (await a.store.tasks())
            .singleWhere((task) => task.id == sharedA.id)
            .title,
        chosenTitle,
      );
      expect(await a.history(datasetId), isNot(historyBeforeChoice));
      final localInspection = await a.session.inspectConflicts();
      expect(localInspection.status, ConflictInspectionStatus.ready);
      expect(localInspection.conflicts, isEmpty);
      await _expectVariants(a, datasetId, left, right);
      expect(await b.store.exportBackup(), convergedB);
      final peerBeforeSync = await b.session.inspectConflicts();
      expect(peerBeforeSync.status, ConflictInspectionStatus.ready);
      expect(
        peerBeforeSync.conflicts
            .singleWhere(
              (item) =>
                  item.entityType == 'task' && item.entityId == sharedB.id,
            )
            .headIds,
        unorderedEquals(originalHeadIds),
      );
      expect(remote.opened, opensBeforeChoice);
      expect(remote.puts, putsBeforeChoice);
      expect(remote.names, unorderedEquals(packsBeforeChoice.keys));
      _expectImmutablePacks(packsBeforeChoice, remote);

      _expectSynced(await a.sync(), datasetId);
      expect(remote.puts, greaterThan(putsBeforeChoice));
      expect(remote.names.length, greaterThan(packsBeforeChoice.length));
      _expectImmutablePacks(packsBeforeChoice, remote);
      _expectSynced(await b.sync(), datasetId);
      for (final replica in [a, b]) {
        final task = (await replica.store.tasks()).singleWhere(
          (task) => task.id == sharedA.id,
        );
        expect(task.title, chosenTitle);
        expect(task.notes, 'Keep these notes');
        final reviewed = await replica.session.inspectConflicts();
        expect(reviewed.status, ConflictInspectionStatus.ready);
        expect(reviewed.conflicts, isEmpty);
        await _expectVariants(replica, datasetId, left, right);
        final retainedHistory = await replica.history(datasetId);
        for (final id in originalHeadIds) {
          expect(retainedHistory, contains(id));
        }
      }
      _expectImmutablePacks(packsBeforeChoice, remote);

      // Leave a valid but stale dataset on the remote. Neither replica may
      // silently republish over the loss of previously confirmed history.
      expect(remote.names.length, greaterThan(baseline.length));
      remote.retainOnly(baseline.keys.toSet());
      expect(remote.names, isNotEmpty);
      await _expectFailurePreservesLocal(
        a,
        remote,
        datasetId,
        SyncSessionStatus.rollback,
      );
      await _expectFailurePreservesLocal(
        b,
        remote,
        datasetId,
        SyncSessionStatus.rollback,
      );

      // Complete remote deletion must also fail without recreating a dataset.
      remote.retainOnly(<String>{});
      expect(remote.names, isEmpty);
      await _expectFailurePreservesLocal(
        a,
        remote,
        datasetId,
        SyncSessionStatus.missingDataset,
      );
      await _expectFailurePreservesLocal(
        b,
        remote,
        datasetId,
        SyncSessionStatus.missingDataset,
      );
      await _expectVariants(a, datasetId, left, right);
      await _expectVariants(b, datasetId, left, right);
      _expectPreserved(recoveryA, await a.recoveries());
      _expectPreserved(recoveryB, await b.recoveries());
      expect(remote.closed, remote.opened);
    });
  }
}

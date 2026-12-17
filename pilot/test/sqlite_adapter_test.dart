import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/data/task_store.dart';
import 'package:doto/sync/coordinator.dart';
import 'package:doto/sync/revisions.dart';
import 'package:doto/sync/sqlite_adapter.dart';

const dataset = '10000000-0000-4000-8000-000000000001';
const deviceA = '20000000-0000-4000-8000-000000000001';
const deviceB = '20000000-0000-4000-8000-000000000002';
const listId = '30000000-0000-4000-8000-000000000001';
const taskId = '40000000-0000-4000-8000-000000000001';

// Simulate a verified remote snapshot containing the supplied graph.
Future<void> _applyVerified(
  SqliteAdapter adapter,
  LocalBundle<RevisionGraph> local,
  RevisionGraph remote,
) async {
  expect(
    await adapter.apply(
      local.generation,
      remote,
      remote.revisions.keys.toSet(),
    ),
    isTrue,
  );
}

void main() {
  sqfliteFfiInit();
  late _Fixture a;
  late _Fixture b;

  setUp(() async {
    a = await _Fixture.open(deviceA);
    b = await _Fixture.open(deviceB);
  });

  tearDown(() async {
    await a.close();
    await b.close();
  });

  Future<void> seed() async {
    await a.db.insert('task_lists', {'id': listId, 'name': 'Work'});
    await a.db.insert('tasks', {
      'id': taskId,
      'title': 'Original',
      'notes': '',
      'completed': 0,
      'recurrence': 'none',
      'created_at': 1700000000000,
      'list_id': listId,
      'deleted': 0,
      'tags': jsonEncode(['second', 'first']),
    });
    final first = await a.adapter.load();
    final empty = await b.adapter.load();
    final union = first.graph.merge(empty.graph);
    await _applyVerified(a.adapter, first, union);
    await _applyVerified(b.adapter, empty, union);
  }

  test(
    'unchanged retries reuse revision IDs and round trips are stable',
    () async {
      await seed();
      await a.edit({'title': 'Changed'});
      final first = await a.adapter.load();
      final retry = await a.adapter.load();
      expect(retry.graph.exportCanonical(), first.graph.exportCanonical());
      expect(retry.generation, first.generation);
      expect(retry.confirmedIds, first.confirmedIds);
      final restarted = SqliteAdapter(
        store: a.store,
        datasetId: dataset,
        deviceId: deviceA,
        saveVerifiedRecovery: (_) async {},
      );
      expect(
        (await restarted.load()).graph.exportCanonical(),
        first.graph.exportCanonical(),
      );
      await _applyVerified(a.adapter, retry, retry.graph);
      expect(
        (await a.adapter.load()).graph.exportCanonical(),
        first.graph.exportCanonical(),
      );
      expect((await a.task())['tags'], ['second', 'first']);
    },
  );

  test(
    'applying remote confirmations preserves pending local revisions',
    () async {
      await seed();
      await a.edit({'title': 'Pending'});
      await b.edit({'title': 'Published'});
      final local = await a.adapter.load();
      final remote = await b.adapter.load();
      final merged = local.graph.merge(remote.graph);
      final confirmed = remote.graph.revisions.keys.toSet();
      final pending = local.graph.revisions.keys.toSet().difference(confirmed);
      expect(pending, hasLength(1));
      expect(
        await a.adapter.apply(local.generation, merged, confirmed),
        isTrue,
      );
      final reloaded = await a.adapter.load();
      expect(reloaded.confirmedIds, confirmed);
      expect(
        reloaded.graph.revisions.keys.toSet().difference(reloaded.confirmedIds),
        pending,
      );
      expect(reloaded.graph.exportCanonical(), merged.exportCanonical());
      expect((await a.store.captureSyncState()).confirmedIds, confirmed);
      await _applyVerified(a.adapter, reloaded, merged);
      expect(
        (await a.adapter.load()).confirmedIds,
        merged.revisions.keys.toSet(),
      );
    },
  );

  test(
    'concurrent edits survive merge and ordinary edits keep the other branch',
    () async {
      await seed();
      await a.edit({'title': 'Left'});
      await b.edit({'title': 'Right'});
      final left = await a.adapter.load();
      final right = await b.adapter.load();
      final merged = left.graph.merge(right.graph);
      expect(merged.heads('task', taskId), hasLength(2));
      await _applyVerified(a.adapter, left, merged);
      await _applyVerified(b.adapter, right, merged);
      expect(await a.task(), await b.task());
      final visible = merged.projection('task', taskId)!.provisional;
      await a.edit({'title': 'Another edit'});
      final edited = await a.adapter.load();
      final heads = edited.graph.heads('task', taskId);
      expect(heads, hasLength(2));
      expect(
        heads.singleWhere((h) => h.payload['title'] == 'Another edit').parents,
        [visible.id],
      );
      final other = merged
          .heads('task', taskId)
          .singleWhere((h) => h.id != visible.id);
      expect(heads.any((h) => h.id == other.id), isTrue);
    },
  );

  test('equal concurrent edits are joined by the next edit', () async {
    await seed();
    await a.edit({'title': 'Same'});
    await b.edit({'title': 'Same'});
    final local = await a.adapter.load();
    final merged = local.graph.merge((await b.adapter.load()).graph);
    await _applyVerified(a.adapter, local, merged);
    await a.edit({'title': 'Next'});
    final next = await a.adapter.load();
    expect(
      next.graph.heads('task', taskId).single.parents,
      merged.heads('task', taskId).map((h) => h.id).toList()..sort(),
    );
  });

  test(
    'rename and list deletion recover Inbox without task revisions',
    () async {
      await seed();
      final original = await a.adapter.load();
      await a.db.update(
        'task_lists',
        {'name': 'Renamed'},
        where: 'id = ?',
        whereArgs: [listId],
      );
      final renamed = await a.adapter.load();
      final receiver = await b.adapter.load();
      await _applyVerified(a.adapter, renamed, renamed.graph);
      await _applyVerified(b.adapter, receiver, renamed.graph);
      expect((await b.backup())['lists'].single['name'], 'Renamed');
      await a.db.transaction((txn) async {
        await txn.update(
          'tasks',
          {'list_id': null},
          where: 'list_id = ?',
          whereArgs: [listId],
        );
        await txn.delete('task_lists', where: 'id = ?', whereArgs: [listId]);
      });
      final deleted = await a.adapter.load();
      expect(deleted.graph.heads('list', listId).single.deleted, isTrue);
      expect(
        deleted.graph.heads('task', taskId).single.id,
        original.graph.heads('task', taskId).single.id,
      );
      await _applyVerified(b.adapter, await b.adapter.load(), deleted.graph);
      expect((await b.backup())['lists'], isEmpty);
      expect((await b.task())['list_id'], isNull);
      expect(
        (await b.adapter.load()).graph.exportCanonical(),
        deleted.graph.exportCanonical(),
      );
    },
  );

  test('trash retains the complete task and can be restored', () async {
    await seed();
    final before = await a.task();
    await a.edit({'deleted': 1});
    final deleted = await a.adapter.load();
    expect(deleted.graph.heads('task', taskId).single.deleted, isTrue);
    await _applyVerified(b.adapter, await b.adapter.load(), deleted.graph);
    expect(await b.task(), {...before, 'deleted': 1});
    await b.edit({'deleted': 0});
    final restored = await b.adapter.load();
    expect(restored.graph.heads('task', taskId).single.deleted, isFalse);
    expect(restored.graph.heads('task', taskId).single.parents, [
      deleted.graph.heads('task', taskId).single.id,
    ]);
  });

  test('stale Apply cannot overwrite an intervening local edit', () async {
    await seed();
    final stale = await a.adapter.load();
    await a.edit({'title': 'Keep me'});
    final before = await a.store.captureSyncState();
    expect(
      await a.adapter.apply(stale.generation, stale.graph, stale.confirmedIds),
      isFalse,
    );
    final after = await a.store.captureSyncState();
    expect(after.backup, before.backup);
    expect(after.history, before.history);
    expect(after.generation, before.generation);
    expect(after.confirmedIds, before.confirmedIds);
    expect((await a.task())['title'], 'Keep me');
    final fresh = await a.adapter.load();
    expect(
      fresh.graph.projection('task', taskId)!.provisional.payload['title'],
      'Keep me',
    );
  });

  test('wrong generation returns false without recovery or mutation', () async {
    await seed();
    final local = await a.adapter.load();
    final before = await a.store.captureSyncState();
    final count = a.recoveries.length;
    expect(
      await a.adapter.apply(
        local.generation + 1,
        local.graph,
        local.confirmedIds,
      ),
      isFalse,
    );
    final after = await a.store.captureSyncState();
    expect(after.backup, before.backup);
    expect(after.history, before.history);
    expect(after.generation, before.generation);
    expect(after.confirmedIds, before.confirmedIds);
    expect(a.recoveries, hasLength(count));
  });

  test('failed recovery leaves SQLite and retry identities intact', () async {
    await seed();
    await b.edit({'title': 'Remote'});
    final local = await a.adapter.load();
    final union = local.graph.merge((await b.adapter.load()).graph);
    final before = await a.store.captureSyncState();
    a.failRecovery = true;
    await expectLater(
      a.adapter.apply(local.generation, union, union.revisions.keys.toSet()),
      throwsA(isA<StateError>()),
    );
    final after = await a.store.captureSyncState();
    expect(after.backup, before.backup);
    expect(after.history, before.history);
    expect(after.generation, before.generation);
    final retry = await a.adapter.load();
    expect(retry.graph.exportCanonical(), local.graph.exportCanonical());
    a.failRecovery = false;
    await _applyVerified(a.adapter, retry, union);
    expect(a.recoveries.last, before.backup);
    expect((await a.task())['title'], 'Remote');
  });

  test('omitted local lineage is rejected before recovery', () async {
    await seed();
    final older = await b.adapter.load();
    await a.edit({'title': 'Unpublished'});
    final local = await a.adapter.load();
    final before = await a.store.captureSyncState();
    final count = a.recoveries.length;
    await expectLater(
      a.adapter.apply(local.generation, older.graph, older.confirmedIds),
      throwsFormatException,
    );
    expect(a.recoveries, hasLength(count));
    expect((await a.store.captureSyncState()).backup, before.backup);
  });
}

final class _Fixture {
  final Database db;
  final TaskStore store;
  final Directory directory;
  final List<String> recoveries = [];
  bool failRecovery = false;
  late final SqliteAdapter adapter;

  _Fixture(this.db, this.store, this.directory, String device) {
    adapter = SqliteAdapter(
      store: store,
      datasetId: dataset,
      deviceId: device,
      saveVerifiedRecovery: (backup) async {
        if (failRecovery) throw StateError('Recovery unavailable');
        final decoded = jsonDecode(backup);
        expect(decoded['magic'], 'doto-backup');
        recoveries.add(backup);
      },
    );
  }

  static Future<_Fixture> open(String device) async {
    final dir = await Directory.systemTemp.createTemp('doto_actual_store_');
    final path = '${dir.path}${Platform.pathSeparator}tasks.sqlite';
    final store = await TaskStore.open(databaseFactoryFfi, path);
    final db = await databaseFactoryFfi.openDatabase(path);
    return _Fixture(db, store, dir, device);
  }

  Future<void> close() async {
    await store.close();
    for (final entry in await directory.list(followLinks: false).toList()) {
      if (entry is File) await entry.delete();
    }
    await directory.delete();
  }

  Future<void> edit(Map<String, Object?> values) async {
    expect(
      await db.update('tasks', values, where: 'id = ?', whereArgs: [taskId]),
      1,
    );
  }

  Future<Map<String, dynamic>> backup() async =>
      jsonDecode((await store.captureSyncState()).backup)
          as Map<String, dynamic>;

  Future<Map<String, dynamic>> task() async =>
      (await backup())['tasks'].single as Map<String, dynamic>;
}

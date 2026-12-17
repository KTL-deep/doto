import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/data/task_store.dart';

void main() {
  sqfliteFfiInit();
  late Database db;
  late TaskStore store;

  setUp(() async {
    store = await TaskStore.open(databaseFactoryFfi, inMemoryDatabasePath);
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.insert('task_lists', <String, Object?>{
      'id': 'work',
      'name': 'Work',
    });
  });

  tearDown(() async {
    await store.close();
  });
  Future<void> seed(
    String id, {
    bool deleted = false,
    bool completed = false,
    String recurrence = 'none',
    String? listId,
    int? priority,
  }) async {
    await db.insert('tasks', <String, Object?>{
      'id': id,
      'title': 'Task $id',
      'notes': '',
      'tags': '[]',
      'deleted': deleted ? 1 : 0,
      'completed': completed ? 1 : 0,
      'recurrence': recurrence,
      'due_date': recurrence == 'none' ? null : '2024-01-31',
      'list_id': listId,
      'priority': priority,
      'created_at': 1706659200000,
    });
  }

  Future<Map<String, Object?>> task(String id) async {
    final rows = await db.query(
      'tasks',
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    return rows.single;
  }

  Future<List<Map<String, Object?>>> successors(String id) {
    return db.query(
      'tasks',
      where: 'predecessor_id = ?',
      whereArgs: <Object?>[id],
    );
  }

  test(
    'concurrent duplicate completion creates exactly one successor',
    () async {
      await seed('a', recurrence: 'monthly');
      final counts = await Future.wait<int>(<Future<int>>[
        store.applyBulk(<String>['a', 'a'], TaskBulkAction.complete),
        store.applyBulk(<String>['a'], TaskBulkAction.complete),
      ]);
      expect(counts, unorderedEquals(<int>[1, 0]));
      expect((await task('a'))['completed'], 1);
      final next = await successors('a');
      expect(next, hasLength(1));
      expect(next.single['due_date'], '2024-02-29');
      expect(next.single['monthly_day'], 31);
      expect(await store.applyBulk(['a'], TaskBulkAction.reopen), 1);
      expect(await store.applyBulk(['a'], TaskBulkAction.complete), 1);
      expect(await successors('a'), hasLength(1));
    },
  );

  test('missing ID leaves tasks and recurrence unchanged', () async {
    await seed('a', recurrence: 'daily');
    final before = await task('a');
    await expectLater(
      store.applyBulk(['a', 'missing'], TaskBulkAction.complete),
      throwsStateError,
    );
    expect(await task('a'), before);
    expect(await successors('a'), isEmpty);
  });

  test('missing destination leaves the entire selection unchanged', () async {
    await seed('a', listId: 'work');
    await seed('b');
    await expectLater(
      store.applyBulk(['a', 'b'], TaskBulkAction.moveToList, listId: 'missing'),
      throwsStateError,
    );
    expect((await task('a'))['list_id'], 'work');
    expect((await task('b'))['list_id'], isNull);
  });

  test('move to inbox and clear priority preserve unrelated fields', () async {
    await seed('a', listId: 'work', priority: 2);
    await seed('b');
    expect(
      await store.applyBulk(['a', 'b', 'a'], TaskBulkAction.moveToList),
      1,
    );
    expect((await task('a'))['list_id'], isNull);
    expect((await task('a'))['priority'], 2);
    expect(await store.applyBulk(['a', 'b'], TaskBulkAction.setPriority), 1);
    expect((await task('a'))['priority'], isNull);
    expect(await store.applyBulk(['a'], TaskBulkAction.setPriority), 0);
    expect(
      await store.applyBulk(
        ['a', 'b'],
        TaskBulkAction.moveToList,
        listId: 'work',
      ),
      2,
    );
    expect(
      await store.applyBulk(
        ['a', 'b'],
        TaskBulkAction.setPriority,
        priority: 1,
      ),
      2,
    );
    for (final id in ['a', 'b']) {
      expect((await task(id))['list_id'], 'work');
      expect((await task(id))['priority'], 1);
    }
  });

  test('mixed trash selection rejects every action except restore', () async {
    await seed('a', recurrence: 'daily');
    await seed('b', deleted: true, completed: true);
    final beforeA = await task('a');
    final beforeB = await task('b');
    for (final action in TaskBulkAction.values) {
      if (action == TaskBulkAction.restore) continue;
      await expectLater(store.applyBulk(['a', 'b'], action), throwsStateError);
      expect(await task('a'), beforeA);
      expect(await task('b'), beforeB);
      expect(await successors('a'), isEmpty);
    }
    expect(await store.applyBulk(['a', 'b', 'b'], TaskBulkAction.restore), 1);
    expect((await task('b'))['deleted'], 0);
    expect((await task('b'))['completed'], 1);
    expect(await store.applyBulk(['a', 'b'], TaskBulkAction.trash), 2);
    expect((await task('a'))['deleted'], 1);
    expect((await task('b'))['deleted'], 1);
  });

  test(
    'empty selection is a no-op and limit applies to distinct IDs',
    () async {
      expect(
        await store.applyBulk([], TaskBulkAction.moveToList, listId: 'missing'),
        0,
      );
      await seed('a');
      expect(
        await store.applyBulk(
          List<String>.filled(513, 'a'),
          TaskBulkAction.complete,
        ),
        1,
      );
      await expectLater(
        store.applyBulk(
          List<String>.generate(513, (i) => '$i'),
          TaskBulkAction.complete,
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'a late SQLite failure rolls back earlier updates and successors',
    () async {
      await seed('a', recurrence: 'daily');
      await seed('b');
      await db.execute('''
      CREATE TRIGGER reject_b BEFORE UPDATE ON tasks
      WHEN OLD.id = 'b'
      BEGIN
        SELECT RAISE(ABORT, 'forced failure');
      END
    ''');
      await expectLater(
        store.applyBulk(['a', 'b'], TaskBulkAction.complete),
        throwsA(isA<DatabaseException>()),
      );
      expect((await task('a'))['completed'], 0);
      expect((await task('b'))['completed'], 0);
      expect(await successors('a'), isEmpty);
    },
  );
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/data/task_store.dart';
import 'package:doto/domain/tasks.dart';

void main() {
  late Directory directory;
  late TaskStore store;
  late String path;

  setUpAll(sqfliteFfiInit);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('doto_metadata_');
    path = '${directory.path}/tasks.db';
    store = await TaskStore.open(databaseFactoryFfi, path);
  });

  tearDown(() async {
    await store.close();
    for (final entry in await directory.list(followLinks: false).toList()) {
      if (entry is File) await entry.delete();
    }
    await directory.delete();
  });

  Future<Map<String, dynamic>> snapshot() async =>
      jsonDecode(await store.exportBackup()) as Map<String, dynamic>;

  Map<String, dynamic> firstTask(Map<String, dynamic> backup) =>
      (backup['tasks'] as List<dynamic>).first as Map<String, dynamic>;

  Map<String, dynamic> legacy(Map<String, dynamic> backup) {
    backup['version'] = 1;
    for (final row in backup['tasks'] as List<dynamic>) {
      (row as Map<String, dynamic>)
        ..remove('subtasks')
        ..remove('board_stage')
        ..remove('matrix_quadrant');
    }
    return backup;
  }

  test('immutable checklist, copyWith and SQLite roundtrip', () async {
    final items = <Subtask>[
      const Subtask(id: 'a', title: 'Prepare', done: true),
      const Subtask(id: 'b', title: 'Review'),
    ];
    final task = await store.createTask(
      title: 'Release',
      subtasks: items,
      boardStage: 'doing',
      matrixQuadrant: 'urgentImportant',
    );
    items.clear();
    expect(task.subtasks, hasLength(2));
    expect(() => task.subtasks.clear(), throwsUnsupportedError);
    expect(task.copyWith().matrixQuadrant, 'urgentImportant');
    expect(task.copyWith(completed: true).effectiveBoardStage, 'done');
    expect(task.boardStage, 'doing');

    await store.close();
    store = await TaskStore.open(databaseFactoryFfi, path);
    final loaded = (await store.tasks()).single;
    expect(loaded.boardStage, 'doing');
    expect(loaded.matrixQuadrant, 'urgentImportant');
    expect(loaded.subtasks.map((s) => s.id), ['a', 'b']);
    expect(loaded.subtasks.map((s) => s.done), [true, false]);
    await store.saveTask(
      loaded.copyWith(
        subtasks: [loaded.subtasks.first.copyWith(done: false)],
        matrixQuadrant: null,
        boardStage: 'todo',
      ),
    );
    final changed = (await store.tasks()).single;
    expect(changed.matrixQuadrant, isNull);
    expect(changed.boardStage, 'todo');
    expect(changed.subtasks.single.title, 'Prepare');
    expect(changed.subtasks.single.done, isFalse);
    await store.saveTask(changed.copyWith(subtasks: const []));
    expect((await store.tasks()).single.subtasks, isEmpty);
  });

  test(
    'v2 backup retains metadata and v1 imports exact legacy records',
    () async {
      await store.createTask(
        title: 'Plan',
        priority: 2,
        tags: const ['home'],
        boardStage: 'doing',
        matrixQuadrant: 'important',
        subtasks: const [Subtask(id: 'a', title: 'Read', done: true)],
      );
      final original = await snapshot();
      expect(original['version'], 2);
      expect(firstTask(original)['subtasks'], [
        {'id': 'a', 'title': 'Read', 'done': true},
      ]);
      await store.createTask(title: 'Discard');
      await store.restoreBackup(jsonEncode(original), apply: true);
      expect(await snapshot(), original);

      final old = legacy(await snapshot());
      final preview = await store.restoreBackup(jsonEncode(old), apply: false);
      expect(preview.tasks, 1);
      expect(await snapshot(), original);
      await store.restoreBackup(jsonEncode(old), apply: true);
      final migrated = (await store.tasks()).single;
      expect(migrated.subtasks, isEmpty);
      expect(migrated.boardStage, 'todo');
      expect(migrated.matrixQuadrant, isNull);
      expect(migrated.tags, ['home']);
      expect(migrated.priority, 2);
      final exported = await snapshot();
      expect(exported['version'], 2);
      expect(firstTask(exported), {
        ...firstTask(old),
        'subtasks': [],
        'board_stage': 'todo',
        'matrix_quadrant': null,
      });
    },
  );

  test(
    'rejects mixed versions, malformed metadata and duplicate keys',
    () async {
      await store.createTask(
        title: 'Keep',
        subtasks: const [Subtask(id: 'a', title: 'Read')],
      );
      final before = await store.exportBackup();
      Future<void> reject(String input) async {
        await expectLater(
          store.restoreBackup(input, apply: true),
          throwsFormatException,
        );
        expect(await store.exportBackup(), before);
      }

      final mixed = await snapshot();
      mixed['version'] = 1;
      await reject(jsonEncode(mixed));
      final missing = await snapshot();
      firstTask(missing).remove('matrix_quadrant');
      await reject(jsonEncode(missing));
      final old = legacy(await snapshot());
      firstTask(old).remove('notes');
      await reject(jsonEncode(old));
      final future = await snapshot();
      future['version'] = 3;
      await reject(jsonEncode(future));
      for (final fields in <Map<String, Object?>>[
        {'board_stage': 'done'},
        {'board_stage': null},
        {'matrix_quadrant': 'unknown'},
        {'matrix_quadrant': 1},
        {'subtasks': null},
        {'subtasks': '[]'},
        {
          'subtasks': [
            {'id': 'a', 'title': 'Read', 'done': 1},
          ],
        },
        {
          'subtasks': [
            {'id': 'a', 'title': ' ', 'done': false},
          ],
        },
        {
          'subtasks': [
            {'id': 'a', 'title': 'Read', 'done': false, 'x': 1},
          ],
        },
        {
          'subtasks': [
            {'id': 'a', 'title': 'Read', 'done': false},
            {'id': 'a', 'title': 'Write', 'done': true},
          ],
        },
      ]) {
        final invalid = await snapshot();
        firstTask(invalid).addAll(fields);
        await reject(jsonEncode(invalid));
      }
      final duplicate = before.replaceFirst(
        '"done":false',
        '"done":true,"done":false',
      );
      expect(duplicate, isNot(before));
      await reject(duplicate);
    },
  );

  test('invalid metadata cannot be created or saved', () async {
    await expectLater(
      store.createTask(title: 'Bad', boardStage: 'done'),
      throwsArgumentError,
    );
    await expectLater(
      store.createTask(title: 'Bad', matrixQuadrant: 'other'),
      throwsArgumentError,
    );
    final task = await store.createTask(title: 'Keep');
    await expectLater(
      store.saveTask(
        task.copyWith(
          subtasks: const [
            Subtask(id: 'a', title: 'One'),
            Subtask(id: 'a', title: 'Two'),
          ],
        ),
      ),
      throwsArgumentError,
    );
    expect((await store.tasks()).single.subtasks, isEmpty);
  });

  test(
    'duration survives restart, recurrence, mixed v3 and v2 restore',
    () async {
      final task = await store.createTask(
        title: 'Night',
        dueDate: '2028-02-29',
        dueMinutes: 1410,
        recurrence: 'daily',
      );
      final old = await store.exportBackup();
      await store.saveTask(task.copyWith(durationMinutes: 90));
      await store.close();
      store = await TaskStore.open(databaseFactoryFfi, path);
      final saved = (await store.tasks()).single;
      expect(saved.durationMinutes, 90);
      await store.saveTask(saved.copyWith(completed: true));
      expect((await store.tasks()).map((t) => t.durationMinutes), [90, 90]);
      await store.createTask(title: 'No duration');
      final mixed = await store.exportBackup();
      expect(jsonDecode(mixed)['version'], 3);
      await store.restoreBackup(old, apply: true);
      expect((await store.tasks()).single.durationMinutes, isNull);
      await store.restoreBackup(mixed, apply: true);
      expect((await store.tasks()).map((t) => t.durationMinutes), [
        90,
        90,
        null,
      ]);
      final bad = jsonDecode(mixed);
      bad['tasks'][0]['duration_minutes'] = 1440;
      await expectLater(
        store.restoreBackup(jsonEncode(bad), apply: true),
        throwsFormatException,
      );
      expect(await store.exportBackup(), mixed);
      await expectLater(
        store.saveTask(saved.copyWith(durationMinutes: 0)),
        throwsRangeError,
      );
    },
  );
  for (final version in [1, 2, 3]) {
    test('SQLite v$version upgrades in place without losing rows', () async {
      final oldPath = '${directory.path}/old$version.db';
      final db = await databaseFactoryFfi.openDatabase(oldPath);
      try {
        final current = await databaseFactoryFfi.openDatabase(path);
        final schema = await current.rawQuery(
          "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' ORDER BY CASE type WHEN 'table' THEN 0 WHEN 'index' THEN 1 ELSE 2 END",
        );
        for (final item in schema) {
          final name = item['name'] as String;
          if (version == 1 &&
              !const {
                'tasks',
                'task_lists',
                'tasks_list_idx',
                'tasks_created_idx',
              }.contains(name)) {
            continue;
          }
          if (name == 'tasks') {
            await db.execute('''
              CREATE TABLE tasks (
                id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL,
                notes TEXT NOT NULL, due_date TEXT, due_minutes INTEGER,
                priority INTEGER, tags TEXT NOT NULL,
                list_id TEXT REFERENCES task_lists(id) ON DELETE SET NULL,
                recurrence TEXT NOT NULL, completed INTEGER NOT NULL,
                deleted INTEGER NOT NULL, occurrence_root TEXT REFERENCES tasks(id),
                predecessor_id TEXT UNIQUE REFERENCES tasks(id),
                monthly_day INTEGER, created_at INTEGER NOT NULL
              )
            ''');
          } else {
            await db.execute(item['sql'] as String);
          }
        }
        if (version == 3) {
          await db.execute(
            "ALTER TABLE tasks ADD COLUMN subtasks TEXT NOT NULL DEFAULT '[]'",
          );
          await db.execute(
            "ALTER TABLE tasks ADD COLUMN board_stage TEXT NOT NULL DEFAULT 'todo'",
          );
          await db.execute('ALTER TABLE tasks ADD COLUMN matrix_quadrant TEXT');
        }
        await db.insert('task_lists', {'id': 'list', 'name': 'Work'});
        await db.insert('tasks', {
          'id': 'legacy',
          'title': 'Keep',
          'notes': 'Original',
          'tags': '["work"]',
          'priority': 3,
          'list_id': 'list',
          'recurrence': 'none',
          'completed': 0,
          'deleted': 0,
          'created_at': 7,
        });
        await db.setVersion(version);
      } finally {
        await db.close();
      }
      final upgraded = await TaskStore.open(databaseFactoryFfi, oldPath);
      try {
        final task = (await upgraded.tasks()).single;
        expect(task.id, 'legacy');
        expect(task.notes, 'Original');
        expect(task.tags, ['work']);
        expect(task.priority, 3);
        expect(task.listId, 'list');
        expect(task.createdAt, 7);
        expect(task.subtasks, isEmpty);
        expect(task.boardStage, 'todo');
        expect(task.matrixQuadrant, isNull);
        expect((await upgraded.lists()).single.name, 'Work');
        await upgraded.captureSyncState();
        expect(task.durationMinutes, isNull);
        await upgraded.saveTask(
          task.copyWith(boardStage: 'doing', durationMinutes: 45),
        );
        expect((await upgraded.tasks()).single.durationMinutes, 45);
        expect((await upgraded.tasks()).single.boardStage, 'doing');
      } finally {
        await upgraded.close();
      }
    });
  }

  test('independent stores produce identical recurring successors', () async {
    final parent = await store.createTask(
      title: 'Monthly',
      dueDate: '2024-01-31',
      recurrence: 'monthly',
      priority: 1,
      tags: const ['work'],
      boardStage: 'doing',
      matrixQuadrant: 'urgent',
      subtasks: const [
        Subtask(id: 'a', title: 'Read', done: true),
        Subtask(id: 'b', title: 'Write'),
      ],
    );
    final seed = await store.exportBackup();
    final other = await TaskStore.open(
      databaseFactoryFfi,
      '${directory.path}/other.db',
    );
    try {
      await other.restoreBackup(seed, apply: true);
      await store.setCompleted(parent.id, true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await other.setCompleted(parent.id, true);
      final first = (await store.tasks()).singleWhere((t) => t.id != parent.id);
      final second = (await other.tasks()).singleWhere(
        (t) => t.id != parent.id,
      );
      expect({first.id, second.id}, hasLength(1));
      expect(
        first.id,
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
      expect(first.createdAt, parent.createdAt);
      expect(second.createdAt, first.createdAt);
      expect(first.dueDate, '2024-02-29');
      expect(first.occurrenceRoot, parent.id);
      expect(first.boardStage, 'todo');
      expect(first.matrixQuadrant, 'urgent');
      expect(first.priority, 1);
      expect(first.tags, ['work']);
      expect(first.subtasks.map((s) => s.title), ['Read', 'Write']);
      expect(first.subtasks.map((s) => s.done), [false, false]);
      expect(jsonDecode(await other.exportBackup()), await snapshot());
      await store.setCompleted(parent.id, false);
      await store.setCompleted(parent.id, true);
      expect(await store.tasks(), hasLength(2));
      await store.setCompleted(first.id, true);
      await other.setCompleted(second.id, true);
      expect(jsonDecode(await other.exportBackup()), await snapshot());
      expect((await store.tasks()).last.dueDate, '2024-03-31');
    } finally {
      await other.close();
    }
  });

  test('legacy random successor identity survives recompletion', () async {
    final parent = await store.createTask(
      title: 'Repeat',
      dueDate: '2025-01-01',
      recurrence: 'daily',
    );
    await store.setCompleted(parent.id, true);
    final old = legacy(await snapshot());
    final rows = old['tasks'] as List<dynamic>;
    (rows.last as Map<String, dynamic>)['id'] = 'old-random-occurrence';
    await store.restoreBackup(jsonEncode(old), apply: true);
    await store.setCompleted(parent.id, false);
    await store.setCompleted(parent.id, true);
    expect((await store.tasks()).map((t) => t.id), [
      parent.id,
      'old-random-occurrence',
    ]);
  });
}

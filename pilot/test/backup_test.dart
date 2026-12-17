import 'dart:convert';
import 'dart:io';

import 'package:doto/data/task_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// Keep the actual in-memory connection available for failure-injection tests.
class _CapturingFactory implements DatabaseFactory {
  late Database database;

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    database = await databaseFactoryFfi.openDatabase(path, options: options);
    return database;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _decode(String input) =>
    jsonDecode(input) as Map<String, dynamic>;

List<dynamic> _tasks(Map<String, dynamic> data) =>
    data['tasks'] as List<dynamic>;

List<dynamic> _lists(Map<String, dynamic> data) =>
    data['lists'] as List<dynamic>;

Map<String, dynamic> _task(Map<String, dynamic> data, [int index = 0]) =>
    _tasks(data)[index] as Map<String, dynamic>;

Map<String, dynamic> _list(Map<String, dynamic> data, [int index = 0]) =>
    _lists(data)[index] as Map<String, dynamic>;

Future<void> _seed(TaskStore store) async {
  await store.addList('Personal');
  await store.addList('Work');
  final lists = await store.lists();
  final first = await store.createTask(
    title: 'Monthly review',
    notes: 'Line one\nLine two: "quoted", [details] \\ end',
    dueDate: '2024-01-31',
    dueMinutes: 1439,
    priority: 3,
    tags: const <String>['review', 'Работа', '🌙'],
    listId: lists.first.id,
    recurrence: 'monthly',
  );
  await store.setCompleted(first.id, true);
  final trash = await store.createTask(
    title: 'Archived task',
    listId: lists.last.id,
  );
  await store.setCompleted(trash.id, true);
  await store.setDeleted(trash.id, true);
  await store.createTask(title: 'Inbox');
}

void main() {
  sqfliteFfiInit();

  late TaskStore store;
  late _CapturingFactory factory;

  setUp(() async {
    factory = _CapturingFactory();
    store = await TaskStore.open(factory, inMemoryDatabasePath);
  });

  tearDown(() async {
    await store.close();
  });

  test(
    'preview reports incoming counts without altering populated data',
    () async {
      await _seed(store);
      final incoming = await store.exportBackup();
      await store.addList('Existing only');
      await store.createTask(title: 'Keep until confirmed');
      final before = await store.exportBackup();

      final preview = await store.restoreBackup(incoming, apply: false);

      expect(preview.tasks, 4);
      expect(preview.lists, 2);
      expect(await store.exportBackup(), before);
      expect((await store.tasks()).length, 5);
      expect((await store.lists()).length, 3);
    },
  );

  test(
    'replacement round-trips every field, trash and monthly lineage',
    () async {
      await _seed(store);
      final snapshot = await store.exportBackup();
      final data = _decode(snapshot);
      expect(data['magic'], 'doto-backup');
      expect(data['version'], 1);
      final january = _task(data);
      final february = _task(data, 1);
      expect(january['completed'], 1);
      expect(february['due_date'], '2024-02-29');
      expect(february['monthly_day'], 31);
      expect(february['occurrence_root'], january['id']);
      expect(february['predecessor_id'], january['id']);
      expect(_task(data, 2)['deleted'], 1);
      expect(_task(data, 2)['completed'], 1);

      await store.removeList(_list(data)['id'] as String);
      await store.addList('Must disappear');
      await store.createTask(title: 'Must disappear');
      final result = await store.restoreBackup(snapshot, apply: true);
      expect(result.tasks, 4);
      expect(result.lists, 2);
      expect(await store.exportBackup(), snapshot);

      final restored = await store.tasks();
      final root = restored.singleWhere((task) => task.id == january['id']);
      expect(root.completed, isTrue);
      expect(root.createdAt, january['created_at']);
      expect(root.notes, january['notes']);
      expect(root.priority, 3);
      expect(root.dueMinutes, 1439);
      expect(root.tags, <String>['review', 'Работа', '🌙']);
      expect(root.listId, _list(data)['id']);
      final trash = restored.singleWhere((task) => task.deleted);
      expect(trash.completed, isTrue);
      expect(trash.listId, _list(data, 1)['id']);
      expect(
        restored.singleWhere((task) => task.title == 'Inbox').listId,
        isNull,
      );

      // A restored predecessor must still suppress duplicate successors.
      await store.setCompleted(root.id, false);
      await store.setCompleted(root.id, true);
      expect((await store.tasks()).length, 4);
      await store.setCompleted(february['id'] as String, true);
      final next = _decode(await store.exportBackup());
      final march = _task(next, 4);
      expect(march['due_date'], '2024-03-31');
      expect(march['monthly_day'], 31);
      expect(march['occurrence_root'], january['id']);
      expect(march['predecessor_id'], february['id']);
      expect(march['list_id'], _list(data)['id']);
    },
  );

  test(
    'restores into another empty database with original identifiers',
    () async {
      await _seed(store);
      final original = await store.exportBackup();
      final temporary = await Directory.systemTemp.createTemp(
        'doto_backup_target_',
      );
      try {
        final destination = await TaskStore.open(
          databaseFactoryFfi,
          '${temporary.path}${Platform.pathSeparator}destination.sqlite',
        );
        try {
          expect(await destination.tasks(), isEmpty);
          await destination.restoreBackup(original, apply: true);
          expect(await destination.exportBackup(), original);
        } finally {
          await destination.close();
        }
      } finally {
        for (final entry in await temporary.list(followLinks: false).toList()) {
          if (entry is File) await entry.delete();
        }
        await temporary.delete();
      }
    },
  );

  test(
    'accepts forward references and preserves list deletion behavior',
    () async {
      await _seed(store);
      final data = _decode(await store.exportBackup());
      data['tasks'] = _tasks(data).reversed.toList();
      final input = jsonEncode(data);
      await store.restoreBackup(input, apply: true);
      expect(_decode(await store.exportBackup()), data);
      final personal = _list(data)['id'] as String;
      final work = _list(data, 1)['id'] as String;
      await store.removeList(personal);
      final tasks = await store.tasks();
      expect(
        tasks
            .where((task) => task.title == 'Monthly review')
            .map((t) => t.listId),
        <String?>[null, null],
      );
      expect(tasks.singleWhere((task) => task.deleted).listId, work);
      expect((await store.lists()).single.id, work);
      expect(
        await factory.database.rawQuery('PRAGMA foreign_key_check'),
        isEmpty,
      );
    },
  );

  test('empty snapshot clears populated data only on explicit apply', () async {
    final empty = await store.exportBackup();
    await _seed(store);
    final before = await store.exportBackup();
    final preview = await store.restoreBackup(empty, apply: false);
    expect(preview.tasks, 0);
    expect(preview.lists, 0);
    expect(await store.exportBackup(), before);
    await store.restoreBackup(empty, apply: true);
    expect(await store.tasks(), isEmpty);
    expect(await store.lists(), isEmpty);
    expect(await store.exportBackup(), empty);
  });

  test('both modes reject malformed headers and JSON without writes', () async {
    await _seed(store);
    final before = await store.exportBackup();
    final badInputs = <String>[
      '',
      '{',
      'null',
      '[]',
      '{}',
      '{"version":1,${before.substring(1)}',
      '$before trailing',
      '[[[[[0]]]]]',
      jsonEncode(_decode(before)..['magic'] = 'another-application'),
      jsonEncode(_decode(before)..['version'] = 2),
      jsonEncode(_decode(before)..['version'] = 1.0),
      jsonEncode(_decode(before)..['version'] = '1'),
      jsonEncode(_decode(before)..remove('lists')),
      jsonEncode(_decode(before)..['extra'] = null),
      jsonEncode(_decode(before)..['tasks'] = <String, Object?>{}),
      jsonEncode(_decode(before)..['lists'] = null),
      jsonEncode(_decode(before)..['tasks'] = <Object?>[null]),
    ];
    for (final input in badInputs) {
      for (final apply in <bool>[false, true]) {
        await expectLater(
          store.restoreBackup(input, apply: apply),
          throwsA(isA<FormatException>()),
        );
      }
    }
    expect(await store.exportBackup(), before);
  });

  test(
    'both modes validate exact row shapes, types and scalar ranges',
    () async {
      await _seed(store);
      final before = await store.exportBackup();
      final mutations = <String, void Function(Map<String, dynamic>)>{
        'missing nullable field': (data) => _task(data).remove('priority'),
        'extra task field': (data) => _task(data)['unexpected'] = 1,
        'missing list name': (data) => _list(data).remove('name'),
        'extra list field': (data) => _list(data)['other'] = null,
        'blank list': (data) => _list(data)['name'] = '  \t',
        'blank title': (data) => _task(data)['title'] = '\n ',
        'non-string notes': (data) => _task(data)['notes'] = 7,
        'empty ID': (data) => _task(data)['id'] = '',
        'invalid list ID': (data) => _list(data)['id'] = false,
        'invalid date': (data) => _task(data)['due_date'] = '2023-02-29',
        'invalid month': (data) => _task(data)['due_date'] = '2024-13-01',
        'year zero': (data) => _task(data)['due_date'] = '0000-01-01',
        'date format': (data) => _task(data)['due_date'] = '2024-1-01',
        'minutes high': (data) => _task(data)['due_minutes'] = 1440,
        'minutes negative': (data) => _task(data)['due_minutes'] = -1,
        'minutes double': (data) => _task(data)['due_minutes'] = 10.0,
        'priority low': (data) => _task(data)['priority'] = 0,
        'priority high': (data) => _task(data)['priority'] = 4,
        'unknown recurrence': (data) => _task(data)['recurrence'] = 'yearly',
        'boolean completion': (data) => _task(data)['completed'] = true,
        'invalid trash': (data) => _task(data)['deleted'] = 2,
        'invalid timestamp': (data) => _task(data)['created_at'] = -1,
        'double timestamp': (data) => _task(data)['created_at'] = 1.5,
        'timestamp overflow': (data) =>
            _task(data)['created_at'] = 8640000000000001,
        'tags string': (data) => _task(data)['tags'] = '[]',
        'invalid tag': (data) => _task(data)['tags'] = <Object?>['tag', 1],
        'anchor zero': (data) => _task(data, 1)['monthly_day'] = 0,
        'anchor high': (data) => _task(data, 1)['monthly_day'] = 32,
        'anchor mismatch': (data) => _task(data, 1)['monthly_day'] = 12,
        'anchor without recurrence': (data) =>
            _task(data, 1)['recurrence'] = 'none',
        'anchor without date': (data) => _task(data, 1)['due_date'] = null,
        'embedded null': (data) => _task(data)['title'] = 'a\u0000b',
      };
      for (final mutation in mutations.entries) {
        final data = _decode(before);
        mutation.value(data);
        final input = jsonEncode(data);
        for (final apply in <bool>[false, true]) {
          await expectLater(
            store.restoreBackup(input, apply: apply),
            throwsA(isA<FormatException>()),
            reason: '${mutation.key}, apply=$apply',
          );
        }
      }
      expect(await store.exportBackup(), before);
    },
  );

  test(
    'rejects duplicate IDs, broken dependencies, forks and cycles',
    () async {
      await _seed(store);
      final before = await store.exportBackup();
      final mutations = <String, void Function(Map<String, dynamic>)>{
        'duplicate task': (data) => _tasks(data).add(_task(data)),
        'duplicate list': (data) => _lists(data).add(_list(data)),
        'missing list': (data) => _task(data)['list_id'] = 'missing',
        'missing parent': (data) =>
            _task(data, 1)['predecessor_id'] = 'missing',
        'missing root': (data) => _task(data, 1)['occurrence_root'] = 'missing',
        'wrong root': (data) =>
            _task(data, 1)['occurrence_root'] = _task(data, 2)['id'],
        'root without parent': (data) =>
            _task(data, 1)['predecessor_id'] = null,
        'parent without root': (data) =>
            _task(data, 1)['occurrence_root'] = null,
        'self reference': (data) =>
            _task(data, 1)['predecessor_id'] = _task(data, 1)['id'],
        'duplicate predecessor': (data) {
          _task(data, 2)['occurrence_root'] = _task(data)['id'];
          _task(data, 2)['predecessor_id'] = _task(data)['id'];
        },
        'two-node cycle': (data) {
          final root = _task(data)['id'];
          _task(data, 2)['occurrence_root'] = root;
          _task(data, 3)['occurrence_root'] = root;
          _task(data, 2)['predecessor_id'] = _task(data, 3)['id'];
          _task(data, 3)['predecessor_id'] = _task(data, 2)['id'];
        },
      };
      for (final mutation in mutations.entries) {
        final data = _decode(before);
        mutation.value(data);
        for (final apply in <bool>[false, true]) {
          await expectLater(
            store.restoreBackup(jsonEncode(data), apply: apply),
            throwsA(isA<FormatException>()),
            reason: '${mutation.key}, apply=$apply',
          );
        }
      }
      expect(await store.exportBackup(), before);
    },
  );

  test('enforces input, record, identifier, string and tag limits', () async {
    await _seed(store);
    final before = await store.exportBackup();
    final longNotes = _decode(before);
    _task(longNotes)['notes'] = 'x' * 65537;
    final longId = _decode(before);
    _task(longId, 3)['id'] = 'x' * 129;
    final manyTags = _decode(before);
    _task(manyTags)['tags'] = List<String>.filled(257, 'tag');
    final inputs = <String>[
      ' ' * (8 * 1024 * 1024 + 1),
      '界' * 3000000,
      jsonEncode(longNotes),
      jsonEncode(longId),
      jsonEncode(manyTags),
      jsonEncode(
        _decode(before)..['tasks'] = List<Object?>.filled(10001, null),
      ),
      jsonEncode(_decode(before)..['lists'] = List<Object?>.filled(1001, null)),
    ];
    for (final input in inputs) {
      for (final apply in <bool>[false, true]) {
        await expectLater(
          store.restoreBackup(input, apply: apply),
          throwsA(isA<FormatException>()),
        );
      }
    }
    expect(await store.exportBackup(), before);
  });

  test('apply independently validates input changed after preview', () async {
    await _seed(store);
    final before = await store.exportBackup();
    await store.restoreBackup(before, apply: false);
    final changed = _decode(before);
    _task(changed)['list_id'] = 'not-in-snapshot';
    await expectLater(
      store.restoreBackup(jsonEncode(changed), apply: true),
      throwsA(isA<FormatException>()),
    );
    expect(await store.exportBackup(), before);
  });

  test(
    'SQLite insertion failure rolls back deletes and partial inserts',
    () async {
      await _seed(store);
      final before = await store.exportBackup();
      final incoming = _decode(before);
      _list(incoming)['name'] = 'Replacement list';
      _task(incoming)['title'] = 'Replacement task';
      _task(incoming, 2)['title'] = 'Trigger failure';
      final input = jsonEncode(incoming);
      await factory.database.execute('''
      CREATE TRIGGER reject_backup_task
      BEFORE INSERT ON tasks
      WHEN NEW.title = 'Trigger failure'
      BEGIN
        SELECT RAISE(ABORT, 'Injected restore failure');
      END
    ''');

      final preview = await store.restoreBackup(input, apply: false);
      expect(preview.tasks, 4);
      await expectLater(
        store.restoreBackup(input, apply: true),
        throwsA(isA<DatabaseException>()),
      );
      expect(await store.exportBackup(), before);
      expect(
        await factory.database.rawQuery('PRAGMA foreign_key_check'),
        isEmpty,
      );
      final lists = await store.lists();
      final tasks = await store.tasks();
      expect(lists.first.name, 'Personal');
      expect(tasks.singleWhere((task) => task.deleted).listId, lists.last.id);
    },
  );

  test(
    'commit verification rolls back silently altered restored rows',
    () async {
      await _seed(store);
      final before = await store.exportBackup();
      final incoming = _decode(before);
      _list(incoming)['name'] = 'Replacement';
      await factory.database.execute('''
      CREATE TRIGGER alter_restored_list
      AFTER INSERT ON task_lists
      WHEN NEW.name = 'Replacement'
      BEGIN
        UPDATE task_lists SET name = 'Unexpected' WHERE id = NEW.id;
      END
    ''');
      await expectLater(
        store.restoreBackup(jsonEncode(incoming), apply: true),
        throwsA(isA<StateError>()),
      );
      expect(await store.exportBackup(), before);
    },
  );

  test(
    'restored deleted successor still prevents another occurrence',
    () async {
      await _seed(store);
      final data = _decode(await store.exportBackup());
      final parentId = _task(data)['id'] as String;
      final childId = _task(data, 1)['id'] as String;
      await store.setDeleted(childId, true);
      final snapshot = await store.exportBackup();
      await store.setDeleted(childId, false);
      await store.restoreBackup(snapshot, apply: true);
      await store.setCompleted(parentId, false);
      await store.setCompleted(parentId, true);
      final tasks = await store.tasks();
      expect(tasks.length, 4);
      expect(tasks.singleWhere((task) => task.id == childId).deleted, isTrue);
    },
  );
}

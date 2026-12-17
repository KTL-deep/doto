import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show databaseFactoryFfi, sqfliteFfiInit;

import 'package:doto/data/task_store.dart';
import 'package:doto/io/ticktick_import.dart';

class _Candidate {
  final String title;
  final String content;
  final String listName;
  final String sourceId;
  final TickPriority priority;
  final TickStatus status;
  final DateTime? due;
  final bool dateOnly;
  final List<String> tags;
  final String timezone;
  final Map<String, String> original;

  _Candidate({
    this.title = 'Imported task',
    this.content = '',
    this.listName = '',
    this.sourceId = '',
    this.priority = TickPriority.none,
    this.status = TickStatus.active,
    this.due,
    this.dateOnly = false,
    this.tags = const <String>[],
    this.timezone = '',
    String? rawStatus,
    Map<String, String> extra = const <String, String>{},
  }) : original = <String, String>{
         'Status': rawStatus ?? status.name,
         ...extra,
       };
}

TickPreview _preview(List<_Candidate> input) {
  final headers = [
    'Title',
    'Content',
    'List Name',
    'Task ID',
    'Priority',
    'Status',
    'Due Date',
    'Tags',
    'Timezone',
    'Parent ID',
    'Reminder',
    'Repeat',
    'Attachments',
  ];
  String cell(String v) => '"${v.replaceAll('"', '""')}"';
  final rows = <String>[headers.join(',')];
  for (final c in input) {
    final date = c.due?.toIso8601String() ?? '';
    rows.add(
      [
        c.title,
        c.content,
        c.listName,
        c.sourceId,
        const ['0', '1', '3', '5'][c.priority.index],
        c.original['Status']!,
        c.dateOnly ? date.substring(0, 10) : date,
        c.tags.join(','),
        c.timezone,
        for (final h in headers.skip(9)) c.original[h] ?? '',
      ].map(cell).join(','),
    );
  }
  return parseTickTickCsv(rows.join('\r\n'));
}

// Retain the exact connection opened by TaskStore, including for :memory:.
class _RecordingFactory implements DatabaseFactory {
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
  Future<String> getDatabasesPath() => databaseFactoryFfi.getDatabasesPath();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  sqfliteFfiInit();
  late TaskStore store;
  late Database db;

  setUp(() async {
    final factory = _RecordingFactory();
    store = await TaskStore.open(factory, inMemoryDatabasePath);
    db = factory.database;
  });

  tearDown(() async {
    await store.close();
  });

  Future<List<Map<String, Object?>>> tasks() =>
      db.query('tasks', orderBy: 'id');
  Future<List<Map<String, Object?>>> lists() =>
      db.query('task_lists', orderBy: 'id');

  test('dry run predicts counts without any writes', () async {
    final input = _preview(<_Candidate>[
      _Candidate(sourceId: 'a', listName: 'Work'),
      _Candidate(sourceId: 'a', listName: 'Unused'),
      _Candidate(sourceId: 'b', listName: 'work'),
      _Candidate(title: '   ', listName: 'Invalid'),
    ]);
    final beforeTasks = await tasks();
    final beforeLists = await lists();
    final beforeChanges = await db.rawQuery('SELECT total_changes() AS n');
    final result = await store.importTickTick(input, apply: false);
    expect(result.imported, 2);
    expect(result.duplicates, 1);
    expect(result.skipped, 1);
    expect(result.lists, 1);
    expect(await tasks(), beforeTasks);
    expect(await lists(), beforeLists);
    expect(await db.rawQuery('SELECT total_changes() AS n'), beforeChanges);
    final applied = await store.importTickTick(input, apply: true);
    expect(applied.imported, result.imported);
    expect(applied.lists, result.lists);
    expect(applied.duplicates, result.duplicates);
    expect(applied.skipped, result.skipped);
  });

  test('reimport preserves local tasks and existing imported rows', () async {
    await store.createTask(title: 'Local', notes: 'Keep me');
    final local = (await tasks()).single;
    final first = await store.importTickTick(
      _preview(<_Candidate>[
        _Candidate(sourceId: 'stable', listName: 'Projects'),
      ]),
      apply: true,
    );
    expect(first.imported, 1);
    final beforeTasks = await tasks();
    final beforeLists = await lists();
    expect(beforeTasks.singleWhere((r) => r['id'] == local['id']), local);
    final again = await store.importTickTick(
      _preview(<_Candidate>[
        _Candidate(
          sourceId: 'stable',
          title: 'Changed upstream',
          listName: 'Must not be created',
        ),
      ]),
      apply: true,
    );
    expect(again.imported, 0);
    expect(again.duplicates, 1);
    expect(again.lists, 0);
    expect(await tasks(), beforeTasks);
    expect(await lists(), beforeLists);
  });

  test('fallback identity includes content and normalizes tag order', () async {
    final input = _preview(<_Candidate>[
      _Candidate(content: 'A\r\nB', tags: <String>['x', 'y']),
      _Candidate(content: 'A\nB', tags: <String>['y', 'x']),
      _Candidate(content: 'Different', tags: <String>['x', 'y']),
      _Candidate(content: 'Different', priority: TickPriority.high),
    ]);
    final first = await store.importTickTick(input, apply: true);
    expect(first.imported, 3);
    expect(first.duplicates, 1);
    final again = await store.importTickTick(input, apply: true);
    expect(again.imported, 0);
    expect(again.duplicates, 4);
    for (final task in await tasks()) {
      expect(
        task['id'],
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
    }
  });

  test('missing lists are created once and Inbox stays unassigned', () async {
    final before = await lists();
    final result = await store.importTickTick(
      _preview(<_Candidate>[
        _Candidate(sourceId: 'a', title: 'A', listName: ' Research '),
        _Candidate(sourceId: 'b', title: 'B', listName: 'RESEARCH'),
        _Candidate(sourceId: 'c', title: 'C', listName: 'Inbox'),
        _Candidate(sourceId: 'd', title: 'D', listName: '  '),
        _Candidate(sourceId: 'e', title: 'E', listName: 'Default'),
      ]),
      apply: true,
    );
    expect(result.lists, 1);
    final after = await lists();
    expect(after.length, before.length + 1);
    final id = after.singleWhere((row) => row['name'] == 'Research')['id'];
    for (final row in await tasks()) {
      expect(
        row['list_id'],
        <String>{'A', 'B'}.contains(row['title']) ? id : null,
      );
    }
    final reuse = await store.importTickTick(
      _preview(<_Candidate>[
        _Candidate(sourceId: 'f', title: 'F', listName: 'research'),
      ]),
      apply: true,
    );
    expect(reuse.lists, 0);
    expect(await lists(), after);
    expect(
      (await tasks()).singleWhere((r) => r['title'] == 'F')['list_id'],
      id,
    );
  });

  test('preserves local dates, midnight, priorities and completion', () async {
    final result = await store.importTickTick(
      _preview(<_Candidate>[
        _Candidate(
          title: 'Timed',
          due: DateTime(2026, 12, 31, 23, 45),
          priority: TickPriority.high,
          status: TickStatus.completed,
          tags: <String>['one', 'two'],
        ),
        _Candidate(
          title: 'Date only',
          due: DateTime(2027, 1, 1),
          dateOnly: true,
          priority: TickPriority.medium,
          rawStatus: '',
          timezone: 'UTC',
        ),
        _Candidate(
          title: 'Midnight',
          due: DateTime(2027, 1, 2),
          priority: TickPriority.low,
        ),
        _Candidate(title: 'Unknown', rawStatus: 'trash', listName: 'Trash'),
        _Candidate(title: 'Unknown numeric', rawStatus: '99'),
      ]),
      apply: true,
    );
    expect(result.imported, 3);
    expect(result.skipped, 2);
    expect(result.lists, 0);
    final rows = <Object?, Map<String, Object?>>{
      for (final row in await tasks()) row['title']: row,
    };
    final timed = rows['Timed']!;
    expect(timed['due_date'], '2026-12-31');
    expect(timed['due_minutes'], 1425);
    expect(timed['priority'], 3);
    expect(jsonDecode(timed['tags'] as String), <String>['one', 'two']);
    expect(
      timed['completed'] == 1 ||
          timed['is_completed'] == 1 ||
          timed['completed_at'] != null ||
          timed['board_stage'] == 'done',
      isTrue,
    );
    expect(rows['Date only']!['due_date'], '2027-01-01');
    expect(rows['Date only']!['due_minutes'], isNull);
    expect(rows['Date only']!['priority'], 2);
    expect(rows['Midnight']!['due_minutes'], 0);
    expect(rows['Midnight']!['priority'], 1);
  });

  test('rejects oversized fields without truncation or orphan lists', () async {
    final limit = List<String>.filled(65536, 'x').join();
    final over = '${limit}x';
    final result = await store.importTickTick(
      _preview(<_Candidate>[
        _Candidate(title: over, listName: 'Invalid title'),
        _Candidate(content: over, listName: 'Invalid notes'),
        _Candidate(listName: over),
        _Candidate(tags: List<String>.generate(257, (i) => 't$i')),
        _Candidate(tags: <String>[over]),
        _Candidate(title: 'Boundary', content: limit),
      ]),
      apply: true,
    );
    expect(result.skipped, 5);
    expect(result.imported, 1);
    expect(result.lists, 0);
    expect((await tasks()).single['notes'], limit);
  });

  test('reports unsupported fields without importing their data', () async {
    final result = await store.importTickTick(
      _preview(<_Candidate>[
        _Candidate(
          extra: const <String, String>{
            'Parent ID': 'parent',
            'Reminder': '09:00',
            'Repeat': 'FREQ=DAILY',
            'Attachments': 'document.pdf',
          },
        ),
      ]),
      apply: false,
    );
    expect(result.warnings, hasLength(4));
    expect(await tasks(), isEmpty);
  });

  test('failed insert rolls back every new task and list', () async {
    await store.createTask(title: 'Local');
    final beforeTasks = await tasks();
    final beforeLists = await lists();
    await db.execute('''
      CREATE TRIGGER reject_tick_import
      BEFORE INSERT ON tasks
      WHEN NEW.title = 'Reject'
      BEGIN
        SELECT RAISE(ABORT, 'Import rollback test');
      END
    ''');
    final input = _preview(<_Candidate>[
      _Candidate(sourceId: 'first', title: 'First', listName: 'New list'),
      _Candidate(sourceId: 'second', title: 'Reject', listName: 'Another'),
    ]);
    await expectLater(
      store.importTickTick(input, apply: true),
      throwsA(isA<DatabaseException>()),
    );
    expect(await tasks(), beforeTasks);
    expect(await lists(), beforeLists);
    await db.execute('DROP TRIGGER reject_tick_import');
    final retry = await store.importTickTick(input, apply: true);
    expect(retry.imported, 2);
    expect(retry.lists, 2);
  });
}

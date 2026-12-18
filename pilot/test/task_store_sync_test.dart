import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/data/task_store.dart';
import 'package:doto/sync/revisions.dart';

String _history([String dataset = '10000000-0000-4000-8000-000000000001']) =>
    jsonEncode(<String, Object?>{
      'schema': 1,
      'datasetId': dataset,
      'revisions': <Object?>[],
    });

String _withTask(String backup, String title) {
  final data = jsonDecode(backup) as Map<String, dynamic>;
  data['lists'] = <Object?>[
    <String, Object?>{'id': 'list-a', 'name': 'Inbox'},
  ];
  data['tasks'] = <Object?>[
    <String, Object?>{
      'id': 'task-a',
      'title': title,
      'notes': '',
      'due_date': null,
      'due_minutes': null,
      'priority': null,
      'tags': <String>[],
      'list_id': 'list-a',
      'recurrence': 'none',
      'completed': 0,
      'deleted': 0,
      'occurrence_root': null,
      'predecessor_id': null,
      'monthly_day': null,
      'created_at': 1700000000000,
      'subtasks': <Object?>[],
      'board_stage': 'todo',
      'matrix_quadrant': null,
    },
  ];
  return jsonEncode(data);
}

void main() {
  sqfliteFfiInit();
  final factory = databaseFactoryFfi;
  late Directory directory;
  late String path;
  late TaskStore store;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('doto_sync_');
    path = '${directory.path}${Platform.pathSeparator}tasks.sqlite';
    store = await TaskStore.open(factory, path);
  });

  tearDown(() async {
    await store.close();
    for (final entry in await directory.list(followLinks: false).toList()) {
      if (entry is File) await entry.delete();
    }
    await directory.delete();
  });

  Future<bool> apply(
    TaskSyncState expected, {
    String? history,
    String? backup,
    Set<String> ids = const <String>{},
    Future<void> Function(String)? recovery,
  }) => store.applySyncState(
    expected: expected,
    newHistory: history ?? _history(),
    confirmedIds: ids,
    replacementBackup: backup ?? expected.backup,
    saveVerifiedRecovery:
        recovery ??
        (_) async {
          fail('Unexpected recovery callback');
        },
  );

  Future<void> expectUnchanged(TaskSyncState before) async {
    final after = await store.captureSyncState();
    expect(after.generation, before.generation);
    expect(after.backup, before.backup);
    expect(after.history, before.history);
    expect(after.confirmedIds, before.confirmedIds);
  }

  test(
    'fresh install is unbound and exposes immutable confirmations',
    () async {
      final state = await store.captureSyncState();
      expect(state.generation, 0);
      expect(state.history, isNull);
      expect(state.confirmedIds, isEmpty);
      expect(() => state.confirmedIds.add('x'), throwsUnsupportedError);
      expect(state.backup, await store.exportBackup());
      expect(
        jsonDecode(state.backup).keys,
        unorderedEquals(<String>['magic', 'version', 'lists', 'tasks']),
      );
    },
  );

  test('v1 upgrade preserves existing tasks and lists', () async {
    final input = _withTask(await store.exportBackup(), 'Before upgrade');
    await store.restoreBackup(input, apply: true);
    final before = await store.exportBackup();
    await store.close();
    // Reconstruct v1 by removing schema additions from versions 2–4. This retains
    // the actual v1 task schema, indexes, foreign keys and populated rows.
    final db = await factory.openDatabase(path);
    try {
      await db.execute('DROP TABLE _task_sync_state');
      await db.execute('ALTER TABLE tasks DROP COLUMN duration_minutes');
      await db.execute('ALTER TABLE tasks DROP COLUMN matrix_quadrant');
      await db.execute('ALTER TABLE tasks DROP COLUMN board_stage');
      await db.execute('ALTER TABLE tasks DROP COLUMN subtasks');
      await db.setVersion(1);
    } finally {
      await db.close();
    }
    store = await TaskStore.open(factory, path);
    final state = await store.captureSyncState();
    expect(state.backup, before);
    expect(state.generation, 0);
    expect(state.history, isNull);
    expect(state.confirmedIds, isEmpty);
    expect(await apply(state), isTrue);
    expect((await store.captureSyncState()).generation, 1);
    expect(await store.exportBackup(), before);
  });

  test('graph-only commits persist and reject a stale generation', () async {
    final before = await store.captureSyncState();
    final pretty = const JsonEncoder.withIndent(
      '  ',
    ).convert(jsonDecode(before.backup));
    expect(await apply(before, backup: pretty), isTrue);
    final bound = await store.captureSyncState();
    expect(bound.generation, 1);
    expect(bound.history, RevisionGraph.read(_history()).exportCanonical());
    expect(bound.backup, before.backup);
    expect(await apply(before, history: 'invalid'), isFalse);
    await expectUnchanged(bound);
    expect(await apply(bound), isTrue);
    await store.close();
    store = await TaskStore.open(factory, path);
    final reopened = await store.captureSyncState();
    expect(reopened.generation, 2);
    expect(reopened.history, bound.history);
    expect(reopened.backup, bound.backup);
  });

  test('local task mutation invalidates a matching generation', () async {
    final initial = await store.captureSyncState();
    await store.restoreBackup(
      _withTask(initial.backup, 'Original'),
      apply: true,
    );
    final before = await store.captureSyncState();
    await store.restoreBackup(
      _withTask(before.backup, 'Local edit'),
      apply: true,
    );
    final edited = await store.captureSyncState();
    expect(edited.generation, before.generation);
    expect(edited.backup, isNot(before.backup));
    expect(await apply(before), isFalse);
    await expectUnchanged(edited);
  });

  test(
    'invalid history, confirmations and replacement leave state intact',
    () async {
      final before = await store.captureSyncState();
      await expectLater(apply(before, history: '{'), throwsFormatException);
      await expectUnchanged(before);
      await expectLater(
        apply(before, ids: const <String>{'missing'}),
        throwsFormatException,
      );
      await expectUnchanged(before);
      await expectLater(apply(before, backup: '{}'), throwsFormatException);
      await expectUnchanged(before);
    },
  );

  test('a bound store rejects an unexpected dataset switch', () async {
    expect(await apply(await store.captureSyncState()), isTrue);
    final bound = await store.captureSyncState();
    await expectLater(
      apply(bound, history: _history('10000000-0000-4000-8000-000000000002')),
      throwsFormatException,
    );
    await expectUnchanged(bound);
  });

  test('failed recovery preserves projection and existing metadata', () async {
    expect(await apply(await store.captureSyncState()), isTrue);
    final before = await store.captureSyncState();
    var calls = 0;
    await expectLater(
      apply(
        before,
        backup: _withTask(before.backup, 'Incoming'),
        recovery: (backup) async {
          calls++;
          expect(backup, before.backup);
          throw StateError('Recovery verification failed');
        },
      ),
      throwsStateError,
    );
    expect(calls, 1);
    await expectUnchanged(before);
  });

  test(
    'changed projection saves exactly one recovery and commits both',
    () async {
      final before = await store.captureSyncState();
      final incoming = _withTask(before.backup, 'Incoming');
      final recoveries = <String>[];
      expect(
        await apply(
          before,
          backup: incoming,
          recovery: (backup) async {
            recoveries.add(backup);
          },
        ),
        isTrue,
      );
      expect(recoveries, <String>[before.backup]);
      final after = await store.captureSyncState();
      expect(after.generation, 1);
      expect(after.history, RevisionGraph.read(_history()).exportCanonical());
      expect(jsonDecode(after.backup), jsonDecode(incoming));
      expect(await apply(after), isTrue);
      expect((await store.captureSyncState()).generation, 2);
    },
  );

  test('metadata write failure rolls back projection replacement', () async {
    final before = await store.captureSyncState();
    await store.close();
    final db = await factory.openDatabase(path);
    try {
      await db.execute('''
        CREATE TRIGGER reject_sync BEFORE INSERT ON _task_sync_state
        BEGIN SELECT RAISE(ABORT, 'metadata failure'); END
      ''');
    } finally {
      await db.close();
    }
    store = await TaskStore.open(factory, path);
    var recovered = false;
    await expectLater(
      apply(
        before,
        backup: _withTask(before.backup, 'Incoming'),
        recovery: (backup) async {
          expect(backup, before.backup);
          recovered = true;
        },
      ),
      throwsA(isA<DatabaseException>()),
    );
    expect(recovered, isTrue);
    await expectUnchanged(before);
  });
}

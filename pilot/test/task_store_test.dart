import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/data/task_store.dart';
import 'package:doto/domain/tasks.dart';

Future<TaskEntry> _task(TaskStore store, String id) async =>
    (await store.tasks()).singleWhere((task) => task.id == id);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('TaskStore in memory', () {
    late TaskStore store;

    setUp(() async {
      store = await TaskStore.open(databaseFactoryFfi, inMemoryDatabasePath);
    });

    tearDown(() async {
      await store.close();
    });

    test('creates, edits, completes, deletes and restores a task', () async {
      final tags = <String>['work', 'a,b', '日本語', '"quoted"'];
      final original = await store.createTask(
        title: "Don't forget",
        notes: 'First line\nSecond line',
        dueDate: '2024-02-29',
        dueMinutes: 0,
        priority: 3,
        tags: tags,
      );
      tags.clear();
      expect(original.tags, hasLength(4));
      expect(() => original.tags.add('extra'), throwsUnsupportedError);

      final loaded = await _task(store, original.id);
      expect(loaded.title, original.title);
      expect(loaded.notes, original.notes);
      expect(loaded.tags, original.tags);
      expect(loaded.dueDate, '2024-02-29');
      expect(loaded.dueMinutes, 0);
      expect(loaded.priority, 3);
      expect(loaded.createdAt, original.createdAt);
      expect(loaded.listId, isNull);
      expect(loaded.occurrenceRoot, isNull);
      expect(loaded.recurrence, 'none');
      expect(loaded.completed, isFalse);
      expect(loaded.deleted, isFalse);

      await store.saveTask(loaded.copyWith(title: 'Edited', notes: ''));
      await store.setCompleted(original.id, true);
      await store.setDeleted(original.id, true);
      final deleted = await _task(store, original.id);
      expect(deleted.title, 'Edited');
      expect(deleted.notes, isEmpty);
      expect(deleted.completed, isTrue);
      expect(deleted.deleted, isTrue);
      expect(deleted.tags, original.tags);

      await store.setDeleted(original.id, false);
      await store.setCompleted(original.id, false);
      final restored = (await store.tasks()).single;
      expect(restored.id, original.id);
      expect(restored.createdAt, original.createdAt);
      expect(restored.deleted, isFalse);
      expect(restored.completed, isFalse);
    });

    test('copyWith distinguishes omitted fields from explicit nulls', () async {
      await store.addList('Personal');
      final list = (await store.lists()).single;
      final original = await store.createTask(
        title: 'Task',
        dueDate: '2025-01-01',
        dueMinutes: 1439,
        priority: 1,
        listId: list.id,
        tags: <String>['one'],
      );
      final edited = original.copyWith(notes: 'Keep everything else');
      expect(edited.dueDate, original.dueDate);
      expect(edited.dueMinutes, 1439);
      expect(edited.priority, 1);
      expect(edited.listId, list.id);

      await store.saveTask(
        edited.copyWith(
          dueDate: null,
          dueMinutes: null,
          priority: null,
          listId: null,
          tags: const <String>[],
        ),
      );
      final cleared = (await store.tasks()).single;
      expect(cleared.dueDate, isNull);
      expect(cleared.dueMinutes, isNull);
      expect(cleared.priority, isNull);
      expect(cleared.listId, isNull);
      expect(cleared.tags, isEmpty);
      expect(cleared.notes, edited.notes);
      expect(original.listId, list.id);
    });

    test('removing a list moves only its associated tasks to inbox', () async {
      await store.addList('Work');
      await store.addList('Home');
      final lists = await store.lists();
      final work = lists.singleWhere((list) => list.name == 'Work');
      final home = lists.singleWhere((list) => list.name == 'Home');
      final a = await store.createTask(
        title: 'A',
        listId: work.id,
        notes: 'Keep',
        priority: 2,
      );
      final b = await store.createTask(title: 'B', listId: home.id);
      final c = await store.createTask(title: 'C');
      final d = await store.createTask(title: 'D', listId: work.id);
      await store.setDeleted(d.id, true);
      await store.saveTask(c.copyWith(listId: home.id));
      final inbox = await store.createTask(title: 'Inbox');

      await store.removeList(work.id);
      expect((await store.lists()).single.id, home.id);
      expect(await store.tasks(), hasLength(5));
      final moved = await _task(store, a.id);
      expect(moved.listId, isNull);
      expect(moved.title, a.title);
      expect(moved.notes, a.notes);
      expect(moved.priority, a.priority);
      expect(moved.createdAt, a.createdAt);
      expect((await _task(store, b.id)).listId, home.id);
      expect((await _task(store, c.id)).listId, home.id);
      expect((await _task(store, inbox.id)).listId, isNull);
      expect((await _task(store, d.id)).listId, isNull);
      expect((await _task(store, d.id)).deleted, isTrue);
    });

    test(
      'daily recurrence is atomic and idempotent across repeated edits',
      () async {
        await store.addList('Routine');
        final list = (await store.lists()).single;
        final source = await store.createTask(
          title: 'Read',
          notes: 'Chapter',
          dueDate: '2024-02-28',
          dueMinutes: 480,
          priority: 2,
          tags: <String>['habit'],
          listId: list.id,
          recurrence: 'daily',
        );
        await Future.wait<void>(<Future<void>>[
          store.setCompleted(source.id, true),
          store.setCompleted(source.id, true),
        ]);
        final initial = await store.tasks();
        expect(initial, hasLength(2));
        final next = initial.singleWhere((task) => task.id != source.id);
        expect(next.occurrenceRoot, source.id);
        expect(next.dueDate, '2024-02-29');
        expect(next.title, source.title);
        expect(next.notes, source.notes);
        expect(next.tags, source.tags);
        expect(next.priority, source.priority);
        expect(next.dueMinutes, source.dueMinutes);
        expect(next.listId, source.listId);
        expect(next.recurrence, 'daily');
        expect(next.completed, isFalse);
        expect(next.deleted, isFalse);
        expect((await _task(store, source.id)).dueDate, source.dueDate);

        await store.setCompleted(source.id, false);
        await store.saveTask(source.copyWith(completed: true));
        expect(await store.tasks(), hasLength(2));
        await store.setDeleted(next.id, true);
        await store.setCompleted(source.id, false);
        await store.setCompleted(source.id, true);
        expect(await store.tasks(), hasLength(2));
        expect((await _task(store, next.id)).deleted, isTrue);
        await store.setDeleted(next.id, false);
        await store.setCompleted(next.id, true);
        final third = (await store.tasks()).singleWhere(
          (task) => !task.completed,
        );
        expect(third.dueDate, '2024-03-01');
        expect(third.occurrenceRoot, source.id);
      },
    );

    test(
      'saveTask completion generates a weekly occurrence across years',
      () async {
        final task = await store.createTask(
          title: 'Weekly',
          dueDate: '2025-12-29',
          recurrence: 'weekly',
        );
        await store.saveTask(task.copyWith(completed: true, notes: 'Updated'));
        final next = (await store.tasks()).singleWhere((t) => !t.completed);
        expect(next.dueDate, '2026-01-05');
        expect(next.notes, 'Updated');
        expect(next.occurrenceRoot, task.id);
      },
    );

    test(
      'monthly recurrence clamps February and restores the original day',
      () async {
        final january = await store.createTask(
          title: 'Monthly',
          dueDate: '2025-01-31',
          recurrence: 'monthly',
        );
        await store.setCompleted(january.id, true);
        final february = (await store.tasks()).singleWhere((t) => !t.completed);
        expect(february.dueDate, '2025-02-28');
        await store.saveTask(february.copyWith(notes: 'Preserve the anchor'));
        await store.setCompleted(february.id, true);
        final march = (await store.tasks()).singleWhere((t) => !t.completed);
        expect(march.dueDate, '2025-03-31');
        expect(march.occurrenceRoot, january.id);
        await store.saveTask(march.copyWith(dueDate: '2025-03-15'));
        await store.setCompleted(march.id, true);
        final april = (await store.tasks()).singleWhere((t) => !t.completed);
        expect(april.dueDate, '2025-04-15');
      },
    );

    test('invalid input fails without changing existing data', () async {
      await expectLater(store.addList('  '), throwsArgumentError);
      await expectLater(store.createTask(title: ' '), throwsArgumentError);
      await expectLater(
        store.createTask(title: 'A', dueDate: '2025-02-29'),
        throwsArgumentError,
      );
      await expectLater(
        store.createTask(title: 'A', dueDate: '2025-1-01'),
        throwsArgumentError,
      );
      await expectLater(
        store.createTask(title: 'A', dueMinutes: 1440),
        throwsRangeError,
      );
      await expectLater(
        store.createTask(title: 'A', priority: 0),
        throwsRangeError,
      );
      await expectLater(
        store.createTask(title: 'A', recurrence: 'yearly'),
        throwsArgumentError,
      );
      await expectLater(
        store.createTask(title: 'A', listId: 'missing'),
        throwsA(isA<DatabaseException>()),
      );
      expect(await store.tasks(), isEmpty);
      final task = await store.createTask(title: 'Valid');
      await expectLater(
        store.saveTask(task.copyWith(priority: 4)),
        throwsRangeError,
      );
      expect((await store.tasks()).single.priority, isNull);
      await expectLater(store.setCompleted('missing', true), throwsStateError);
    });

    test(
      'failed successor generation rolls back completion and edits',
      () async {
        final task = await store.createTask(
          title: 'Last day',
          dueDate: '9999-12-31',
          recurrence: 'daily',
        );
        await expectLater(
          store.saveTask(task.copyWith(completed: true, title: 'Changed')),
          throwsStateError,
        );
        final unchanged = (await store.tasks()).single;
        expect(unchanged.completed, isFalse);
        expect(unchanged.title, task.title);
      },
    );

    test('SQL-like input remains literal data', () async {
      const input = "O'Reilly (draft); note";
      await store.addList(input);
      final list = (await store.lists()).single;
      expect(list.name, input);
      final task = await store.createTask(
        title: input,
        notes: input,
        tags: <String>[input],
        listId: list.id,
      );
      await store.removeList("missing-list-with-a-'");
      expect((await store.lists()).single.id, list.id);
      expect((await _task(store, task.id)).title, input);
      expect((await _task(store, task.id)).tags, <String>[input]);
    });
  });

  test(
    'file reopen preserves tasks, lists, monthly anchor and idempotence',
    () async {
      final directory = await Directory.systemTemp.createTemp('doto_store_');
      final path = '${directory.path}${Platform.pathSeparator}tasks.sqlite';
      try {
        final first = await TaskStore.open(databaseFactoryFfi, path);
        late TaskEntry january;
        late TaskEntry february;
        late TaskListEntry list;
        try {
          await first.addList('Persistent');
          list = (await first.lists()).single;
          january = await first.createTask(
            title: 'Monthly',
            dueDate: '2024-01-31',
            recurrence: 'monthly',
            listId: list.id,
            tags: <String>['saved'],
          );
          await first.setCompleted(january.id, true);
          february = (await first.tasks()).singleWhere((t) => !t.completed);
          expect(february.dueDate, '2024-02-29');
          await first.setCompleted(january.id, false);
        } finally {
          await first.close();
        }

        final reopened = await TaskStore.open(databaseFactoryFfi, path);
        try {
          expect((await reopened.lists()).single.id, list.id);
          expect(await reopened.tasks(), hasLength(2));
          final original = await _task(reopened, january.id);
          expect(original.createdAt, january.createdAt);
          expect(original.completed, isFalse);
          expect(original.tags, <String>['saved']);
          await reopened.setCompleted(january.id, true);
          expect(await reopened.tasks(), hasLength(2));
          expect((await _task(reopened, february.id)).listId, list.id);
          await reopened.setCompleted(february.id, true);
          final all = await reopened.tasks();
          expect(all, hasLength(3));
          final march = all.singleWhere((t) => !t.completed);
          expect(march.dueDate, '2024-03-31');
          expect(march.occurrenceRoot, january.id);
        } finally {
          await reopened.close();
        }
      } finally {
        for (final entry in await directory.list(followLinks: false).toList()) {
          if (entry is File) await entry.delete();
        }
        await directory.delete();
      }
    },
  );
}

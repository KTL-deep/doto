// Tests supplied for execution with flutter test. Not run in this response.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/productivity/store.dart';
import 'package:doto/ui/productivity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final factory = databaseFactoryFfiNoIsolate;

  group('ProductivityStore', () {
    late DateTime clock;
    late ProductivityStore store;

    setUp(() async {
      clock = DateTime(2026, 12, 31, 23, 58);
      store = await ProductivityStore.open(
        factory,
        inMemoryDatabasePath,
        clock: () => clock,
      );
    });

    tearDown(() async => store.close());

    test('habit names, duplicate checks, invalid and archived ids', () async {
      await expectLater(
        store.addHabit('  \n '),
        throwsA(isA<ProductivityException>()),
      );
      final id = await store.addHabit('  Читать   книгу  ');
      await expectLater(
        store.addHabit('ЧИТАТЬ книгу'),
        throwsA(isA<ProductivityException>()),
      );
      await expectLater(
        store.setHabitDone(999, true),
        throwsA(isA<ProductivityException>()),
      );
      await expectLater(
        store.archiveHabit(-1),
        throwsA(isA<ProductivityException>()),
      );
      await store.setHabitDone(id, true);
      await store.setHabitDone(id, true);
      final habit = (await store.habits()).habits.single;
      expect(habit.name, 'Читать книгу');
      expect(habit.streak, 1);
      expect(habit.days, [false, false, false, false, false, false, true]);
      await store.setHabitDone(id, false);
      expect((await store.habits()).habits.single.streak, 0);
      await store.archiveHabit(id);
      expect((await store.habits()).habits, isEmpty);
      await expectLater(
        store.archiveHabit(id),
        throwsA(isA<ProductivityException>()),
      );
      await expectLater(
        store.setHabitDone(id, true),
        throwsA(isA<ProductivityException>()),
      );
      expect(await store.addHabit('Читать книгу'), isNot(id));
    });

    test(
      'local midnight and year rollover preserve the current streak',
      () async {
        final id = await store.addHabit('Прогулка');
        await store.setHabitDone(id, true);
        clock = DateTime(2027, 1, 1, 0, 1);
        var calendar = await store.habits();
        expect(calendar.today, DateTime.utc(2027, 1, 1));
        expect(calendar.dates.first, DateTime.utc(2026, 12, 26));
        expect(calendar.habits.single.doneToday, isFalse);
        expect(calendar.habits.single.streak, 1);
        await store.setHabitDone(id, true);
        expect((await store.habits()).habits.single.streak, 2);
        clock = DateTime(2027, 1, 3, 10);
        expect((await store.habits()).habits.single.streak, 0);
        await store.setHabitDone(id, true);
        await store.setHabitDone(id, true, date: DateTime(2027, 1, 2));
        calendar = await store.habits();
        expect(calendar.habits.single.streak, 4);
        expect(calendar.habits.single.days, [
          false,
          false,
          false,
          true,
          true,
          true,
          true,
        ]);
        await store.setHabitDone(id, false, date: DateTime(2027, 1, 2));
        expect((await store.habits()).habits.single.streak, 1);
        await expectLater(
          store.setHabitDone(id, true, date: DateTime(2027, 1, 4)),
          throwsA(isA<ProductivityException>()),
        );
        await expectLater(
          store.setHabitDone(id, true, date: DateTime(2026, 12, 27)),
          throwsA(isA<ProductivityException>()),
        );
      },
    );

    test('streak can exceed the seven-day display window', () async {
      final id = await store.addHabit('Зарядка');
      for (var day = 1; day <= 10; day++) {
        clock = DateTime(2026, 3, day, 12);
        await store.setHabitDone(id, true);
      }
      final habit = (await store.habits()).habits.single;
      expect(habit.streak, 10);
      expect(habit.days, List.filled(7, true));
    });

    test('leap day is a separate civil date', () async {
      final id = await store.addHabit('Вода');
      for (final date in [
        DateTime(2024, 2, 28),
        DateTime(2024, 2, 29),
        DateTime(2024, 3, 1),
      ]) {
        clock = date;
        await store.setHabitDone(id, true);
      }
      expect((await store.habits()).habits.single.streak, 3);
    });

    test(
      'defaults, validation and reset do not record incomplete sessions',
      () async {
        final initial = await store.focus();
        expect(initial.phase, FocusPhase.focus);
        expect(initial.status, FocusStatus.idle);
        expect(initial.focusMinutes, 25);
        expect(initial.breakMinutes, 5);
        expect(initial.remaining, const Duration(minutes: 25));
        await expectLater(
          store.configureFocus(focusMinutes: 0, breakMinutes: 5),
          throwsA(isA<ProductivityException>()),
        );
        await expectLater(
          store.configureFocus(focusMinutes: 25, breakMinutes: 61),
          throwsA(isA<ProductivityException>()),
        );
        await store.configureFocus(focusMinutes: 15, breakMinutes: 3);
        await store.start();
        final deadline = (await store.focus()).deadline;
        clock = clock.add(const Duration(seconds: 10));
        await store.start();
        expect((await store.focus()).deadline, deadline);
        await expectLater(
          store.configureFocus(focusMinutes: 30, breakMinutes: 3),
          throwsA(isA<ProductivityException>()),
        );
        await store.reset();
        final reset = await store.focus();
        expect(reset.remaining, const Duration(minutes: 15));
        expect(reset.status, FocusStatus.idle);
        expect(reset.deadline, isNull);
        expect(reset.history.every((d) => d.count == 0), isTrue);
      },
    );

    test(
      'pause freezes exact remaining time and resume completes once',
      () async {
        await store.configureFocus(focusMinutes: 2, breakMinutes: 1);
        await store.start();
        final running = await store.focus();
        clock = clock.add(const Duration(seconds: 30, milliseconds: 250));
        expect(
          running.remainingAt(clock),
          const Duration(seconds: 89, milliseconds: 750),
        );
        await store.pause();
        await store.pause();
        clock = clock.add(const Duration(hours: 8));
        final paused = await store.focus();
        expect(paused.status, FocusStatus.paused);
        expect(paused.deadline, isNull);
        expect(
          paused.remaining,
          const Duration(seconds: 89, milliseconds: 750),
        );
        await store.resume();
        final deadline = clock.add(paused.remaining);
        expect((await store.focus()).deadline, deadline);
        clock = deadline.subtract(const Duration(microseconds: 1));
        expect(
          (await store.focus()).remaining,
          const Duration(microseconds: 1),
        );
        clock = deadline;
        await Future.wait([
          store.reconcile(),
          store.reconcile(),
          store.reconcile(),
        ]);
        await store.pause();
        await store.resume();
        final completed = await store.focus();
        expect(completed.phase, FocusPhase.rest);
        expect(completed.status, FocusStatus.idle);
        expect(completed.remaining, const Duration(minutes: 1));
        expect(completed.history.first.count, 1);
        expect(completed.history.first.minutes, 2);
        await store.start();
        clock = clock.add(const Duration(hours: 2));
        final afterBreak = await store.focus();
        expect(afterBreak.phase, FocusPhase.focus);
        expect(afterBreak.status, FocusStatus.idle);
        expect(afterBreak.history.first.count, 1);
        await store.start();
        clock = clock.add(const Duration(minutes: 2));
        final second = await store.focus();
        expect(second.history.first.count, 2);
        expect(second.history.first.minutes, 4);
      },
    );

    test('late reconciliation attributes completion to deadline day', () async {
      await store.configureFocus(focusMinutes: 1, breakMinutes: 1);
      await store.start();
      clock = DateTime(2027, 1, 2, 12);
      await store.reconcile();
      final state = await store.focus();
      expect(state.history, hasLength(7));
      expect(state.history.first.count, 0);
      expect(state.history[2].date, DateTime.utc(2026, 12, 31));
      expect(state.history[2].count, 1);
      expect(state.history[2].minutes, 1);
      expect(state.phase, FocusPhase.rest);
    });
  });

  test(
    'file reopen restores paused state and reconciles expired deadline once',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'doto_productivity_',
      );
      final path = '${directory.path}${Platform.pathSeparator}productivity.db';
      var now = DateTime(2026, 6, 10, 9);
      Future<ProductivityStore> open() =>
          ProductivityStore.open(factory, path, clock: () => now);
      ProductivityStore? active;
      try {
        final first = active = await open();
        await first.configureFocus(focusMinutes: 10, breakMinutes: 2);
        await first.start();
        now = now.add(const Duration(minutes: 3));
        await first.pause();
        await first.close();
        active = null;
        now = now.add(const Duration(hours: 1));
        final second = active = await open();
        expect((await second.focus()).remaining, const Duration(minutes: 7));
        expect((await second.focus()).status, FocusStatus.paused);
        await second.resume();
        await second.close();
        active = null;
        now = now.add(const Duration(minutes: 20));
        final third = active = await open();
        expect((await third.focus()).phase, FocusPhase.rest);
        expect((await third.focus()).history.first.minutes, 10);
        await third.close();
        active = null;
        final fourth = active = await open();
        final state = await fourth.focus();
        expect(state.history.first.count, 1);
        expect(state.history.first.minutes, 10);
        expect(state.remaining, const Duration(minutes: 2));
      } finally {
        await active?.close();
        for (final entry in await directory.list(followLinks: false).toList()) {
          if (entry is File) await entry.delete();
        }
        await directory.delete();
      }
    },
  );

  testWidgets('360dp focus screen starts, pauses and releases its timer', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var now = DateTime(2026, 6, 10, 9);
    final db = await ProductivityStore.open(
      databaseFactoryFfiNoIsolate,
      inMemoryDatabasePath,
      clock: () => now,
    );
    Future<void> flushDatabase() async {
      await tester.pump();
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
    }

    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: ProductivityScreen(store: db, mode: ProductivityMode.focus),
        ),
      );
      await flushDatabase();
      expect(find.text('25:00'), findsOneWidget);
      expect(find.text('Начать'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('focus-action')));
      await flushDatabase();
      expect(find.text('Пауза'), findsOneWidget);
      now = now.add(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('24:57'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('focus-action')));
      await flushDatabase();
      expect(find.text('Продолжить'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      final state = await db.focus();
      expect(state.status, FocusStatus.paused);
      expect(state.remaining, const Duration(minutes: 24, seconds: 57));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await db.close();
    }
  });
}

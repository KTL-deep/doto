import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/data/task_store.dart';
import 'package:doto/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const reminders = MethodChannel('com.ktldeep.doto/reminders');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    messenger.setMockMethodCallHandler(reminders, (call) {
      if (call.method == 'cancel') {
        return SynchronousFuture<Object?>(const {'status': 'cancelled'});
      }
      throw MissingPluginException();
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(reminders, null);
  });

  for (final size in const [Size(390, 844), Size(1280, 800)]) {
    final mobile = size.width < 900;
    testWidgets('Быстрый повтор на экране $size', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      sqfliteFfiInit();
      final store = await TaskStore.open(
        databaseFactoryFfiNoIsolate,
        inMemoryDatabasePath,
      );
      try {
        await tester.pumpWidget(DoToApp(store: store));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('quick-add')),
          'Полить цветы ^сегодня *еженедельно',
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('Каждую неделю'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('quick-submit')));
        await tester.pumpAndSettle();
        final task = (await store.tasks()).single;
        expect(task.title, 'Полить цветы');
        expect(task.recurrence, 'weekly');
        await tester.tap(find.byKey(ValueKey('complete-${task.id}')));
        await tester.pumpAndSettle();
        final next = (await store.tasks()).singleWhere((t) => !t.completed);
        final due = DateTime.parse(task.dueDate!);
        expect(
          DateTime.parse(next.dueDate!),
          DateTime(due.year, due.month, due.day + 7),
        );
        expect(next.recurrence, 'weekly');
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
      }
    });

    testWidgets(
      '${mobile ? 'Телефон' : 'Компьютер'} — создание, редактирование и отмена завершения',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetViewInsets);

        sqfliteFfiInit();
        final store = await TaskStore.open(
          databaseFactoryFfiNoIsolate,
          inMemoryDatabasePath,
        );
        try {
          await tester.pumpWidget(DoToApp(store: store));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('На сегодня задач нет'), findsOneWidget);

          final input = find.byKey(const ValueKey('quick-add'));
          final submit = find.byKey(const ValueKey('quick-submit'));
          expect(input, findsOneWidget);
          expect(
            find.byKey(const ValueKey('open-menu')),
            mobile ? findsOneWidget : findsNothing,
          );
          if (!mobile) {
            expect(find.text('Выберите задачу'), findsOneWidget);
            expect(find.byKey(const ValueKey('nav-inbox')), findsOneWidget);
          }

          if (mobile) {
            tester.view.viewInsets = const FakeViewPadding(bottom: 320);
            await tester.pumpAndSettle();
          }
          await tester.enterText(input, 'Купить молоко');
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('quick-preview')), findsOneWidget);
          expect(tester.takeException(), isNull);
          if (mobile) {
            expect(tester.getBottomLeft(submit).dy, lessThanOrEqualTo(524));
          }
          final before = DateTime.now().toIso8601String().split('T').first;
          await tester.tap(submit);
          await tester.pumpAndSettle();
          final after = DateTime.now().toIso8601String().split('T').first;
          expect(tester.takeException(), isNull);
          final created = (await store.tasks()).single;
          expect(created.title, 'Купить молоко');
          expect(created.dueDate, anyOf(before, after));
          expect(created.completed, isFalse);
          expect(created.deleted, isFalse);
          expect(find.text('Купить молоко'), findsOneWidget);
          expect(find.text('Без времени'), findsOneWidget);

          if (mobile) {
            tester.view.resetViewInsets();
            await tester.pumpAndSettle();
          }
          await tester.tap(find.byKey(ValueKey('task-${created.id}')));
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('edit-title')), findsOneWidget);
          await tester.enterText(
            find.byKey(const ValueKey('edit-notes')),
            'Две упаковки',
          );
          await tester.tap(find.byKey(const ValueKey('save-task')));
          await tester.pumpAndSettle();
          expect((await store.tasks()).single.notes, 'Две упаковки');
          expect(tester.takeException(), isNull);

          await tester.tap(find.byKey(ValueKey('complete-${created.id}')));
          await tester.pumpAndSettle();
          expect((await store.tasks()).single.completed, isTrue);
          expect(find.text('Купить молоко'), findsNothing);
          expect(find.text('Отменить'), findsOneWidget);
          await tester.tap(find.text('Отменить'));
          await tester.pumpAndSettle();
          expect((await store.tasks()).single.completed, isFalse);
          expect(find.text('Купить молоко'), findsOneWidget);
          expect(tester.takeException(), isNull);

          await tester.tap(find.byKey(ValueKey('trash-${created.id}')));
          await tester.pumpAndSettle();
          expect((await store.tasks()).single.deleted, isTrue);
          await tester.pump(const Duration(seconds: 7));
          await tester.pumpAndSettle();
          if (mobile) {
            await tester.tap(find.byKey(const ValueKey('open-menu')));
            await tester.pumpAndSettle();
          }
          await tester.tap(find.byKey(const ValueKey('nav-trash')));
          await tester.pumpAndSettle();
          expect(find.text('Купить молоко'), findsOneWidget);
          await tester.tap(find.byKey(ValueKey('restore-${created.id}')));
          await tester.pumpAndSettle();
          expect((await store.tasks()).single.deleted, isFalse);
          expect(find.text('Корзина пуста'), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          await store.close();
        }
      },
    );
  }
}

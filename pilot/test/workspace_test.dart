import 'dart:io';
import 'package:flutter/gestures.dart' show PointerScrollEvent;

import 'package:doto/data/task_store.dart';
import 'package:doto/main.dart';
import 'package:doto/platform/global_capture.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late TaskStore store;
  late Directory temp;
  late WidgetTester ui;
  Finder key(String id) => find.byKey(ValueKey(id));
  Future<void> tap(Finder f) async {
    await ui.ensureVisible(f);
    await ui.pumpAndSettle();
    await ui.tap(f);
    await ui.pumpAndSettle();
  }

  Future<void> start(
    WidgetTester tester, {
    double width = 1280,
    GlobalCapture? capture,
  }) async {
    ui = tester;
    ui.view.devicePixelRatio = 1;
    ui.view.physicalSize = Size(width, 850);
    addTearDown(ui.view.resetDevicePixelRatio);
    addTearDown(ui.view.resetPhysicalSize);
    await ui.pumpWidget(
      DoToApp(
        store: store,
        capture: capture,
        recoveryDirectory: Directory('${temp.path}/recovery'),
      ),
    );
    await ui.pumpAndSettle();
  }

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('doto-layout-test-');
    store = await TaskStore.open(
      databaseFactoryFfiNoIsolate,
      inMemoryDatabasePath,
    );
  });
  tearDown(() async {
    await store.close();
    temp.deleteSync(recursive: true);
  });
  testWidgets('Local sidebar, theme and list settings survive restart', (
    tester,
  ) async {
    await start(tester);
    expect(find.text('Привычки'), findsNothing);
    expect(find.textContaining('Матрица'), findsNothing);
    expect(find.textContaining('TickTick'), findsNothing);
    expect(key('backup-settings'), findsNothing);
    await tap(key('settings'));
    expect(key('backup-settings'), findsOneWidget);
    await tap(key('theme-toggle'));
    await tap(find.text('Боковая панель'));
    await tap(
      find.descendant(
        of: key('section-inbox'),
        matching: find.byType(Checkbox),
      ),
    );
    await tap(
      find.descendant(
        of: key('section-planner'),
        matching: find.byTooltip('Выше'),
      ),
    );
    await tap(find.text('Готово'));
    await tap(key('add-folder'));
    await ui.enterText(find.byType(TextFormField).last, 'Проекты');
    await tap(find.text('Сохранить'));
    await tap(key('add-list'));
    await ui.enterText(key('list-name'), 'Сад');
    await ui.enterText(key('list-hex'), '123');
    await tap(find.text('Создать'));
    expect(find.text('Введите 6 цифр HEX'), findsOneWidget);
    await ui.enterText(key('list-hex'), '#AABBCC');
    await tap(find.text('Без папки'));
    await tap(find.text('Проекты').last);
    await tap(find.text('Создать'));
    final id = (await store.lists()).single.id;
    await tap(key('list-options-$id'));
    await ui.enterText(key('list-hex'), '00FFAA');
    await tap(find.text('Сохранить'));
    await ui.pumpWidget(const SizedBox());
    await start(tester);
    expect(key('nav-inbox'), findsNothing);
    expect(
      ui.getTopLeft(key('nav-planner')).dy,
      lessThan(ui.getTopLeft(key('nav-today')).dy),
    );
    expect(Theme.of(ui.element(key('settings'))).brightness, Brightness.light);
    expect(
      find.descendant(of: find.byType(ExpansionTile), matching: key('nav-$id')),
      findsOneWidget,
    );
    expect(
      (ui.widget<ListTile>(key('nav-$id')).leading as Icon).color,
      const Color(0xff00ffaa),
    );
  });
  testWidgets('Kanban custom column rename, move and removal preserve task', (
    tester,
  ) async {
    final task = await store.createTask(title: 'QA board');
    await start(tester);
    await tap(key('nav-kanban'));
    await tap(key('new-column'));
    await ui.enterText(find.byType(TextFormField).last, 'Обзор');
    await tap(find.text('Сохранить'));
    await tap(key('move-${task.id}'));
    await tap(find.text('Обзор'));
    expect((await store.tasks()).single.boardStage, 'doing');
    final board = find.byWidgetPredicate(
      (w) => w is ListView && w.scrollDirection == Axis.horizontal,
    );
    await ui.drag(board, const Offset(-1000, 0));
    await ui.pumpAndSettle();
    expect(find.text('Обзор · 1'), findsOneWidget);
    Finder columnMenu(String title) => find.descendant(
      of: find.ancestor(of: find.text(title), matching: find.byType(Row)).first,
      matching: find.byTooltip('Настроить колонку'),
    );
    await tap(columnMenu('Обзор · 1'));
    await tap(find.text('Переименовать'));
    await ui.enterText(find.byType(TextFormField).last, 'Проверить');
    await tap(find.text('Сохранить'));
    expect(find.text('Проверить · 1'), findsOneWidget);
    await tap(columnMenu('Проверить · 1'));
    await tap(find.textContaining('Удалить колонку'));
    expect(find.text('В работе · 1'), findsOneWidget);
    expect((await store.tasks()).single.id, task.id);
    expect(find.text('QA board'), findsOneWidget);
  });
  for (final width in [360.0, 1280.0]) {
    Future<void> navigate(String section) async {
      if (width < 900) await tap(key('open-menu'));
      await tap(key('nav-$section'));
    }

    testWidgets(
      'Wheels cancel, keyboard, mouse, touch and duration at $width',
      (tester) async {
        final task = await store.createTask(
          title: 'QA время',
          dueMinutes: 22 * 60 + 30,
          dueDate: DateTime.now().toIso8601String().split('T').first,
        );
        await start(tester, width: width);
        await tap(key('task-${task.id}'));
        await tap(key('edit-time'));
        await ui.drag(key('wheel-minutes'), const Offset(0, -96));
        await ui.pumpAndSettle();
        expect(
          (ui.widget<ListWheelScrollView>(key('wheel-minutes')).controller
                  as FixedExtentScrollController)
              .selectedItem,
          isNot(30),
        );
        await tap(find.text('Отмена').last);
        expect(
          find.descendant(of: key('edit-time'), matching: find.text('22:30')),
          findsOneWidget,
        );
        await tap(key('edit-time'));
        await ui.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await ui.pumpAndSettle();
        await ui.sendEventToBinding(
          PointerScrollEvent(
            position: ui.getCenter(key('wheel-minutes')),
            scrollDelta: const Offset(0, 48),
          ),
        );
        await ui.pumpAndSettle();
        await tap(key('wheel-confirm'));
        expect(find.text('23:31'), findsOneWidget);
        await tap(key('edit-duration'));
        await ui.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await ui.pumpAndSettle();
        await tap(key('wheel-confirm'));
        await tap(key('save-task'));
        expect((await store.tasks()).single.durationMinutes, 90);
        expect((await store.tasks()).single.dueMinutes, 1411);
        await tap(key('task-${task.id}'));
        await tap(key('clear-duration'));
        await tap(key('save-task'));
        expect((await store.tasks()).single.durationMinutes, isNull);
      },
    );
    testWidgets('Tags and smart folder lifecycle on $width', (tester) async {
      await start(tester, width: width);
      await ui.enterText(
        key('quick-add'),
        'QA  https://site.test/#url #Сад #сад !3',
      );
      await tap(key('quick-submit'));
      final first = (await store.tasks()).single;
      expect(first.title, 'QA  https://site.test/#url');
      expect(first.tags, ['Сад']);
      await ui.enterText(key('quick-add'), 'Другая #Дом');
      await tap(key('quick-submit'));
      await navigate('tags');
      await tap(key('tag-сад'));
      expect(find.text(first.title), findsOneWidget);
      expect(find.text('Другая'), findsNothing);
      await navigate('smart');
      await tap(key('add-smart'));
      await ui.enterText(key('filter-name'), 'Мой фильтр');
      await ui.enterText(key('filter-tag'), '#сад');
      await tap(key('filter-save'));
      expect(find.text(first.title), findsOneWidget);
      expect(find.text('Другая'), findsNothing);
      await ui.pumpWidget(const SizedBox());
      await start(tester, width: width);
      await navigate('smart');
      expect(find.text('Мой фильтр'), findsOneWidget);
      await tap(find.byTooltip('Изменить умную папку'));
      await ui.enterText(key('filter-tag'), 'Дом');
      await tap(key('filter-save'));
      expect(find.text(first.title), findsNothing);
      expect(find.text('Другая'), findsOneWidget);
      await tap(find.byTooltip('Удалить умную папку'));
      await tap(find.text('Удалить'));
      expect(find.text('Мой фильтр'), findsNothing);
      expect(
        (await store.tasks()).where((t) => !t.deleted && t.listId == null),
        hasLength(2),
      );
      await tap(
        key('open-menu').evaluate().isEmpty
            ? key('settings')
            : key('open-menu'),
      );
      if (width < 900) await tap(key('settings'));
      await tap(find.text('Боковая панель'));
      await tap(
        find.descendant(
          of: key('section-tags'),
          matching: find.byType(Checkbox),
        ),
      );
      await tap(find.text('Готово'));
      if (width < 900) await tap(key('open-menu'));
      expect(key('nav-tags'), findsNothing);
    });
  }
  testWidgets('Smart folder combines list, due date, status and priority', (
    tester,
  ) async {
    final list = await store.addList('Проект');
    for (final n in [1, 2, 3, 4, 5]) {
      final t = await store.createTask(
        title: 'Case $n',
        listId: n == 2 ? null : list,
        dueDate: n == 3 ? null : '2000-01-01',
        priority: n == 4 ? 1 : 3,
      );
      if (n != 5) await store.saveTask(t.copyWith(completed: true));
    }
    await start(tester);
    await tap(key('nav-smart'));
    await tap(key('add-smart'));
    await ui.enterText(key('filter-name'), 'Отчёт');
    for (final option in {
      'Список': 'Проект',
      'Срок': 'Просрочено',
      'Статус': 'Завершённые',
      'Приоритет': 'P3',
    }.entries) {
      await tap(key('filter-${option.key}'));
      await tap(find.text(option.value).last);
    }
    await tap(key('filter-save'));
    expect(find.text('Case 1'), findsOneWidget);
    for (final n in [2, 3, 4, 5]) {
      expect(find.text('Case $n'), findsNothing);
    }
  });
  for (final width in [360.0, 940.0]) {
    testWidgets('Calendar and non-overlapping editor labels at $width', (
      tester,
    ) async {
      await start(tester, width: width);
      if (key('open-menu').evaluate().isNotEmpty) await tap(key('open-menu'));
      await tap(key('nav-calendar'));
      await tap(find.byTooltip('Следующий месяц'));
      final now = DateTime.now();
      final day = DateTime(
        now.year,
        now.month + 1,
        12,
      ).toIso8601String().split('T').first;
      await tap(key('day-$day'));
      await tap(find.byTooltip('Добавить на выбранную дату'));
      await ui.enterText(key('edit-title'), 'QA дата');
      for (final item in {
        'priority': 'Приоритет',
        'recurrence': 'Повторение',
        'list': 'Список',
      }.entries) {
        final field = key('edit-${item.key}');
        await ui.ensureVisible(field);
        await ui.pumpAndSettle();
        expect(
          ui.getBottomLeft(find.text(item.value)).dy,
          lessThanOrEqualTo(ui.getTopLeft(field).dy),
        );
      }
      await tap(key('edit-priority'));
      await tap(find.text('P3 · Высокий').last);
      expect(
        ui
            .widgetList<Icon>(find.byIcon(Icons.flag))
            .any((icon) => icon.color == Colors.red),
        isTrue,
      );
      await tap(key('save-task'));
      final task = (await store.tasks()).single;
      expect(task.dueDate, day);
      expect(task.priority, 3);
      expect(find.text('QA дата'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets(
    'Native capture rejects blank input and saves exactly once without main dialog',
    (tester) async {
      const channel = MethodChannel(GlobalCapture.channelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => null);
      await start(tester, capture: GlobalCapture(channel: channel));
      Future<void> submit(String value) async {
        const codec = StandardMethodCodec();
        ByteData? response;
        await messenger.handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(MethodCall('submit', value)),
          (r) => response = r,
        );
        await tester.pumpAndSettle();
        codec.decodeEnvelope(response!);
      }

      await expectLater(submit('*daily'), throwsA(isA<PlatformException>()));
      await submit('Тест *weekly !3');
      final task = (await store.tasks()).single;
      expect(task.title, 'Тест');
      expect(task.recurrence, 'weekly');
      expect(task.priority, 3);
      expect(task.listId, isNull);
      expect(key('global-capture-input'), findsNothing);
    },
  );
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:doto/domain/tasks.dart';
import 'package:doto/ui/day_planner.dart';

class _Task extends Fake implements TaskEntry {
  _Task(
    this.title,
    this.dueDate, {
    this.dueMinutes,
    this.durationMinutes,
    this.completed = false,
    this.deleted = false,
  });

  @override
  final String title;
  @override
  final String? dueDate;
  @override
  final int? dueMinutes;
  @override
  final int? durationMinutes;
  @override
  final bool completed;
  @override
  final bool deleted;
}

Future<void> _showPlanner(
  WidgetTester tester, {
  required DateTime date,
  List<TaskEntry> tasks = const [],
  Size size = const Size(1000, 900),
  ValueChanged<TaskEntry>? onOpen,
  ValueChanged<DateTime>? onAdd,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: DayPlanner(
          tasks: tasks,
          initialDate: date,
          onOpen: onOpen ?? (_) {},
          onAdd: onAdd ?? (_) {},
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _key(String value) => find.byKey(ValueKey(value));

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void _expectMobileTarget(WidgetTester tester, Finder target) {
  final size = tester.getSize(target);
  expect(size.width, greaterThanOrEqualTo(48));
  expect(size.height, greaterThanOrEqualTo(48));
}

void main() {
  testWidgets('continuation across New Year excludes an exact midnight end', (
    tester,
  ) async {
    final night = _Task(
      'Night',
      '2027-12-31',
      dueMinutes: 1410,
      durationMinutes: 90,
    );
    final edge = _Task(
      'Edge',
      '2027-12-31',
      dueMinutes: 1410,
      durationMinutes: 30,
    );
    expect(night.scheduleLabel(), '23:30–01:00 (+1)');
    expect(edge.continuationDate, isNull);
    TaskEntry? opened;
    await _showPlanner(
      tester,
      date: DateTime(2028, 1, 1),
      tasks: [night, edge],
      onOpen: (t) => opened = t,
      size: const Size(360, 800),
    );
    expect(find.text('00:00–01:00'), findsOneWidget);
    expect(find.text('Edge'), findsNothing);
    await tester.tap(find.text('Night'));
    expect(opened, same(night));
  });
  testWidgets('Sorts times, groups hours and separates untimed tasks', (
    tester,
  ) async {
    const date = '2024-01-31';
    final tasks = <TaskEntry>[
      _Task('Поздний звонок', date, dueMinutes: 1439),
      _Task('Без срока по времени', date),
      _Task('Встреча', date, dueMinutes: 585),
      _Task('Письмо', date, dueMinutes: 545),
      _Task('Полночь', date, dueMinutes: 0),
      _Task('Ещё письмо', date, dueMinutes: 545),
      _Task('Выполненная', date, completed: true, dueMinutes: 600),
      _Task('Удалённая', date, deleted: true),
      _Task('Другой день', '2024-02-01', dueMinutes: 540),
      _Task('Нет даты', null, dueMinutes: 540),
    ];
    final originalOrder = List<TaskEntry>.of(tasks);
    await _showPlanner(tester, date: DateTime(2024, 1, 31), tasks: tasks);

    expect(find.text('По времени'), findsOneWidget);
    expect(find.text('Без времени'), findsOneWidget);
    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('09:05'), findsNWidgets(2));
    expect(find.text('09:45'), findsOneWidget);
    expect(find.text('23:59'), findsOneWidget);
    expect(_key('planner-hour-0'), findsOneWidget);
    expect(_key('planner-hour-9'), findsOneWidget);
    expect(_key('planner-hour-23'), findsOneWidget);
    expect(_key('planner-hour-10'), findsNothing);

    double top(String title) => tester.getTopLeft(find.text(title)).dy;
    expect(top('Полночь'), lessThan(top('Письмо')));
    expect(top('Письмо'), lessThan(top('Ещё письмо')));
    expect(top('Ещё письмо'), lessThan(top('Встреча')));
    expect(top('Встреча'), lessThan(top('Поздний звонок')));
    expect(
      tester.getTopLeft(find.text('Без срока по времени')).dx,
      greaterThan(tester.getTopLeft(find.text('Встреча')).dx),
    );
    expect(find.text('Выполненная'), findsNothing);
    expect(find.text('Удалённая'), findsNothing);
    expect(find.text('Другой день'), findsNothing);
    expect(find.text('Нет даты'), findsNothing);
    expect(tasks, orderedEquals(originalOrder));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Opens original tasks and adds with a date-only value', (
    tester,
  ) async {
    final timed = _Task('Позвонить', '2024-01-31', dueMinutes: 510);
    final untimed = _Task('Купить хлеб', '2024-01-31');
    final opened = <TaskEntry>[];
    final added = <DateTime>[];
    await _showPlanner(
      tester,
      date: DateTime.utc(2024, 1, 31, 23, 45),
      tasks: [timed, untimed],
      onOpen: opened.add,
      onAdd: added.add,
    );

    await _tap(tester, find.text('Позвонить'));
    await _tap(tester, find.text('Купить хлеб'));
    expect(opened, hasLength(2));
    expect(opened.first, same(timed));
    expect(opened.last, same(untimed));
    await _tap(tester, _key('planner-add'));
    expect(added.single, DateTime(2024, 1, 31));
    expect(added.single.isUtc, isFalse);

    await _tap(tester, find.byTooltip('Следующий день'));
    expect(find.text('1 февраля 2024'), findsOneWidget);
    expect(find.text('Позвонить'), findsNothing);
    expect(find.text('Нет задач со временем'), findsOneWidget);
    expect(find.text('Нет задач без времени'), findsOneWidget);
    await _tap(tester, _key('planner-add'));
    expect(added.last, DateTime(2024, 2, 1));
    await _tap(tester, find.byTooltip('Предыдущий день'));
    expect(find.text('31 января 2024'), findsOneWidget);
    expect(find.text('Купить хлеб'), findsOneWidget);
    expect(opened, hasLength(2));
  });

  testWidgets('Week selection crosses a month and survives resizing', (
    tester,
  ) async {
    final added = <DateTime>[];
    await _showPlanner(
      tester,
      date: DateTime(2024, 1, 31),
      size: const Size(390, 800),
      tasks: [
        _Task('Январская', '2024-01-31'),
        _Task('Февральская', '2024-02-04', dueMinutes: 720),
        _Task('Чтение', '2024-02-04'),
      ],
      onAdd: added.add,
    );

    expect(_key('week-2024-01-29'), findsOneWidget);
    expect(_key('week-2024-02-04'), findsOneWidget);
    expect(_key('week-2024-02-05'), findsNothing);
    expect(
      tester.widget<Semantics>(_key('week-2024-01-31')).properties.selected,
      isTrue,
    );
    await _tap(tester, _key('week-2024-02-04'));
    expect(find.text('4 февраля 2024'), findsOneWidget);
    expect(find.text('Январская'), findsNothing);
    expect(find.text('Февральская'), findsOneWidget);
    expect(
      tester.widget<Semantics>(_key('week-2024-02-04')).properties.selected,
      isTrue,
    );
    expect(
      tester.widget<Semantics>(_key('week-2024-01-31')).properties.selected,
      isFalse,
    );
    expect(find.byType(ListView), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Чтение')).dy,
      greaterThan(tester.getTopLeft(find.text('Февральская')).dy),
    );

    tester.view.physicalSize = const Size(1100, 800);
    await tester.pumpAndSettle();
    expect(find.byType(ListView), findsNWidgets(2));
    expect(find.text('4 февраля 2024'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Без времени')).dx,
      greaterThan(tester.getTopLeft(find.text('По времени')).dx),
    );
    await _tap(tester, _key('planner-add'));
    expect(added.single, DateTime(2024, 2, 4));

    tester.view.physicalSize = const Size(360, 740);
    await tester.pumpAndSettle();
    expect(find.text('4 февраля 2024'), findsOneWidget);
    await _tap(tester, find.byTooltip('Следующий день'));
    expect(_key('week-2024-02-05'), findsOneWidget);
    expect(_key('week-2024-02-04'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Month picker handles year rollover, leap day and cancellation', (
    tester,
  ) async {
    final added = <DateTime>[];
    await _showPlanner(
      tester,
      date: DateTime(2023, 12, 31),
      size: const Size(360, 760),
      tasks: [_Task('Високосный день', '2024-02-29')],
      onAdd: added.add,
    );

    await _tap(tester, _key('planner-date'));
    expect(find.text('Декабрь 2023'), findsOneWidget);
    await _tap(tester, find.byTooltip('Следующий месяц'));
    expect(find.text('Январь 2024'), findsOneWidget);
    await _tap(tester, find.byTooltip('Предыдущий месяц'));
    expect(find.text('Декабрь 2023'), findsOneWidget);
    await _tap(tester, find.byTooltip('Следующий месяц'));
    await _tap(tester, find.byTooltip('Следующий месяц'));
    expect(find.text('Февраль 2024'), findsOneWidget);
    expect(_key('month-2024-02-29'), findsOneWidget);
    expect(_key('month-2024-02-30'), findsNothing);
    _expectMobileTarget(tester, _key('month-2024-02-29'));
    await _tap(tester, _key('month-2024-02-29'));

    expect(find.byType(Dialog), findsNothing);
    expect(find.text('29 февраля 2024'), findsOneWidget);
    expect(find.text('Високосный день'), findsOneWidget);
    expect(added, isEmpty);
    await _tap(tester, _key('planner-date'));
    await _tap(tester, find.byTooltip('Следующий месяц'));
    expect(find.text('Март 2024'), findsOneWidget);
    await _tap(tester, find.text('Отмена'));
    expect(find.text('29 февраля 2024'), findsOneWidget);
    await _tap(tester, _key('planner-add'));
    expect(added.single, DateTime(2024, 2, 29));
    await _tap(tester, find.byTooltip('Следующий день'));
    expect(find.text('1 марта 2024'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Mobile controls keep 48 dp targets and both sections scroll', (
    tester,
  ) async {
    final opened = <TaskEntry>[];
    final last = _Task('Последняя задача', '2024-01-31');
    await _showPlanner(
      tester,
      date: DateTime(2024, 1, 31),
      size: const Size(320, 640),
      tasks: [
        for (var i = 0; i < 14; i++)
          _Task('Задача $i', '2024-01-31', dueMinutes: 480 + i * 5),
        last,
      ],
      onOpen: opened.add,
    );

    _expectMobileTarget(tester, _key('planner-today'));
    _expectMobileTarget(tester, _key('planner-add'));
    _expectMobileTarget(tester, _key('planner-date'));
    _expectMobileTarget(tester, _key('week-2024-01-31'));
    _expectMobileTarget(tester, find.byTooltip('Предыдущий день'));
    _expectMobileTarget(tester, find.byTooltip('Следующий день'));
    final taskTarget = find.ancestor(
      of: find.text('Задача 0'),
      matching: find.byType(InkWell),
    );
    _expectMobileTarget(tester, taskTarget);
    expect(tester.takeException(), isNull);

    final vertical = find.byWidgetPredicate(
      (widget) =>
          widget is Scrollable && widget.axisDirection == AxisDirection.down,
    );
    await tester.scrollUntilVisible(
      find.text('Последняя задача'),
      250,
      scrollable: vertical,
    );
    await tester.pumpAndSettle();
    await _tap(tester, find.text('Последняя задача'));
    expect(opened.single, same(last));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Today returns to the current local calendar date', (
    tester,
  ) async {
    final added = <DateTime>[];
    await _showPlanner(tester, date: DateTime(2001, 1, 1), onAdd: added.add);
    final before = DateUtils.dateOnly(DateTime.now());
    await _tap(tester, _key('planner-today'));
    await _tap(tester, _key('planner-add'));
    final after = DateUtils.dateOnly(DateTime.now());
    expect(added.single, anyOf(equals(before), equals(after)));
    expect(added.single.isUtc, isFalse);
    expect(tester.takeException(), isNull);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:doto/domain/tasks.dart';
import 'package:doto/ui/task_boards.dart';

class _Task extends Fake implements TaskEntry {
  _Task(
    this.id, {
    String? title,
    this.dueDate,
    this.priority,
    this.completed = false,
    this.deleted = false,
  }) : title = title ?? id;
  @override
  final String id;
  @override
  final String title;
  @override
  final String? dueDate;
  @override
  final int? priority;
  @override
  final bool completed;
  @override
  final bool deleted;
}

Finder keyed(String key) => find.byKey(ValueKey(key));
Finder inside(String group, String id) =>
    find.descendant(of: keyed('group-$group'), matching: keyed('task-$id'));

Future<void> showBoard(
  WidgetTester tester,
  List<TaskEntry> tasks, {
  double width = 1200,
  BoardMode mode = BoardMode.kanban,
  Map<String, BoardStage> stages = const {},
  Map<String, MatrixQuadrant> overrides = const {},
  ValueChanged<TaskEntry>? open,
  Future<void> Function(TaskEntry, BoardStage)? stage,
  Future<void> Function(TaskEntry, MatrixQuadrant)? matrix,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 844);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: MediaQuery(
          data: MediaQueryData(size: Size(width, 844), disableAnimations: true),
          child: TaskBoards(
            mode: mode,
            tasks: tasks,
            stages: stages,
            overrides: overrides,
            today: DateTime(2026, 12, 18, 15),
            onOpen: open ?? (_) {},
            onStageChanged: stage ?? (_, _) async {},
            onMatrixMove: matrix ?? (_, _) async {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> choose(WidgetTester tester, String id, String destination) async {
  await tester.ensureVisible(keyed('move-$id'));
  await tester.pumpAndSettle();
  await tester.tap(keyed('move-$id'));
  await tester.pumpAndSettle();
  await tester.tap(keyed('destination-$destination'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Kanban groups tasks, completion wins and trash is hidden', (
    tester,
  ) async {
    await showBoard(
      tester,
      [
        _Task('a'),
        _Task('b'),
        _Task('c', completed: true),
        _Task('trash', deleted: true),
      ],
      stages: {'b': BoardStage.doing, 'c': BoardStage.todo},
    );
    expect(inside('todo', 'a'), findsOneWidget);
    expect(inside('doing', 'b'), findsOneWidget);
    expect(inside('done', 'c'), findsOneWidget);
    expect(keyed('task-trash'), findsNothing);
    expect(
      tester.getTopLeft(keyed('group-doing')).dx,
      greaterThan(tester.getTopLeft(keyed('group-todo')).dx),
    );
  });

  testWidgets('Matrix uses calendar day, priority and explicit overrides', (
    tester,
  ) async {
    await showBoard(
      tester,
      [
        _Task('today', dueDate: '2026-12-18', priority: 2),
        _Task('late', dueDate: '2026-12-17', priority: 1),
        _Task('future', dueDate: '2026-12-19', priority: 3),
        _Task('plain'),
        _Task('manual', dueDate: '2026-12-16', priority: 3),
        _Task('finished', completed: true),
        _Task('trash', deleted: true),
      ],
      mode: BoardMode.eisenhower,
      overrides: {'manual': MatrixQuadrant.neither},
    );
    expect(inside('urgentImportant', 'today'), findsOneWidget);
    expect(inside('urgent', 'late'), findsOneWidget);
    expect(inside('important', 'future'), findsOneWidget);
    expect(inside('neither', 'plain'), findsOneWidget);
    expect(inside('neither', 'manual'), findsOneWidget);
    expect(keyed('task-finished'), findsNothing);
    expect(keyed('task-trash'), findsNothing);
  });

  for (final width in [1200.0, 390.0]) {
    testWidgets('Open, cancel and controlled Kanban move at $width dp', (
      tester,
    ) async {
      final task = _Task(
        'a',
        title:
            'Проверить подробное описание задачи и согласовать изменения с коллегами',
      );
      final opened = <TaskEntry>[];
      final moves = <BoardStage>[];
      await showBoard(
        tester,
        [task],
        width: width,
        open: opened.add,
        stage: (entry, destination) async {
          expect(entry, same(task));
          moves.add(destination);
        },
      );
      await tester.tap(find.text(task.title));
      await tester.pumpAndSettle();
      expect(opened, [task]);
      await tester.tap(keyed('move-a'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(2, 2));
      await tester.pumpAndSettle();
      expect(moves, isEmpty);
      await choose(tester, 'a', 'doing');
      expect(moves, [BoardStage.doing]);
      expect(inside('todo', 'a'), findsOneWidget);
      await showBoard(
        tester,
        [task],
        width: width,
        stages: {'a': BoardStage.doing},
      );
      expect(inside('doing', 'a'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Controlled matrix move preserves deadline at $width dp', (
      tester,
    ) async {
      final task = _Task('a', dueDate: '2026-12-18', priority: 3);
      final moves = <MatrixQuadrant>[];
      await showBoard(
        tester,
        [task],
        width: width,
        mode: BoardMode.eisenhower,
        matrix: (entry, destination) async {
          expect(entry, same(task));
          moves.add(destination);
        },
      );
      await choose(tester, 'a', 'neither');
      expect(moves, [MatrixQuadrant.neither]);
      expect(task.dueDate, '2026-12-18');
      expect(inside('urgentImportant', 'a'), findsOneWidget);
      await showBoard(
        tester,
        [task],
        width: width,
        mode: BoardMode.eisenhower,
        overrides: {'a': MatrixQuadrant.neither},
      );
      expect(inside('neither', 'a'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Desktop long press drag requests one move', (tester) async {
    final moves = <BoardStage>[];
    await showBoard(
      tester,
      [_Task('a')],
      stage: (_, stage) async {
        moves.add(stage);
      },
    );
    final gesture = await tester.startGesture(
      tester.getCenter(keyed('task-a')),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await gesture.moveTo(tester.getCenter(keyed('group-doing')));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(moves, [BoardStage.doing]);
  });

  testWidgets('Failed move shows an error and leaves task in place', (
    tester,
  ) async {
    await showBoard(
      tester,
      [_Task('a')],
      width: 390,
      stage: (_, _) async {
        throw StateError('failed');
      },
    );
    await choose(tester, 'a', 'done');
    expect(find.textContaining('Не удалось переместить'), findsOneWidget);
    expect(inside('todo', 'a'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('390 dp stacks sections and wraps long Cyrillic titles', (
    tester,
  ) async {
    final title = List.filled(
      12,
      'Подготовить документацию для согласования',
    ).join(' ');
    await showBoard(
      tester,
      [_Task('a', title: title)],
      width: 390,
      mode: BoardMode.eisenhower,
    );
    expect(find.text(title), findsOneWidget);
    expect(find.text('Нет задач'), findsNWidgets(3));
    expect(
      tester.getTopLeft(keyed('group-important')).dy,
      greaterThan(tester.getTopLeft(keyed('group-urgentImportant')).dy),
    );
    await tester.ensureVisible(keyed('move-a'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}

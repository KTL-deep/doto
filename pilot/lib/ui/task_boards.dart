import 'package:flutter/material.dart';
import 'package:doto/domain/tasks.dart';

enum BoardMode { kanban, eisenhower }

enum BoardStage {
  todo('К выполнению'),
  doing('В работе'),
  done('Готово');

  const BoardStage(this.label);
  final String label;
}

enum MatrixQuadrant {
  urgentImportant('Срочно и важно'),
  important('Важно, но не срочно'),
  urgent('Срочно, но не важно'),
  neither('Не срочно и не важно');

  const MatrixQuadrant(this.label);
  final String label;
}

class TaskBoards extends StatefulWidget {
  TaskBoards({
    super.key,
    required this.mode,
    required List<TaskEntry> tasks,
    required Map<String, BoardStage> stages,
    required this.today,
    required this.onOpen,
    required this.onStageChanged,
    required this.onMatrixMove,
    Map<String, MatrixQuadrant> overrides = const {},
  }) : tasks = List.unmodifiable(tasks),
       stages = Map.unmodifiable(stages),
       overrides = Map.unmodifiable(overrides);

  final BoardMode mode;
  final List<TaskEntry> tasks;
  final Map<String, BoardStage> stages;
  final Map<String, MatrixQuadrant> overrides;
  final DateTime today;
  final ValueChanged<TaskEntry> onOpen;
  final Future<void> Function(TaskEntry, BoardStage) onStageChanged;
  final Future<void> Function(TaskEntry, MatrixQuadrant) onMatrixMove;

  @override
  State<TaskBoards> createState() => _TaskBoardsState();
}

class _TaskBoardsState extends State<TaskBoards> {
  final _pending = <String>{};
  String? _error;

  bool get _kanban => widget.mode == BoardMode.kanban;
  List<Enum> get _groups => _kanban ? BoardStage.values : MatrixQuadrant.values;
  String _label(Enum group) =>
      group is BoardStage ? group.label : (group as MatrixQuadrant).label;

  Enum _group(TaskEntry task) {
    if (_kanban) {
      return task.completed
          ? BoardStage.done
          : widget.stages[task.id] ?? BoardStage.todo;
    }
    final override = widget.overrides[task.id];
    if (override != null) return override;
    final due = DateTime.tryParse(task.dueDate ?? '');
    final now = widget.today;
    final urgent =
        due != null &&
        !DateTime(
          due.year,
          due.month,
          due.day,
        ).isAfter(DateTime(now.year, now.month, now.day));
    final important = (task.priority ?? 0) >= 2;
    if (important) {
      return urgent ? MatrixQuadrant.urgentImportant : MatrixQuadrant.important;
    }
    return urgent ? MatrixQuadrant.urgent : MatrixQuadrant.neither;
  }

  bool _eligible(TaskEntry task) =>
      !task.deleted && (_kanban || !task.completed);

  TaskEntry? _find(String id) {
    for (final task in widget.tasks) {
      if (task.id == id && _eligible(task)) return task;
    }
    return null;
  }

  Future<void> _move(String id, Enum destination) async {
    if (!mounted || _pending.contains(id) || !_groups.contains(destination)) {
      return;
    }
    final task = _find(id);
    if (task == null || _group(task) == destination) return;
    setState(() {
      _pending.add(id);
      _error = null;
    });
    try {
      if (destination is BoardStage) {
        await widget.onStageChanged(task, destination);
      } else {
        await widget.onMatrixMove(task, destination as MatrixQuadrant);
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _error =
              'Не удалось переместить задачу «${task.title}». Повторите попытку.',
        );
      }
    } finally {
      if (mounted) setState(() => _pending.remove(id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final groups = {for (final group in _groups) group: <TaskEntry>[]};
    for (final task in widget.tasks.where(_eligible)) {
      groups[_group(task)]!.add(task);
    }
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final columns = _kanban ? 3 : 2;
        final stacked = width < columns * 280 + 24;
        final available = (width - 24).clamp(0.0, double.infinity).toDouble();
        final sectionWidth = stacked
            ? available
            : (available - 12 * (columns - 1)) / columns;
        return SizedBox(
          width: width,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_error != null) ...[
                  Semantics(
                    liveRegion: true,
                    child: Material(
                      color: colors.errorContainer,
                      borderRadius: BorderRadius.circular(12),
                      child: Row(
                        children: [
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Text(
                                _error!,
                                style: TextStyle(
                                  color: colors.onErrorContainer,
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Закрыть сообщение',
                            onPressed: () => setState(() => _error = null),
                            icon: const Icon(Icons.close),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    for (final entry in groups.entries)
                      SizedBox(
                        width: sectionWidth,
                        child: _section(entry.key, entry.value),
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _section(Enum group, List<TaskEntry> tasks) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return DragTarget<String>(
      key: ValueKey('group-${group.name}'),
      onWillAcceptWithDetails: (details) {
        final task = _find(details.data);
        return task != null &&
            !_pending.contains(task.id) &&
            _group(task) != group;
      },
      onAcceptWithDetails: (details) => _move(details.data, group),
      builder: (context, candidates, rejected) => DecoratedBox(
        decoration: BoxDecoration(
          color: candidates.isEmpty
              ? colors.surfaceContainerLow
              : colors.primaryContainer,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: candidates.isEmpty ? colors.outlineVariant : colors.primary,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        _label(group),
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text('${tasks.length}', style: theme.textTheme.labelLarge),
                ],
              ),
              const SizedBox(height: 8),
              if (tasks.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Text(
                    'Нет задач',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: colors.onSurfaceVariant),
                  ),
                ),
              for (final task in tasks) _card(task, group),
            ],
          ),
        ),
      ),
    );
  }

  Widget _card(TaskEntry task, Enum group) {
    final busy = _pending.contains(task.id);
    final reduced = MediaQuery.disableAnimationsOf(context);
    final title = task.title.trim().isEmpty ? 'Без названия' : task.title;
    final card = Card(
      key: ValueKey('task-${task.id}'),
      margin: const EdgeInsets.symmetric(vertical: 4),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: busy ? null : () => widget.onOpen(task),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 52),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Text(
                      title,
                      softWrap: true,
                      style: TextStyle(
                        decoration: task.completed
                            ? TextDecoration.lineThrough
                            : null,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (busy)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Icon(Icons.hourglass_top, semanticLabel: 'Сохранение'),
            )
          else
            PopupMenuButton<Enum>(
              key: ValueKey('move-${task.id}'),
              tooltip: 'Переместить задачу «$title»',
              icon: const Icon(Icons.more_vert),
              popUpAnimationStyle: reduced ? AnimationStyle.noAnimation : null,
              onSelected: (destination) => _move(task.id, destination),
              itemBuilder: (_) => [
                for (final destination in _groups)
                  if (destination != group)
                    PopupMenuItem<Enum>(
                      key: ValueKey('destination-${destination.name}'),
                      value: destination,
                      child: Text(_label(destination)),
                    ),
              ],
            ),
        ],
      ),
    );
    if (busy) return card;
    return LongPressDraggable<String>(
      key: ValueKey('drag-${task.id}'),
      data: task.id,
      maxSimultaneousDrags: 1,
      feedback: Material(
        elevation: 6,
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          width: 220,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Text(title, maxLines: 3, overflow: TextOverflow.ellipsis),
          ),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.4, child: card),
      child: card,
    );
  }
}

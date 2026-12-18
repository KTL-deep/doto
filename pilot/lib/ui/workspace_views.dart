part of '../main.dart';

extension _Board on _HomeState {
  Future<void> _column([String? id]) async {
    final name = await _name(
      id == null ? 'Новая колонка' : 'Название колонки',
      layout.columns.values,
      initial: layout.columns[id] ?? '',
    );
    if (!mounted || name == null) return;
    _changeLayout(
      () =>
          layout.columns[id ??
                  DateTime.now().microsecondsSinceEpoch.toString()] =
              name,
    );
  }

  Widget _board(List<TaskEntry> tasks) {
    final groups = {for (final id in layout.columns.keys) id: <TaskEntry>[]};
    for (final task in tasks) {
      groups[layout.column(task)]!.add(task);
    }
    final ids = [...groups.keys.where((id) => id != 'done'), 'done'];
    return Column(
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const ValueKey('new-column'),
            onPressed: () => _column(),
            icon: const Icon(Icons.add),
            label: const Text('Новая колонка'),
          ),
        ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, box) => ListView.builder(
              scrollDirection: Axis.horizontal,
              itemExtent: box.maxWidth.clamp(160.0, 300.0),
              itemCount: ids.length,
              itemBuilder: (context, index) {
                final id = ids[index];
                final items = groups[id]!;
                return DragTarget<TaskEntry>(
                  onAcceptWithDetails: (details) =>
                      _changeBoardStage(details.data, id),
                  builder: (context, hover, _) => Card(
                    color: hover.isEmpty
                        ? Theme.of(context).colorScheme.surfaceContainerLow
                        : Theme.of(context).colorScheme.secondaryContainer,
                    child: Column(
                      children: [
                        Row(
                          children: [
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                '${layout.columns[id]} · ${items.length}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            PopupMenuButton<String>(
                              tooltip: 'Настроить колонку',
                              onSelected: (action) {
                                if (action == 'rename') {
                                  _column(id);
                                  return;
                                }
                                _changeLayout(() {
                                  layout.columns.remove(id);
                                  layout.placements.removeWhere(
                                    (_, v) => v == id,
                                  );
                                });
                              },
                              itemBuilder: (_) => [
                                const PopupMenuItem(
                                  value: 'rename',
                                  child: Text('Переименовать'),
                                ),
                                if (!const {
                                  'todo',
                                  'doing',
                                  'done',
                                }.contains(id))
                                  PopupMenuItem(
                                    value: 'remove',
                                    child: Text(
                                      'Удалить колонку и перенести задачи в «${layout.columns['doing']}»',
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                        Expanded(
                          child: ListView.builder(
                            itemCount: items.length,
                            itemBuilder: (ctx, i) {
                              final task = items[i];
                              return LongPressDraggable<TaskEntry>(
                                data: task,
                                feedback: Material(
                                  child: SizedBox(
                                    width: 200,
                                    child: Text(
                                      task.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ),
                                child: Card(
                                  child: ListTile(
                                    contentPadding: const EdgeInsets.only(
                                      left: 8,
                                    ),
                                    minLeadingWidth: 20,
                                    horizontalTitleGap: 4,
                                    leading: _flag(task.priority),
                                    title: Text(task.title),
                                    onTap: () => _open(_Draft.edit(task)),
                                    subtitle: Text(
                                      [
                                        if (task.dueDate != null)
                                          _dateLabel(task.dueDate!),
                                        if (task.priority != null)
                                          'P${task.priority}',
                                        if (task.completed) 'Завершено',
                                      ].join(' · '),
                                    ),
                                    trailing: PopupMenuButton<String>(
                                      key: ValueKey('move-${task.id}'),
                                      tooltip: 'Переместить',
                                      onSelected: (value) =>
                                          _changeBoardStage(task, value),
                                      itemBuilder: (_) => [
                                        for (final to in ids)
                                          if (to != id)
                                            PopupMenuItem(
                                              value: to,
                                              child: Text(layout.columns[to]!),
                                            ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _MonthView extends StatefulWidget {
  const _MonthView({
    required this.tasks,
    required this.onOpen,
    required this.onAdd,
  });
  final List<TaskEntry> tasks;
  final ValueChanged<TaskEntry> onOpen;
  final ValueChanged<DateTime> onAdd;
  @override
  State<_MonthView> createState() => _MonthViewState();
}

class _MonthViewState extends State<_MonthView> {
  DateTime selected = DateTime.now();
  static const months = [
    'Январь',
    'Февраль',
    'Март',
    'Апрель',
    'Май',
    'Июнь',
    'Июль',
    'Август',
    'Сентябрь',
    'Октябрь',
    'Ноябрь',
    'Декабрь',
  ];
  void shift(int delta) => setState(
    () => selected = DateTime(selected.year, selected.month + delta),
  );
  @override
  Widget build(BuildContext context) {
    final first = DateTime(selected.year, selected.month);
    final days = DateUtils.getDaysInMonth(first.year, first.month);
    final byDay = <String, List<TaskEntry>>{};
    for (final task in widget.tasks) {
      if (task.dueDate != null) (byDay[task.dueDate!] ??= []).add(task);
      final next = task.continuationDate;
      if (next != null) (byDay[next] ??= []).add(task);
    }
    final items = byDay[_day(selected)] ?? [];
    final scheme = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(8),
      children: [
        Row(
          children: [
            IconButton(
              tooltip: 'Предыдущий месяц',
              onPressed: () => shift(-1),
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Text(
                '${months[first.month - 1]} ${first.year}',
                textAlign: TextAlign.center,
              ),
            ),
            IconButton(
              tooltip: 'Следующий месяц',
              onPressed: () => shift(1),
              icon: const Icon(Icons.chevron_right),
            ),
            IconButton(
              tooltip: 'К сегодняшнему дню',
              onPressed: () => setState(() => selected = DateTime.now()),
              icon: const Icon(Icons.today),
            ),
          ],
        ),
        Row(
          children: [
            for (final name in const ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'])
              Expanded(child: Center(child: Text(name))),
          ],
        ),
        for (int start = 2 - first.weekday; start <= days; start += 7)
          Row(
            children: [
              for (int i = 0; i < 7; i++)
                Expanded(
                  child: SizedBox(
                    height: 48,
                    child: start + i < 1 || start + i > days
                        ? null
                        : cell(
                            DateTime(first.year, first.month, start + i),
                            byDay,
                            scheme,
                          ),
                  ),
                ),
            ],
          ),
        const Divider(),
        Row(
          children: [
            Expanded(child: Text('${_day(selected)} · ${items.length} задач')),
            IconButton(
              tooltip: 'Добавить на выбранную дату',
              onPressed: () => widget.onAdd(selected),
              icon: const Icon(Icons.add),
            ),
          ],
        ),
        for (final task in items)
          ListTile(
            title: Text(task.title),
            leading: _flag(task.priority),
            subtitle: task.durationMinutes == null && task.dueMinutes == null
                ? null
                : Text(
                    task.scheduleLabel(
                      continuation: task.dueDate != _day(selected),
                    ),
                  ),
            onTap: () => widget.onOpen(task),
          ),
      ],
    );
  }

  Widget cell(
    DateTime date,
    Map<String, List<TaskEntry>> byDay,
    ColorScheme scheme,
  ) {
    final active = DateUtils.isSameDay(selected, date);
    final count = byDay[_day(date)]?.length ?? 0;
    return Semantics(
      selected: active,
      label: '${_day(date)}, задач $count',
      child: Material(
        color: active ? scheme.primaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          key: ValueKey('day-${_day(date)}'),
          onTap: () => setState(() => selected = date),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                '${date.day}',
                style: TextStyle(
                  color: active ? scheme.onPrimaryContainer : scheme.onSurface,
                ),
              ),
              if (count > 0)
                Icon(
                  Icons.circle,
                  size: 6,
                  color: active ? scheme.onPrimaryContainer : scheme.primary,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

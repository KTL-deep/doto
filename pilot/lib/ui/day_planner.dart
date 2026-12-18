import 'package:flutter/material.dart';
import 'package:doto/domain/tasks.dart';

const _months = <String>[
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

const _monthsGenitive = <String>[
  'января',
  'февраля',
  'марта',
  'апреля',
  'мая',
  'июня',
  'июля',
  'августа',
  'сентября',
  'октября',
  'ноября',
  'декабря',
];

const _weekdays = <String>['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];
const _fullWeekdays = <String>[
  'Понедельник',
  'Вторник',
  'Среда',
  'Четверг',
  'Пятница',
  'Суббота',
  'Воскресенье',
];

String _two(int value) => value.toString().padLeft(2, '0');

String _iso(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${_two(date.month)}-${_two(date.day)}';

String _dateLabel(DateTime date) =>
    '${date.day} ${_monthsGenitive[date.month - 1]} ${date.year}';

DateTime _shiftDay(DateTime date, int offset) =>
    DateTime(date.year, date.month, date.day + offset);

Widget _arrow(String tooltip, IconData icon, VoidCallback onPressed) {
  return SizedBox.square(
    dimension: 48,
    child: IconButton(tooltip: tooltip, icon: Icon(icon), onPressed: onPressed),
  );
}

class DayPlanner extends StatefulWidget {
  const DayPlanner({
    required this.tasks,
    required this.initialDate,
    required this.onOpen,
    required this.onAdd,
    super.key,
  });

  final List<TaskEntry> tasks;
  final DateTime initialDate;
  final ValueChanged<TaskEntry> onOpen;
  final ValueChanged<DateTime> onAdd;

  @override
  State<DayPlanner> createState() => _DayPlannerState();
}

class _DayPlannerState extends State<DayPlanner> {
  late DateTime _day;

  @override
  void initState() {
    super.initState();
    _day = DateUtils.dateOnly(widget.initialDate);
  }

  void _select(DateTime date) {
    final next = DateUtils.dateOnly(date);
    if (next != _day) {
      setState(() => _day = next);
    }
  }

  Future<void> _pickDate() async {
    final result = await showDialog<DateTime>(
      context: context,
      barrierLabel: 'Закрыть календарь',
      builder: (context) => _MonthPicker(selected: _day),
    );
    if (mounted && result != null) {
      _select(result);
    }
  }

  Widget _header(BuildContext context, bool wide) {
    final theme = Theme.of(context);
    final navigation = Row(
      children: [
        _arrow(
          'Предыдущий день',
          Icons.chevron_left,
          () => _select(_shiftDay(_day, -1)),
        ),
        Expanded(
          child: Tooltip(
            message: 'Выбрать дату',
            child: TextButton(
              key: const ValueKey('planner-date'),
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 48),
                padding: const EdgeInsets.symmetric(horizontal: 4),
              ),
              onPressed: _pickDate,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.calendar_month_outlined, size: 21),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      _dateLabel(_day),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        _arrow(
          'Следующий день',
          Icons.chevron_right,
          () => _select(_shiftDay(_day, 1)),
        ),
      ],
    );

    final actions = Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 4,
      children: [
        TextButton.icon(
          key: const ValueKey('planner-today'),
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: () => _select(DateTime.now()),
          icon: const Icon(Icons.today_outlined, size: 20),
          label: const Text('Сегодня'),
        ),
        FilledButton.icon(
          key: const ValueKey('planner-add'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 16),
          ),
          onPressed: () => widget.onAdd(_day),
          icon: const Icon(Icons.add, size: 21),
          label: const Text('Добавить'),
        ),
      ],
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
          child: wide
              ? Row(
                  children: [
                    Expanded(child: navigation),
                    const SizedBox(width: 16),
                    Flexible(child: actions),
                  ],
                )
              : Column(children: [navigation, actions]),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: _CalendarGrid(
            first: _shiftDay(_day, 1 - _day.weekday),
            count: 7,
            selected: _day,
            week: true,
            onSelect: _select,
          ),
        ),
        const Divider(height: 1),
      ],
    );
  }

  List<Widget> _section(
    BuildContext context,
    List<TaskEntry> entries, {
    required bool timed,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final result = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(4, 18, 4, 12),
        child: Semantics(
          header: true,
          child: Row(
            children: [
              Icon(
                timed ? Icons.schedule : Icons.event_note_outlined,
                size: 21,
                color: colors.primary,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  timed ? 'По времени' : 'Без времени',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text('${entries.length}', style: theme.textTheme.labelLarge),
            ],
          ),
        ),
      ),
    ];

    if (entries.isEmpty) {
      result.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 8, 4, 20),
          child: Text(
            timed ? 'Нет задач со временем' : 'Нет задач без времени',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ),
      );
      return result;
    }

    int? previousHour;
    for (final task in entries) {
      final continuing = task.dueDate != _iso(_day);
      final minutes = continuing ? 0 : task.dueMinutes;
      if (minutes != null && minutes ~/ 60 != previousHour) {
        final hour = minutes ~/ 60;
        previousHour = hour;
        result.add(
          Padding(
            key: ValueKey('planner-hour-$hour'),
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
            child: Row(
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    '${_two(hour)}:00 – ${_two(hour)}:59',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                const Expanded(child: Divider(height: 1)),
              ],
            ),
          ),
        );
      }
      result.add(
        _TaskRow(task: task, onOpen: widget.onOpen, continuing: continuing),
      );
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final date = _iso(_day);
    final untimed = <TaskEntry>[];
    final byMinute = <int, List<TaskEntry>>{};
    for (final task in widget.tasks) {
      if (task.deleted || task.completed) continue;
      final continuing = task.dueDate != date;
      if (continuing && task.continuationDate != date) continue;
      final minutes = continuing ? 0 : task.dueMinutes;
      if (minutes == null) {
        untimed.add(task);
      } else {
        (byMinute[minutes] ??= <TaskEntry>[]).add(task);
      }
    }
    final minutes = byMinute.keys.toList()..sort();
    final timed = <TaskEntry>[
      for (final minute in minutes) ...byMinute[minute]!,
    ];
    final timedRows = _section(context, timed, timed: true);
    final untimedRows = _section(context, untimed, timed: false);

    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1120),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide = constraints.maxWidth >= 760;
                final scaled = MediaQuery.textScalerOf(context).scale(16);
                final fixedHeader =
                    constraints.hasBoundedHeight &&
                    constraints.maxHeight >= 240 + scaled * 7;
                final header = _header(context, wide);

                Widget pane(String name, List<Widget> rows) {
                  const padding = EdgeInsets.fromLTRB(16, 0, 16, 24);
                  if (!fixedHeader) {
                    return Padding(
                      padding: padding,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: rows,
                      ),
                    );
                  }
                  return ListView(
                    key: ValueKey('planner-$name-$date'),
                    primary: false,
                    padding: padding,
                    children: rows,
                  );
                }

                final agenda = wide
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(flex: 6, child: pane('timed', timedRows)),
                          if (fixedHeader) const VerticalDivider(width: 1),
                          Expanded(
                            flex: 5,
                            child: pane('untimed', untimedRows),
                          ),
                        ],
                      )
                    : pane('agenda', [
                        ...timedRows,
                        const SizedBox(height: 8),
                        const Divider(height: 1),
                        ...untimedRows,
                      ]);

                if (!fixedHeader) {
                  return SingleChildScrollView(
                    key: ValueKey('planner-scroll-$date'),
                    child: Column(children: [header, agenda]),
                  );
                }
                return Column(
                  children: [
                    header,
                    Expanded(child: agenda),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _TaskRow extends StatelessWidget {
  const _TaskRow({
    required this.task,
    required this.onOpen,
    required this.continuing,
  });
  final bool continuing;

  final TaskEntry task;
  final ValueChanged<TaskEntry> onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final minutes = task.dueMinutes;
    final radius = BorderRadius.circular(14);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: colors.surfaceContainerLow,
        borderRadius: radius,
        child: Semantics(
          button: true,
          child: InkWell(
            borderRadius: radius,
            onTap: () => onOpen(task),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 56),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    if (minutes != null || task.durationMinutes != null) ...[
                      Flexible(
                        child: Text(
                          task.scheduleLabel(continuation: continuing),
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: colors.primary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 14),
                    ],
                    Expanded(
                      child: Text(task.title, style: theme.textTheme.bodyLarge),
                    ),
                    const SizedBox(width: 8),
                    Icon(
                      Icons.chevron_right,
                      size: 20,
                      color: colors.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CalendarGrid extends StatelessWidget {
  const _CalendarGrid({
    required this.first,
    required this.count,
    required this.selected,
    required this.week,
    required this.onSelect,
  });

  final DateTime first;
  final int count;
  final DateTime selected;
  final bool week;
  final ValueChanged<DateTime> onSelect;

  Widget _cell(BuildContext context, DateTime date, DateTime today) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final chosen = DateUtils.isSameDay(date, selected);
    final current = DateUtils.isSameDay(date, today);
    final foreground = chosen ? colors.onPrimary : colors.onSurface;
    final radius = BorderRadius.circular(14);
    final label =
        '${_fullWeekdays[date.weekday - 1]}, ${_dateLabel(date)}'
        '${current ? ', сегодня' : ''}';

    return Semantics(
      key: ValueKey('${week ? 'week' : 'month'}-${_iso(date)}'),
      button: true,
      selected: chosen,
      excludeSemantics: true,
      label: label,
      onTap: () => onSelect(date),
      child: Material(
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: current
              ? BorderSide(
                  color: chosen ? colors.onPrimary : colors.primary,
                  width: 2,
                )
              : BorderSide.none,
        ),
        color: chosen ? colors.primary : Colors.transparent,
        child: InkWell(
          borderRadius: radius,
          onTap: () => onSelect(date),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: week ? 64 : 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (week) ...[
                    Text(
                      _weekdays[date.weekday - 1],
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: foreground,
                      ),
                    ),
                    const SizedBox(height: 3),
                  ],
                  Text(
                    '${date.day}',
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: foreground,
                      fontWeight: chosen ? FontWeight.w800 : FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Container(
                    width: 14,
                    height: 3,
                    decoration: BoxDecoration(
                      color: chosen ? foreground : Colors.transparent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final offset = first.weekday - 1;
    final today = DateTime.now();
    return LayoutBuilder(
      builder: (context, constraints) {
        final textSize = MediaQuery.textScalerOf(context).scale(16);
        final minimum = (textSize * 2.4).clamp(48.0, double.infinity) * 7;
        final width = constraints.maxWidth < minimum
            ? minimum.toDouble()
            : constraints.maxWidth;
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          reverse: selected.weekday > 4,
          child: SizedBox(
            width: width,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!week)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      children: [
                        for (final name in _weekdays)
                          Expanded(
                            child: Text(
                              name,
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.labelMedium,
                            ),
                          ),
                      ],
                    ),
                  ),
                for (var start = 0; start < count + offset; start += 7)
                  Row(
                    children: [
                      for (var column = 0; column < 7; column++)
                        Expanded(
                          child:
                              start + column < offset ||
                                  start + column >= offset + count
                              ? const SizedBox.shrink()
                              : _cell(
                                  context,
                                  _shiftDay(first, start + column - offset),
                                  today,
                                ),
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
}

class _MonthPicker extends StatefulWidget {
  const _MonthPicker({required this.selected});

  final DateTime selected;

  @override
  State<_MonthPicker> createState() => _MonthPickerState();
}

class _MonthPickerState extends State<_MonthPicker> {
  late DateTime _month = DateTime(widget.selected.year, widget.selected.month);

  void _move(int delta) {
    setState(() => _month = DateTime(_month.year, _month.month + delta));
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
      child: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(4, 12, 4, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  _arrow(
                    'Предыдущий месяц',
                    Icons.chevron_left,
                    () => _move(-1),
                  ),
                  Expanded(
                    child: Semantics(
                      header: true,
                      liveRegion: true,
                      child: Text(
                        '${_months[_month.month - 1]} ${_month.year}',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                  _arrow(
                    'Следующий месяц',
                    Icons.chevron_right,
                    () => _move(1),
                  ),
                ],
              ),
              _CalendarGrid(
                first: _month,
                count: DateUtils.getDaysInMonth(_month.year, _month.month),
                selected: widget.selected,
                week: false,
                onSelect: (date) => Navigator.of(context).pop(date),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Отмена'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

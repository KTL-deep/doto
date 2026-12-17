import 'dart:async';

import 'package:flutter/material.dart';

import '../productivity/store.dart';

enum ProductivityMode { focus, habits }

class ProductivityScreen extends StatefulWidget {
  const ProductivityScreen({
    super.key,
    required this.store,
    required this.mode,
  });

  final ProductivityStore store;
  final ProductivityMode mode;

  @override
  State<ProductivityScreen> createState() => _ProductivityScreenState();
}

class _ProductivityScreenState extends State<ProductivityScreen>
    with WidgetsBindingObserver {
  Timer? _timer;
  FocusState? _focus;
  HabitCalendar? _calendar;
  String? _error;
  bool _busy = false;
  bool _foreground = true;
  bool _reloadQueued = false;
  int _generation = 0;

  bool get _isFocus => widget.mode == ProductivityMode.focus;
  bool get _loaded => _isFocus ? _focus != null : _calendar != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void didUpdateWidget(ProductivityScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store || oldWidget.mode != widget.mode) {
      _generation++;
      _timer?.cancel();
      _focus = null;
      _calendar = null;
      _busy = false;
      _reloadQueued = false;
      _refresh();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _timer?.cancel();
    if (_foreground) {
      if (_busy) {
        _reloadQueued = true;
      } else {
        _refresh();
      }
    }
  }

  @override
  void dispose() {
    _generation++;
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _refresh([Future<void> Function()? action]) async {
    if (!mounted || _busy) return;
    final generation = _generation;
    final store = widget.store;
    final focusMode = _isFocus;
    _timer?.cancel();
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      if (action != null) await action();
      if (!mounted || generation != _generation) return;
      if (focusMode) {
        final value = await store.focus();
        if (mounted && generation == _generation) _focus = value;
      } else {
        await store.reconcile();
        final value = await store.habits();
        if (mounted && generation == _generation) _calendar = value;
      }
    } on ProductivityException catch (e) {
      error = e.message;
    } catch (_) {
      error = 'Не удалось прочитать или сохранить данные. Повторите попытку.';
    } finally {
      if (mounted && generation == _generation) {
        setState(() {
          _busy = false;
          _error = error;
        });
        if (_reloadQueued && _foreground) {
          _reloadQueued = false;
          _refresh();
        } else if (_foreground && error == null) {
          _schedule();
        }
      }
    }
  }

  void _schedule() {
    _timer?.cancel();
    if (!mounted || !_foreground || _busy) return;
    final now = widget.store.now.toLocal();
    final midnight = DateTime(now.year, now.month, now.day + 1);
    var delay = midnight.difference(now);
    if (_isFocus && _focus?.status == FocusStatus.running) {
      final left = _focus!.remainingAt(now);
      final untilTick = left.inMicroseconds % Duration.microsecondsPerSecond;
      final tick = left == Duration.zero
          ? Duration.zero
          : Duration(
              microseconds: untilTick == 0
                  ? Duration.microsecondsPerSecond
                  : untilTick,
            );
      if (tick < delay) delay = tick;
    }
    _timer = Timer(delay, () {
      if (!mounted || !_foreground) return;
      final at = widget.store.now;
      final shownDay = _isFocus ? _focus?.history.first.date : _calendar?.today;
      if (calendarDay(at) != shownDay ||
          (_isFocus &&
              _focus?.status == FocusStatus.running &&
              _focus!.remainingAt(at) == Duration.zero)) {
        _refresh();
      } else {
        setState(() {});
        _schedule();
      }
    });
  }

  Future<void> _addHabit() async {
    final generation = _generation;
    final name = await showDialog<String>(
      context: context,
      builder: (context) => const _HabitDialog(),
    );
    if (!mounted || generation != _generation || name == null) return;
    await _refresh(() async {
      await widget.store.addHabit(name);
    });
  }

  Future<void> _archive(Habit habit) async {
    final generation = _generation;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('В архив?'),
        content: Text(
          '«${habit.name}» исчезнет из списка. История сохранится.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('В архив'),
          ),
        ],
      ),
    );
    if (!mounted || generation != _generation || confirmed != true) return;
    await _refresh(() => widget.store.archiveHabit(habit.id));
  }

  Future<void> _configure(FocusState state) async {
    final generation = _generation;
    final values = await showDialog<List<int>>(
      context: context,
      builder: (context) => _DurationDialog(state: state),
    );
    if (!mounted || generation != _generation || values == null) return;
    await _refresh(
      () => widget.store.configureFocus(
        focusMinutes: values[0],
        breakMinutes: values[1],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_isFocus ? 'Фокус' : 'Привычки')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Column(
              children: [
                SizedBox(
                  height: 4,
                  child: _busy && _loaded
                      ? const LinearProgressIndicator()
                      : null,
                ),
                if (_error != null)
                  MaterialBanner(
                    content: Semantics(liveRegion: true, child: Text(_error!)),
                    actions: [
                      TextButton(
                        onPressed: _busy ? null : () => _refresh(),
                        child: const Text('Повторить'),
                      ),
                    ],
                  ),
                Expanded(
                  child: !_loaded
                      ? Center(
                          child: _busy
                              ? const CircularProgressIndicator(
                                  semanticsLabel: 'Загрузка',
                                )
                              : const Text('Данные недоступны'),
                        )
                      : _isFocus
                      ? _focusBody(_focus!)
                      : _habitsBody(_calendar!),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _focusBody(FocusState state) {
    final theme = Theme.of(context);
    final running = state.status == FocusStatus.running;
    final paused = state.status == FocusStatus.paused;
    final idle = state.status == FocusStatus.idle;
    final seconds =
        (state.remainingAt(widget.store.now).inMicroseconds +
            Duration.microsecondsPerSecond -
            1) ~/
        Duration.microsecondsPerSecond;
    final minutes = seconds ~/ 60;
    final rest = seconds % 60;
    final label = running
        ? 'Пауза'
        : paused
        ? 'Продолжить'
        : 'Начать';
    final action = running
        ? widget.store.pause
        : paused
        ? widget.store.resume
        : widget.store.start;
    final total = state.history.fold<int>(0, (sum, day) => sum + day.minutes);
    final count = state.history.fold<int>(0, (sum, day) => sum + day.count);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Semantics(
                  header: true,
                  liveRegion: true,
                  child: Text(
                    state.phase == FocusPhase.focus
                        ? 'Время фокуса'
                        : 'Перерыв',
                    style: theme.textTheme.headlineSmall,
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  running
                      ? 'Идёт отсчёт'
                      : paused
                      ? 'На паузе'
                      : 'Готов к запуску',
                ),
                const SizedBox(height: 16),
                Semantics(
                  label: 'Осталось $minutes мин. $rest сек.',
                  excludeSemantics: true,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '${minutes.toString().padLeft(2, '0')}:${rest.toString().padLeft(2, '0')}',
                      key: const ValueKey('focus-time'),
                      style: theme.textTheme.displayLarge?.copyWith(
                        fontSize: 72,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                LinearProgressIndicator(
                  value: (1 - seconds / (state.phaseMinutes * 60))
                      .clamp(0.0, 1.0)
                      .toDouble(),
                  semanticsLabel: 'Прогресс текущего этапа',
                ),
                const SizedBox(height: 24),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      key: const ValueKey('focus-action'),
                      onPressed: _busy ? null : () => _refresh(action),
                      icon: Icon(running ? Icons.pause : Icons.play_arrow),
                      label: Text(label),
                    ),
                    OutlinedButton.icon(
                      onPressed: _busy || idle
                          ? null
                          : () => _refresh(widget.store.reset),
                      icon: const Icon(Icons.restart_alt),
                      label: const Text('Сбросить'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          title: const Text('Длительность'),
          subtitle: Text(
            'Фокус ${state.focusMinutes} мин · Перерыв ${state.breakMinutes} мин',
          ),
          trailing: IconButton(
            tooltip: 'Изменить длительность',
            onPressed: _busy || !idle ? null : () => _configure(state),
            icon: const Icon(Icons.tune),
          ),
        ),
        if (!idle)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              'Длительность можно изменить после завершения или сброса.',
            ),
          ),
        const SizedBox(height: 20),
        Text('За 7 дней', style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        Text(
          'Сессий фокуса — $count · Всего $total мин',
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 12),
        for (final day in state.history)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 16,
              runSpacing: 4,
              children: [
                Text(
                  day == state.history.first ? 'Сегодня' : _shortDate(day.date),
                ),
                Text('Сессий — ${day.count} · ${day.minutes} мин'),
              ],
            ),
          ),
      ],
    );
  }

  Widget _habitsBody(HabitCalendar calendar) {
    final dates = calendar.dates;
    final done = calendar.habits.where((h) => h.doneToday).length;
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
      itemCount: calendar.habits.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Сегодня, ${_shortDate(calendar.today)}',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 4),
                Text('Выполнено $done из ${calendar.habits.length}'),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: _busy ? null : _addHabit,
                  icon: const Icon(Icons.add),
                  label: const Text('Добавить привычку'),
                ),
                const SizedBox(height: 16),
                Text(
                  calendar.habits.isEmpty
                      ? 'Добавьте первую привычку и отмечайте её каждый день.'
                      : 'Нажмите на день, чтобы изменить отметку.',
                ),
              ],
            ),
          );
        }
        final habit = calendar.habits[index - 1];
        return Card(
          key: ValueKey('habit-${habit.id}'),
          margin: const EdgeInsets.symmetric(vertical: 6),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        habit.name,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    IconButton(
                      tooltip: 'В архив — ${habit.name}',
                      onPressed: _busy ? null : () => _archive(habit),
                      icon: const Icon(Icons.archive_outlined),
                    ),
                  ],
                ),
                Text('Дней подряд — ${habit.streak}'),
                const SizedBox(height: 8),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final scale =
                        MediaQuery.textScalerOf(context).scale(14) / 14;
                    final width = (48.0 * scale).clamp(48.0, 120.0).toDouble();
                    final columns = (constraints.maxWidth / width)
                        .floor()
                        .clamp(1, 7)
                        .toInt();
                    final cell = constraints.maxWidth / columns;
                    return Wrap(
                      runSpacing: 8,
                      children: [
                        for (var i = 0; i < 7; i++)
                          SizedBox(
                            width: cell,
                            child: _dayButton(habit, dates[i], i),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _dayButton(Habit habit, DateTime date, int index) {
    final checked = habit.days[index];
    final today = index == 6;
    final colors = Theme.of(context).colorScheme;
    final description =
        '${habit.name}, ${today ? 'сегодня, ' : ''}${_shortDate(date)}';
    void toggle() {
      final local = DateTime(date.year, date.month, date.day, 12);
      _refresh(
        () => widget.store.setHabitDone(habit.id, !checked, date: local),
      );
    }

    return Semantics(
      label: description,
      checked: checked,
      enabled: !_busy,
      onTap: _busy ? null : toggle,
      excludeSemantics: true,
      child: Tooltip(
        message: '${checked ? 'Снять отметку' : 'Отметить'} — $description',
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _busy ? null : toggle,
          child: Container(
            constraints: const BoxConstraints(minHeight: 72),
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              color: today ? colors.primaryContainer : null,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_weekdays[date.weekday - 1]),
                Text(
                  '${date.day}',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                Icon(
                  checked ? Icons.check_circle : Icons.radio_button_unchecked,
                  color: checked ? colors.primary : colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

const _weekdays = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];
const _months = [
  'янв',
  'фев',
  'мар',
  'апр',
  'мая',
  'июн',
  'июл',
  'авг',
  'сен',
  'окт',
  'ноя',
  'дек',
];
String _shortDate(DateTime date) => '${date.day} ${_months[date.month - 1]}';

class _HabitDialog extends StatefulWidget {
  const _HabitDialog();

  @override
  State<_HabitDialog> createState() => _HabitDialogState();
}

class _HabitDialogState extends State<_HabitDialog> {
  final _controller = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Введите название');
      return;
    }
    Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Новая привычка'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      maxLength: 100,
      textCapitalization: TextCapitalization.sentences,
      textInputAction: TextInputAction.done,
      decoration: InputDecoration(labelText: 'Название', errorText: _error),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Добавить')),
    ],
  );
}

class _DurationDialog extends StatefulWidget {
  const _DurationDialog({required this.state});
  final FocusState state;

  @override
  State<_DurationDialog> createState() => _DurationDialogState();
}

class _DurationDialogState extends State<_DurationDialog> {
  late int _focus = widget.state.focusMinutes;
  late int _rest = widget.state.breakMinutes;

  Widget _control(String name, int value, int max, ValueChanged<int> change) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('$name, мин', style: Theme.of(context).textTheme.titleMedium),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            IconButton(
              tooltip: 'Уменьшить — $name',
              onPressed: value > 1 ? () => change(value - 1) : null,
              icon: const Icon(Icons.remove),
            ),
            Flexible(
              child: Text(
                '$value',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
            ),
            IconButton(
              tooltip: 'Увеличить — $name',
              onPressed: value < max ? () => change(value + 1) : null,
              icon: const Icon(Icons.add),
            ),
          ],
        ),
        Slider(
          min: 1,
          max: max.toDouble(),
          divisions: max - 1,
          value: value.toDouble(),
          label: '$value мин',
          semanticFormatterCallback: (v) => '$name, ${v.round()} мин',
          onChanged: (v) => change(v.round()),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Длительность'),
    content: SizedBox(
      width: 320,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _control('Фокус', _focus, 120, (v) => setState(() => _focus = v)),
          const SizedBox(height: 12),
          _control('Перерыв', _rest, 60, (v) => setState(() => _rest = v)),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, [_focus, _rest]),
        child: const Text('Сохранить'),
      ),
    ],
  );
}

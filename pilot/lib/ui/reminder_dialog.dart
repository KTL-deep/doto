import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../platform/reminders.dart';

bool get androidRemindersAvailable =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

Future<void> showReminderDialog(
  BuildContext context, {
  required String id,
  required String title,
  String? date,
  int? minutes,
  PlatformReminderService? service,
}) async {
  if (service == null && !androidRemindersAvailable) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => ReminderDialog(
      id: id,
      title: title,
      date: date,
      minutes: minutes,
      service: service ?? const PlatformReminderService(),
    ),
  );
}

class ReminderDialog extends StatefulWidget {
  const ReminderDialog({
    super.key,
    required this.id,
    required this.title,
    this.date,
    this.minutes,
    this.service = const PlatformReminderService(),
  });

  final String id;
  final String title;
  final String? date;
  final int? minutes;
  final PlatformReminderService service;

  @override
  State<ReminderDialog> createState() => _ReminderDialogState();
}

class _ReminderDialogState extends State<ReminderDialog>
    with WidgetsBindingObserver {
  late DateTime _date;
  late TimeOfDay _time;
  ReminderPermissions? _permissions;
  bool _busy = false;
  bool _allowInexact = false;
  bool _refreshPending = false;
  String? _message;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final now = DateTime.now();
    final day = DateTime.tryParse(widget.date ?? '');
    final minutes = widget.minutes ?? 540;
    final due = day == null || minutes < 0 || minutes >= 1440
        ? null
        : DateTime(day.year, day.month, day.day, minutes ~/ 60, minutes % 60);
    final initial = due != null && due.isAfter(now)
        ? due
        : now.add(const Duration(hours: 1));
    _date = DateUtils.dateOnly(initial);
    _time = TimeOfDay.fromDateTime(initial);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (_busy) {
      _refreshPending = true;
    } else {
      _check();
    }
  }

  void _finish() {
    if (!mounted) return;
    setState(() => _busy = false);
    if (_refreshPending) {
      _refreshPending = false;
      _check();
    }
  }

  Future<void> _check({bool request = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _permissions = null;
      _allowInexact = false;
      if (request) _message = null;
    });
    try {
      final permissions = request
          ? await widget.service.requestPermissions()
          : await widget.service.checkPermissions();
      if (!mounted) return;
      setState(() => _permissions = permissions);
    } catch (_) {
      if (mounted) {
        _feedback(
          _windows
              ? 'Не удалось проверить доступность напоминаний.'
              : 'Не удалось проверить разрешения Android.',
          true,
        );
      }
    } finally {
      _finish();
    }
  }

  void _feedback(String message, bool error) {
    setState(() {
      _message = message;
      _error = error;
    });
  }

  Future<void> _pickDate() async {
    final today = DateUtils.dateOnly(DateTime.now());
    final initial = _date.isBefore(today) ? today : _date;
    final result = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: today,
      lastDate: DateTime(initial.year > 2200 ? initial.year : 2200, 12, 31),
      helpText: 'Дата напоминания',
      cancelText: 'Отмена',
      confirmText: 'Готово',
      fieldLabelText: 'Дата',
    );
    if (!mounted || result == null) return;
    setState(() {
      _date = result;
      _message = null;
    });
  }

  Future<void> _pickTime() async {
    final result = await showTimePicker(
      context: context,
      initialTime: _time,
      helpText: 'Время напоминания',
      cancelText: 'Отмена',
      confirmText: 'Готово',
      hourLabelText: 'Часы',
      minuteLabelText: 'Минуты',
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child!,
      ),
    );
    if (!mounted || result == null) return;
    setState(() {
      _time = result;
      _message = null;
    });
  }

  bool get _windows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  bool get _canSchedule {
    final p = _permissions;
    return !_busy &&
        p != null &&
        p.supported &&
        p.notifications &&
        (_windows || p.exactAlarms || _allowInexact);
  }

  Future<void> _schedule() async {
    if (!_canSchedule) return;
    final at = DateTime(
      _date.year,
      _date.month,
      _date.day,
      _time.hour,
      _time.minute,
    );
    if (!DateUtils.isSameDay(at, _date) ||
        at.hour != _time.hour ||
        at.minute != _time.minute) {
      _feedback('Такого местного времени нет. Выберите другое время.', true);
      return;
    }
    if (!at.isAfter(DateTime.now())) {
      _feedback('Выберите время в будущем.', true);
      return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final result = await widget.service.schedule(
        id: widget.id,
        title: widget.title,
        at: at,
        allowInexact: _allowInexact,
      );
      if (!mounted) return;
      switch (result.status) {
        case ReminderStatus.scheduled:
          if (_windows) {
            _feedback(
              'Напоминание установлено на $_dateLabel в $_timeLabel.',
              false,
            );
            break;
          }
          final mode = result.mode;
          if (mode == null ||
              (mode == ReminderMode.inexact && !_allowInexact)) {
            _feedback('Android не подтвердил режим напоминания.', true);
            break;
          }
          final label = mode == ReminderMode.exact
              ? 'Точное'
              : 'Приблизительное';
          _feedback(
            '$label напоминание установлено на $_dateLabel в $_timeLabel.',
            false,
          );
          break;
        case ReminderStatus.past:
          _feedback('Выберите время в будущем.', true);
          break;
        case ReminderStatus.notificationsDisabled:
          _permissions = (
            supported: true,
            notifications: false,
            exactAlarms: _permissions!.exactAlarms,
          );
          _allowInexact = false;
          _feedback('Уведомления отключены. Напоминание не установлено.', true);
          break;
        case ReminderStatus.exactAlarmDenied:
          _permissions = (
            supported: true,
            notifications: true,
            exactAlarms: false,
          );
          _allowInexact = false;
          _feedback('Android не разрешил точное напоминание.', true);
          break;
        case ReminderStatus.unsupported:
          _permissions = (
            supported: false,
            notifications: false,
            exactAlarms: false,
          );
          _feedback('Напоминания недоступны на этом устройстве.', true);
          break;
        case ReminderStatus.cancelled:
          _feedback('Android не подтвердил установку напоминания.', true);
          break;
      }
    } catch (_) {
      if (mounted) {
        _feedback('Не удалось подтвердить установку напоминания.', true);
      }
    } finally {
      _finish();
    }
  }

  Future<void> _cancel() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final status = await widget.service.cancel(widget.id);
      if (!mounted) return;
      if (status == ReminderStatus.cancelled) {
        _feedback('Напоминание на этом устройстве отключено.', false);
      } else {
        _feedback(
          _windows
              ? 'Не удалось подтвердить отмену напоминания.'
              : 'Android не подтвердил отмену напоминания.',
          true,
        );
      }
    } catch (_) {
      if (mounted) _feedback('Не удалось отменить напоминание.', true);
    } finally {
      _finish();
    }
  }

  String _two(int value) => value.toString().padLeft(2, '0');
  String get _dateLabel =>
      '${_two(_date.day)}.${_two(_date.month)}.${_date.year}';
  String get _timeLabel => '${_two(_time.hour)}:${_two(_time.minute)}';

  @override
  Widget build(BuildContext context) {
    final p = _permissions;
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        title: const Text('Напоминание'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.title, maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 8),
            const Text(
              'Только на этом устройстве, по местному времени. Новая установка заменит предыдущее напоминание задачи.',
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('reminder-date'),
                  onPressed: _busy ? null : _pickDate,
                  icon: const Icon(Icons.calendar_today_outlined),
                  label: Text(_dateLabel),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('reminder-time'),
                  onPressed: _busy ? null : _pickTime,
                  icon: const Icon(Icons.access_time),
                  label: Text(_timeLabel),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_busy) const LinearProgressIndicator(),
            if (p != null && !p.supported)
              const Text('Напоминания недоступны на этом устройстве.')
            else if (_windows)
              const Text(
                'Напоминания работают, только пока DoTo запущено, в том числе в свёрнутом виде. '
                'Если Windows скрывает уведомления, доставка не гарантируется. '
                'DoTo не включает автозапуск и не меняет настройки Windows.',
              )
            else if (p != null && !p.notifications)
              const Text('Для напоминаний разрешите уведомления Android.')
            else if (p != null && !p.exactAlarms) ...[
              const Text('Точные напоминания не разрешены.'),
              CheckboxListTile(
                key: const ValueKey('reminder-inexact'),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('Разрешить приблизительное время'),
                subtitle: const Text('Уведомление может прийти позже.'),
                value: _allowInexact,
                onChanged: _busy
                    ? null
                    : (value) => setState(() {
                        _allowInexact = value == true;
                        _message = null;
                      }),
              ),
            ] else if (p != null)
              const Text('Точные напоминания разрешены.'),
            if (!_windows &&
                p != null &&
                p.supported &&
                (!p.notifications || !p.exactAlarms))
              TextButton(
                key: const ValueKey('reminder-permission'),
                onPressed: _busy ? null : () => _check(request: true),
                child: Text(
                  !p.notifications
                      ? 'Разрешить уведомления'
                      : 'Разрешить точные напоминания',
                ),
              ),
            if (!_busy && p == null)
              TextButton(
                onPressed: () => _check(),
                child: Text(
                  _windows
                      ? 'Проверить доступность снова'
                      : 'Проверить разрешения снова',
                ),
              ),
            if (_message != null)
              Semantics(
                liveRegion: true,
                child: Text(
                  _message!,
                  style: TextStyle(
                    color: _error
                        ? theme.colorScheme.error
                        : theme.colorScheme.primary,
                  ),
                ),
              ),
            TextButton.icon(
              key: const ValueKey('reminder-cancel'),
              onPressed: _busy ? null : _cancel,
              icon: const Icon(Icons.notifications_off_outlined),
              label: const Text('Отменить напоминание'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Закрыть'),
          ),
          FilledButton(
            key: const ValueKey('reminder-schedule'),
            onPressed: _canSchedule ? _schedule : null,
            child: const Text('Установить'),
          ),
        ],
      ),
    );
  }
}

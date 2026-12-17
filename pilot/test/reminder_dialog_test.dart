import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:doto/platform/reminders.dart';
import 'package:doto/ui/reminder_dialog.dart';

class _FakeReminders implements PlatformReminderService {
  ReminderPermissions permissions = (
    supported: true,
    notifications: true,
    exactAlarms: true,
  );
  ReminderPermissions? requested;
  Completer<ReminderPermissions>? pending;
  ReminderResult result = (
    status: ReminderStatus.scheduled,
    mode: ReminderMode.exact,
  );
  ReminderStatus cancellation = ReminderStatus.cancelled;
  int checks = 0;
  int requests = 0;
  int schedules = 0;
  String? cancelledId;
  String? scheduledId;
  String? scheduledTitle;
  DateTime? at;
  bool? inexact;
  bool failSchedule = false;
  bool failCancel = false;

  @override
  Future<ReminderPermissions> checkPermissions() {
    checks++;
    return pending?.future ?? Future.value(permissions);
  }

  @override
  Future<ReminderPermissions> requestPermissions() async {
    requests++;
    return permissions = requested ?? permissions;
  }

  @override
  Future<ReminderResult> schedule({
    required String id,
    required String title,
    required DateTime at,
    bool allowInexact = false,
  }) async {
    schedules++;
    scheduledId = id;
    scheduledTitle = title;
    this.at = at;
    inexact = allowInexact;
    if (failSchedule) throw Exception('schedule failed');
    return result;
  }

  @override
  Future<ReminderStatus> cancel(String id) async {
    cancelledId = id;
    if (failCancel) throw Exception('cancel failed');
    return cancellation;
  }
}

Finder _key(String name) => find.byKey(ValueKey('reminder-$name'));

Future<void> _open(
  WidgetTester tester,
  _FakeReminders service, {
  String? date,
  int? minutes,
  bool settle = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showReminderDialog(
              context,
              id: 'task-7',
              title: 'Купить чай',
              date: date,
              minutes: minutes,
              service: service,
            ),
            child: const Text('Открыть'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Открыть'));
  await tester.pump();
  if (settle) await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String name) async {
  await tester.ensureVisible(_key(name));
  await tester.pumpAndSettle();
  await tester.tap(_key(name));
  await tester.pumpAndSettle();
}

bool _enabled(WidgetTester tester) =>
    tester.widget<FilledButton>(_key('schedule')).onPressed != null;

void main() {
  testWidgets('Проверка разрешений блокирует установку и не вызывает запрос', (
    tester,
  ) async {
    final service = _FakeReminders()
      ..pending = Completer<ReminderPermissions>();
    await _open(tester, service, settle: false);
    expect(service.checks, 1);
    expect(service.requests, 0);
    expect(_enabled(tester), isFalse);
    service.pending!.complete(service.permissions);
    await tester.pumpAndSettle();
    expect(_enabled(tester), isTrue);
    expect(service.requests, 0);
  });

  testWidgets('Запрос разрешения выполняется только по кнопке', (tester) async {
    final service = _FakeReminders()
      ..permissions = (
        supported: true,
        notifications: false,
        exactAlarms: false,
      )
      ..requested = (supported: true, notifications: true, exactAlarms: false);
    await _open(tester, service);
    expect(service.requests, 0);
    expect(_enabled(tester), isFalse);
    await _tap(tester, 'permission');
    expect(service.requests, 1);
    expect(_enabled(tester), isFalse);
    expect(_key('inexact'), findsOneWidget);
    service.requested = (
      supported: true,
      notifications: true,
      exactAlarms: true,
    );
    await _tap(tester, 'permission');
    expect(service.requests, 2);
    expect(_enabled(tester), isTrue);
    expect(_key('inexact'), findsNothing);
  });

  testWidgets('Будущий срок используется в местном времени', (tester) async {
    final tomorrow = DateUtils.dateOnly(
      DateTime.now().add(const Duration(days: 2)),
    );
    final service = _FakeReminders();
    await _open(
      tester,
      service,
      date: tomorrow.toIso8601String().split('T').first,
      minutes: 615,
    );
    expect(find.text('10:15'), findsOneWidget);
    await _tap(tester, 'schedule');
    expect(service.scheduledId, 'task-7');
    expect(service.scheduledTitle, 'Купить чай');
    expect(
      service.at,
      DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 10, 15),
    );
    expect(service.at!.isUtc, isFalse);
    expect(service.inexact, isFalse);
    expect(
      find.textContaining('Точное напоминание установлено'),
      findsOneWidget,
    );
  });

  testWidgets('Прошедший срок заменяется ближайшим будущим временем', (
    tester,
  ) async {
    final service = _FakeReminders();
    final now = DateTime.now();
    await _open(tester, service, date: '2000-01-01', minutes: 0);
    await _tap(tester, 'schedule');
    expect(service.at!.isAfter(now), isTrue);
    expect(service.at!.difference(now).inMinutes, inInclusiveRange(58, 61));
  });

  testWidgets('Приблизительное время требует явного согласия', (tester) async {
    final service = _FakeReminders()
      ..permissions = (supported: true, notifications: true, exactAlarms: false)
      ..result = (status: ReminderStatus.scheduled, mode: ReminderMode.inexact);
    await _open(tester, service);
    expect(_enabled(tester), isFalse);
    expect(tester.widget<CheckboxListTile>(_key('inexact')).value, isFalse);
    await _tap(tester, 'inexact');
    expect(_enabled(tester), isTrue);
    await _tap(tester, 'schedule');
    expect(service.inexact, isTrue);
    expect(service.requests, 0);
    expect(
      find.textContaining('Приблизительное напоминание установлено'),
      findsOneWidget,
    );
  });

  testWidgets('Показывается фактический режим Android', (tester) async {
    final service = _FakeReminders()
      ..permissions = (
        supported: true,
        notifications: true,
        exactAlarms: false,
      );
    await _open(tester, service);
    await _tap(tester, 'inexact');
    await _tap(tester, 'schedule');
    expect(service.inexact, isTrue);
    expect(
      find.textContaining('Точное напоминание установлено'),
      findsOneWidget,
    );
  });

  testWidgets('Отказ Android не отображается как успех', (tester) async {
    final service = _FakeReminders()
      ..result = (status: ReminderStatus.exactAlarmDenied, mode: null);
    await _open(tester, service);
    await _tap(tester, 'schedule');
    expect(find.textContaining('напоминание установлено на'), findsNothing);
    expect(_enabled(tester), isFalse);
    expect(_key('inexact'), findsOneWidget);
    expect(service.requests, 0);
  });

  testWidgets('Прошедшее время отклоняется без сообщения об успехе', (
    tester,
  ) async {
    final service = _FakeReminders()
      ..result = (status: ReminderStatus.past, mode: null);
    await _open(tester, service);
    await _tap(tester, 'schedule');
    expect(find.text('Выберите время в будущем.'), findsOneWidget);
    expect(find.textContaining('напоминание установлено на'), findsNothing);
  });

  testWidgets('Ошибка платформы не подтверждает установку', (tester) async {
    final service = _FakeReminders()..failSchedule = true;
    await _open(tester, service);
    await _tap(tester, 'schedule');
    expect(
      find.text('Не удалось подтвердить установку напоминания.'),
      findsOneWidget,
    );
    expect(_enabled(tester), isTrue);
  });

  testWidgets('Отмена по ID доступна без разрешения уведомлений', (
    tester,
  ) async {
    final service = _FakeReminders()
      ..permissions = (
        supported: true,
        notifications: false,
        exactAlarms: false,
      );
    await _open(tester, service);
    await _tap(tester, 'cancel');
    expect(service.cancelledId, 'task-7');
    expect(service.requests, 0);
    expect(service.schedules, 0);
    expect(
      find.text('Напоминание на этом устройстве отключено.'),
      findsOneWidget,
    );
  });

  testWidgets('Ошибка отмены отображается пользователю', (tester) async {
    final service = _FakeReminders()..failCancel = true;
    await _open(tester, service);
    await _tap(tester, 'cancel');
    expect(find.text('Не удалось отменить напоминание.'), findsOneWidget);
    expect(
      find.text('Напоминание на этом устройстве отключено.'),
      findsNothing,
    );
  });
}

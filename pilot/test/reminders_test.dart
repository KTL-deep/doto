import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:doto/platform/reminders.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.ktldeep.doto/reminders');
  const service = PlatformReminderService();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  late Map<String, Object?> response;
  late DateTime future;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls.clear();
    future = DateTime.now().toUtc().add(const Duration(days: 1));
    response = {'status': 'scheduled', 'mode': 'exact'};
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return response;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('schedules an absolute instant with exact-only default', () async {
    const id = 'task/42?#% Пример';
    final result = await service.schedule(
      id: id,
      title: 'Review notes',
      at: future.toLocal(),
    );
    expect(result, (
      status: ReminderStatus.scheduled,
      mode: ReminderMode.exact,
    ));
    expect(calls.single.method, 'schedule');
    expect(calls.single.arguments, {
      'id': id,
      'title': 'Review notes',
      'atMillis': future.millisecondsSinceEpoch,
      'allowInexact': false,
    });
  });

  test('reports explicitly opted-in inexact delivery', () async {
    response = {'status': 'scheduled', 'mode': 'inexact'};
    final result = await service.schedule(
      id: 'a',
      title: 'Call',
      at: future,
      allowInexact: true,
    );
    expect(result.mode, ReminderMode.inexact);
    expect((calls.single.arguments as Map)['allowInexact'], isTrue);
  });

  test('rejects unexpected native downgrade', () async {
    response = {'status': 'scheduled', 'mode': 'inexact'};
    await expectLater(
      service.schedule(id: 'a', title: 'Call', at: future),
      throwsFormatException,
    );
  });

  test('permission failures never trigger a permission request', () async {
    for (final status in [
      ReminderStatus.notificationsDisabled,
      ReminderStatus.exactAlarmDenied,
      ReminderStatus.past,
    ]) {
      response = {'status': status.name};
      final result = await service.schedule(id: 'a', title: 'Call', at: future);
      expect(result.status, status);
      expect(result.mode, isNull);
    }
    expect(calls.map((call) => call.method), everyElement('schedule'));
    expect(calls, hasLength(3));
  });

  test('rescheduling and cancellation preserve full task identity', () async {
    for (final id in ['Aa', 'BB', 'Aa']) {
      await service.schedule(id: id, title: 'Task', at: future);
    }
    response = {'status': 'cancelled'};
    expect(await service.cancel('Aa'), ReminderStatus.cancelled);
    expect(await service.cancel('Aa'), ReminderStatus.cancelled);
    expect(calls.map((call) => (call.arguments as Map)['id']), [
      'Aa',
      'BB',
      'Aa',
      'Aa',
      'Aa',
    ]);
    expect(calls.last.method, 'cancel');
    expect(calls.last.arguments, {'id': 'Aa'});
  });

  test('permission inspection and user request use separate methods', () async {
    response = {
      'supported': true,
      'notifications': false,
      'exactAlarms': false,
    };
    final before = await service.checkPermissions();
    expect(before.supported, isTrue);
    expect(before.notifications, isFalse);
    expect(calls.single.method, 'checkPermission');
    response = {'supported': true, 'notifications': true, 'exactAlarms': false};
    final after = await service.requestPermissions();
    expect(after.notifications, isTrue);
    expect(after.exactAlarms, isFalse);
    expect(calls.map((call) => call.method), [
      'checkPermission',
      'enablePermissions',
    ]);
  });

  test('invalid input and past dates do not cross the channel', () async {
    for (final id in ['', '  ', 'bad\nkey', 'x' * 257]) {
      await expectLater(service.cancel(id), throwsArgumentError);
      await expectLater(
        service.schedule(id: id, title: 'Task', at: future),
        throwsArgumentError,
      );
    }
    for (final title in [' ', 'x' * 513]) {
      await expectLater(
        service.schedule(id: 'a', title: title, at: future),
        throwsArgumentError,
      );
    }
    final result = await service.schedule(
      id: 'a',
      title: 'Task',
      at: DateTime.now().subtract(const Duration(minutes: 1)),
    );
    expect(result.status, ReminderStatus.past);
    expect(calls, isEmpty);
  });

  test('Windows is unsupported and makes no native calls', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final result = await service.schedule(id: 'a', title: 'Task', at: future);
    expect(result.status, ReminderStatus.unsupported);
    expect(result.mode, isNull);
    expect(await service.cancel('a'), ReminderStatus.unsupported);
    expect((await service.checkPermissions()).supported, isFalse);
    expect((await service.requestPermissions()).supported, isFalse);
    expect(calls, isEmpty);
  });

  test('propagates native failures without reporting success', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'reminder_error');
    });
    await expectLater(
      service.schedule(id: 'a', title: 'Task', at: future),
      throwsA(isA<PlatformException>()),
    );
  });
}

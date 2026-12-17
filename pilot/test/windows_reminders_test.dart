import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:doto/platform/windows_reminders.dart';

void main() {
  late Directory directory;
  late _FakeTime time;
  late List<String> delivered;
  late List<Object> errors;
  late WindowsReminders reminders;

  WindowsReminders create({ReminderDelivery? deliver}) => WindowsReminders(
    directory: directory,
    clock: () => time.now,
    timerFactory: time.timer,
    deliver:
        deliver ??
        (title) async {
          delivered.add(title);
          return true;
        },
    onError: (error, _) => errors.add(error),
  );

  File queueFile() => File(
    '${directory.path}${Platform.pathSeparator}windows_reminders.v1.json',
  );

  Future<List<dynamic>> persisted() async {
    final document =
        jsonDecode(await queueFile().readAsString()) as Map<String, dynamic>;
    return document['items'] as List<dynamic>;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('doto_reminders_test_');
    time = _FakeTime(DateTime.utc(2026, 1, 1, 12));
    delivered = [];
    errors = [];
    reminders = create();
  });

  tearDown(() async {
    await reminders.close();
    for (final suffix in ['', '.tmp']) {
      final file = File('${queueFile().path}$suffix');
      if (await file.exists()) await file.delete();
    }
    await directory.delete();
  });

  test(
    'replaces by stable task key and consumes before notification',
    () async {
      await reminders.close();
      final observed = <List<dynamic>>[];
      reminders = create(
        deliver: (title) async {
          observed.add(await persisted());
          delivered.add(title);
          return true;
        },
      );
      await reminders.start();
      expect(
        await reminders.schedule(
          'task/1',
          'Old',
          time.now.add(const Duration(seconds: 5)),
        ),
        isTrue,
      );
      expect(
        await reminders.schedule(
          'task/1',
          'Новая задача 🚀',
          time.now.add(const Duration(seconds: 10)),
        ),
        isTrue,
      );
      expect(await persisted(), hasLength(1));
      time.advance(const Duration(seconds: 5));
      await reminders.start();
      expect(delivered, isEmpty);
      time.advance(const Duration(seconds: 5));
      await reminders.start();
      expect(delivered, ['Новая задача 🚀']);
      expect(observed, [isEmpty]);
      expect(time.active, isEmpty);
      await reminders.close();
      reminders = create();
      await reminders.start();
      expect(delivered, hasLength(1));
    },
  );

  test('cancel persists and leaves unrelated tasks intact', () async {
    final at = time.now.add(const Duration(minutes: 2));
    await Future.wait([
      reminders.schedule('a', 'A', at),
      reminders.schedule('b', 'B', at),
    ]);
    await reminders.cancel('a');
    await reminders.cancel('a');
    await reminders.close();
    time.advance(const Duration(minutes: 3));
    reminders = create();
    await reminders.start();
    expect(delivered, ['B']);
    expect(await persisted(), isEmpty);
  });

  test('pause retains future queue and restart catches up once', () async {
    await reminders.start();
    await reminders.schedule(
      'a',
      'Catch up',
      time.now.add(const Duration(minutes: 3)),
    );
    await reminders.close();
    expect(time.active, isEmpty);
    time.advance(const Duration(minutes: 5));
    expect(delivered, isEmpty);
    expect(await persisted(), hasLength(1));
    reminders = create();
    await reminders.start();
    await reminders.start();
    expect(delivered, ['Catch up']);
    expect(time.active, isEmpty);
  });

  test('restart discards stale entries and preserves future entries', () async {
    await reminders.schedule(
      'old',
      'Expired',
      time.now.add(const Duration(minutes: 1)),
    );
    await reminders.schedule(
      'new',
      'Later',
      time.now.add(const Duration(hours: 2)),
    );
    await reminders.close();
    time.advance(const Duration(hours: 1));
    reminders = create();
    await reminders.start();
    expect(delivered, isEmpty);
    final items = await persisted();
    expect(items, hasLength(1));
    expect(items.single['id'], 'new');
    expect(time.active.single.delay, const Duration(minutes: 1));
  });

  test(
    'bounded timer resync handles forward and backward clock changes',
    () async {
      final at = time.now.add(const Duration(hours: 2));
      await reminders.schedule('a', 'Clock', at);
      expect(time.active.single.delay, const Duration(minutes: 1));
      time.now = time.now.subtract(const Duration(hours: 1));
      time.fireNext();
      // Serializing an unrelated cancellation waits for the timer pump.
      await reminders.cancel('missing');
      expect(delivered, isEmpty);
      expect(time.active.single.delay, const Duration(minutes: 1));
      time.now = at.add(const Duration(seconds: 20));
      time.fireNext();
      await reminders.cancel('missing');
      expect(delivered, ['Clock']);
      expect(time.active, isEmpty);
    },
  );

  test('failed acceptance and thrown delivery are never retried', () async {
    await reminders.close();
    reminders = create(
      deliver: (title) async {
        delivered.add(title);
        if (title == 'Throws') throw StateError('Fake failure');
        return false;
      },
    );
    final at = time.now.add(const Duration(seconds: 1));
    await reminders.schedule('a', 'Declined', at);
    await reminders.schedule('b', 'Throws', at);
    time.advance(const Duration(seconds: 1));
    await reminders.start();
    expect(delivered, ['Declined', 'Throws']);
    expect(errors, hasLength(2));
    expect(await persisted(), isEmpty);
    await reminders.close();
    reminders = create();
    await reminders.start();
    expect(delivered, hasLength(2));
  });

  test('malformed storage is preserved and never delivered', () async {
    await queueFile().writeAsString('{broken');
    await expectLater(reminders.start(), throwsFormatException);
    expect(
      await reminders.schedule(
        'a',
        'A',
        time.now.add(const Duration(minutes: 1)),
      ),
      isFalse,
    );
    expect(await queueFile().readAsString(), '{broken');
    expect(delivered, isEmpty);
    expect(time.active, isEmpty);
  });

  test('uncommitted temporary file is ignored after restart', () async {
    await reminders.schedule(
      'a',
      'Committed',
      time.now.add(const Duration(seconds: 5)),
    );
    await reminders.close();
    await File('${queueFile().path}.tmp').writeAsString('{incomplete');
    time.advance(const Duration(seconds: 6));
    reminders = create();
    await reminders.start();
    expect(delivered, ['Committed']);
    expect(await persisted(), isEmpty);
  });

  test('invalid and past schedules do not create timers', () async {
    final future = time.now.add(const Duration(minutes: 1));
    expect(await reminders.schedule('', 'A', future), isFalse);
    expect(await reminders.schedule('a', '  ', future), isFalse);
    expect(await reminders.schedule('a', 'A', time.now), isFalse);
    expect(await reminders.schedule('a', 'A\u0000B', future), isFalse);
    expect(time.active, isEmpty);
    await reminders.close();
    expect(await reminders.schedule('a', 'A', future), isFalse);
  });
}

class _FakeTime {
  _FakeTime(this.now);

  DateTime now;
  final List<_FakeTimer> _timers = [];

  List<_FakeTimer> get active =>
      _timers.where((timer) => timer.isActive).toList();

  Timer timer(Duration delay, void Function() callback) {
    final result = _FakeTimer(delay, now.add(delay), callback);
    _timers.add(result);
    return result;
  }

  void advance(Duration duration) {
    now = now.add(duration);
    for (final timer in active) {
      if (!timer.deadline.isAfter(now)) timer.fire();
    }
  }

  void fireNext() => active.single.fire();
}

class _FakeTimer implements Timer {
  _FakeTimer(this.delay, this.deadline, this.callback);

  final Duration delay;
  final DateTime deadline;
  final void Function() callback;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() => _active = false;

  void fire() {
    if (!_active) return;
    _active = false;
    _tick++;
    callback();
  }
}

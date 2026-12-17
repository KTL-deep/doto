import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

typedef ReminderDelivery = Future<bool> Function(String title);
typedef ReminderTimerFactory =
    Timer Function(Duration delay, void Function() callback);

/// Device-local reminders for a running Windows process, including minimized
/// windows. Closing the process stops delivery until the next start.
/// Use one instance per app-owned directory.
class WindowsReminders {
  WindowsReminders({
    required this._directory,
    DateTime Function()? clock,
    ReminderDelivery? deliver,
    ReminderTimerFactory? timerFactory,
    this.onError,
    this.resyncInterval = const Duration(minutes: 1),
    this.staleAfter = const Duration(minutes: 15),
  }) : _clock = clock ?? DateTime.now,
       _deliver = deliver ?? _show,
       _timerFactory = timerFactory ?? _createTimer {
    if (resyncInterval <= Duration.zero ||
        resyncInterval > const Duration(minutes: 5)) {
      throw ArgumentError.value(resyncInterval, 'resyncInterval');
    }
    if (staleAfter < Duration.zero) {
      throw ArgumentError.value(staleAfter, 'staleAfter');
    }
  }

  static const _channel = MethodChannel('com.ktldeep.doto/windows_reminders');
  static const _fileName = 'windows_reminders.v1.json';
  static const _maxEntries = 4096;
  static const _maxBytes = 8 * 1024 * 1024;

  final Directory _directory;
  final DateTime Function() _clock;
  final ReminderDelivery _deliver;
  final ReminderTimerFactory _timerFactory;
  final void Function(Object error, StackTrace stack)? onError;
  final Duration resyncInterval;
  final Duration staleAfter;

  Map<String, _Reminder> _queue = {};
  Future<void> _tail = Future<void>.value();
  Timer? _timer;
  bool _started = false;
  bool _closed = false;
  int _generation = 0;

  File get _file =>
      File('${_directory.path}${Platform.pathSeparator}$_fileName');

  static Timer _createTimer(Duration delay, void Function() callback) =>
      Timer(delay, callback);

  static Future<bool> _show(String title) async {
    if (!Platform.isWindows) {
      throw UnsupportedError('Windows reminders require Windows.');
    }
    return await _channel.invokeMethod<bool>('show', {'title': title}) ?? false;
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _tail.then<T>((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  void _report(Object error, StackTrace stack) {
    try {
      onError?.call(error, stack);
    } catch (_) {
      // A diagnostic callback must not stop queue processing.
    }
  }

  /// Reloads the persisted queue and processes recent overdue reminders.
  /// Storage and format errors are surfaced without overwriting the file.
  Future<void> start() => _serialize<void>(() async {
    if (_closed) throw StateError('WindowsReminders is closed.');
    await _ensureStarted();
    await _pump();
  });

  Future<void> _ensureStarted() async {
    if (_started) return;
    await _directory.create(recursive: true);
    final file = _file;
    final loaded = <String, _Reminder>{};
    if (await file.exists()) {
      if (await file.length() > _maxBytes) {
        throw const FormatException('Reminder queue exceeds size limit.');
      }
      final data = jsonDecode(await file.readAsString());
      if (data is! Map<String, dynamic> ||
          data['version'] != 1 ||
          data['items'] is! List) {
        throw const FormatException('Invalid reminder queue.');
      }
      final items = data['items'] as List;
      if (items.length > _maxEntries) {
        throw const FormatException('Too many reminders.');
      }
      for (final item in items) {
        if (item is! Map<String, dynamic>) {
          throw const FormatException('Invalid reminder entry.');
        }
        final id = item['id'];
        final title = item['title'];
        final at = item['atUtcUs'];
        if (id is! String ||
            title is! String ||
            at is! int ||
            !_valid(id, title) ||
            loaded.containsKey(id) ||
            at < -8640000000000000000 ||
            at > 8640000000000000000) {
          throw const FormatException('Invalid reminder fields.');
        }
        loaded[id] = _Reminder(id, title, at);
      }
    }
    _queue = loaded;
    _started = true;
  }

  static bool _valid(String id, String title) =>
      id.trim().isNotEmpty &&
      id.length <= 512 &&
      title.trim().isNotEmpty &&
      title.length <= 4096 &&
      !id.contains('\u0000') &&
      !title.contains('\u0000');

  /// True means the reminder was persisted. Shell acceptance is reported
  /// separately at delivery time. An existing task key is replaced.
  Future<bool> schedule(String id, String title, DateTime at) =>
      _serialize<bool>(() async {
        if (_closed || !_valid(id, title)) return false;
        try {
          await _ensureStarted();
          if (_closed || !at.isAfter(_clock())) return false;
          if (!_queue.containsKey(id) && _queue.length >= _maxEntries) {
            return false;
          }
          final next = Map<String, _Reminder>.of(_queue);
          next[id] = _Reminder(id, title, at.microsecondsSinceEpoch);
          await _commit(next);
          return true;
        } catch (error, stack) {
          _report(error, stack);
          return false;
        } finally {
          _arm();
        }
      });

  /// Idempotent. A failed storage operation leaves the previous queue intact.
  Future<void> cancel(String id) => _serialize<void>(() async {
    if (_closed) throw StateError('WindowsReminders is closed.');
    try {
      await _ensureStarted();
      if (!_queue.containsKey(id)) return;
      final next = Map<String, _Reminder>.of(_queue)..remove(id);
      await _commit(next);
    } finally {
      _arm();
    }
  });

  Future<void> _commit(Map<String, _Reminder> next) async {
    final bytes = utf8.encode(
      jsonEncode({
        'version': 1,
        'items': next.values.map((entry) => entry.toJson()).toList(),
      }),
    );
    if (bytes.length > _maxBytes) {
      throw const FormatException('Reminder queue exceeds size limit.');
    }
    final target = _file;
    final temp = File('${target.path}.tmp');
    try {
      await temp.writeAsBytes(bytes, flush: true);
      // Same-directory rename uses the platform's replacement operation.
      // Never delete the committed queue before attempting replacement.
      await temp.rename(target.path);
      _queue = next;
    } finally {
      try {
        if (await temp.exists()) await temp.delete();
      } on FileSystemException catch (error, stack) {
        _report(error, stack);
      }
    }
  }

  void _disarm() {
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  void _arm({bool retry = false}) {
    _disarm();
    if (_closed || !_started || _queue.isEmpty) return;
    final now = _clock().microsecondsSinceEpoch;
    var delay = resyncInterval;
    if (!retry) {
      for (final entry in _queue.values) {
        final remaining = entry.atUtcUs - now;
        if (remaining <= 0) {
          delay = Duration.zero;
          break;
        }
        if (remaining < delay.inMicroseconds) {
          delay = Duration(microseconds: remaining);
        }
      }
    }
    final generation = _generation;
    _timer = _timerFactory(delay, () {
      if (_closed || generation != _generation) return;
      _timer = null;
      unawaited(
        _serialize<void>(() async {
          if (_closed || generation != _generation) return;
          try {
            await _pump();
          } catch (error, stack) {
            _report(error, stack);
          }
        }),
      );
    });
  }

  Future<void> _pump() async {
    _disarm();
    var retry = false;
    try {
      while (!_closed && _queue.isNotEmpty) {
        final now = _clock().microsecondsSinceEpoch;
        _Reminder? due;
        for (final entry in _queue.values) {
          if (entry.atUtcUs <= now &&
              (due == null || entry.atUtcUs < due.atUtcUs)) {
            due = entry;
          }
        }
        if (due == null) break;
        final next = Map<String, _Reminder>.of(_queue)..remove(due.id);
        // Commit consumption first. A crash or rejected balloon can lose a
        // reminder, but restarting must never retry an attempted delivery.
        await _commit(next);
        if (_closed) break;
        if (_clock().microsecondsSinceEpoch - due.atUtcUs >
            staleAfter.inMicroseconds) {
          continue;
        }
        try {
          if (!await _deliver(due.title)) {
            _report(
              StateError('Windows declined the reminder.'),
              StackTrace.current,
            );
          }
        } catch (error, stack) {
          _report(error, stack);
        }
      }
    } catch (_) {
      retry = true;
      rethrow;
    } finally {
      _arm(retry: retry);
    }
  }

  /// Stops timers without clearing persisted future reminders. Create a new
  /// instance to restart. An already submitted balloon cannot be recalled.
  Future<void> close() {
    _closed = true;
    _disarm();
    return _tail;
  }
}

class _Reminder {
  const _Reminder(this.id, this.title, this.atUtcUs);

  final String id;
  final String title;
  final int atUtcUs;

  Map<String, Object> toJson() => {
    'id': id,
    'title': title,
    'atUtcUs': atUtcUs,
  };
}

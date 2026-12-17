import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'windows_reminders.dart';

enum ReminderStatus {
  scheduled,
  cancelled,
  past,
  notificationsDisabled,
  exactAlarmDenied,
  unsupported,
}

enum ReminderMode { exact, inexact }

typedef ReminderResult = ({ReminderStatus status, ReminderMode? mode});

typedef ReminderPermissions = ({
  bool supported,
  bool notifications,
  bool exactAlarms,
});

/// Android alarms and optional device-local Windows reminders.
///
/// Times are absolute instants. Scheduling never opens permission dialogs.
/// A rejected replacement leaves the previous schedule unchanged.
/// Call cancel when completing, trashing or clearing a task reminder.
class PlatformReminderService {
  const PlatformReminderService({WindowsReminders? windows})
    : _windows = windows;

  final WindowsReminders? _windows;

  static const _channel = MethodChannel('com.ktldeep.doto/reminders');
  static const ReminderPermissions _unsupportedPermissions = (
    supported: false,
    notifications: false,
    exactAlarms: false,
  );

  bool get _useWindows =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.windows &&
      _windows != null;

  bool get _supported =>
      _useWindows ||
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  static void _validateId(String id) {
    if (id.trim().isEmpty ||
        id.length > 256 ||
        RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'Invalid task ID');
    }
  }

  static Future<Map<String, Object?>> _invoke(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    final reply = await _channel.invokeMapMethod<String, Object?>(
      method,
      arguments,
    );
    if (reply == null) {
      throw const FormatException('Missing native reminder response');
    }
    return reply;
  }

  /// Android inexact delivery requires explicit caller opt-in.
  /// Windows queue entries have no Android alarm mode.
  Future<ReminderResult> schedule({
    required String id,
    required String title,
    required DateTime at,
    bool allowInexact = false,
  }) async {
    if (!_supported) {
      return (status: ReminderStatus.unsupported, mode: null);
    }
    _validateId(id);
    if (title.trim().isEmpty || title.length > 512) {
      throw ArgumentError.value(title, 'title', 'Invalid reminder title');
    }
    final millis = at.millisecondsSinceEpoch;
    if (millis <= 0 || millis > 253402300799999) {
      throw ArgumentError.value(at, 'at', 'Invalid reminder timestamp');
    }
    if (millis <= DateTime.now().millisecondsSinceEpoch) {
      return (status: ReminderStatus.past, mode: null);
    }
    if (_useWindows) {
      if (await _windows!.schedule(id, title, at)) {
        return (status: ReminderStatus.scheduled, mode: null);
      }
      if (!at.isAfter(DateTime.now())) {
        return (status: ReminderStatus.past, mode: null);
      }
      throw StateError('Could not persist the Windows reminder.');
    }
    final reply = await _invoke('schedule', {
      'id': id,
      'title': title,
      'atMillis': millis,
      'allowInexact': allowInexact,
    });
    final status = switch (reply['status']) {
      'scheduled' => ReminderStatus.scheduled,
      'past' => ReminderStatus.past,
      'notificationsDisabled' => ReminderStatus.notificationsDisabled,
      'exactAlarmDenied' => ReminderStatus.exactAlarmDenied,
      _ => throw const FormatException('Invalid reminder status'),
    };
    if (status != ReminderStatus.scheduled) {
      return (status: status, mode: null);
    }
    final mode = switch (reply['mode']) {
      'exact' => ReminderMode.exact,
      'inexact' when allowInexact => ReminderMode.inexact,
      _ => throw const FormatException('Unexpected reminder mode'),
    };
    return (status: status, mode: mode);
  }

  /// Idempotently cancels the pending reminder on this device.
  Future<ReminderStatus> cancel(String id) async {
    if (!_supported) return ReminderStatus.unsupported;
    _validateId(id);
    if (_useWindows) {
      await _windows!.cancel(id);
      return ReminderStatus.cancelled;
    }
    final reply = await _invoke('cancel', {'id': id});
    if (reply['status'] != 'cancelled') {
      throw const FormatException('Invalid cancellation response');
    }
    return ReminderStatus.cancelled;
  }

  Future<ReminderPermissions> checkPermissions() =>
      _permissions('checkPermission');

  /// Invoke only from a user action. Opens at most one system prompt or
  /// settings screen per invocation. Inspect the returned state before
  /// offering another explicit action for any remaining permission.
  Future<ReminderPermissions> requestPermissions() =>
      _permissions('enablePermissions');

  Future<ReminderPermissions> _permissions(String method) async {
    if (!_supported) return _unsupportedPermissions;
    if (_useWindows) {
      // Queue availability does not imply Windows will display a notification.
      return (supported: true, notifications: true, exactAlarms: false);
    }
    final reply = await _invoke(method);
    if (reply case {
      'supported': true,
      'notifications': bool notifications,
      'exactAlarms': bool exactAlarms,
    }) {
      return (
        supported: true,
        notifications: notifications,
        exactAlarms: exactAlarms,
      );
    }
    throw const FormatException('Invalid reminder permission response');
  }
}

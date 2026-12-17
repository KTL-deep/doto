import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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

/// Android local reminders. Other platforms require separate adapters.
///
/// Times are absolute instants. Scheduling never opens permission dialogs.
/// A rejected replacement leaves the previous schedule unchanged.
/// Call cancel when completing, trashing or clearing a task reminder.
class PlatformReminderService {
  const PlatformReminderService();

  static const _channel = MethodChannel('com.ktldeep.doto/reminders');
  static const ReminderPermissions _unsupportedPermissions = (
    supported: false,
    notifications: false,
    exactAlarms: false,
  );

  bool get _supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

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

  /// Inexact delivery is permitted only with explicit caller opt-in.
  /// The returned mode describes the alarm actually scheduled.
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

  /// Idempotently removes the alarm, persisted schedule and notification.
  Future<ReminderStatus> cancel(String id) async {
    if (!_supported) return ReminderStatus.unsupported;
    _validateId(id);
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

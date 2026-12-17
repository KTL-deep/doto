import 'package:doto/platform/reminders.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: Scaffold(body: SizedBox.shrink())));
  var code = 'STARTUP';
  try {
    await WidgetsBinding.instance.endOfFrame;
    if (!kDebugMode) {
      code = 'DEBUG_REQUIRED';
      throw StateError(code);
    }
    const service = PlatformReminderService();
    code = 'PERMISSIONS';
    final permissions = await service.checkPermissions();
    if (!permissions.supported) {
      code = 'UNSUPPORTED';
      throw StateError(code);
    }
    if (!permissions.notifications) {
      code = 'NOTIFICATIONS_DENIED';
      throw StateError(code);
    }
    if (!permissions.exactAlarms) {
      code = 'EXACT_ALARMS_DENIED';
      throw StateError(code);
    }
    final now = DateTime.now();
    code = 'SCHEDULE_DELIVERED';
    final delivered = await service.schedule(
      id: 'qa-delivered',
      title: 'DOTO_QA_DELIVERED',
      at: now.add(const Duration(seconds: 18)),
      allowInexact: false,
    );
    if (delivered.status.name != 'scheduled' ||
        delivered.mode?.name != 'exact') {
      throw StateError(code);
    }
    code = 'SCHEDULE_CANCELLED';
    final cancelled = await service.schedule(
      id: 'qa-cancelled',
      title: 'DOTO_QA_CANCELLED',
      at: now.add(const Duration(seconds: 22)),
      allowInexact: false,
    );
    if (cancelled.status.name != 'scheduled' ||
        cancelled.mode?.name != 'exact') {
      throw StateError(code);
    }
    code = 'CANCEL';
    final status = await service.cancel('qa-cancelled');
    if (status.name != 'cancelled') throw StateError(code);
    debugPrint(
      'DOTO_ANDROID_REMINDER_ARMED '
      'delivered=${delivered.mode?.name} '
      'cancelled=${cancelled.mode?.name}',
    );
  } catch (_) {
    debugPrint('DOTO_ANDROID_REMINDER_FAILURE $code');
  }
}

// Dart checks only. Run flutter test and flutter analyze separately.
// Not executed here. Native QA requires Windows CI with CMake, then an
// interactive desktop check of conflicts, switching, minimized activation,
// foreground restrictions, open editors/dialogs, Escape and exit cleanup.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:doto/domain/quick_add.dart';
import 'package:doto/platform/global_capture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(GlobalCapture.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late GlobalCapture capture;
  late List<String> calls;

  Future<void> activate() async {
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('activated'),
      ),
      (_) {},
    );
  }

  setUp(() {
    calls = [];
    capture = GlobalCapture(channel: channel);
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'setShortcut');
      calls.add(call.arguments as String);
      return null;
    });
  });

  tearDown(() async {
    await capture.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('default registration, activation, off and disposal', () async {
    var count = 0;
    expect(await capture.start(() => count++), isNull);
    expect(calls, ['ctrlAltSpace']);
    await activate();
    expect(count, 1);
    expect(await capture.setShortcut(CaptureShortcut.off), isNull);
    await activate();
    expect(count, 1);
    await capture.dispose();
    expect(calls.last, 'off');
  });

  test('Win32 conflict retains the previous active choice', () async {
    var count = 0;
    await capture.start(() => count++);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.arguments == 'ctrlAltT') {
        throw PlatformException(code: 'conflict', details: 1409);
      }
      return null;
    });
    final error = await capture.setShortcut(CaptureShortcut.ctrlAltT);
    expect(error, contains('1409'));
    expect(capture.active, CaptureShortcut.ctrlAltSpace);
    await activate();
    expect(count, 1);
    expect(await capture.setShortcut(CaptureShortcut.ctrlShiftSpace), isNull);
    expect(capture.active, CaptureShortcut.ctrlShiftSpace);
  });

  test(
    'first-run conflict and missing native implementation are recoverable',
    () async {
      messenger.setMockMethodCallHandler(channel, (_) async {
        throw PlatformException(code: 'conflict', details: 1409);
      });
      expect(await capture.start(() {}), contains('1409'));
      expect(capture.active, CaptureShortcut.off);
      messenger.setMockMethodCallHandler(channel, null);
      expect(await capture.setShortcut(CaptureShortcut.ctrlAltT), isNotNull);
      expect(capture.active, CaptureShortcut.off);
    },
  );

  test(
    'saved choice loads and a failed change leaves the file intact',
    () async {
      final directory = await Directory.systemTemp.createTemp('doto_capture_');
      addTearDown(() => directory.delete(recursive: true));
      final file = File(
        '${directory.path}${Platform.pathSeparator}shortcut.txt',
      );
      await file.writeAsString('ctrlShiftSpace');
      capture = GlobalCapture(channel: channel, preferences: file);
      await capture.start(() {});
      expect(calls, ['ctrlShiftSpace']);
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.arguments == 'ctrlAltT') {
          throw PlatformException(code: 'win32', details: 5);
        }
        return null;
      });
      expect(
        await capture.setShortcut(CaptureShortcut.ctrlAltT),
        contains('5'),
      );
      expect(await file.readAsString(), 'ctrlShiftSpace');
      await capture.setShortcut(CaptureShortcut.off);
      expect(await file.readAsString(), 'off');
    },
  );

  test('Inbox preserves an undated title and assigns local today to time', () {
    final now = DateTime(2026, 12, 18, 23, 55);
    final parsed = parseQuickAdd('Купить молоко', now: now);
    expect(parsed.title, 'Купить молоко');
    expect(
      quickAddSchedule(
        now: now,
        date: parsed.date,
        hour: parsed.hour,
        minute: parsed.minute,
      ),
      (date: null, minutes: null),
    );
    expect(quickAddSchedule(now: now, hour: 9, minute: 5), (
      date: '2026-12-18',
      minutes: 545,
    ));
    expect(quickAddSchedule(now: now, hour: 0), (
      date: '2026-12-18',
      minutes: 0,
    ));
    expect(quickAddSchedule(now: now, date: DateTime(2027, 1, 2), hour: 14), (
      date: '2027-01-02',
      minutes: 840,
    ));
    expect(quickAddSchedule(now: now, defaultToday: true), (
      date: '2026-12-18',
      minutes: null,
    ));
  });
}

import 'dart:io';

import 'package:flutter/services.dart';

enum CaptureShortcut {
  ctrlAltSpace('Ctrl + Alt + Space'),
  ctrlShiftSpace('Ctrl + Shift + Space'),
  ctrlAltT('Ctrl + Alt + T'),
  off('Отключено');

  const CaptureShortcut(this.label);
  final String label;
}

({String? date, int? minutes}) quickAddSchedule({
  required DateTime now,
  DateTime? date,
  int? hour,
  int? minute,
  bool defaultToday = false,
}) {
  final day = date ?? (hour != null || defaultToday ? now.toLocal() : null);
  return (
    date: day?.toIso8601String().split('T').first,
    minutes: hour == null ? null : hour * 60 + (minute ?? 0),
  );
}

class GlobalCapture {
  GlobalCapture({this.preferences, MethodChannel? channel})
    : _channel =
          channel ??
          (Platform.isWindows ? const MethodChannel(channelName) : null);

  static const channelName = 'com.ktldeep.doto/global_capture';
  final File? preferences;
  final MethodChannel? _channel;
  CaptureShortcut _active = CaptureShortcut.off;
  CaptureShortcut get active => _active;
  bool _disposed = false;

  Future<String?> start(
    VoidCallback onActivated, {
    Future<String?> Function(String)? onSubmit,
  }) async {
    final channel = _channel;
    if (channel == null || _disposed) return null;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'submit' && onSubmit != null) {
        if (_disposed || _active == CaptureShortcut.off) {
          throw PlatformException(code: 'inactive');
        }
        final error = await onSubmit(call.arguments as String);
        if (error != null) {
          throw PlatformException(code: 'save', message: error);
        }
        return null;
      }
      if (call.method != 'activated') throw MissingPluginException();
      if (!_disposed && _active != CaptureShortcut.off) onActivated();
      return null;
    });
    var choice = CaptureShortcut.ctrlAltSpace;
    final file = preferences;
    try {
      if (file != null && await file.exists()) {
        final name = (await file.readAsString()).trim();
        choice = CaptureShortcut.values.firstWhere(
          (value) => value.name == name,
          orElse: () => CaptureShortcut.ctrlAltSpace,
        );
      }
    } on FileSystemException {
      return 'Не удалось прочитать настройки сочетания клавиш';
    } on FormatException {
      return 'Повреждён файл настроек сочетания клавиш';
    }
    return setShortcut(choice, persist: false);
  }

  Future<String?> setShortcut(
    CaptureShortcut choice, {
    bool persist = true,
  }) async {
    final channel = _channel;
    if (channel == null || _disposed) return null;
    try {
      await channel.invokeMethod<void>('setShortcut', choice.name);
    } on MissingPluginException {
      return 'Глобальные сочетания клавиш недоступны в этой сборке';
    } on PlatformException catch (error) {
      final code = error.details ?? error.code;
      if (error.code == 'conflict') {
        return '${choice.label} уже занято (Windows $code)';
      }
      return 'Не удалось изменить сочетание клавиш (Windows $code)';
    }
    if (_disposed) return null;
    _active = choice;
    final file = preferences;
    if (persist && file != null) {
      try {
        await file.writeAsString(choice.name, flush: true);
      } on FileSystemException {
        return 'Сочетание изменено, но настройку не удалось сохранить';
      }
    }
    return null;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _channel?.setMethodCallHandler(null);
    _active = CaptureShortcut.off;
    try {
      await _channel?.invokeMethod<void>('setShortcut', 'off');
    } on MissingPluginException {
      return;
    } on PlatformException {
      // The runner also releases its registration on window destruction.
      return;
    }
  }
}

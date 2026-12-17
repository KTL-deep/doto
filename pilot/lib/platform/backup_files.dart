import 'dart:convert';

import 'package:flutter/services.dart';

class BackupFiles {
  const BackupFiles({
    MethodChannel channel = const MethodChannel(
      'com.ktldeep.doto/backup_files',
    ),
  }) : this._(channel);

  const BackupFiles._(this._channel);

  static const int maxBytes = 8 * 1024 * 1024;
  final MethodChannel _channel;

  static void validateText(String value) {
    if (value.length > maxBytes) {
      throw const FormatException('Backup exceeds 8 MiB');
    }
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit < 0xd800 || unit > 0xdfff) continue;
      if (unit > 0xdbff || ++i >= value.length) {
        throw const FormatException('Invalid Unicode in backup');
      }
      final low = value.codeUnitAt(i);
      if (low < 0xdc00 || low > 0xdfff) {
        throw const FormatException('Invalid Unicode in backup');
      }
    }
    if (utf8.encode(value).length > maxBytes) {
      throw const FormatException('Backup exceeds 8 MiB');
    }
  }

  Future<Object?> _invoke(String method, [String? contents]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, contents);
    } on PlatformException catch (error) {
      if (error.code == 'too_large') {
        throw const FormatException('Backup exceeds 8 MiB');
      }
      if (error.code == 'invalid_utf8') {
        throw const FormatException('Invalid UTF-8 in backup');
      }
      throw PlatformException(
        code:
            const {
              'busy',
              'activity_detached',
              'invalid_argument',
              'invalid_selection',
              'dialog_error',
              'io_error',
            }.contains(error.code)
            ? error.code
            : 'backup_error',
        message: 'Backup operation failed',
      );
    }
  }

  Future<bool> save(String contents) async {
    validateText(contents);
    final result = await _invoke('save', contents);
    if (result is! bool) {
      throw const FormatException('Invalid backup save response');
    }
    return result;
  }

  Future<String?> read() => _read('read');

  Future<String?> readCsv() => _read('readCsv');

  Future<String?> _read(String method) async {
    final result = await _invoke(method);
    if (result == null) return null;
    if (result is! String) {
      throw const FormatException('Invalid backup read response');
    }
    validateText(result);
    return result;
  }
}

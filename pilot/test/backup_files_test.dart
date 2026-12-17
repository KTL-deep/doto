import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:doto/platform/backup_files.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    group(platform.name, () {
      final channel = MethodChannel('test/backup_files/${platform.name}');
      final files = BackupFiles(channel: channel);
      final calls = <MethodCall>[];
      Object? response;

      setUp(() {
        debugDefaultTargetPlatformOverride = platform;
        calls.clear();
        response = null;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          final value = response;
          if (value is PlatformException) throw value;
          return value;
        });
      });

      tearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      });

      test('passes UTF-8 text through the injected channel', () async {
        const contents = '{"title":"Задача 📝"}';
        response = true;
        expect(await files.save(contents), isTrue);
        expect(calls.single.method, 'save');
        expect(calls.single.arguments, contents);
        response = contents;
        expect(await files.read(), contents);
        expect(calls.last.method, 'read');
        expect(calls.last.arguments, isNull);
      });

      test('distinguishes cancellation from an empty file', () async {
        response = false;
        expect(await files.save('{}'), isFalse);
        response = null;
        expect(await files.read(), isNull);
        response = '';
        expect(await files.read(), '');
      });

      test('accepts exactly 8 MiB and rejects one extra UTF-8 byte', () async {
        final limit = 'é' * (BackupFiles.maxBytes ~/ 2);
        response = true;
        expect(await files.save(limit), isTrue);
        response = limit;
        expect(await files.read(), limit);
        calls.clear();
        final oversized = '${limit}x';
        await expectLater(files.save(oversized), throwsFormatException);
        expect(calls, isEmpty);
        response = oversized;
        await expectLater(files.read(), throwsFormatException);
      });

      test('rejects malformed Unicode before invoking the platform', () async {
        for (final text in ['\ud800', '\udc00', '\ud800x']) {
          await expectLater(files.save(text), throwsFormatException);
        }
        expect(calls, isEmpty);
      });

      test(
        'maps native format errors and rejects unexpected responses',
        () async {
          for (final code in ['too_large', 'invalid_utf8']) {
            response = PlatformException(code: code);
            await expectLater(files.read(), throwsFormatException);
            await expectLater(files.save('{}'), throwsFormatException);
          }
          response = 1;
          await expectLater(files.read(), throwsFormatException);
          await expectLater(files.save('{}'), throwsFormatException);
          response = null;
          await expectLater(files.save('{}'), throwsFormatException);
        },
      );

      test('preserves typed failures without exposing native paths', () async {
        response = PlatformException(
          code: 'io_error',
          message: 'private.json',
          details: 'private.json',
        );
        await expectLater(
          files.read(),
          throwsA(
            isA<PlatformException>()
                .having((e) => e.code, 'code', 'io_error')
                .having(
                  (e) => e.message,
                  'message',
                  isNot(contains('private.json')),
                )
                .having((e) => e.details, 'details', isNull),
          ),
        );
      });
    });
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:doto/data/task_store.dart';
import 'package:doto/io/ticktick_import.dart';
import 'package:doto/platform/backup_files.dart';
import 'package:doto/ui/ticktick_dialog.dart';

// Synthetic fixtures only. No filesystem, database or native picker is used.
// These tests have not been executed in this no-tools response.
const _csv =
    'Folder Name,List Name,Title,Content,Tags,Priority,Status,Due Date,Task ID,Reminder\r\n'
    ',Учёба,Тестовая задача,Заметка,пример,0,0,,synthetic-1,09:00\r\n';

class _Store implements TaskStore {
  final calls = <bool>[];
  final previews = <Object>[];
  Completer<TickImportResult>? pending;
  bool failPreview = false;
  bool failApply = false;
  TickImportResult result = const TickImportResult(
    imported: 1,
    skipped: 2,
    duplicates: 3,
    lists: 1,
    warnings: ['Reminders are not imported.'],
  );

  @override
  Future<TickImportResult> importTickTick(
    Object preview, {
    required bool apply,
  }) async {
    calls.add(apply);
    previews.add(preview);
    if (apply ? failApply : failPreview) {
      throw StateError('PRIVATE_SYNTHETIC_ERROR');
    }
    if (pending != null) return pending!.future;
    return result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _open(
  WidgetTester tester,
  _Store store,
  Future<String?> Function() choose, {
  ValueChanged<bool?>? onResult,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              final result = await showDialog<bool>(
                context: context,
                builder: (_) => TickTickDialog(store: store, chooseCsv: choose),
              );
              onResult?.call(result);
            },
            child: const Text('Открыть'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Открыть'));
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester) async {
  await tester.tap(find.text('Выбрать CSV'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Synthetic CSV produces a task candidate', () {
    final preview = parseTickTickCsv(_csv);
    expect(preview.candidates, hasLength(1));
    expect(preview.candidates.first.title, 'Тестовая задача');
  });

  testWidgets('Preview is read-only and confirmation reuses the same preview', (
    tester,
  ) async {
    final store = _Store();
    bool? result;
    var picks = 0;
    await _open(tester, store, () async {
      picks++;
      return _csv;
    }, onResult: (value) => result = value);
    await _choose(tester);
    expect(store.calls, [false]);
    expect(result, isNull);
    expect(find.text('Новых задач: 1'), findsOneWidget);
    expect(find.text('Новых списков: 1'), findsOneWidget);
    expect(find.text('Дубликатов: 3'), findsOneWidget);
    expect(find.text('Пропущено строк: 2'), findsOneWidget);
    expect(
      find.textContaining('Предупреждений при разборе CSV'),
      findsOneWidget,
    );
    expect(find.textContaining('неподдерживаемых полях: 1'), findsOneWidget);
    expect(find.textContaining('Reminders are not imported.'), findsNothing);
    expect(find.textContaining('Тестовая задача'), findsNothing);
    await tester.tap(find.text('Импортировать'));
    await tester.pumpAndSettle();
    expect(store.calls, [false, true]);
    expect(identical(store.previews.first, store.previews.last), isTrue);
    expect(picks, 1);
    expect(result, isTrue);
    expect(find.byType(TickTickDialog), findsNothing);
  });

  testWidgets('Picker cancellation makes no store calls', (tester) async {
    final store = _Store();
    await _open(tester, store, () async => null);
    await _choose(tester);
    expect(store.calls, isEmpty);
    expect(find.text('Выбрать CSV'), findsOneWidget);
    expect(find.textContaining('Не удалось'), findsNothing);
  });

  testWidgets('Leaving preview never applies changes', (tester) async {
    final store = _Store();
    bool? result;
    await _open(tester, store, () async => _csv, onResult: (v) => result = v);
    await _choose(tester);
    await tester.tap(find.text('Назад'));
    await tester.pumpAndSettle();
    expect(find.text('Импортировать'), findsNothing);
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
    expect(store.calls, [false]);
    expect(result, isFalse);
  });

  testWidgets(
    'Empty CSV and picker errors are handled without disclosing data',
    (tester) async {
      final store = _Store();
      var first = true;
      await _open(tester, store, () async {
        if (first) {
          first = false;
          return '  \r\n';
        }
        throw StateError('PRIVATE_SYNTHETIC_ERROR');
      });
      await _choose(tester);
      expect(find.textContaining('Не удалось прочитать CSV'), findsOneWidget);
      await _choose(tester);
      expect(find.textContaining('PRIVATE_SYNTHETIC_ERROR'), findsNothing);
      expect(find.textContaining('Не удалось прочитать CSV'), findsOneWidget);
      expect(store.calls, isEmpty);
    },
  );

  testWidgets('Preview and apply errors are sanitized and retryable', (
    tester,
  ) async {
    final store = _Store()..failPreview = true;
    await _open(tester, store, () async => _csv);
    await _choose(tester);
    expect(find.textContaining('Не удалось прочитать CSV'), findsOneWidget);
    expect(find.textContaining('PRIVATE_SYNTHETIC_ERROR'), findsNothing);
    store.failPreview = false;
    store.failApply = true;
    await _choose(tester);
    await tester.tap(find.text('Импортировать'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Не удалось импортировать'), findsOneWidget);
    expect(find.textContaining('PRIVATE_SYNTHETIC_ERROR'), findsNothing);
    expect(find.byType(TickTickDialog), findsOneWidget);
    store.failApply = false;
    await tester.tap(find.text('Импортировать'));
    await tester.pumpAndSettle();
    expect(store.calls, [false, false, true, true]);
    expect(find.byType(TickTickDialog), findsNothing);
  });

  testWidgets('Duplicate-only preview disables confirmation', (tester) async {
    final store = _Store()
      ..result = const TickImportResult(
        imported: 0,
        skipped: 0,
        duplicates: 1,
        lists: 0,
      );
    await _open(tester, store, () async => _csv);
    await _choose(tester);
    expect(find.text('Нет новых задач для импорта.'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Импортировать'),
          )
          .onPressed,
      isNull,
    );
    expect(store.calls, [false]);
  });

  testWidgets('Busy picker, preview and commit block dismissal', (
    tester,
  ) async {
    final store = _Store();
    final picker = Completer<String?>();
    final preview = Completer<TickImportResult>();
    store.pending = preview;
    await _open(tester, store, () => picker.future);
    await tester.tap(find.text('Выбрать CSV'));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(TickTickDialog), findsOneWidget);
    picker.complete(_csv);
    await tester.pump();
    expect(store.calls, [false]);
    await tester.tapAt(const Offset(2, 2));
    await tester.pump();
    expect(find.byType(TickTickDialog), findsOneWidget);
    preview.complete(store.result);
    await tester.pumpAndSettle();
    final commit = Completer<TickImportResult>();
    store.pending = commit;
    await tester.tap(find.text('Импортировать'));
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(TickTickDialog), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Импортировать'),
          )
          .onPressed,
      isNull,
    );
    expect(store.calls, [false, true]);
    commit.complete(store.result);
    await tester.pumpAndSettle();
    expect(find.byType(TickTickDialog), findsNothing);
  });

  testWidgets('Small screens keep actions accessible', (tester) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = _Store();
    await _open(tester, store, () async => _csv);
    await _choose(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('Импортировать'), findsOneWidget);
    await tester.tap(find.text('Назад'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  group('BackupFiles CSV channel', () {
    const channel = MethodChannel('synthetic.doto.backup_files');
    const files = BackupFiles(channel: channel);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test(
      'CSV and JSON use separate methods and support cancellation',
      () async {
        final methods = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          methods.add(call.method);
          expect(call.arguments, isNull);
          return call.method == 'readCsv' ? _csv : null;
        });
        expect(await files.readCsv(), _csv);
        expect(await files.read(), isNull);
        expect(methods, ['readCsv', 'read']);
        messenger.setMockMethodCallHandler(channel, (_) async => null);
        expect(await files.readCsv(), isNull);
      },
    );

    test('CSV rejects wrong response types and oversized UTF-8', () async {
      messenger.setMockMethodCallHandler(channel, (_) async => 42);
      await expectLater(files.readCsv(), throwsFormatException);
      final oversized = 'я' * (BackupFiles.maxBytes ~/ 2 + 1);
      messenger.setMockMethodCallHandler(channel, (_) async => oversized);
      await expectLater(files.readCsv(), throwsFormatException);
    });

    test(
      'Shared validation accepts the boundary and rejects malformed Unicode',
      () {
        expect(
          () => BackupFiles.validateText('a' * BackupFiles.maxBytes),
          returnsNormally,
        );
        expect(
          () => BackupFiles.validateText('a' * (BackupFiles.maxBytes + 1)),
          throwsFormatException,
        );
        expect(
          () => BackupFiles.validateText(String.fromCharCode(0xd800)),
          throwsFormatException,
        );
        expect(
          () => BackupFiles.validateText(String.fromCharCode(0xdc00)),
          throwsFormatException,
        );
      },
    );

    test('Native CSV failures are sanitized', () async {
      for (final code in ['too_large', 'invalid_utf8']) {
        messenger.setMockMethodCallHandler(channel, (_) async {
          throw PlatformException(
            code: code,
            message: 'PRIVATE_SYNTHETIC_ERROR',
          );
        });
        await expectLater(files.readCsv(), throwsFormatException);
      }
      messenger.setMockMethodCallHandler(channel, (_) async {
        throw PlatformException(
          code: 'invalid_selection',
          message: 'PRIVATE_SYNTHETIC_ERROR',
        );
      });
      await expectLater(
        files.readCsv(),
        throwsA(
          isA<PlatformException>()
              .having((e) => e.code, 'code', 'invalid_selection')
              .having((e) => e.message, 'message', 'Backup operation failed'),
        ),
      );
    });
  });
}

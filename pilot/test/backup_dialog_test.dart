import 'dart:io';

import 'package:doto/data/task_store.dart';
import 'package:doto/platform/backup_files.dart';
import 'package:doto/ui/backup_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Picker implements BackupFiles {
  String? input;
  String? saved;
  bool acceptSave = true;
  bool failRead = false;
  int reads = 0;

  @override
  Future<String?> read() async {
    reads++;
    if (failRead) throw StateError('PRIVATE_PATH_TOKEN');
    return input;
  }

  @override
  Future<String?> readCsv() => throw UnimplementedError();

  @override
  Future<bool> save(String text) async {
    if (acceptSave) saved = text;
    return acceptSave;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late TaskStore store;
  late Directory temp;
  late Directory recovery;
  late _Picker picker;

  setUp(() async {
    store = await TaskStore.open(
      databaseFactoryFfiNoIsolate,
      inMemoryDatabasePath,
    );
    temp = await Directory.systemTemp.createTemp('doto-backup-test-');
    recovery = Directory(p.join(temp.path, 'recovery'));
    picker = _Picker();
  });

  tearDown(() async {
    await store.close();
    if (await recovery.exists()) {
      await for (final entry in recovery.list(followLinks: false)) {
        if (entry is Directory &&
            p.basename(entry.path).startsWith('restore-')) {
          final file = File(p.join(entry.path, 'before-restore.json'));
          if (await file.exists()) await file.delete();
          await entry.delete();
        }
      }
      await recovery.delete();
    }
    await temp.delete();
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (_) => BackupDialog(
                  store: store,
                  recoveryDirectory: recovery,
                  files: picker,
                ),
              ),
              child: const Text('Открыть'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Открыть'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.runAsync(() async {
      await tester.tap(find.text(label));
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await tester.pump();
        if (find.byType(LinearProgressIndicator).evaluate().isEmpty) break;
      }
    });
    await tester.pumpAndSettle();
  }

  testWidgets('export and cancelled save leave recovery untouched', (
    tester,
  ) async {
    await open(tester);
    picker.acceptSave = false;
    await tap(tester, 'Экспорт');
    expect(picker.saved, isNull);
    expect(find.text('Резервная копия сохранена.'), findsNothing);
    picker.acceptSave = true;
    await tap(tester, 'Экспорт');
    expect(picker.saved, isNotNull);
    await tester.runAsync(() async {
      await store.restoreBackup(picker.saved!, apply: false);
      expect(await recovery.exists(), isFalse);
    });
  });

  testWidgets(
    'cancelled chooser, read failure and invalid input never restore',
    (tester) async {
      final before = await tester.runAsync(() => store.exportBackup());
      await open(tester);
      await tap(tester, 'Восстановить из файла');
      expect(find.text('Заменить данные'), findsNothing);
      expect(find.textContaining('Не удалось'), findsNothing);
      picker.failRead = true;
      await tap(tester, 'Восстановить из файла');
      expect(find.textContaining('Не удалось прочитать'), findsOneWidget);
      expect(find.textContaining('PRIVATE_PATH_TOKEN'), findsNothing);
      picker.failRead = false;
      picker.input = '{invalid';
      await tap(tester, 'Восстановить из файла');
      expect(picker.reads, 3);
      expect(find.textContaining('Не удалось прочитать'), findsOneWidget);
      expect(find.text('Заменить данные'), findsNothing);
      await tester.runAsync(() async {
        expect(await recovery.exists(), isFalse);
        final summary = await store.restoreBackup(before!, apply: false);
        expect((await store.tasks()).length, summary.tasks);
        expect((await store.lists()).length, summary.lists);
      });
    },
  );

  testWidgets(
    'preview requires confirmation and cancellation creates no file',
    (tester) async {
      picker.input = await tester.runAsync(() => store.exportBackup());
      final summary = await tester.runAsync(
        () => store.restoreBackup(picker.input!, apply: false),
      );
      await open(tester);
      await tap(tester, 'Восстановить из файла');
      expect(find.text('Задач в файле: ${summary!.tasks}'), findsOneWidget);
      expect(find.text('Списков в файле: ${summary.lists}'), findsOneWidget);
      expect(find.textContaining('будут заменены'), findsOneWidget);
      await tap(tester, 'Отмена');
      expect(find.text('Заменить данные'), findsNothing);
      await tester.runAsync(() async {
        expect(await recovery.exists(), isFalse);
      });
    },
  );

  testWidgets('confirmed restores preserve separate verified recovery files', (
    tester,
  ) async {
    picker.input = await tester.runAsync(() => store.exportBackup());
    await open(tester);
    String? firstPath;
    String? firstText;
    for (var i = 0; i < 2; i++) {
      if (i > 0) {
        await tester.tap(find.text('Открыть'));
        await tester.pumpAndSettle();
      }
      await tap(tester, 'Восстановить из файла');
      await tester.runAsync(() async {
        if (i == 0) expect(await recovery.exists(), isFalse);
      });
      await tap(tester, 'Заменить данные');
      expect(find.byType(BackupDialog), findsNothing);
      await tester.runAsync(() async {
        final dirs = await recovery.list(followLinks: false).toList();
        expect(dirs, hasLength(i + 1));
        for (final dir in dirs) {
          expect(dir, isA<Directory>());
          final file = File(p.join(dir.path, 'before-restore.json'));
          final text = await file.readAsString();
          final summary = await store.restoreBackup(text, apply: false);
          expect(summary.tasks, (await store.tasks()).length);
          expect(summary.lists, (await store.lists()).length);
          if (i == 0) {
            firstPath = file.path;
            firstText = text;
          }
        }
        expect(await File(firstPath!).readAsString(), firstText);
      });
    }
  });

  testWidgets('unavailable recovery location blocks replacement', (
    tester,
  ) async {
    picker.input = await tester.runAsync(() => store.exportBackup());
    final blocker = File(recovery.path);
    await tester.runAsync(() async {
      await blocker.writeAsString('keep');
    });
    try {
      await open(tester);
      await tap(tester, 'Восстановить из файла');
      await tap(tester, 'Заменить данные');
      expect(find.textContaining('Восстановление отменено'), findsOneWidget);
      expect(find.byType(BackupDialog), findsOneWidget);
      await tester.runAsync(() async {
        expect(await blocker.readAsString(), 'keep');
      });
    } finally {
      await tester.runAsync(() async {
        await blocker.delete();
      });
    }
  });
}

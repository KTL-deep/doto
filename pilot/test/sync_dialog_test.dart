import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:doto/data/task_store.dart';
import 'package:doto/sync/pack_coordinator.dart';
import 'package:doto/sync/session.dart';
import 'package:doto/ui/sync_dialog.dart';

const _server = 'https://cloud.example.org/nextcloud';
const _user = 'anna';
const _password = 'test-secret-do-not-display';
const _first = '11111111-1111-4111-8111-111111111111';
const _second = '22222222-2222-4222-8222-222222222222';
const _device = '33333333-3333-4333-8333-333333333333';

String _pack(String id) => 'pack-$id-${List.filled(64, 'a').join()}.json';

class _Remote implements SessionRemote {
  _Remote(this.owner);
  final _Fixture owner;

  @override
  Future<Iterable<String>> listNames() async {
    owner.lists++;
    final gate = owner.gate;
    if (gate != null) await gate.future;
    if (owner.fail) throw StateError('remote exception: $_password');
    return List<String>.of(owner.names);
  }

  @override
  Future<void> mkdir() async {
    owner.directories++;
    throw StateError('Unexpected directory creation');
  }

  @override
  PackTransport get transport {
    owner.transports++;
    throw StateError('Transport is outside the listing fixture');
  }

  @override
  void close() => owner.closed++;
}

class _Fixture {
  _Fixture(this.directory, this.store);
  final Directory directory;
  final TaskStore store;
  String? binding;
  final names = <String>[];
  int opens = 0;
  int lists = 0;
  int closed = 0;
  int directories = 0;
  int transports = 0;
  bool fail = false;
  bool credentialsMatched = false;
  Uri? collection;
  Completer<void>? gate;
  bool? returned;
  bool dismissed = false;

  late final SyncSession session = SyncSession(
    store: store,
    privateDirectory: directory,
    readBoundDataset: () async => binding,
    openRemote: (uri, username, password) {
      opens++;
      collection = uri;
      credentialsMatched = username == _user && password == _password;
      return _Remote(this);
    },
  );

  File get configFile =>
      File('${directory.path}${Platform.pathSeparator}sync-config.json');

  Future<void> configure({String? dataset}) async {
    final config = SyncConfig(
      baseUrl: _server,
      username: _user,
      datasetId: dataset,
      deviceId: _device,
    );
    await configFile.writeAsString(jsonEncode(config.toJson()), flush: true);
    binding = dataset;
  }

  static Future<_Fixture> create() async {
    final directory = await Directory.systemTemp.createTemp(
      'doto-sync-dialog-',
    );
    try {
      final store = await TaskStore.open(
        databaseFactoryFfi,
        '${directory.path}${Platform.pathSeparator}fixture.sqlite',
      );
      return _Fixture(directory, store);
    } catch (_) {
      await _deleteOwned(directory);
      rethrow;
    }
  }

  static Future<void> _deleteOwned(Directory directory) async {
    final prefix =
        '${Directory.systemTemp.absolute.path}${Platform.pathSeparator}doto-sync-dialog-';
    if (!directory.absolute.path.startsWith(prefix)) {
      throw StateError('Test temporary path mismatch');
    }
    await directory.delete(recursive: true);
  }

  Future<void> dispose() async {
    final pending = gate;
    if (pending != null && !pending.isCompleted) pending.complete();
    await store.close();
    if (await directory.exists()) await _deleteOwned(directory);
  }
}

Finder _key(String name) => find.byKey(ValueKey('sync-$name'));

Future<void> _until(WidgetTester tester, bool Function() condition) async {
  for (var i = 0; i < 300; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    if (condition()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  fail('Timed out waiting for the dialog');
}

Future<void> _open(
  WidgetTester tester,
  _Fixture fixture, {
  Size size = const Size(800, 900),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              fixture.returned = await showDialog<bool>(
                context: context,
                builder: (_) => SyncDialog(session: fixture.session),
              );
              fixture.dismissed = true;
            },
            child: const Text('Открыть'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Открыть'));
  await tester.pump();
  await _until(tester, () => _key('primary').evaluate().isNotEmpty);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _credentials(WidgetTester tester) async {
  await tester.enterText(_key('server'), _server);
  await tester.enterText(_key('username'), _user);
  await tester.enterText(_key('password'), _password);
  await tester.pump();
}

Future<void> _idle(WidgetTester tester) async {
  await _until(
    tester,
    () =>
        _key('primary').evaluate().isNotEmpty &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty,
  );
  await tester.pumpAndSettle();
}

String _value(WidgetTester tester, String name) =>
    tester.widget<TextFormField>(_key(name)).controller!.text;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late _Fixture fixture;

  setUp(() async {
    fixture = await _Fixture.create();
  });
  tearDown(() async {
    await fixture.dispose();
  });

  testWidgets('360dp: offline startup, protected password and explicit close', (
    tester,
  ) async {
    await _open(tester, fixture, size: const Size(360, 740));
    expect(fixture.opens, 0);
    expect(find.text('Синхронизация'), findsOneWidget);
    expect(find.textContaining('Устройства и сеансы'), findsOneWidget);
    expect(
      find.textContaining('Таймеры, привычки и напоминания'),
      findsOneWidget,
    );
    expect(find.textContaining('Копия для восстановления'), findsOneWidget);
    expect(_value(tester, 'password'), isEmpty);
    final field = tester.widget<TextField>(
      find.descendant(of: _key('password'), matching: find.byType(TextField)),
    );
    expect(field.obscureText, isTrue);
    expect(field.autofillHints, isNull);
    expect(field.enableInteractiveSelection, isFalse);
    expect(field.enableSuggestions, isFalse);
    expect(field.enableIMEPersonalizedLearning, isFalse);
    await _credentials(tester);
    expect(tester.takeException(), isNull);
    await _tap(tester, _key('close'));
    await tester.pumpAndSettle();
    expect(fixture.dismissed, isTrue);
    expect(fixture.returned, isFalse);
    expect(fixture.opens, 0);
    expect(await tester.runAsync(() => fixture.configFile.exists()), isFalse);
  });

  testWidgets('rejects HTTP and WebDAV paths without contacting the server', (
    tester,
  ) async {
    await _open(tester, fixture);
    await _credentials(tester);
    await tester.enterText(_key('server'), 'http://cloud.example.org');
    await _tap(tester, _key('discover'));
    expect(find.text('Укажите корректный HTTPS-адрес'), findsOneWidget);
    await tester.enterText(
      _key('server'),
      '$_server/remote.php/dav/files/anna',
    );
    await _tap(tester, _key('primary'));
    expect(
      find.textContaining('корневой адрес без пути WebDAV'),
      findsOneWidget,
    );
    expect(_key('confirm'), findsNothing);
    expect(fixture.opens, 0);
    expect(_value(tester, 'password'), _password);
  });

  testWidgets(
    'creation requires confirmation and never overwrites an existing dataset',
    (tester) async {
      fixture.names.add(_pack(_first));
      await _open(tester, fixture);
      await _credentials(tester);
      await _tap(tester, _key('primary'));
      await tester.pumpAndSettle();
      expect(find.textContaining('покинут устройство'), findsOneWidget);
      expect(find.textContaining('только эта папка'), findsOneWidget);
      expect(fixture.opens, 0);
      await _tap(tester, _key('secondary'));
      expect(fixture.opens, 0);
      expect(_value(tester, 'password'), _password);
      await _tap(tester, _key('primary'));
      await _tap(tester, _key('confirm'));
      await _idle(tester);
      expect(fixture.opens, 1);
      expect(fixture.closed, 1);
      expect(fixture.directories, 0);
      expect(fixture.transports, 0);
      expect(fixture.credentialsMatched, isTrue);
      expect(
        fixture.collection.toString(),
        '$_server/remote.php/dav/files/anna/DoTo/',
      );
      expect(find.textContaining('уже есть набор данных'), findsOneWidget);
      expect(_value(tester, 'password'), _password);
      expect(find.text('Подключить набор'), findsNothing);
      expect(await tester.runAsync(() => fixture.configFile.exists()), isFalse);
    },
  );

  testWidgets(
    'one result is never auto-selected, and merging requires explicit consent',
    (tester) async {
      fixture.names.addAll([_pack(_first), _pack(_first), 'notes.txt']);
      await _open(tester, fixture, size: const Size(360, 740));
      await _credentials(tester);
      await _tap(tester, _key('discover'));
      await _idle(tester);
      expect(fixture.opens, 1);
      expect(fixture.directories, 0);
      expect(_value(tester, 'password'), isEmpty);
      expect(find.text(_first), findsOneWidget);
      expect(find.text('Подключить набор'), findsNothing);
      expect(find.text('Создать набор'), findsOneWidget);
      await _tap(tester, _key('dataset-$_first'));
      expect(find.text('Подключить набор'), findsOneWidget);
      await _tap(tester, _key('primary'));
      expect(find.text('Введите пароль приложения'), findsOneWidget);
      expect(fixture.opens, 1);
      await tester.enterText(_key('password'), _password);
      await _tap(tester, _key('primary'));
      await tester.pumpAndSettle();
      expect(find.text('Объединить данные?'), findsOneWidget);
      expect(find.text(_first), findsOneWidget);
      expect(fixture.opens, 1);
      await _tap(tester, _key('secondary'));
      expect(_value(tester, 'password'), _password);
      expect(fixture.opens, 1);
      await _tap(tester, _key('primary'));
      fixture.names.clear();
      await _tap(tester, _key('confirm'));
      await _idle(tester);
      expect(fixture.opens, 2);
      expect(fixture.closed, 2);
      expect(fixture.transports, 0);
      expect(find.textContaining('не найден на сервере'), findsOneWidget);
      expect(_value(tester, 'password'), _password);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('editing an account invalidates results and UUID selection', (
    tester,
  ) async {
    fixture.names.addAll([_pack(_second), _pack(_first)]);
    await _open(tester, fixture);
    await _credentials(tester);
    await _tap(tester, _key('discover'));
    await _idle(tester);
    expect(find.text(_first), findsOneWidget);
    expect(find.text(_second), findsOneWidget);
    await _tap(tester, _key('dataset-$_second'));
    expect(find.text('Подключить набор'), findsOneWidget);
    await tester.enterText(_key('username'), 'other');
    await tester.pump();
    expect(find.text(_first), findsNothing);
    expect(find.text(_second), findsNothing);
    expect(find.text('Подключить набор'), findsNothing);
    expect(fixture.opens, 1);
  });

  testWidgets(
    'transport failure preserves drafts and never renders exception details or retries',
    (tester) async {
      fixture.fail = true;
      await _open(tester, fixture);
      await _credentials(tester);
      await _tap(tester, _key('discover'));
      await _idle(tester);
      expect(
        find.textContaining('Не удалось связаться с Nextcloud'),
        findsOneWidget,
      );
      expect(find.textContaining('remote exception'), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) => w is Text && (w.data?.contains(_password) ?? false),
        ),
        findsNothing,
      );
      expect(_value(tester, 'server'), _server);
      expect(_value(tester, 'username'), _user);
      expect(_value(tester, 'password'), _password);
      await tester.pump(const Duration(minutes: 2));
      expect(fixture.opens, 1);
      expect(fixture.closed, 1);

      expect(await tester.runAsync(() => fixture.configFile.exists()), isFalse);
    },
  );

  testWidgets('busy session blocks back, barrier, Escape and explicit close', (
    tester,
  ) async {
    fixture.gate = Completer<void>();
    await _open(tester, fixture);
    await _credentials(tester);
    await _tap(tester, _key('discover'));
    await _until(tester, () => fixture.lists == 1);
    expect(tester.widget<IconButton>(_key('close')).onPressed, isNull);
    expect(_key('primary'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.tapAt(const Offset(2, 2));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(SyncDialog), findsOneWidget);
    expect(fixture.dismissed, isFalse);
    expect(fixture.opens, 1);
    fixture.gate!.complete();
    await _idle(tester);
    expect(fixture.closed, 1);
    expect(_value(tester, 'password'), isEmpty);
    expect(find.textContaining('нет наборов данных'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(fixture.dismissed, isTrue);
    expect(fixture.returned, isFalse);
  });

  testWidgets(
    'saved account without a binding remains editable and starts offline',
    (tester) async {
      await tester.runAsync(() => fixture.configure());
      await _open(tester, fixture);
      expect(_value(tester, 'server'), _server);
      expect(_value(tester, 'username'), _user);
      expect(_value(tester, 'password'), isEmpty);
      expect(fixture.opens, 0);
      expect(_key('discover'), findsOneWidget);
      await tester.enterText(_key('username'), 'another');
      expect(_value(tester, 'username'), 'another');
    },
  );

  testWidgets(
    'bound account is read-only and manual sync uses the saved UUID',
    (tester) async {
      await tester.runAsync(() => fixture.configure(dataset: _first));
      fixture.names.add(_pack(_second));
      await _open(tester, fixture);
      expect(fixture.opens, 0);
      expect(_key('server'), findsNothing);
      expect(_key('username'), findsNothing);
      expect(_key('discover'), findsNothing);
      expect(find.text(_server), findsOneWidget);
      expect(find.text(_user), findsOneWidget);
      expect(
        find.byWidgetPredicate((w) => w is SelectableText && w.data == _first),
        findsOneWidget,
      );
      expect(find.text('Синхронизировать'), findsOneWidget);
      await tester.enterText(_key('password'), _password);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await _until(tester, () => fixture.closed == 1);
      await _idle(tester);
      expect(fixture.opens, 1);
      expect(fixture.credentialsMatched, isTrue);
      expect(fixture.transports, 0);
      expect(find.textContaining('не найден на сервере'), findsOneWidget);
      expect(_value(tester, 'password'), _password);
      expect(_key('dataset-$_second'), findsNothing);
      final saved = await tester.runAsync(
        () => fixture.configFile.readAsString(),
      );
      expect(saved, isNot(contains(_password)));
      await _tap(tester, _key('secondary'));
      await tester.pumpAndSettle();
      expect(fixture.returned, isFalse);
    },
  );

  testWidgets(
    'corrupt local configuration fails closed without exposing its contents',
    (tester) async {
      await tester.runAsync(() async {
        await fixture.configFile.writeAsString(
          'invalid $_password',
          flush: true,
        );
      });
      await _open(tester, fixture);
      expect(
        find.textContaining('Не удалось прочитать настройки'),
        findsOneWidget,
      );
      expect(find.textContaining(_password), findsNothing);
      expect(_key('password'), findsNothing);
      expect(_key('discover'), findsNothing);
      expect(fixture.opens, 0);
      await tester.runAsync(() => fixture.configure(dataset: _first));
      await _tap(tester, _key('primary'));
      await _idle(tester);
      expect(find.text('Набор подключён'), findsOneWidget);
      expect(fixture.opens, 0);
    },
  );
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show DatabaseFactory, databaseFactoryFfi, sqfliteFfiInit;

import 'productivity/store.dart';
import 'data/task_store.dart';
import 'domain/quick_add.dart';
import 'domain/tasks.dart';
import 'platform/global_capture.dart';
import 'platform/reminders.dart';
import 'platform/windows_reminders.dart';
import 'sync/session.dart';
import 'ui/backup_dialog.dart';
import 'ui/sync_dialog.dart';
import 'ui/ticktick_dialog.dart';
import 'ui/day_planner.dart';
import 'ui/productivity.dart';
import 'ui/reminder_dialog.dart';
import 'ui/task_boards.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final DatabaseFactory factory;
    if (Platform.isWindows) {
      sqfliteFfiInit();
      factory = databaseFactoryFfi;
    } else {
      factory = sqflite.databaseFactory;
    }
    final Directory directory;
    if (Platform.isWindows) {
      final appData = Platform.environment['LOCALAPPDATA'];
      if (appData == null || appData.isEmpty) {
        throw StateError('Local application data directory is unavailable.');
      }
      directory = Directory(p.join(appData, 'DoTo'));
    } else {
      directory = Directory(await sqflite.getDatabasesPath());
    }
    await directory.create(recursive: true);
    final store = await TaskStore.open(
      factory,
      p.join(directory.path, 'doto.sqlite'),
    );
    final syncSession = SyncSession(
      store: store,
      privateDirectory: Directory(p.join(directory.path, 'sync')),
    );
    WindowsReminders? windowsReminders;
    if (Platform.isWindows) {
      windowsReminders = WindowsReminders(directory: directory);
      try {
        await windowsReminders.start();
      } catch (_) {
        debugPrint('Не удалось запустить напоминания Windows.');
      }
    }
    ProductivityStore? productivityStore;
    try {
      productivityStore = await ProductivityStore.open(
        factory,
        p.join(directory.path, 'productivity.sqlite'),
      );
    } catch (_) {
      debugPrint('Не удалось открыть базу продуктивности.');
    }
    runApp(
      DoToApp(
        store: store,
        syncSession: syncSession,
        productivityStore: productivityStore,
        closeOnDispose: true,
        windowsReminders: windowsReminders,
        recoveryDirectory: Directory(p.join(directory.path, 'recovery')),
        capture: Platform.isWindows
            ? GlobalCapture(
                preferences: File(p.join(directory.path, 'shortcut.txt')),
              )
            : null,
      ),
    );
  } catch (error) {
    runApp(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _theme(false),
        home: Scaffold(
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: SelectableText('Не удалось открыть базу задач.\n$error'),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

ThemeData _theme(bool paper) {
  final scheme =
      ColorScheme.fromSeed(
        seedColor: const Color(0xFFF3BD55),
        brightness: paper ? Brightness.light : Brightness.dark,
      ).copyWith(
        primary: paper ? const Color(0xFF815300) : const Color(0xFFF3BD55),
        onPrimary: paper ? Colors.white : const Color(0xFF251B09),
        surface: paper ? const Color(0xFFFAF9F6) : const Color(0xFF17191D),
        surfaceContainerLow: paper
            ? const Color(0xFFF1F0EC)
            : const Color(0xFF121418),
        surfaceContainer: paper
            ? const Color(0xFFF4F3EF)
            : const Color(0xFF1E2126),
        surfaceContainerHighest: paper
            ? const Color(0xFFE9E7E1)
            : const Color(0xFF292D34),
        outlineVariant: paper
            ? const Color(0xFFDDDAD2)
            : const Color(0xFF30343B),
      );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    dividerColor: scheme.outlineVariant,
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainerHighest,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    ),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
  );
}

class DoToApp extends StatefulWidget {
  const DoToApp({
    super.key,
    required this.store,
    this.productivityStore,
    this.syncSession,
    this.closeOnDispose = false,
    this.windowsReminders,
    this.capture,
    this.recoveryDirectory,
  });

  final TaskStore store;
  final ProductivityStore? productivityStore;
  final SyncSession? syncSession;
  final bool closeOnDispose;
  final WindowsReminders? windowsReminders;
  final GlobalCapture? capture;
  final Directory? recoveryDirectory;

  @override
  State<DoToApp> createState() => _DoToAppState();
}

class _DoToAppState extends State<DoToApp> {
  bool _paper = false;

  @override
  void dispose() {
    if (widget.closeOnDispose) {
      unawaited(widget.windowsReminders?.close());
      unawaited(widget.productivityStore?.close());
      widget.store.close();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'DoTo',
      debugShowCheckedModeBanner: false,
      theme: _theme(_paper),
      themeAnimationDuration: Duration.zero,
      home: _Home(
        reminderService: widget.windowsReminders == null
            ? null
            : PlatformReminderService(windows: widget.windowsReminders),
        store: widget.store,
        productivityStore: widget.productivityStore,
        capture: widget.capture,
        recoveryDirectory: widget.recoveryDirectory,
        syncSession: widget.syncSession,
        paper: _paper,
        toggleTheme: () => setState(() => _paper = !_paper),
      ),
    );
  }
}

enum _Section {
  today('Сегодня', Icons.wb_sunny_outlined),
  inbox('Входящие', Icons.inbox_outlined),
  upcoming('Предстоящие', Icons.date_range_outlined),
  all('Все задачи', Icons.checklist_rounded),
  kanban('Канбан', Icons.view_kanban_outlined),
  matrix('Матрица Эйзенхауэра', Icons.grid_view_rounded),
  completed('Завершённые', Icons.task_alt_rounded),
  trash('Корзина', Icons.delete_outline_rounded),
  custom('Список', Icons.list_rounded);

  const _Section(this.label, this.icon);
  final String label;
  final IconData icon;
}

String _day(DateTime date) => date.toIso8601String().split('T').first;

String _two(int value) => value.toString().padLeft(2, '0');

String _clock(int minutes) => '${_two(minutes ~/ 60)}:${_two(minutes % 60)}';

String _dateLabel(String value) {
  final date = DateTime.tryParse(value);
  if (date == null) return value;
  final now = DateTime.now();
  if (value == _day(now)) return 'Сегодня';
  if (value == _day(DateTime(now.year, now.month, now.day + 1))) {
    return 'Завтра';
  }
  const months = <String>[
    'января',
    'февраля',
    'марта',
    'апреля',
    'мая',
    'июня',
    'июля',
    'августа',
    'сентября',
    'октября',
    'ноября',
    'декабря',
  ];
  final year = date.year == now.year ? '' : ' ${date.year}';
  return '${date.day} ${months[date.month - 1]}$year';
}

const _recurrences = <String, String>{
  'none': 'Без повтора',
  'daily': 'Каждый день',
  'weekly': 'Каждую неделю',
  'monthly': 'Каждый месяц',
};

class _Draft {
  _Draft({
    this.original,
    this.quickInput,
    required this.title,
    this.notes = '',
    this.date,
    this.minutes,
    this.priority,
    this.tags = const <String>[],
    this.listId,
    this.recurrence = 'none',
  });

  factory _Draft.edit(TaskEntry task) => _Draft(
    original: task,
    title: task.title,
    notes: task.notes,
    date: task.dueDate,
    minutes: task.dueMinutes,
    priority: task.priority,
    tags: List<String>.of(task.tags),
    listId: task.listId,
    recurrence: task.recurrence,
  );

  final TaskEntry? original;
  late final List<Subtask> subtasks = List<Subtask>.of(
    original?.subtasks ?? const <Subtask>[],
  );
  final String? quickInput;
  String title;
  String notes;
  String? date;
  int? minutes;
  int? priority;
  List<String> tags;
  String? listId;
  String recurrence;
}

class _Home extends StatefulWidget {
  final PlatformReminderService? reminderService;

  const _Home({
    this.reminderService,
    required this.store,
    this.productivityStore,
    required this.capture,
    required this.recoveryDirectory,
    this.syncSession,
    required this.paper,
    required this.toggleTheme,
  });

  final TaskStore store;
  final ProductivityStore? productivityStore;
  final GlobalCapture? capture;
  final Directory? recoveryDirectory;
  final SyncSession? syncSession;
  final bool paper;
  final VoidCallback toggleTheme;

  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  final _quick = TextEditingController();
  final _search = TextEditingController();
  final _scaffold = GlobalKey<ScaffoldState>();
  List<TaskEntry> _tasks = <TaskEntry>[];
  List<TaskListEntry> _lists = <TaskListEntry>[];
  _Section _section = _Section.today;
  DateTime? _plannerDate;
  String? _listId;
  _Draft? _draft;
  bool _selecting = false;
  final Set<String> _selectedIds = <String>{};
  bool _searching = false;
  bool _busy = false;
  bool _loaded = false;
  String? _error;

  bool _shortcutBusy = true;
  bool _captureOpen = false;
  bool _backupOpen = false;
  String? _shortcutIssue;

  void _openProductivity(ProductivityMode mode) {
    _scaffold.currentState?.closeDrawer();
    final store = widget.productivityStore;
    final title = mode == ProductivityMode.focus ? 'Pomodoro' : 'Привычки';
    if (store == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Раздел «$title» временно недоступен.')),
      );
      return;
    }
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => Scaffold(
          appBar: AppBar(title: Text(title)),
          body: SafeArea(
            child: ProductivityScreen(store: store, mode: mode),
          ),
        ),
      ),
    );
  }

  bool get _canBackup => widget.recoveryDirectory != null && _canOpenDataDialog;

  bool get _canOpenDataDialog =>
      _loaded &&
      !_busy &&
      !_backupOpen &&
      !_captureOpen &&
      _draft == null &&
      (widget.capture == null || !_shortcutBusy);

  Future<void> _openDataDialog({required bool sync}) async {
    final session = widget.syncSession;
    if (!mounted ||
        !_canOpenDataDialog ||
        (sync && session == null) ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    setState(() {
      _backupOpen = true;
      _captureOpen = true;
    });
    try {
      final scaffold = _scaffold.currentState;
      if (scaffold != null && scaffold.isDrawerOpen) scaffold.closeDrawer();
      if (scaffold != null && scaffold.isEndDrawerOpen) {
        scaffold.closeEndDrawer();
      }
      final oldReminderIds = <String>{
        if (sync && (Platform.isAndroid || widget.reminderService != null))
          for (final task in _tasks)
            if (!task.deleted && !task.completed) task.id,
      };
      final changed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => sync
            ? SyncDialog(session: session!)
            : TickTickDialog(store: widget.store),
      );
      if (!mounted || changed != true) return;
      ScaffoldMessenger.of(context).clearSnackBars();
      setState(() => _backupOpen = false);
      await _run();
      if (!mounted || _error != null) return;
      final activeIds = <String>{
        for (final task in _tasks)
          if (!task.deleted && !task.completed) task.id,
      };
      setState(() {
        if (_listId != null && !_lists.any((list) => list.id == _listId)) {
          _listId = null;
          if (_section == _Section.custom) {
            _section = _Section.today;
            _plannerDate = null;
          }
        }
        _selectedIds.retainAll(_tasks.map((task) => task.id));
        if (_selectedIds.isEmpty) _selecting = false;
      });
      final obsoleteIds = oldReminderIds.difference(activeIds);
      if (obsoleteIds.isEmpty) return;
      setState(() => _busy = true);
      var cancellationFailed = false;
      try {
        for (final id in obsoleteIds) {
          if (!mounted) return;
          try {
            if (await _cancelTaskReminder(id) == false) {
              cancellationFailed = true;
            }
          } catch (_) {
            cancellationFailed = true;
          }
        }
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      if (mounted && cancellationFailed) {
        _notice('Не удалось отменить некоторые старые напоминания.');
      }
    } catch (_) {
      if (mounted) {
        _notice(
          sync
              ? 'Не удалось выполнить синхронизацию.'
              : 'Не удалось выполнить импорт из TickTick.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _backupOpen = false;
          _captureOpen = false;
        });
      }
    }
  }

  Future<void> _openBackup() async {
    if (!_canBackup || !mounted || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    setState(() {
      _backupOpen = true;
      _captureOpen = true;
    });
    try {
      final scaffold = _scaffold.currentState;
      if (scaffold != null && scaffold.isDrawerOpen) scaffold.closeDrawer();
      if (scaffold != null && scaffold.isEndDrawerOpen) {
        scaffold.closeEndDrawer();
      }
      final android = Platform.isAndroid;
      final restored = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => BackupDialog(
          android: android,
          store: widget.store,
          recoveryDirectory: widget.recoveryDirectory!,
        ),
      );
      if (!mounted || restored != true) return;
      final oldTaskIds = _tasks.map((task) => task.id).toSet();
      ScaffoldMessenger.of(context).clearSnackBars();
      setState(() {
        _listId = null;
        _section = _Section.today;
        _plannerDate = null;
        _busy = true;
        _error = null;
      });
      var cancellationFailed = false;
      if (android || widget.reminderService != null) {
        for (final id in oldTaskIds) {
          try {
            final cancellation = _cancelTaskReminder(id);
            if ((await cancellation) == false) cancellationFailed = true;
          } catch (_) {
            cancellationFailed = true;
          }
        }
      }
      if (!mounted) return;
      final reminderWarning = cancellationFailed
          ? ' Не удалось отменить некоторые старые напоминания.'
          : '';
      try {
        final tasks = await widget.store.tasks();
        final lists = await widget.store.lists();
        if (!mounted) return;
        setState(() {
          _tasks = tasks;
          _lists = lists;
          _loaded = true;
        });
        _notice('Данные восстановлены.$reminderWarning');
      } catch (_) {
        if (mounted) {
          setState(() {
            _tasks = <TaskEntry>[];
            _lists = <TaskListEntry>[];
            _loaded = false;
            _error =
                'Данные восстановлены, но не удалось обновить список задач.$reminderWarning';
          });
        }
      } finally {
        if (mounted) setState(() => _busy = false);
      }
    } finally {
      if (mounted) {
        setState(() {
          _backupOpen = false;
          _captureOpen = false;
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _run();
    if (widget.capture != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_configureShortcut());
      });
    }
  }

  @override
  void dispose() {
    unawaited(widget.capture?.dispose());
    _quick.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _run({
    Future<void> Function()? write,
    VoidCallback? onWritten,
    String? message,
    VoidCallback? undo,
  }) async {
    if (_busy || _backupOpen || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (write != null) {
        await write();
        if (!mounted) return;
        onWritten?.call();
      }
      final tasks = await widget.store.tasks();
      final lists = await widget.store.lists();
      if (!mounted) return;
      setState(() {
        _tasks = tasks;
        _lists = lists;
        _loaded = true;
      });
      if (message != null) _notice(message, undo: undo);
    } catch (error) {
      if (mounted) {
        setState(() => _error = 'Не удалось выполнить операцию. $error');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _notice(String text, {VoidCallback? undo}) {
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          duration: Duration(seconds: undo == null ? 3 : 6),
          action: undo == null
              ? null
              : SnackBarAction(label: 'Отменить', onPressed: undo),
        ),
      );
  }

  String? _listName(String? id) {
    if (id == null) return null;
    for (final list in _lists) {
      if (list.id == id) return list.name;
    }
    return null;
  }

  String get _heading => _plannerDate != null
      ? 'План дня'
      : _section == _Section.custom
      ? _listName(_listId) ?? 'Список'
      : _section.label;

  void _select(_Section? section, [String? id]) {
    if (_busy) return;
    _scaffold.currentState?.closeDrawer();
    FocusScope.of(context).unfocus();
    setState(() {
      _selecting = false;
      _selectedIds.clear();
      _plannerDate = section == null ? DateTime.now() : null;
      _section = section ?? _Section.all;
      _listId = id;
      _draft = null;
      _searching = false;
      _search.clear();
    });
  }

  _Draft _parse(String input, {bool inbox = false}) {
    final now = DateTime.now();
    final parsed = parseQuickAdd(input, now: now);
    final schedule = quickAddSchedule(
      now: now,
      date: parsed.date,
      hour: parsed.hour,
      minute: parsed.minute,
      defaultToday: !inbox && _section == _Section.today,
    );
    return _Draft(
      quickInput: input,
      title: parsed.title,
      date: schedule.date,
      minutes: schedule.minutes,
      priority: parsed.priority,
      tags: List<String>.of(parsed.tags),
      listId: !inbox && _section == _Section.custom ? _listId : null,
    );
  }

  Future<void> _configureShortcut([CaptureShortcut? choice]) async {
    final capture = widget.capture;
    if (capture == null || !mounted) return;
    setState(() => _shortcutBusy = true);
    final issue = choice == null
        ? await capture.start(_showCapture)
        : await capture.setShortcut(choice);
    if (!mounted) return;
    setState(() {
      _shortcutBusy = false;
      _shortcutIssue = issue;
    });
    if (issue != null) {
      ScaffoldMessenger.of(context)
        ..removeCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(issue),
            duration: const Duration(seconds: 10),
            action: SnackBarAction(
              label: 'Изменить',
              onPressed: _shortcutSettings,
            ),
          ),
        );
    }
  }

  Future<void> _shortcutSettings() async {
    final capture = widget.capture;
    if (capture == null ||
        _shortcutBusy ||
        !mounted ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final choice = await showDialog<CaptureShortcut>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: const Text('Быстрое добавление'),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 0, 24, 12),
            child: Text('Работает, пока DoTo запущено, даже в свёрнутом окне.'),
          ),
          if (_shortcutIssue != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
              child: Text(
                _shortcutIssue!,
                style: TextStyle(color: Theme.of(dialog).colorScheme.error),
              ),
            ),
          for (final option in CaptureShortcut.values)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialog, option),
              child: Row(
                children: [
                  Icon(
                    option == capture.active
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                  ),
                  const SizedBox(width: 12),
                  Text(option.label),
                ],
              ),
            ),
        ],
      ),
    );
    if (mounted && choice != null) await _configureShortcut(choice);
  }

  Future<void> _showCapture() async {
    if (!mounted || _captureOpen || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    _captureOpen = true;
    var input = '';
    var saving = false;
    String? error;
    try {
      await showDialog<void>(
        context: context,
        builder: (_) => StatefulBuilder(
          builder: (dialog, update) {
            Future<void> submit() async {
              if (saving || !mounted) return;
              if (_busy) {
                update(() => error = 'Дождитесь завершения операции');
                return;
              }
              final draft = _parse(input, inbox: true);
              final title = draft.title.trim();
              if (input.trim().isEmpty || title.isEmpty) {
                update(() => error = 'Введите название задачи');
                return;
              }
              update(() {
                saving = true;
                error = null;
              });
              var written = false;
              await _run(
                write: () async {
                  await widget.store.createTask(
                    title: title,
                    notes: draft.notes,
                    dueDate: draft.date,
                    dueMinutes: draft.minutes,
                    priority: draft.priority,
                    tags: draft.tags,
                    listId: null,
                    recurrence: draft.recurrence,
                  );
                },
                onWritten: () => written = true,
              );
              if (!mounted || !dialog.mounted) return;
              if (written) {
                Navigator.pop(dialog);
                _notice('Задача добавлена во «Входящие»');
              } else {
                update(() {
                  saving = false;
                  error = _error ?? 'Не удалось добавить задачу';
                });
              }
            }

            void cancel() {
              if (!saving) Navigator.pop(dialog);
            }

            return PopScope(
              canPop: !saving,
              child: CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.escape): cancel,
                },
                child: AlertDialog(
                  title: const Text('Новая задача · Входящие'),
                  content: SizedBox(
                    width: 420,
                    child: TextField(
                      key: const ValueKey('global-capture-input'),
                      autofocus: true,
                      readOnly: saving,
                      textInputAction: TextInputAction.done,
                      decoration: InputDecoration(
                        hintText: 'Название задачи',
                        errorText: error,
                        errorMaxLines: 3,
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: Theme.of(dialog).colorScheme.primary,
                            width: 2,
                          ),
                        ),
                      ),
                      onChanged: (value) => input = value,
                      onEditingComplete: () {},
                      onSubmitted: (_) => submit(),
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: saving ? null : cancel,
                      child: const Text('Отмена'),
                    ),
                    FilledButton(
                      onPressed: saving ? null : submit,
                      child: const Text('Добавить'),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      );
    } finally {
      _captureOpen = false;
    }
  }

  void _open(_Draft draft) {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() => _draft = draft);
  }

  void _closeEditor() {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() => _draft = null);
  }

  Future<void> _save(_Draft draft) async {
    if (_busy) return;
    final title = draft.title.trim();
    if (title.isEmpty) {
      _notice('Введите название задачи');
      return;
    }
    final subtasks = List<Subtask>.unmodifiable(draft.subtasks);
    final original = draft.original?.copyWith(subtasks: subtasks);
    final date =
        draft.date ??
        (draft.minutes != null ||
                (original == null && _section == _Section.today)
            ? _day(DateTime.now())
            : null);
    final outsideToday =
        _section == _Section.today && date != _day(DateTime.now());
    final outsideUpcoming =
        _section == _Section.upcoming &&
        (date == null || date.compareTo(_day(DateTime.now())) <= 0);
    final outsideList =
        (_section == _Section.inbox && draft.listId != null) ||
        (_section == _Section.custom && draft.listId != _listId);
    await _run(
      write: () async {
        if (original == null) {
          await widget.store.createTask(
            title: title,
            notes: draft.notes,
            subtasks: subtasks,
            dueDate: date,
            dueMinutes: draft.minutes,
            priority: draft.priority,
            tags: draft.tags,
            listId: draft.listId,
            recurrence: draft.recurrence,
          );
        } else {
          await widget.store.saveTask(
            original.copyWith(
              title: title,
              notes: draft.notes,
              dueDate: date,
              dueMinutes: draft.minutes,
              priority: draft.priority,
              tags: draft.tags,
              listId: draft.listId,
              recurrence: draft.recurrence,
            ),
          );
        }
      },
      onWritten: () {
        if (identical(_draft, draft)) _draft = null;
        if (draft.quickInput != null && draft.quickInput == _quick.text) {
          _quick.clear();
        }
        if (original == null) {
          _search.clear();
          _searching = false;
        }
      },
      message: outsideToday || outsideUpcoming || outsideList
          ? 'Задача сохранена в другом разделе'
          : null,
    );
  }

  Future<bool> _cancelTaskReminder(String id) async {
    final service = widget.reminderService;
    if (service == null && !androidRemindersAvailable) return true;
    try {
      return await (service ?? const PlatformReminderService()).cancel(id) ==
          ReminderStatus.cancelled;
    } catch (_) {
      return false;
    }
  }

  void _showReminderCancellationError() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'Задача сохранена, но отмену напоминания подтвердить не удалось.',
        ),
      ),
    );
  }

  Future<void> _complete(
    TaskEntry task,
    bool value, {
    bool offerUndo = true,
  }) async {
    var written = false;
    await _run(
      write: () => widget.store.setCompleted(task.id, value),
      onWritten: () {
        written = true;
        if (_draft?.original?.id == task.id) _draft = null;
      },
      message: offerUndo
          ? (value ? 'Задача завершена' : 'Задача снова активна')
          : null,
      undo: offerUndo ? () => _complete(task, !value, offerUndo: false) : null,
    );
    if (written && value) unawaited(_cancelAfterWrite(task));
  }

  Future<void> _changeBoardStage(TaskEntry task, BoardStage stage) async {
    if (_busy) return;
    if (_draft?.original?.id == task.id) {
      _notice('Сначала сохрани изменения задачи.');
      return;
    }
    final completed = stage == BoardStage.done;
    final boardStage = completed ? task.boardStage : stage.name;
    if (task.completed == completed && task.boardStage == boardStage) return;
    var written = false;
    await _run(
      write: () => widget.store.saveTask(
        task.copyWith(boardStage: boardStage, completed: completed),
      ),
      onWritten: () {
        written = true;
        if (_draft?.original?.id == task.id) _draft = null;
      },
    );
    if (written && completed && !task.completed) {
      unawaited(_cancelAfterWrite(task));
    }
  }

  Future<void> _moveMatrixTask(TaskEntry task, MatrixQuadrant quadrant) async {
    if (_busy || task.matrixQuadrant == quadrant.name) return;
    if (_draft?.original?.id == task.id) {
      _notice('Сначала сохрани изменения задачи.');
      return;
    }
    await _run(
      write: () =>
          widget.store.saveTask(task.copyWith(matrixQuadrant: quadrant.name)),
      onWritten: () {
        if (_draft?.original?.id == task.id) _draft = null;
      },
    );
  }

  Future<void> _cancelAfterWrite(TaskEntry task) async {
    final cancelled = await _cancelTaskReminder(task.id);
    if (mounted && !cancelled) _showReminderCancellationError();
  }

  Future<void> _delete(
    TaskEntry task,
    bool value, {
    bool offerUndo = true,
  }) async {
    var written = false;
    await _run(
      write: () => widget.store.setDeleted(task.id, value),
      onWritten: () {
        written = true;
        if (_draft?.original?.id == task.id) _draft = null;
      },
      message: offerUndo
          ? (value ? 'Задача в корзине' : 'Задача восстановлена')
          : null,
      undo: offerUndo ? () => _delete(task, !value, offerUndo: false) : null,
    );
    if (written && value) unawaited(_cancelAfterWrite(task));
  }

  Future<void> _addList() async {
    if (_busy) return;
    _scaffold.currentState?.closeDrawer();
    String name = '';
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Новый список'),
        content: TextFormField(
          key: const ValueKey('list-name'),
          autofocus: true,
          maxLength: 80,
          decoration: const InputDecoration(hintText: 'Название списка'),
          onChanged: (value) => name = value,
          onFieldSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, name),
            child: const Text('Создать'),
          ),
        ],
      ),
    );
    if (!mounted || result == null) return;
    final trimmed = result.trim();
    if (trimmed.isEmpty) {
      _notice('Введите название списка');
      return;
    }
    if (_lists.any(
      (item) => item.name.toLowerCase() == trimmed.toLowerCase(),
    )) {
      _notice('Такой список уже есть');
      return;
    }
    await _run(
      write: () async {
        await widget.store.addList(trimmed);
      },
    );
  }

  Future<void> _removeList(TaskListEntry list) async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Удалить список?'),
        content: Text(
          'Все задачи из списка «${list.name}» перейдут во «Входящие». Задачи сохранятся.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Удалить список'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    _scaffold.currentState?.closeDrawer();
    await _run(
      write: () async {
        await widget.store.removeList(list.id);
      },
      onWritten: () {
        if (_listId == list.id) {
          _section = _Section.inbox;
          _listId = null;
        }
        if (_draft?.listId == list.id || _draft?.original?.listId == list.id) {
          _draft = null;
        }
      },
      message: 'Список удалён. Задачи сохранены',
    );
  }

  bool _matches(TaskEntry task, _Section section, String today, [String? id]) {
    if (section == _Section.trash) return task.deleted;
    if (task.deleted) return false;
    if (section == _Section.completed) return task.completed;
    if (section == _Section.kanban) return true;
    if (task.completed) return false;
    return switch (section) {
      _Section.today => task.dueDate == today,
      _Section.inbox => task.listId == null,
      _Section.upcoming => (task.dueDate ?? '').compareTo(today) > 0,
      _Section.all || _Section.kanban || _Section.matrix => true,
      _Section.custom => task.listId == id,
      _Section.completed || _Section.trash => false,
    };
  }

  List<TaskEntry> _visible(String today) {
    final query = _search.text.trim().toLowerCase();
    final result = _tasks.where((task) {
      if (!_matches(task, _section, today, _listId)) return false;
      if (query.isEmpty) return true;
      return <String>[
        task.title,
        task.notes,
        ...task.tags,
      ].join(' ').toLowerCase().contains(query);
    }).toList();
    result.sort((a, b) {
      final date = (a.dueDate ?? '9999-12-31').compareTo(
        b.dueDate ?? '9999-12-31',
      );
      if (date != 0) return date;
      final time = (a.dueMinutes ?? 1440).compareTo(b.dueMinutes ?? 1440);
      if (time != 0) return time;
      final title = a.title.toLowerCase().compareTo(b.title.toLowerCase());
      return title == 0 ? a.id.compareTo(b.id) : title;
    });
    return result;
  }

  Widget _navigation(String today) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    Widget item(_Section? section, {TaskListEntry? list}) {
      final selected = _plannerDate != null
          ? section == null
          : _section == section && _listId == list?.id;
      final count = section == null
          ? 0
          : _tasks
                .where((task) => _matches(task, section, today, list?.id))
                .length;
      return ListTile(
        key: ValueKey('nav-${list?.id ?? section?.name ?? 'planner'}'),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        selected: selected,
        selectedColor: colors.primary,
        selectedTileColor: colors.primary.withValues(alpha: 0.12),
        contentPadding: const EdgeInsets.only(left: 12, right: 8),
        horizontalTitleGap: 10,
        minLeadingWidth: 22,
        leading: Icon(section?.icon ?? Icons.calendar_month_outlined, size: 21),
        title: Text(
          list?.name ?? section?.label ?? 'План дня',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
        ),
        trailing: list != null
            ? IconButton(
                key: ValueKey('remove-list-${list.id}'),
                tooltip: 'Удалить список',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.more_horiz, size: 20),
                onPressed: () => _removeList(list),
              )
            : count > 0
            ? Text('$count', style: theme.textTheme.labelMedium)
            : null,
        onTap: () => _select(section, list?.id),
      );
    }

    return Material(
      color: colors.surfaceContainerLow,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 24, 16, 20),
            child: Row(
              children: [
                Icon(
                  Icons.check_circle_rounded,
                  color: colors.primary,
                  size: 28,
                ),
                const SizedBox(width: 10),
                Text(
                  'DoTo',
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.8,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: [
                for (final section in _Section.values) ...[
                  if (section != _Section.custom) item(section),
                  if (section == _Section.today) item(null),
                ],
                const Divider(height: 32, indent: 10, endIndent: 10),
                Padding(
                  padding: const EdgeInsets.only(left: 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Списки',
                          style: theme.textTheme.titleSmall,
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('add-list'),
                        tooltip: 'Новый список',
                        onPressed: _addList,
                        icon: const Icon(Icons.add_rounded, size: 22),
                      ),
                    ],
                  ),
                ),
                for (final list in _lists) item(_Section.custom, list: list),
                const Divider(height: 32, indent: 10, endIndent: 10),
                if (widget.capture != null)
                  ListTile(
                    key: const ValueKey('capture-settings'),
                    leading: Icon(
                      _shortcutIssue == null
                          ? Icons.keyboard_outlined
                          : Icons.warning_amber_rounded,
                    ),
                    title: const Text('Быстрое добавление'),
                    subtitle: Text(widget.capture!.active.label),
                    onTap: _shortcutBusy ? null : _shortcutSettings,
                  ),
                ListTile(
                  key: const ValueKey('nav-pomodoro'),
                  leading: const Icon(Icons.timer_outlined),
                  title: const Text('Pomodoro'),
                  onTap: () => _openProductivity(ProductivityMode.focus),
                ),
                ListTile(
                  key: const ValueKey('nav-habits'),
                  leading: const Icon(Icons.repeat_outlined),
                  title: const Text('Привычки'),
                  onTap: () => _openProductivity(ProductivityMode.habits),
                ),
                if (widget.syncSession != null)
                  ListTile(
                    key: const ValueKey('sync-settings'),
                    leading: const Icon(Icons.sync_rounded),
                    title: const Text('Синхронизация DoTo'),
                    enabled: _canOpenDataDialog,
                    onTap: _canOpenDataDialog
                        ? () => _openDataDialog(sync: true)
                        : null,
                  ),
                ListTile(
                  key: const ValueKey('ticktick-import'),
                  leading: const Icon(Icons.file_download_outlined),
                  title: const Text('Импорт из TickTick'),
                  enabled: _canOpenDataDialog,
                  onTap: _canOpenDataDialog
                      ? () => _openDataDialog(sync: false)
                      : null,
                ),
                if (widget.recoveryDirectory != null)
                  ListTile(
                    key: const ValueKey('backup-settings'),
                    leading: const Icon(Icons.backup_outlined),
                    title: const Text('Резервная копия'),
                    subtitle: const Text(
                      'Таймер, история Pomodoro и привычки хранятся только на этом устройстве, не синхронизируются и не входят в резервную копию задач.',
                    ),
                    enabled: _canBackup,
                    onTap: _canBackup ? _openBackup : null,
                  ),
                ListTile(
                  key: const ValueKey('theme-toggle'),
                  leading: Icon(
                    widget.paper
                        ? Icons.dark_mode_outlined
                        : Icons.light_mode_outlined,
                  ),
                  title: Text(widget.paper ? 'Графит' : 'Бумага'),
                  onTap: widget.toggleTheme,
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
        ],
      ),
    );
  }

  bool get _supportsBulk =>
      _plannerDate == null &&
      !const {'kanban', 'matrix', 'eisenhower'}.contains(_section.name);

  void _toggleBulkTask(String id) {
    if (_busy || !_selecting || _draft != null) return;
    setState(() {
      if (!_selectedIds.remove(id) && _selectedIds.length < 512) {
        _selectedIds.add(id);
      }
    });
  }

  Future<void> _applySelection(
    TaskBulkAction action,
    List<TaskEntry> visible,
  ) async {
    if (_busy || !_selecting || !_supportsBulk || _draft != null) return;
    final ids = visible
        .where((task) => _selectedIds.contains(task.id))
        .map((task) => task.id)
        .toSet();
    if (ids.isEmpty) return;
    final section = _section;
    final sourceList = _listId;
    String? listId;
    int? priority;
    if (action == TaskBulkAction.trash) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Переместить в корзину?'),
          content: Text(
            'Выбрано задач: ${ids.length}. Их можно будет восстановить из корзины.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('В корзину'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    } else if (action == TaskBulkAction.moveToList) {
      final lists = List<TaskListEntry>.of(_lists);
      final choice = await showDialog<int>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Переместить в список'),
          children: [
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, 0),
              child: const Text('Входящие'),
            ),
            for (var i = 0; i < lists.length; i++)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, i + 1),
                child: Text(_listName(lists[i].id) ?? 'Список'),
              ),
          ],
        ),
      );
      if (choice == null) return;
      listId = choice == 0 ? null : lists[choice - 1].id;
    } else if (action == TaskBulkAction.setPriority) {
      final choice = await showDialog<int>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Установить приоритет'),
          children: [
            for (final value in const [1, 2, 3, 0])
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, value),
                child: Text(value == 0 ? 'Без приоритета' : 'P$value'),
              ),
          ],
        ),
      );
      if (choice == null) return;
      priority = choice == 0 ? null : choice;
    }
    if (!mounted ||
        _busy ||
        !_selecting ||
        !_supportsBulk ||
        _draft != null ||
        _section != section ||
        _listId != sourceList) {
      return;
    }
    int? changed;
    await _run(
      write: () async {
        changed = await widget.store.applyBulk(
          ids,
          action,
          listId: listId,
          priority: priority,
        );
      },
    );
    if (!mounted || changed == null || _error != null) return;
    if (changed! > 0 &&
        (action == TaskBulkAction.complete || action == TaskBulkAction.trash)) {
      for (final task in visible) {
        if (ids.contains(task.id) &&
            !task.deleted &&
            (action == TaskBulkAction.trash || !task.completed)) {
          unawaited(_cancelAfterWrite(task));
        }
      }
    }
    setState(() {
      _selecting = false;
      _selectedIds.clear();
    });
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('Изменено задач: $changed')));
  }

  Widget _header(bool wide, List<TaskEntry> visible) {
    final theme = Theme.of(context);
    final visibleIds = visible.map((task) => task.id).toSet();
    final count = _selectedIds.intersection(visibleIds).length;
    final allSelected = visibleIds.isNotEmpty && count == visibleIds.length;
    if (_selecting && _supportsBulk) {
      return Padding(
        padding: EdgeInsets.fromLTRB(wide ? 22 : 6, 12, 8, 12),
        child: Row(
          children: [
            IconButton(
              key: const ValueKey('bulk-close'),
              tooltip: 'Завершить выбор',
              icon: const Icon(Icons.close_rounded),
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _selecting = false;
                      _selectedIds.clear();
                    }),
            ),
            Expanded(
              child: Text(
                'Выбрано: $count',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium,
              ),
            ),
            IconButton(
              key: const ValueKey('bulk-select-all'),
              tooltip: allSelected
                  ? 'Снять выделение'
                  : 'Выбрать до 512 видимых задач',
              icon: Icon(allSelected ? Icons.deselect : Icons.select_all),
              onPressed: _busy || visibleIds.isEmpty
                  ? null
                  : () => setState(() {
                      _selectedIds.clear();
                      if (!allSelected) {
                        _selectedIds.addAll(visibleIds.take(512));
                      }
                    }),
            ),
            PopupMenuButton<TaskBulkAction>(
              key: const ValueKey('bulk-actions'),
              tooltip: 'Действия с выбранными задачами',
              enabled: !_busy && count > 0 && _draft == null,
              icon: const Icon(Icons.more_vert_rounded),
              onSelected: (action) => _applySelection(action, visible),
              itemBuilder: (context) => [
                if (_section == _Section.trash)
                  const PopupMenuItem(
                    value: TaskBulkAction.restore,
                    child: Text('Восстановить'),
                  )
                else ...[
                  if (visible.any(
                    (task) => _selectedIds.contains(task.id) && !task.completed,
                  ))
                    const PopupMenuItem(
                      value: TaskBulkAction.complete,
                      child: Text('Завершить'),
                    ),
                  if (visible.any(
                    (task) => _selectedIds.contains(task.id) && task.completed,
                  ))
                    const PopupMenuItem(
                      value: TaskBulkAction.reopen,
                      child: Text('Вернуть в работу'),
                    ),
                  const PopupMenuItem(
                    value: TaskBulkAction.moveToList,
                    child: Text('Переместить в список…'),
                  ),
                  const PopupMenuItem(
                    value: TaskBulkAction.setPriority,
                    child: Text('Установить приоритет…'),
                  ),
                  const PopupMenuItem(
                    value: TaskBulkAction.trash,
                    child: Text('В корзину…'),
                  ),
                ],
              ],
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(wide ? 22 : 6, 12, 8, 12),
      child: Row(
        children: [
          if (!wide)
            IconButton(
              key: const ValueKey('open-menu'),
              tooltip: 'Разделы',
              icon: const Icon(Icons.menu_rounded),
              onPressed: () => _scaffold.currentState?.openDrawer(),
            ),
          Expanded(
            child: Text(
              _heading,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w700,
                letterSpacing: -0.5,
              ),
            ),
          ),
          if (_supportsBulk)
            IconButton(
              key: const ValueKey('toggle-selection'),
              tooltip: _draft == null
                  ? 'Выбрать задачи'
                  : 'Сначала закройте редактор задачи',
              icon: const Icon(Icons.checklist_rounded),
              onPressed: _busy || _draft != null || visible.isEmpty
                  ? null
                  : () {
                      FocusScope.of(context).unfocus();
                      setState(() {
                        _selectedIds.clear();
                        _selecting = true;
                      });
                    },
            ),
          IconButton(
            key: const ValueKey('toggle-search'),
            tooltip: _searching ? 'Закрыть поиск' : 'Поиск',
            icon: Icon(_searching ? Icons.close_rounded : Icons.search_rounded),
            onPressed: () {
              setState(() {
                _searching = !_searching;
                if (!_searching) _search.clear();
              });
            },
          ),
        ],
      ),
    );
  }

  Widget _composer() {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        child: ValueListenableBuilder<TextEditingValue>(
          valueListenable: _quick,
          builder: (context, value, child) {
            final draft = value.text.trim().isEmpty ? null : _parse(value.text);
            final preview = <String>[
              if (draft?.date != null) _dateLabel(draft!.date!),
              if (draft?.minutes != null) _clock(draft!.minutes!),
              if (draft?.priority != null) 'P${draft!.priority}',
              if (draft != null) ...draft.tags.map((tag) => '#$tag'),
            ];
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (preview.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                    child: Text(
                      preview.join('  ·  '),
                      key: const ValueKey('quick-preview'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(
                        context,
                      ).textTheme.labelMedium?.copyWith(color: colors.primary),
                    ),
                  ),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('quick-add'),
                        controller: _quick,
                        textInputAction: TextInputAction.done,
                        decoration: InputDecoration(
                          hintText: 'Добавить задачу',
                          suffixIcon: IconButton(
                            key: const ValueKey('quick-details'),
                            tooltip: 'Открыть подробности',
                            icon: const Icon(Icons.tune_rounded, size: 21),
                            onPressed: () => _open(_parse(_quick.text)),
                          ),
                        ),
                        onSubmitted: (text) => _save(_parse(text)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(
                      key: const ValueKey('quick-submit'),
                      tooltip: 'Добавить задачу',
                      icon: const Icon(Icons.add_rounded),
                      onPressed: () => _save(_parse(_quick.text)),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _taskTile(TaskEntry task) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final selecting = _selecting && _supportsBulk;
    final selected = selecting
        ? _selectedIds.contains(task.id)
        : _draft?.original?.id == task.id;
    final listName = _listName(task.listId);
    final details = <String>[
      if (task.dueDate != null &&
          _section != _Section.today &&
          _section != _Section.upcoming)
        _dateLabel(task.dueDate!),
      if (task.dueMinutes != null) _clock(task.dueMinutes!),
      if (task.priority != null) 'P${task.priority}',
      if (task.recurrence != 'none')
        _recurrences[task.recurrence] ?? task.recurrence,
      if (listName != null && _section != _Section.custom) listName,
      ...task.tags.map((tag) => '#$tag'),
    ];
    return Material(
      key: ValueKey('task-${task.id}'),
      color: selected
          ? colors.primary.withValues(alpha: 0.09)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: selecting
            ? (_busy ? null : () => _toggleBulkTask(task.id))
            : task.deleted
            ? null
            : () => _open(_Draft.edit(task)),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Row(
            children: [
              if (selecting)
                Checkbox(
                  key: ValueKey('select-${task.id}'),
                  value: selected,
                  onChanged: _busy ? null : (_) => _toggleBulkTask(task.id),
                )
              else if (task.deleted)
                const SizedBox(
                  width: 48,
                  child: Icon(Icons.delete_outline_rounded, size: 20),
                )
              else
                Checkbox(
                  key: ValueKey('complete-${task.id}'),
                  value: task.completed,
                  shape: const CircleBorder(),
                  onChanged: (value) {
                    if (value != null) _complete(task, value);
                  },
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      task.title,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        decoration: task.completed
                            ? TextDecoration.lineThrough
                            : null,
                        color: task.completed
                            ? colors.onSurfaceVariant
                            : colors.onSurface,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (details.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        details.join('  ·  '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                key: ValueKey(
                  '${task.deleted ? 'restore' : 'trash'}-${task.id}',
                ),
                tooltip: task.deleted ? 'Восстановить' : 'В корзину',
                icon: Icon(
                  task.deleted
                      ? Icons.restore_rounded
                      : Icons.delete_outline_rounded,
                  size: 20,
                ),
                color: colors.onSurfaceVariant,
                onPressed: () => _delete(task, !task.deleted),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String? _group(TaskEntry task) {
    if (_section == _Section.today) {
      return task.dueMinutes == null ? 'Без времени' : 'По времени';
    }
    if (_section == _Section.upcoming && task.dueDate != null) {
      return _dateLabel(task.dueDate!);
    }
    return null;
  }

  Widget _checklist(List<TaskEntry> tasks) {
    final theme = Theme.of(context);
    if (!_loaded && _busy) {
      return const Center(child: CircularProgressIndicator());
    }
    if (tasks.isEmpty) {
      final empty = _search.text.trim().isNotEmpty
          ? 'Ничего не найдено'
          : switch (_section) {
              _Section.today => 'На сегодня задач нет',
              _Section.upcoming => 'Нет предстоящих задач',
              _Section.completed => 'Здесь появятся завершённые задачи',
              _Section.trash => 'Корзина пуста',
              _Section.inbox => 'Во входящих пусто',
              _Section.all ||
              _Section.kanban ||
              _Section.matrix ||
              _Section.custom => 'Задач пока нет',
            };
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _search.text.trim().isEmpty
                    ? Icons.done_all_rounded
                    : Icons.search_off_rounded,
                size: 40,
                color: theme.colorScheme.outline,
              ),
              const SizedBox(height: 12),
              Text(
                empty,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return ListView.builder(
      key: ValueKey('tasks-${_section.name}-${_listId ?? ''}'),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
      itemCount: tasks.length,
      itemBuilder: (context, index) {
        final task = tasks[index];
        final group = _group(task);
        final start =
            group != null && (index == 0 || _group(tasks[index - 1]) != group);
        return Column(
          key: ValueKey('row-${task.id}'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (start)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 16, 12, 7),
                child: Text(
                  group,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            _taskTile(task),
            const Divider(height: 1, indent: 48, endIndent: 12),
          ],
        );
      },
    );
  }

  Widget _taskContent(List<TaskEntry> tasks, String today) {
    if (_section != _Section.kanban && _section != _Section.matrix) {
      return _checklist(tasks);
    }
    return TaskBoards(
      mode: _section == _Section.kanban
          ? BoardMode.kanban
          : BoardMode.eisenhower,
      tasks: tasks,
      stages: <String, BoardStage>{
        for (final task in tasks)
          task.id: task.completed
              ? BoardStage.done
              : task.boardStage == 'doing'
              ? BoardStage.doing
              : BoardStage.todo,
      },
      overrides: <String, MatrixQuadrant>{
        for (final task in tasks)
          for (final quadrant in MatrixQuadrant.values)
            if (quadrant.name == task.matrixQuadrant) task.id: quadrant,
      },
      today: DateTime.parse(today),
      onOpen: (task) => _open(_Draft.edit(task)),
      onStageChanged: _changeBoardStage,
      onMatrixMove: _moveMatrixTask,
    );
  }

  Widget _middle(bool wide, String today) {
    final tasks = _visible(today);
    return Column(
      children: [
        _header(wide, tasks),
        if (_searching)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
            child: TextField(
              key: const ValueKey('search'),
              controller: _search,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'Поиск в разделе',
                prefixIcon: Icon(Icons.search_rounded),
              ),
              onChanged: (_) => setState(() {
                if (_selecting) _selectedIds.clear();
              }),
            ),
          ),
        const Divider(height: 1),
        Expanded(
          child: AnimatedSwitcher(
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 180),
            child: SizedBox.expand(
              key: ValueKey(_plannerDate != null),
              child: _plannerDate == null
                  ? _taskContent(tasks, today)
                  : DayPlanner(
                      tasks: tasks,
                      initialDate: _plannerDate!,
                      onOpen: (task) => _open(_Draft.edit(task)),
                      onAdd: (date) =>
                          _open(_Draft(title: '', date: _day(date))),
                    ),
            ),
          ),
        ),
        if (!_selecting &&
            _plannerDate == null &&
            _section != _Section.completed &&
            _section != _Section.trash) ...[
          const Divider(height: 1),
          _composer(),
        ],
      ],
    );
  }

  Widget _details(bool wide) {
    final draft = _draft;
    final theme = Theme.of(context);
    if (draft == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.subject_rounded,
                size: 36,
                color: theme.colorScheme.outline,
              ),
              const SizedBox(height: 12),
              Text('Выберите задачу', style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                'Здесь можно изменить её детали',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return _Editor(
      key: ObjectKey(draft),
      draft: draft,
      lists: _lists,
      wide: wide,
      onClose: _closeEditor,
      onSave: () => _save(draft),
    );
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final wide = width >= 900;
    final editing = !wide && _draft != null;
    final today = _day(DateTime.now());
    final colors = Theme.of(context).colorScheme;
    return PopScope<Object?>(
      canPop: !editing,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && editing) _closeEditor();
      },
      child: Scaffold(
        key: _scaffold,
        resizeToAvoidBottomInset: true,
        drawer: wide || editing
            ? null
            : Drawer(width: 286, child: SafeArea(child: _navigation(today))),
        body: SafeArea(
          child: Column(
            children: [
              if (_error != null)
                Material(
                  color: colors.errorContainer,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _error!,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: colors.onErrorContainer),
                          ),
                        ),
                        TextButton(
                          onPressed: () => _run(),
                          child: const Text('Обновить'),
                        ),
                        IconButton(
                          tooltip: 'Закрыть',
                          onPressed: () => setState(() => _error = null),
                          icon: const Icon(Icons.close_rounded),
                        ),
                      ],
                    ),
                  ),
                ),
              Expanded(
                child: AbsorbPointer(
                  absorbing: _busy,
                  child: wide
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(
                              width: width >= 1150 ? 240 : 212,
                              child: _navigation(today),
                            ),
                            const VerticalDivider(width: 1),
                            Expanded(child: _middle(true, today)),
                            const VerticalDivider(width: 1),
                            SizedBox(
                              width: width >= 1150 ? 352 : 300,
                              child: Material(
                                color: colors.surfaceContainer,
                                child: _details(true),
                              ),
                            ),
                          ],
                        )
                      : Stack(
                          fit: StackFit.expand,
                          children: [
                            Visibility(
                              visible: !editing,
                              maintainState: _plannerDate != null,
                              child: _middle(false, today),
                            ),
                            if (editing) _details(false),
                          ],
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Editor extends StatefulWidget {
  const _Editor({
    super.key,
    required this.draft,
    required this.lists,
    required this.wide,
    required this.onClose,
    required this.onSave,
  });

  final _Draft draft;
  final List<TaskListEntry> lists;
  final bool wide;
  final VoidCallback onClose;
  final VoidCallback onSave;

  @override
  State<_Editor> createState() => _ReminderEditorState();
}

class _ReminderEditorState extends _EditorState {
  @override
  Widget build(BuildContext context) {
    final editor = super.build(context);
    final task = draft.original;
    final service = context
        .findAncestorWidgetOfExactType<_Home>()
        ?.reminderService;
    if ((service == null && !androidRemindersAvailable) ||
        task == null ||
        task.completed ||
        task.deleted) {
      return editor;
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: IconButton(
            key: const ValueKey('task-reminder'),
            tooltip: 'Напоминание',
            icon: const Icon(Icons.notifications_outlined),
            onPressed: () => showReminderDialog(
              context,
              service: service,
              id: task.id,
              title: task.title,
              date: draft.date,
              minutes: draft.minutes,
            ),
          ),
        ),
        Flexible(child: editor),
      ],
    );
  }
}

class _EditorState extends State<_Editor> {
  _Draft get draft => widget.draft;

  Future<void> _editSubtask([Subtask? item]) async {
    final target = draft;
    var title = item?.title ?? '';
    final form = GlobalKey<FormState>();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        void submit() {
          if (form.currentState!.validate()) {
            Navigator.pop(dialogContext, title.trim());
          }
        }

        return AlertDialog(
          scrollable: true,
          title: Text(item == null ? 'Новая подзадача' : 'Изменить подзадачу'),
          content: Form(
            key: form,
            child: TextFormField(
              key: const ValueKey('subtask-title'),
              initialValue: title,
              autofocus: true,
              textCapitalization: TextCapitalization.sentences,
              textInputAction: TextInputAction.done,
              decoration: const InputDecoration(
                labelText: 'Название подзадачи',
              ),
              validator: (value) => (value ?? '').trim().isEmpty
                  ? 'Введите название подзадачи'
                  : null,
              onChanged: (value) => title = value,
              onFieldSubmitted: (_) => submit(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Отмена'),
            ),
            FilledButton(
              key: const ValueKey('subtask-submit'),
              onPressed: submit,
              child: Text(item == null ? 'Добавить' : 'Готово'),
            ),
          ],
        );
      },
    );
    if (!mounted || result == null || !identical(draft, target)) return;
    setState(() {
      final items = target.subtasks;
      if (item == null) {
        var stamp = DateTime.now().microsecondsSinceEpoch;
        while (items.any((entry) => entry.id == 'subtask-$stamp')) {
          stamp++;
        }
        items.add(Subtask(id: 'subtask-$stamp', title: result, done: false));
      } else {
        final index = items.indexWhere((entry) => entry.id == item.id);
        if (index >= 0) items[index] = items[index].copyWith(title: result);
      }
    });
  }

  Widget _subtaskRow(Subtask item) {
    return Row(
      key: ValueKey('subtask-${item.id}'),
      children: [
        Checkbox(
          key: ValueKey('subtask-check-${item.id}'),
          semanticLabel: 'Выполнение подзадачи «${item.title}»',
          value: item.done,
          onChanged: (value) {
            if (value == null) return;
            final index = draft.subtasks.indexWhere(
              (entry) => entry.id == item.id,
            );
            if (index < 0) return;
            setState(() {
              draft.subtasks[index] = item.copyWith(done: value);
            });
          },
        ),
        Expanded(
          child: TextButton(
            key: ValueKey('subtask-edit-${item.id}'),
            style: TextButton.styleFrom(
              alignment: AlignmentDirectional.centerStart,
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
              foregroundColor: Theme.of(context).colorScheme.onSurface,
            ),
            onPressed: () => _editSubtask(item),
            child: Text(
              item.title,
              semanticsLabel: 'Изменить подзадачу «${item.title}»',
              style: TextStyle(
                decoration: item.done ? TextDecoration.lineThrough : null,
              ),
            ),
          ),
        ),
        IconButton(
          key: ValueKey('subtask-remove-${item.id}'),
          tooltip: 'Удалить подзадачу «${item.title}»',
          icon: const Icon(Icons.close_rounded, size: 20),
          onPressed: () => setState(() {
            draft.subtasks.removeWhere((entry) => entry.id == item.id);
          }),
        ),
      ],
    );
  }

  Future<void> _pickDate() async {
    final initial = DateTime.tryParse(draft.date ?? '') ?? DateTime.now();
    final result = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(initial.year < 1900 ? initial.year : 1900),
      lastDate: DateTime(initial.year > 2200 ? initial.year : 2200, 12, 31),
      helpText: 'Выберите дату',
      cancelText: 'Отмена',
      confirmText: 'Готово',
      fieldLabelText: 'Дата',
      errorFormatText: 'Проверьте формат даты',
      errorInvalidText: 'Недопустимая дата',
    );
    if (!mounted || result == null) return;
    setState(() => draft.date = _day(result));
  }

  Future<void> _pickTime() async {
    final minutes = draft.minutes;
    final result = await showTimePicker(
      context: context,
      initialTime: minutes == null
          ? TimeOfDay.now()
          : TimeOfDay(hour: minutes ~/ 60, minute: minutes % 60),
      helpText: 'Выберите время',
      cancelText: 'Отмена',
      confirmText: 'Готово',
      hourLabelText: 'Часы',
      minuteLabelText: 'Минуты',
      errorInvalidText: 'Проверьте время',
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child!,
      ),
    );
    if (!mounted || result == null) return;
    setState(() {
      draft.minutes = result.hour * 60 + result.minute;
      draft.date ??= _day(DateTime.now());
    });
  }

  Widget _picker({
    required String name,
    required IconData icon,
    required String label,
    required VoidCallback pick,
    required VoidCallback? clear,
  }) {
    return Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            key: ValueKey('edit-$name'),
            style: OutlinedButton.styleFrom(
              alignment: Alignment.centerLeft,
              minimumSize: const Size(0, 48),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onPressed: pick,
            icon: Icon(icon, size: 20),
            label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
        if (clear != null)
          IconButton(
            key: ValueKey('clear-$name'),
            tooltip: 'Очистить',
            onPressed: clear,
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final priorities = <int>{
      0,
      1,
      2,
      3,
      4,
      if (draft.priority != null) draft.priority!,
    };
    final recurrences = <String, String>{
      ..._recurrences,
      if (!_recurrences.containsKey(draft.recurrence))
        draft.recurrence: draft.recurrence,
    };
    final listId = widget.lists.any((list) => list.id == draft.listId)
        ? draft.listId
        : null;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 12, 12, 12),
          child: Row(
            children: [
              IconButton(
                key: const ValueKey('close-editor'),
                tooltip: 'Закрыть',
                onPressed: widget.onClose,
                icon: Icon(
                  widget.wide ? Icons.close_rounded : Icons.arrow_back_rounded,
                ),
              ),
              Expanded(
                child: Text(
                  draft.original == null ? 'Новая задача' : 'Детали задачи',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.all(16),
            children: [
              TextFormField(
                key: const ValueKey('edit-title'),
                initialValue: draft.title,
                textCapitalization: TextCapitalization.sentences,
                minLines: 1,
                maxLines: 4,
                decoration: const InputDecoration(labelText: 'Название'),
                style: theme.textTheme.titleMedium,
                onChanged: (value) => draft.title = value,
              ),
              const SizedBox(height: 14),
              TextFormField(
                key: const ValueKey('edit-notes'),
                initialValue: draft.notes,
                minLines: 3,
                maxLines: 8,
                keyboardType: TextInputType.multiline,
                decoration: const InputDecoration(
                  labelText: 'Заметки',
                  alignLabelWithHint: true,
                ),
                onChanged: (value) => draft.notes = value,
              ),
              const SizedBox(height: 16),
              Semantics(
                header: true,
                child: Text(
                  'Подзадачи',
                  key: const ValueKey('edit-subtasks'),
                  style: theme.textTheme.titleSmall,
                ),
              ),
              for (final item in draft.subtasks) _subtaskRow(item),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  key: const ValueKey('subtask-add'),
                  onPressed: () => _editSubtask(),
                  icon: const Icon(Icons.add_rounded, size: 20),
                  label: const Text('Добавить подзадачу'),
                ),
              ),
              const SizedBox(height: 12),
              _picker(
                name: 'date',
                icon: Icons.calendar_today_outlined,
                label: draft.date == null
                    ? 'Выбрать дату'
                    : _dateLabel(draft.date!),
                pick: _pickDate,
                clear: draft.date == null
                    ? null
                    : () {
                        setState(() {
                          draft.date = null;
                          draft.minutes = null;
                        });
                      },
              ),
              const SizedBox(height: 10),
              _picker(
                name: 'time',
                icon: Icons.schedule_rounded,
                label: draft.minutes == null
                    ? 'Указать время'
                    : _clock(draft.minutes!),
                pick: _pickTime,
                clear: draft.minutes == null
                    ? null
                    : () => setState(() => draft.minutes = null),
              ),
              const SizedBox(height: 16),
              DropdownButtonFormField<int>(
                key: const ValueKey('edit-priority'),
                initialValue: draft.priority ?? 0,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Приоритет'),
                items: [
                  for (final priority in priorities)
                    DropdownMenuItem<int>(
                      value: priority,
                      child: Text(
                        priority == 0 ? 'Без приоритета' : 'P$priority',
                      ),
                    ),
                ],
                onChanged: (value) =>
                    draft.priority = value == 0 ? null : value,
              ),
              const SizedBox(height: 14),
              DropdownButtonFormField<String>(
                key: const ValueKey('edit-recurrence'),
                initialValue: draft.recurrence,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Повторение'),
                items: [
                  for (final entry in recurrences.entries)
                    DropdownMenuItem<String>(
                      value: entry.key,
                      child: Text(entry.value, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (value) {
                  if (value != null) draft.recurrence = value;
                },
              ),
              const SizedBox(height: 14),
              DropdownButtonFormField<String>(
                key: const ValueKey('edit-list'),
                initialValue: listId ?? '',
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Список'),
                items: [
                  const DropdownMenuItem<String>(
                    value: '',
                    child: Text('Входящие'),
                  ),
                  for (final list in widget.lists)
                    DropdownMenuItem<String>(
                      value: list.id,
                      child: Text(list.name, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (value) => draft.listId = value == '' ? null : value,
              ),
              const SizedBox(height: 14),
              TextFormField(
                key: const ValueKey('edit-tags'),
                initialValue: draft.tags.join(', '),
                decoration: const InputDecoration(
                  labelText: 'Метки через запятую',
                ),
                onChanged: (value) {
                  draft.tags = value
                      .split(',')
                      .map((tag) => tag.trim().replaceFirst(RegExp(r'^#'), ''))
                      .where((tag) => tag.isNotEmpty)
                      .toSet()
                      .toList();
                },
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.all(16),
          child: SizedBox(
            width: double.infinity,
            height: 48,
            child: FilledButton.icon(
              key: const ValueKey('save-task'),
              onPressed: widget.onSave,
              icon: const Icon(Icons.check_rounded),
              label: Text(
                draft.original == null ? 'Создать задачу' : 'Сохранить',
              ),
            ),
          ),
        ),
      ],
    );
  }
}

part of '../main.dart';

final _navigationNames = <String, String>{
  for (final section in _Section.values) ...{
    section.name: section == _Section.custom ? 'Списки' : section.label,
    if (section == _Section.today) 'planner': 'План дня',
  },
  'pomodoro': 'Pomodoro',
};

class _Layout {
  _Layout(this.file);
  final File? file;
  bool paper = false;
  final order = _navigationNames.keys.toList();
  final hidden = <String>{};
  final folders = <String>[];
  final smart = <_SmartFolder>[];
  final folderOf = <String, String>{};
  final colors = <String, String>{};
  final columns = <String, String>{
    'todo': 'К выполнению',
    'doing': 'В работе',
    'done': 'Готово',
  };
  final placements = <String, String>{};

  factory _Layout.read(Directory? recovery) {
    final file = recovery == null
        ? null
        : File(p.join(recovery.parent.path, 'layout-v1.json'));
    final layout = _Layout(file);
    if (file == null || !file.existsSync()) return layout;
    try {
      final data = jsonDecode(file.readAsStringSync()) as Map;
      final names = _navigationNames.keys;
      layout.paper = data['paper'] == true;
      layout.order
        ..clear()
        ..addAll({
          ...List<String>.from(data['order']).where(names.contains),
          ...names,
        });
      layout.hidden.addAll(
        List<String>.from(data['hidden']).where(names.contains),
      );
      for (final item in data['smart'] ?? const []) {
        layout.smart.add(_SmartFolder.fromJson(item));
      }
      layout.folders.addAll(List<String>.from(data['folders']).toSet());
      layout.folderOf.addAll(Map<String, String>.from(data['folderOf']));
      layout.colors.addAll(
        Map<String, String>.from(data['colors'])
          ..removeWhere((k, v) => !_hex.hasMatch(v)),
      );
      layout.columns.addAll(Map<String, String>.from(data['columns']));
      layout.placements.addAll(Map<String, String>.from(data['placements']));
      return layout;
    } catch (_) {
      return _Layout(file)..readFailed = true;
    }
  }
  bool readFailed = false;
  void save() {
    final target = file;
    if (target == null) return;
    if (readFailed) throw const FormatException();
    target.parent.createSync(recursive: true);
    final tmp = File('${target.path}.tmp');
    tmp.writeAsStringSync(
      jsonEncode({
        'paper': paper,
        'order': order,
        'hidden': hidden.toList(),
        'folders': folders,
        'smart': smart,
        'folderOf': folderOf,
        'colors': colors,
        'columns': columns,
        'placements': placements,
      }),
      flush: true,
    );
    tmp.renameSync(target.path);
  }

  String column(TaskEntry task) {
    if (task.completed) return 'done';
    final id = placements[task.id];
    return id != null && columns.containsKey(id) && task.boardStage == 'doing'
        ? id
        : task.boardStage == 'doing'
        ? 'doing'
        : 'todo';
  }
}

final _hex = RegExp(r'^[a-fA-F0-9]{6}$');
Color _fromHex(String value) => Color(0xff000000 | int.parse(value, radix: 16));
Widget _flag(int? value, {bool label = false}) {
  final name = switch (value) {
    null || 0 => 'Без приоритета',
    1 => 'P1 · Низкий',
    2 => 'P2 · Средний',
    _ => 'P$value · Высокий',
  };
  final color = switch (value) {
    null || 0 => Colors.grey,
    1 => Colors.blue,
    2 => Colors.orange,
    _ => Colors.red,
  };
  final icon = Icon(
    value == null || value == 0 ? Icons.outlined_flag : Icons.flag,
    color: color,
    size: 19,
  );
  return label
      ? Row(
          children: [
            icon,
            const SizedBox(width: 6),
            Flexible(child: Text(name, overflow: TextOverflow.ellipsis)),
          ],
        )
      : Tooltip(message: name, child: icon);
}

extension _Preferences on _HomeState {
  _Layout get layout => widget.layout;
  Future<void> _settings() async {
    _scaffold.currentState?.closeDrawer();
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          void change(VoidCallback edit) {
            _changeLayout(edit);
            update(() {});
          }

          return AlertDialog(
            title: const Text('Настройки'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 12),
            content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SwitchListTile(
                      key: const ValueKey('theme-toggle'),
                      title: const Text('Светлая тема'),
                      value: layout.paper,
                      onChanged: (value) {
                        change(() => layout.paper = value);
                        widget.toggleTheme();
                      },
                    ),
                    ExpansionTile(
                      title: const Text('Боковая панель'),
                      children: [
                        for (final id in layout.order)
                          Row(
                            key: ValueKey('section-$id'),
                            children: [
                              Checkbox(
                                value: !layout.hidden.contains(id),
                                onChanged: (v) => change(() {
                                  if (v == true) {
                                    layout.hidden.remove(id);
                                  } else {
                                    layout.hidden.add(id);
                                  }
                                }),
                              ),
                              Expanded(child: Text(_navigationNames[id]!)),
                              for (final delta in [-1, 1])
                                IconButton(
                                  tooltip: delta < 0 ? 'Выше' : 'Ниже',
                                  icon: Icon(
                                    delta < 0
                                        ? Icons.arrow_upward
                                        : Icons.arrow_downward,
                                    size: 18,
                                  ),
                                  onPressed:
                                      (delta < 0
                                          ? id == layout.order.first
                                          : id == layout.order.last)
                                      ? null
                                      : () => change(() {
                                          final index = layout.order.indexOf(
                                            id,
                                          );
                                          layout.order.removeAt(index);
                                          layout.order.insert(
                                            index + delta,
                                            id,
                                          );
                                        }),
                                ),
                            ],
                          ),
                      ],
                    ),
                    if (widget.capture != null)
                      ListTile(
                        key: const ValueKey('capture-settings'),
                        title: const Text('Быстрое добавление'),
                        subtitle: Text(
                          _shortcutIssue ?? widget.capture!.active.label,
                        ),
                        enabled: !_shortcutBusy,
                        onTap: () => Navigator.pop(ctx, 'capture'),
                      ),
                    if (widget.syncSession != null)
                      ListTile(
                        key: const ValueKey('sync-settings'),
                        title: const Text('Синхронизация DoTo'),
                        enabled: _canOpenDataDialog,
                        onTap: () => Navigator.pop(ctx, 'sync'),
                      ),
                    if (widget.recoveryDirectory != null)
                      ListTile(
                        key: const ValueKey('backup-settings'),
                        title: const Text('Резервная копия'),
                        enabled: _canBackup,
                        onTap: () => Navigator.pop(ctx, 'backup'),
                      ),
                    if (_draft != null)
                      const Text(
                        'Для работы с данными сначала закройте редактор задачи.',
                      ),
                    const Text(
                      'Оформление, папки, свои колонки и таймер сохраняются только на этом устройстве.',
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Готово'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted) return;
    switch (action) {
      case 'capture':
        await _shortcutSettings();
      case 'sync':
        await _openDataDialog();
      case 'backup':
        await _openBackup();
    }
  }

  Future<String?> _name(
    String title,
    Iterable<String> names, {
    String initial = '',
  }) async {
    var value = initial;
    final form = GlobalKey<FormState>();
    return showDialog<String>(
      context: context,
      builder: (ctx) {
        void submit() {
          if (form.currentState!.validate()) Navigator.pop(ctx, value.trim());
        }

        return AlertDialog(
          title: Text(title),
          content: Form(
            key: form,
            child: TextFormField(
              autofocus: true,
              initialValue: initial,
              maxLength: 50,
              onChanged: (v) => value = v,
              onFieldSubmitted: (_) => submit(),
              validator: (v) => value.trim().isEmpty
                  ? 'Введите название'
                  : names.any(
                      (s) =>
                          s != initial &&
                          s.toLowerCase() == value.trim().toLowerCase(),
                    )
                  ? 'Название уже занято'
                  : null,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Отмена'),
            ),
            FilledButton(onPressed: submit, child: const Text('Сохранить')),
          ],
        );
      },
    );
  }

  Future<void> _folder([String? old]) async {
    final value = await _name(
      old == null ? 'Новая папка' : 'Переименовать папку',
      layout.folders,
      initial: old ?? '',
    );
    if (!mounted || value == null) return;
    _changeLayout(() {
      if (old == null) {
        layout.folders.add(value);
      } else {
        layout.folders[layout.folders.indexOf(old)] = value;
        layout.folderOf.updateAll((k, v) => v == old ? value : v);
      }
    });
  }

  Future<void> _listOptions([TaskListEntry? list]) async {
    if (_busy) return;
    var name = list?.name ?? '';
    var folder = layout.folderOf[list?.id] ?? '';
    if (!layout.folders.contains(folder)) folder = '';
    var color = layout.colors[list?.id] ?? '4285F4';
    var revision = 0;
    final form = GlobalKey<FormState>();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          void submit() {
            if (form.currentState!.validate()) Navigator.pop(ctx, 'save');
          }

          return AlertDialog(
            title: Text(list == null ? 'Новый список' : list.name),
            content: SingleChildScrollView(
              child: Form(
                key: form,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (list == null)
                      TextFormField(
                        key: const ValueKey('list-name'),
                        autofocus: true,
                        maxLength: 80,
                        decoration: const InputDecoration(
                          hintText: 'Название списка',
                        ),
                        onChanged: (v) => name = v,
                        onFieldSubmitted: (_) => submit(),
                        validator: (_) => name.trim().isEmpty
                            ? 'Введите название списка'
                            : _lists.any(
                                (l) =>
                                    l.name.toLowerCase() ==
                                    name.trim().toLowerCase(),
                              )
                            ? 'Такой список уже есть'
                            : null,
                      ),
                    DropdownButtonFormField<String>(
                      initialValue: folder,
                      isExpanded: true,
                      items: [
                        const DropdownMenuItem(
                          value: '',
                          child: Text('Без папки'),
                        ),
                        for (final f in layout.folders)
                          DropdownMenuItem(
                            value: f,
                            child: Text(f, overflow: TextOverflow.ellipsis),
                          ),
                      ],
                      onChanged: (v) => folder = v ?? '',
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      children: [
                        for (final hex in [
                          '4285F4',
                          '26A69A',
                          'AB47BC',
                          'EF5350',
                          'FF9800',
                        ])
                          IconButton(
                            tooltip: '#$hex',
                            onPressed: () => update(() {
                              color = hex;
                              revision++;
                            }),
                            icon: Icon(
                              color == hex ? Icons.check_circle : Icons.circle,
                              color: _fromHex(hex),
                            ),
                          ),
                      ],
                    ),
                    KeyedSubtree(
                      key: ValueKey(revision),
                      child: TextFormField(
                        key: const ValueKey('list-hex'),
                        initialValue: color,
                        decoration: const InputDecoration(
                          hintText: 'HEX · #4285F4',
                        ),
                        onChanged: (v) => update(() => color = v),
                        validator: (v) =>
                            _hex.hasMatch(
                              v!.trim().replaceFirst(RegExp(r'^#'), ''),
                            )
                            ? null
                            : 'Введите 6 цифр HEX',
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              if (list != null)
                TextButton(
                  onPressed: () => Navigator.pop(ctx, 'delete'),
                  child: const Text('Удалить список'),
                ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: submit,
                child: Text(list == null ? 'Создать' : 'Сохранить'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || result == null) return;
    if (result == 'delete') {
      await _removeList(list!);
      return;
    }
    final hex = color.trim().replaceFirst('#', '').toUpperCase();
    String? id = list?.id;
    if (id == null) {
      await _run(
        write: () async {
          id = await widget.store.addList(name.trim());
        },
      );
    }
    if (!mounted || id == null) return;
    _changeLayout(() {
      layout.colors[id!] = hex;
      layout.folderOf[id!] = folder;
    });
  }
}

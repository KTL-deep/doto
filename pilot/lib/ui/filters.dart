part of '../main.dart';

class _SmartFolder {
  const _SmartFolder(
    this.name,
    this.tag,
    this.list,
    this.due,
    this.status,
    this.priority,
  );
  final String name, tag, list, due, status, priority;
  Map<String, String> toJson() => {
    'name': name,
    'tag': tag,
    'list': list,
    'due': due,
    'status': status,
    'priority': priority,
  };
  factory _SmartFolder.fromJson(Map data) => _SmartFolder(
    data['name'],
    data['tag'],
    data['list'],
    data['due'],
    data['status'],
    data['priority'],
  );
  bool matches(TaskEntry task, String today) {
    if (task.deleted) return false;
    if (status == 'active' && task.completed ||
        status == 'done' && !task.completed) {
      return false;
    }
    if (tag.isNotEmpty && !_hasTag(task, tag)) return false;
    if (list.isNotEmpty && (task.listId ?? 'inbox') != list) return false;
    if (priority.isNotEmpty && (task.priority ?? 0).toString() != priority) {
      return false;
    }
    final date = task.dueDate;
    return switch (due) {
      'today' => date == today,
      'overdue' => date != null && date.compareTo(today) < 0,
      'later' => date != null && date.compareTo(today) > 0,
      'none' => date == null,
      _ => true,
    };
  }
}

bool _hasTag(TaskEntry task, String tag) =>
    task.tags.any((t) => t.toLowerCase() == tag.toLowerCase());

extension _Filters on _HomeState {
  _SmartFolder? get folder =>
      layout.smart.where((f) => f.name == _folderName).firstOrNull ??
      layout.smart.firstOrNull;
  Future<void> _editFolder([_SmartFolder? old]) async {
    var name = old?.name ?? '';
    var tag = old?.tag ?? '';
    var list = old?.list ?? '';
    var due = old?.due ?? '';
    var status = old?.status ?? 'active';
    var priority = old?.priority ?? '';
    final form = GlobalKey<FormState>();
    final result = await showDialog<_SmartFolder>(
      context: context,
      builder: (ctx) {
        Widget field(
          String title,
          String value,
          Map<String, String> choices,
          ValueChanged<String> change,
        ) {
          return Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title),
                const SizedBox(height: 4),
                DropdownButtonFormField<String>(
                  key: ValueKey('filter-$title'),
                  initialValue: value,
                  isExpanded: true,
                  items: [
                    for (final item in choices.entries)
                      DropdownMenuItem(
                        value: item.key,
                        child: Text(
                          item.value,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) => change(v ?? ''),
                ),
              ],
            ),
          );
        }

        return AlertDialog(
          title: Text(
            old == null ? 'Новая умная папка' : 'Изменить умную папку',
          ),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 360,
              child: Form(
                key: form,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextFormField(
                      key: const ValueKey('filter-name'),
                      initialValue: name,
                      maxLength: 60,
                      decoration: const InputDecoration(
                        hintText: 'Название папки',
                      ),
                      onChanged: (v) => name = v.trim(),
                      validator: (_) => name.isEmpty
                          ? 'Введите название'
                          : layout.smart.any(
                              (f) =>
                                  f != old &&
                                  f.name.toLowerCase() == name.toLowerCase(),
                            )
                          ? 'Название занято'
                          : null,
                    ),
                    TextFormField(
                      key: const ValueKey('filter-tag'),
                      initialValue: tag,
                      decoration: const InputDecoration(
                        hintText: 'Тег (необязательно)',
                      ),
                      onChanged: (v) =>
                          tag = v.trim().replaceFirst(RegExp(r'^#'), ''),
                    ),
                    field('Список', list, {
                      '': 'Все списки',
                      'inbox': 'Входящие',
                      for (final l in _lists) l.id: l.name,
                      if (list.isNotEmpty &&
                          list != 'inbox' &&
                          _listName(list) == null)
                        list: 'Список недоступен',
                    }, (v) => list = v),
                    field('Срок', due, const {
                      '': 'Любой срок',
                      'today': 'Сегодня',
                      'overdue': 'Просрочено',
                      'later': 'После сегодня',
                      'none': 'Без даты',
                    }, (v) => due = v),
                    field('Статус', status, const {
                      'active': 'Активные',
                      'done': 'Завершённые',
                      '': 'Все статусы',
                    }, (v) => status = v),
                    field('Приоритет', priority, const {
                      '': 'Любой приоритет',
                      '0': 'Без приоритета',
                      '1': 'P1',
                      '2': 'P2',
                      '3': 'P3',
                    }, (v) => priority = v),
                  ],
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Отмена'),
            ),
            FilledButton(
              key: const ValueKey('filter-save'),
              onPressed: () {
                if (form.currentState!.validate()) {
                  Navigator.pop(
                    ctx,
                    _SmartFolder(name, tag, list, due, status, priority),
                  );
                }
              },
              child: const Text('Сохранить'),
            ),
          ],
        );
      },
    );
    if (!mounted || result == null) return;
    _changeLayout(() {
      if (old == null) {
        layout.smart.add(result);
      } else {
        layout.smart[layout.smart.indexOf(old)] = result;
      }
      _folderName = result.name;
    });
  }

  Future<void> _deleteFolder(_SmartFolder target) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Удалить умную папку?'),
        content: Text(
          'Фильтр «${target.name}» будет удалён. Задачи сохранятся.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (yes == true && mounted) {
      _changeLayout(() {
        layout.smart.remove(target);
        _folderName = null;
      });
    }
  }

  Widget _filterPanel() {
    if (_section == _Section.tags) {
      final tags = <String, String>{};
      for (final task in _tasks.where((t) => !t.deleted)) {
        for (final t in task.tags) {
          tags.putIfAbsent(t.toLowerCase(), () => t);
        }
      }
      final keys = tags.keys.toList()..sort();
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 116),
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Wrap(
            children: [
              for (final key in ['', ...keys])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    key: ValueKey('tag-$key'),
                    label: Text(key.isEmpty ? 'Все с тегами' : '#${tags[key]}'),
                    selected: _tag == key,
                    onSelected: (_) => _filterSelection(tag: key),
                  ),
                ),
              if (_tag.isNotEmpty && !tags.containsKey(_tag))
                Chip(label: Text('#$_tag')),
            ],
          ),
        ),
      );
    }
    final current = folder;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          if (current != null) ...[
            Expanded(
              child: DropdownButton<String>(
                value: current.name,
                isExpanded: true,
                items: [
                  for (final f in layout.smart)
                    DropdownMenuItem(
                      value: f.name,
                      child: Text(f.name, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (name) => _filterSelection(name: name),
              ),
            ),
            IconButton(
              tooltip: 'Изменить умную папку',
              onPressed: () => _editFolder(current),
              icon: const Icon(Icons.edit_outlined),
            ),
            IconButton(
              tooltip: 'Удалить умную папку',
              onPressed: () => _deleteFolder(current),
              icon: const Icon(Icons.delete_outline),
            ),
          ] else
            const Expanded(child: Text('Создайте фильтр задач')),
          IconButton(
            key: const ValueKey('add-smart'),
            tooltip: 'Новая умная папка',
            onPressed: () => _editFolder(),
            icon: const Icon(Icons.create_new_folder_outlined),
          ),
        ],
      ),
    );
  }
}

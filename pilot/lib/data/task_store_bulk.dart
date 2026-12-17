part of 'task_store.dart';

enum TaskBulkAction {
  complete,
  reopen,
  trash,
  restore,
  moveToList,
  setPriority,
}

const int _maxBulkSelection = 512;

Future<int> _applyBulk(
  TaskStore store,
  TaskEntry Function(Map<String, Object?>) fromRow,
  Iterable<String> ids,
  TaskBulkAction action, {
  String? listId,
  int? priority,
}) async {
  final selected = <String>{};
  for (final id in ids) {
    selected.add(id);
    if (selected.length > _maxBulkSelection) {
      throw ArgumentError('At most $_maxBulkSelection tasks may be selected');
    }
  }
  if (selected.isEmpty) return 0;

  return store._db.transaction<int>((txn) async {
    if (action == TaskBulkAction.moveToList && listId != null) {
      final lists = await txn.query(
        'task_lists',
        columns: <String>['id'],
        where: 'id = ?',
        whereArgs: <Object?>[listId],
        limit: 1,
      );
      if (lists.isEmpty) throw StateError('List does not exist: $listId');
    }

    // Resolve the complete selection before any recurrence can create rows.
    final placeholders = List<String>.filled(selected.length, '?').join(',');
    final rows = await txn.query(
      'tasks',
      where: 'id IN ($placeholders)',
      whereArgs: selected.toList(growable: false),
    );
    final byId = <String, Map<String, Object?>>{
      for (final row in rows) row['id'] as String: row,
    };
    for (final id in selected) {
      final row = byId[id];
      if (row == null) throw StateError('Task does not exist: $id');
      if (fromRow(row).deleted && action != TaskBulkAction.restore) {
        throw StateError('Task is in trash: $id');
      }
    }

    var changed = 0;
    for (final id in selected) {
      final row = byId[id]!;
      final Map<String, Object?> patch;
      switch (action) {
        case TaskBulkAction.complete:
          patch = <String, Object?>{'completed': 1};
          break;
        case TaskBulkAction.reopen:
          patch = <String, Object?>{'completed': 0};
          break;
        case TaskBulkAction.trash:
          patch = <String, Object?>{'deleted': 1};
          break;
        case TaskBulkAction.restore:
          patch = <String, Object?>{'deleted': 0};
          break;
        case TaskBulkAction.moveToList:
          patch = <String, Object?>{'list_id': listId};
          break;
        case TaskBulkAction.setPriority:
          patch = <String, Object?>{'priority': priority};
          break;
      }
      if (patch.entries.every((entry) => row[entry.key] == entry.value)) {
        continue;
      }
      await store._modifyIn(
        txn,
        id,
        (current) => fromRow(<String, Object?>{...row, ...patch}),
        selectedRow: row,
      );
      changed++;
    }
    return changed;
  });
}

part of 'task_store.dart';

/// An immutable optimistic concurrency token and its local projection.
class TaskSyncState {
  final int generation;
  final String backup;
  final String? history;
  final Set<String> confirmedIds;

  TaskSyncState._({
    required this.generation,
    required this.backup,
    required this.history,
    required Set<String> confirmedIds,
  }) : confirmedIds = Set<String>.unmodifiable(confirmedIds);
}

class _SyncMetadata {
  static const String table = '_task_sync_state';
  static const int maxGeneration = 9223372036854775807;

  final int generation;
  final RevisionGraph graph;
  final Set<String> confirmedIds;

  _SyncMetadata._(this.generation, this.graph, this.confirmedIds);

  static Future<void> create(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE _task_sync_state (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        generation INTEGER NOT NULL CHECK (
          typeof(generation) = 'integer' AND generation > 0
        ),
        history TEXT NOT NULL,
        confirmed_ids TEXT NOT NULL
      )
    ''');
  }

  static RevisionGraph parse(String history, Set<String> confirmedIds) {
    final graph = RevisionGraph.read(history);
    if (!graph.revisions.keys.toSet().containsAll(confirmedIds)) {
      throw const FormatException('Unknown confirmed revision');
    }
    return graph;
  }

  static Future<_SyncMetadata?> read(Transaction txn) async {
    final rows = await txn.query(table);
    if (rows.isEmpty) return null;
    final row = rows.single;
    final raw = jsonDecode(row['confirmed_ids'] as String);
    if (raw is! List || raw.any((id) => id is! String)) {
      throw const FormatException('Invalid sync confirmations');
    }
    final ids = raw.cast<String>().toSet();
    if (ids.length != raw.length) {
      throw const FormatException('Duplicate sync confirmation');
    }
    final history = row['history'] as String;
    final graph = parse(history, ids);
    if (graph.exportCanonical() != history) {
      throw const FormatException('Noncanonical stored revision history');
    }
    return _SyncMetadata._(row['generation'] as int, graph, ids);
  }

  static Future<TaskSyncState> capture(Transaction txn) async {
    final metadata = await read(txn);
    final backup = await TaskStore._exportBackup(txn);
    return TaskSyncState._(
      generation: metadata?.generation ?? 0,
      backup: backup,
      history: metadata?.graph.exportCanonical(),
      confirmedIds: metadata?.confirmedIds ?? const <String>{},
    );
  }

  static bool _sameRows(
    List<Map<String, Object?>> left,
    List<Map<String, Object?>> right,
  ) {
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      final a = left[i];
      final b = right[i];
      if (a.length != b.length ||
          a.entries.any((e) => !b.containsKey(e.key) || b[e.key] != e.value)) {
        return false;
      }
    }
    return true;
  }

  static Future<bool> apply(
    Transaction txn, {
    required TaskSyncState expected,
    required String newHistory,
    required Set<String> confirmedIds,
    required String replacementBackup,
    required Future<void> Function(String currentBackup) saveVerifiedRecovery,
  }) async {
    final previous = await read(txn);
    final generation = previous?.generation ?? 0;
    if (generation != expected.generation) return false;

    final currentBackup = await TaskStore._exportBackup(txn);
    if (currentBackup != expected.backup) return false;
    if (generation == maxGeneration) {
      throw StateError('Sync generation exhausted');
    }

    final graph = parse(newHistory, confirmedIds);
    if (previous != null && previous.graph.datasetId != graph.datasetId) {
      throw const FormatException('Unexpected sync dataset switch');
    }
    if (previous != null) {
      if (!graph.revisions.keys.toSet().containsAll(
            previous.graph.revisions.keys,
          ) ||
          !confirmedIds.containsAll(previous.confirmedIds)) {
        throw const FormatException('Sync history cannot roll back');
      }
      previous.graph.merge(graph);
    }
    final canonicalHistory = graph.exportCanonical();
    final canonicalIds = jsonEncode(confirmedIds.toList()..sort());
    final replacement = _Backup.decode(replacementBackup);
    final current = _Backup.decode(currentBackup);
    if (!_sameRows(current.lists, replacement.lists) ||
        !_sameRows(current.tasks, replacement.tasks)) {
      await saveVerifiedRecovery(currentBackup);
      await TaskStore._replaceBackup(txn, replacement);
    }

    final values = <String, Object?>{
      'generation': generation + 1,
      'history': canonicalHistory,
      'confirmed_ids': canonicalIds,
    };
    if (previous == null) {
      await txn.insert(table, <String, Object?>{'singleton': 1, ...values});
    } else {
      final count = await txn.update(
        table,
        values,
        where: 'singleton = 1 AND generation = ?',
        whereArgs: <Object?>[generation],
      );
      if (count != 1) throw StateError('Sync metadata update failed');
    }
    return true;
  }
}

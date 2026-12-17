import 'dart:convert';
import 'dart:typed_data';

import 'coordinator.dart';
import 'revisions.dart';

typedef ListPackNames = Future<List<String>> Function();
typedef GetValidatedPack = Future<Uint8List> Function(String name);
typedef PutVerifiedPack =
    Future<String> Function(String datasetId, Uint8List bytes);

/// The transport must hash-check every download and use create-only PUTs.
/// A successful PUT returns the content-addressed name it actually verified.
/// No operation in this interface can replace or delete an existing object.
class PackTransport {
  const PackTransport({
    required this.listNames,
    required this.getValidated,
    required this.putVerified,
  });

  final ListPackNames listNames;
  final GetValidatedPack getValidated;
  final PutVerifiedPack putVerified;
}

/// Deliberately excludes exception text, URLs, filenames and revision data.
enum PackSyncOutcome {
  synced,
  missingDataset,
  alreadyInitialized,
  rollback,
  invalidHistory,
  limitExceeded,
  unconfirmed,
  contention,
  transportFailure,
  localFailure,
}

/// Production binding. The local adapter owns atomic CAS and crash recovery.
///
/// [initialize] is exclusively for a freshly allocated, unconfigured UUID.
/// Persist workspace configuration separately from the contents of a listing.
class PackCoordinator extends PackSync<RevisionGraph> {
  PackCoordinator({
    required super.datasetId,
    required LocalAdapter<RevisionGraph> local,
    required super.transport,
    required super.isConfigured,
  }) : super(
         load: () async {
           final snapshot = await local.load();
           return PackSnapshot<RevisionGraph>(
             graph: snapshot.graph,
             confirmedIds: Set<String>.of(snapshot.confirmedIds),
             commit: (merged, confirmedIds) async {
               return await local.apply(
                 snapshot.generation,
                 merged,
                 confirmedIds,
               );
             },
           );
         },
         exportGraph: (graph) => _exportObject(graph.exportCanonical()),
         readGraph: _readRevisionGraph,
       );
}

Map<String, dynamic> _exportObject(Object? value) {
  if (value is String) return _object(jsonDecode(value));
  if (value is List<int>) {
    return _object(jsonDecode(utf8.decode(value)));
  }
  return _object(value);
}

RevisionGraph _readRevisionGraph(Map<String, dynamic> document) =>
    RevisionGraph.read(jsonEncode(document));

/// A commit is bound to the generation observed by this particular load.
/// It returns false exclusively for a stale generation.
class PackSnapshot<G> {
  PackSnapshot({
    required this.graph,
    required Set<String> confirmedIds,
    required this.commit,
  }) : confirmedIds = Set<String>.unmodifiable(confirmedIds);

  final G graph;
  final Set<String> confirmedIds;
  final Future<bool> Function(G merged, Set<String> confirmedIds) commit;
}

/// Generic boundary permits deterministic tests without storage or WebDAV.
/// The production entry point is [PackCoordinator].
class PackSync<G> {
  PackSync({
    required this.datasetId,
    required this.transport,
    required this.isConfigured,
    required this.load,
    required this.exportGraph,
    required this.readGraph,
  });

  static const int maxNames = 2048;
  static const int maxPackBytes = 2 * 1024 * 1024;
  static const int maxSyncBytes = 32 * 1024 * 1024;
  static const int maxAttempts = 3;
  static const int maxConfirmationReads = 3;

  static final RegExp _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  static final RegExp _name = RegExp(
    r'^pack-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})-([0-9a-f]{64})\.json$',
  );

  final String datasetId;
  final PackTransport transport;
  final bool Function() isConfigured;
  final Future<PackSnapshot<G>> Function() load;
  final Map<String, dynamic> Function(G graph) exportGraph;
  final G Function(Map<String, dynamic> document) readGraph;

  bool _running = false;
  bool _initialized = false;

  Future<PackSyncOutcome> sync() => _run(initialize: false);

  Future<PackSyncOutcome> initialize() => _run(initialize: true);

  Future<PackSyncOutcome> _run({required bool initialize}) async {
    if (_running) return PackSyncOutcome.contention;
    if (!_matches(_uuid, datasetId)) {
      return PackSyncOutcome.invalidHistory;
    }
    _running = true;
    final budget = _Budget();
    final observed = <String, String>{};
    final observedNames = <String>{};
    bool started = false;
    try {
      if (initialize && (_initialized || isConfigured())) {
        return PackSyncOutcome.alreadyInitialized;
      }
      for (var attempt = 0; attempt < maxAttempts; attempt++) {
        final snapshot = await load();
        final local = _Document.parse(exportGraph(snapshot.graph), datasetId);
        if (!local.rows.keys.toSet().containsAll(snapshot.confirmedIds)) {
          return PackSyncOutcome.invalidHistory;
        }
        if (initialize && !started && snapshot.confirmedIds.isNotEmpty) {
          return PackSyncOutcome.alreadyInitialized;
        }

        var remote = await _collect(local, budget);
        if (initialize && !started) {
          if (remote.names.isNotEmpty || isConfigured()) {
            return PackSyncOutcome.alreadyInitialized;
          }
        } else if (remote.names.isEmpty) {
          return observedNames.isEmpty
              ? PackSyncOutcome.missingDataset
              : PackSyncOutcome.rollback;
        }

        _checkHistory(remote, snapshot.confirmedIds, observed, observedNames);
        _remember(remote, observed, observedNames);
        final combined = _merge(local.rows, remote.rows);
        final outgoing = <String, String>{
          for (final entry in local.rows.entries)
            if (!snapshot.confirmedIds.contains(entry.key) &&
                !remote.rows.containsKey(entry.key))
              entry.key: entry.value,
        };

        // Validate the collected remote history as a whole. A local-only
        // parent must never disguise a broken remote history.
        if (remote.names.isNotEmpty && outgoing.isNotEmpty) {
          _validate(local, remote.rows);
        }
        var merged = _validate(local, combined);

        if (outgoing.isNotEmpty || (initialize && !started)) {
          if (remote.names.length >= maxNames) {
            return PackSyncOutcome.limitExceeded;
          }
          final bytes = Uint8List.fromList(
            utf8.encode(_canonical(local.document(outgoing))),
          );
          budget.charge(bytes.length);
          if (initialize && !started && isConfigured()) {
            return PackSyncOutcome.alreadyInitialized;
          }
          final name = await _network(
            () => transport.putVerified(datasetId, Uint8List.fromList(bytes)),
          );
          started = true;
          if (!_selected(name)) {
            return PackSyncOutcome.unconfirmed;
          }
          // Never infer confirmation from the PUT response. A fresh listing
          // and hash-validated GET must expose the exact submitted bytes.
          _Remote? latest;
          for (var poll = 0; poll < maxConfirmationReads; poll++) {
            final view = await _collect(
              local,
              budget,
              expectedName: name,
              expectedBytes: bytes,
            );
            if (!view.names.contains(name) ||
                !view.names.containsAll(observedNames)) {
              continue;
            }
            _checkHistory(view, snapshot.confirmedIds, observed, observedNames);
            if (!view.rows.keys.toSet().containsAll(outgoing.keys)) {
              return PackSyncOutcome.unconfirmed;
            }
            latest = view;
            break;
          }
          if (latest == null) return PackSyncOutcome.unconfirmed;
          remote = latest;
          _remember(remote, observed, observedNames);
          final finalRows = _merge(local.rows, remote.rows);
          if (finalRows.length != remote.rows.length) {
            return PackSyncOutcome.unconfirmed;
          }
          merged = _validate(local, finalRows);
        }

        // Only IDs present in this verified remote view can be confirmed.
        // CAS failure discards the projection and reloads all local edits.
        final confirmed = Set<String>.unmodifiable(remote.rows.keys);
        if (await snapshot.commit(merged, confirmed)) {
          _initialized = true;
          return PackSyncOutcome.synced;
        }
        started = true;
      }
      return PackSyncOutcome.contention;
    } on _Stop catch (failure) {
      return failure.outcome;
    } catch (_) {
      return PackSyncOutcome.localFailure;
    } finally {
      _running = false;
    }
  }

  G _validate(_Document shape, Map<String, String> rows) {
    try {
      final graph = readGraph(shape.document(rows));
      final parsed = _Document.parse(exportGraph(graph), datasetId);
      if (parsed.rows.length != rows.length ||
          !parsed.rows.keys.toSet().containsAll(rows.keys)) {
        throw const _Stop(PackSyncOutcome.invalidHistory);
      }
      return graph;
    } catch (_) {
      throw const _Stop(PackSyncOutcome.invalidHistory);
    }
  }

  bool _selected(String name) {
    final match = _name.firstMatch(name);
    return match != null &&
        match.end == name.length &&
        match.group(1) == datasetId;
  }

  Future<_Remote> _collect(
    _Document shape,
    _Budget budget, {
    String? expectedName,
    Uint8List? expectedBytes,
  }) async {
    final listed = await _network(transport.listNames);
    if (listed.length > maxNames) {
      throw const _Stop(PackSyncOutcome.limitExceeded);
    }
    final names = <String>{};
    for (final name in listed) {
      if (_selected(name)) {
        names.add(name);
      } else if (name.startsWith('pack-$datasetId-')) {
        throw const _Stop(PackSyncOutcome.invalidHistory);
      }
    }
    final ordered = names.toList()..sort();
    final rows = <String, String>{};
    for (final name in ordered) {
      final bytes = await _network(() => transport.getValidated(name));
      budget.charge(bytes.length);
      if (name == expectedName &&
          (expectedBytes == null || !_sameBytes(bytes, expectedBytes))) {
        throw const _Stop(PackSyncOutcome.unconfirmed);
      }
      try {
        final value = _object(jsonDecode(utf8.decode(bytes)));
        final pack = _Document.parse(value, datasetId);
        if (pack.header != shape.header || pack.isList != shape.isList) {
          throw const _Stop(PackSyncOutcome.invalidHistory);
        }
        _addRows(rows, pack.rows);
      } on _Stop {
        rethrow;
      } catch (_) {
        throw const _Stop(PackSyncOutcome.invalidHistory);
      }
    }
    return _Remote(names, rows);
  }

  static void _checkHistory(
    _Remote remote,
    Set<String> confirmed,
    Map<String, String> observed,
    Set<String> observedNames,
  ) {
    if (!remote.names.containsAll(observedNames) ||
        !remote.rows.keys.toSet().containsAll(confirmed) ||
        !remote.rows.keys.toSet().containsAll(observed.keys)) {
      throw const _Stop(PackSyncOutcome.rollback);
    }
    for (final entry in observed.entries) {
      if (remote.rows[entry.key] != entry.value) {
        throw const _Stop(PackSyncOutcome.invalidHistory);
      }
    }
  }

  static void _remember(
    _Remote remote,
    Map<String, String> observed,
    Set<String> names,
  ) {
    _addRows(observed, remote.rows);
    names.addAll(remote.names);
  }
}

class _Remote {
  _Remote(this.names, this.rows);
  final Set<String> names;
  final Map<String, String> rows;
}

class _Document {
  _Document(this.header, this.isList, this.rows);

  final String header;
  final bool isList;
  final Map<String, String> rows;

  static _Document parse(Map<String, dynamic> data, String datasetId) {
    if (data['datasetId'] != datasetId) {
      throw const _Stop(PackSyncOutcome.invalidHistory);
    }
    final envelope = Map<String, dynamic>.of(data)..remove('revisions');
    final raw = data['revisions'];
    final rows = <String, String>{};
    if (raw is Map) {
      for (final entry in raw.entries) {
        final id = entry.key;
        final revision = _object(entry.value);
        if (id is! String ||
            id.isEmpty ||
            (revision.containsKey('id') && revision['id'] != id)) {
          throw const _Stop(PackSyncOutcome.invalidHistory);
        }
        _addRow(rows, id, _canonical(revision));
      }
    } else if (raw is List) {
      for (final value in raw) {
        final revision = _object(value);
        final id = revision['id'];
        if (id is! String || id.isEmpty) {
          throw const _Stop(PackSyncOutcome.invalidHistory);
        }
        _addRow(rows, id, _canonical(revision));
      }
    } else {
      throw const _Stop(PackSyncOutcome.invalidHistory);
    }
    return _Document(_canonical(envelope), raw is List, rows);
  }

  Map<String, dynamic> document(Map<String, String> selected) {
    final result = _object(jsonDecode(header));
    final ids = selected.keys.toList()..sort();
    result['revisions'] = isList
        ? <dynamic>[for (final id in ids) jsonDecode(selected[id]!)]
        : <String, dynamic>{
            for (final id in ids) id: jsonDecode(selected[id]!),
          };
    return result;
  }
}

Map<String, String> _merge(
  Map<String, String> left,
  Map<String, String> right,
) {
  final result = Map<String, String>.of(left);
  _addRows(result, right);
  return result;
}

void _addRows(Map<String, String> target, Map<String, String> source) {
  for (final entry in source.entries) {
    _addRow(target, entry.key, entry.value);
  }
}

void _addRow(Map<String, String> rows, String id, String value) {
  final previous = rows[id];
  if (previous != null && previous != value) {
    throw const _Stop(PackSyncOutcome.invalidHistory);
  }
  rows[id] = value;
}

Map<String, dynamic> _object(Object? value) {
  if (value is! Map) throw const _Stop(PackSyncOutcome.invalidHistory);
  return Map<String, dynamic>.from(value);
}

String _canonical(Object? value) => jsonEncode(_ordered(value, 0));

Object? _ordered(Object? value, int depth) {
  if (depth > 128) throw const _Stop(PackSyncOutcome.invalidHistory);
  if (value is Map) {
    final map = _object(value);
    final keys = map.keys.toList()..sort();
    return <String, dynamic>{
      for (final key in keys) key: _ordered(map[key], depth + 1),
    };
  }
  if (value is List) {
    return <dynamic>[for (final item in value) _ordered(item, depth + 1)];
  }
  return value;
}

bool _matches(RegExp pattern, String value) {
  final match = pattern.firstMatch(value);
  return match != null && match.end == value.length;
}

bool _sameBytes(Uint8List left, Uint8List right) {
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

class _Budget {
  int used = 0;

  void charge(int bytes) {
    if (bytes > PackSync.maxPackBytes || bytes > PackSync.maxSyncBytes - used) {
      throw const _Stop(PackSyncOutcome.limitExceeded);
    }
    used += bytes;
  }
}

Future<T> _network<T>(Future<T> Function() operation) async {
  try {
    return await operation();
  } catch (_) {
    throw const _Stop(PackSyncOutcome.transportFailure);
  }
}

class _Stop implements Exception {
  const _Stop(this.outcome);
  final PackSyncOutcome outcome;
}

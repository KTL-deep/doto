import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:doto/sync/coordinator.dart';

final class Graph {
  Graph(Map<String, String> values, [this.dataset = 'd'])
    : values = Map.unmodifiable(values);

  final String dataset;
  final Map<String, String> values;
  Set<String> get ids => values.keys.toSet();

  String encode() =>
      jsonEncode({'schema': 1, 'dataset': dataset, 'revisions': values});

  static Graph parse(String text) {
    final data = jsonDecode(text) as Map<String, dynamic>;
    if (data['schema'] != 1) throw const FormatException();
    return Graph(
      Map<String, String>.from(data['revisions'] as Map),
      data['dataset'] as String,
    );
  }

  Graph merge(Graph other) {
    if (dataset != other.dataset) throw const FormatException();
    for (final entry in other.values.entries) {
      if (values.containsKey(entry.key) && values[entry.key] != entry.value) {
        throw const FormatException();
      }
    }
    return Graph({...values, ...other.values}, dataset);
  }
}

Graph graph(String ids) => Graph({for (final id in ids.split('')) id: id});

final class Local implements LocalAdapter<Graph> {
  Local(this.graph, [Set<String> confirmed = const {}])
    : confirmed = Set.unmodifiable(confirmed);

  Graph graph;
  Set<String> confirmed;
  int generation = 0;
  int attempts = 0;
  int copies = 0;
  void Function()? beforeApply;

  void edit(Graph changes) {
    graph = graph.merge(changes);
    generation++;
  }

  @override
  Future<LocalBundle<Graph>> load() async =>
      LocalBundle(graph, generation, confirmed);

  @override
  Future<bool> apply(
    int expectedGeneration,
    Graph merged,
    Set<String> ids,
  ) async {
    attempts++;
    beforeApply?.call();
    if (generation != expectedGeneration) return false;
    final recovery = Graph.parse(graph.encode());
    if (recovery.encode() != graph.encode()) throw StateError('copy');
    copies++;
    graph = merged;
    confirmed = Set.unmodifiable(ids);
    generation++;
    return true;
  }
}

final class Remote {
  Remote(this.graph);
  Graph? graph;
  int version = 1;
  int reads = 0;
  int creates = 0;
  int updates = 0;
  String get etag => '"$version"';
  String? overrideTag;
  List<int>? raw;
  RemoteFailure? readFailure;
  Future<void> Function()? beforeUpdate;
  RemoteFailure? afterWrite;
  bool discard = false;
  final log = <String>[];

  Future<RemoteSnapshot?> read() async {
    reads++;
    log.add('read');
    if (readFailure != null) throw readFailure!;
    if (graph == null && raw == null) return null;
    return (
      bytes: raw ?? utf8.encode(graph!.encode()),
      etag: overrideTag ?? etag,
    );
  }

  void write(Uint8List bytes) {
    if (!discard) {
      graph = Graph.parse(utf8.decode(bytes));
      version++;
    }
    if (afterWrite != null) throw afterWrite!;
  }

  Future<void> create(Uint8List bytes) async {
    creates++;
    log.add('create');
    if (graph != null) throw RemoteFailure.conflict;
    write(bytes);
  }

  Future<void> update(Uint8List bytes, String tag) async {
    updates++;
    log.add('update');
    await beforeUpdate?.call();
    if (tag != etag) throw RemoteFailure.conflict;
    write(bytes);
  }
}

SyncCoordinator<Graph> coordinator(
  Local local,
  Remote remote, {
  int limit = 4,
}) => SyncCoordinator<Graph>(
  local: local,
  readRemote: remote.read,
  createRemote: remote.create,
  updateRemote: remote.update,
  parse: Graph.parse,
  dataset: (g) => g.dataset,
  ids: (g) => g.ids,
  merge: (a, b) => a.merge(b),
  encode: (g) => g.encode(),
  classify: (e) => e is RemoteFailure ? e : RemoteFailure.other,
  maxAttempts: limit,
);

void main() {
  test('two replicas race, reread after 412 and converge', () async {
    final remote = Remote(graph('a'));
    final first = Local(graph('ab'));
    final second = Local(graph('ac'));
    final a = coordinator(first, remote);
    final b = coordinator(second, remote);
    remote.beforeUpdate = () async {
      remote.beforeUpdate = null;
      expect(await b.run(), SyncOutcome.synced);
    };
    expect(await a.run(), SyncOutcome.synced);
    expect(remote.updates, 3);
    expect(remote.log, [
      'read',
      'update',
      'read',
      'update',
      'read',
      'read',
      'update',
      'read',
    ]);
    expect(await b.run(), SyncOutcome.synced);
    expect(remote.graph!.ids, graph('abc').ids);
    expect(first.confirmed, graph('abc').ids);
    expect(second.graph.ids, first.graph.ids);
  });

  test('confirmed history cannot disappear or roll back', () async {
    for (final state in <Graph?>[null, graph('a')]) {
      final local = Local(graph('abc'), {'a', 'b'});
      final remote = Remote(state);
      expect(
        await coordinator(local, remote).initialize(),
        SyncOutcome.rollback,
      );
      expect(local.attempts, 0);
      expect(local.graph.ids, graph('abc').ids);
      expect(remote.creates + remote.updates, 0);
    }
  });

  test(
    'rejects malformed UTF-8, schema, conflicting IDs and foreign data',
    () async {
      final cases = <(Remote, SyncOutcome)>[
        (Remote(null)..raw = [0xff], SyncOutcome.invalidRemote),
        (
          Remote(null)..raw = utf8.encode('{"schema":2}'),
          SyncOutcome.invalidRemote,
        ),
        (Remote(Graph({'a': 'changed'})), SyncOutcome.invalidRemote),
        (Remote(Graph({'a': 'a'}, 'other')), SyncOutcome.wrongDataset),
      ];
      for (final (remote, expected) in cases) {
        final local = Local(graph('a'));
        expect(await coordinator(local, remote).run(), expected);
        expect(local.attempts, 0);
        expect(remote.updates + remote.creates, 0);
      }
    },
  );

  test('stale generation reloads both sides and preserves edits', () async {
    final local = Local(graph('a'));
    final remote = Remote(graph('ab'));
    local.beforeApply = () {
      local.beforeApply = null;
      local.edit(graph('c'));
    };
    expect(await coordinator(local, remote).run(), SyncOutcome.synced);
    expect(local.attempts, 2);
    expect(local.copies, 1);
    expect(remote.reads, 3);
    expect(local.graph.ids, graph('abc').ids);
    expect(remote.graph!.ids, local.graph.ids);
  });

  test('lost PUT response is confirmed only by a matching reread', () async {
    final local = Local(graph('ab'));
    final remote = Remote(graph('a'))..afterWrite = RemoteFailure.timeout;
    expect(await coordinator(local, remote).run(), SyncOutcome.synced);
    expect(remote.log, ['read', 'update', 'read']);
    expect(local.confirmed, graph('ab').ids);
  });

  test('ambiguous discarded PUT is reread before bounded retry', () async {
    final local = Local(graph('ab'), {'a'});
    final remote = Remote(graph('a'))
      ..discard = true
      ..afterWrite = RemoteFailure.network;
    expect(
      await coordinator(local, remote, limit: 2).run(),
      SyncOutcome.unverified,
    );
    expect(remote.log, ['read', 'update', 'read', 'read', 'update', 'read']);
    expect(local.confirmed, {'a'});
    expect(local.attempts, 0);
  });

  test('successful PUT without matching content remains unverified', () async {
    final local = Local(graph('ab'));
    final remote = Remote(graph('a'))..discard = true;
    expect(await coordinator(local, remote).run(), SyncOutcome.unverified);
    expect(local.attempts, 0);
    expect(remote.updates, 1);
  });

  test('unreadable verification does not permit another PUT', () async {
    final remote = Remote(graph('a'));
    final local = Local(graph('ab'));
    remote.beforeUpdate = () async {
      remote.readFailure = RemoteFailure.network;
      remote.afterWrite = RemoteFailure.timeout;
    };
    expect(await coordinator(local, remote).run(), SyncOutcome.unverified);
    expect(remote.updates, 1);
    expect(local.confirmed, isEmpty);
  });

  test('auth denial is sanitized and never creates', () async {
    final remote = Remote(null)..readFailure = RemoteFailure.authDenied;
    final local = Local(graph('a'));
    expect(
      await coordinator(local, remote).initialize(),
      SyncOutcome.authDenied,
    );
    expect(remote.creates, 0);
    expect(local.attempts, 0);
  });

  test('only explicit initialization creates a missing document', () async {
    final local = Local(graph('a'));
    final remote = Remote(null);
    final sync = coordinator(local, remote);
    expect(await sync.run(), SyncOutcome.missing);
    expect(remote.creates, 0);
    expect(await sync.initialize(), SyncOutcome.synced);
    expect(remote.creates, 1);
    expect(local.confirmed, {'a'});
    expect(remote.log, ['read', 'read', 'create', 'read']);
  });

  test('weak or malformed ETags cannot authorize an update', () async {
    for (final tag in ['W/"1"', '', '*', '1', '"a"\r\n']) {
      final remote = Remote(graph('a'))..overrideTag = tag;
      expect(
        await coordinator(Local(graph('ab')), remote).run(),
        SyncOutcome.unsafeEtag,
      );
      expect(remote.updates, 0);
    }
  });

  test('persistent conflicts exhaust the attempt budget', () async {
    final remote = Remote(graph('a'));
    remote.beforeUpdate = () async {
      remote.version++;
    };
    final local = Local(graph('ab'));
    expect(
      await coordinator(local, remote, limit: 3).run(),
      SyncOutcome.exhausted,
    );
    expect(remote.reads, 3);
    expect(remote.updates, 3);
    expect(local.attempts, 0);
  });

  test('only one operation can be in flight', () async {
    final gate = Completer<void>();
    final remote = Remote(graph('a'))..beforeUpdate = () => gate.future;
    final sync = coordinator(Local(graph('ab')), remote);
    final pending = sync.run();
    expect(await sync.initialize(), SyncOutcome.busy);
    gate.complete();
    expect(await pending, SyncOutcome.synced);
    expect(await sync.run(), SyncOutcome.synced);
  });
}

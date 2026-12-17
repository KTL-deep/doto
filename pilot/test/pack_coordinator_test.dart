import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:doto/sync/pack_coordinator.dart';

// Entirely synthetic, in-memory fixtures. The fake transport models the
// verified-content contract, using deterministic stand-in digests.
const dataset = '11111111-1111-4111-8111-111111111111';
const foreign = '22222222-2222-4222-8222-222222222222';

typedef Json = Map<String, dynamic>;

Json revision(String id, [List<String> parents = const [], int value = 0]) =>
    <String, dynamic>{
      'id': id,
      'parents': parents,
      'payload': <String, dynamic>{'value': value, 'flag': true},
    };

Json graph(List<Json> rows, {String datasetId = dataset}) => <String, dynamic>{
  'datasetId': datasetId,
  'version': 1,
  'revisions': rows,
};

Json copy(Json input) => jsonDecode(jsonEncode(input)) as Json;

Set<String> ids(Json document) =>
    (document['revisions'] as List).map((row) => row['id'] as String).toSet();

// A strict graph reader for the coordinator seam. Individual packs with
// external parents cannot pass this reader until the union is assembled.
Json readGraph(Json document) {
  if (document['datasetId'] != dataset || document['version'] != 1) {
    throw const FormatException();
  }
  final rows = <String, Json>{};
  for (final row in document['revisions'] as List) {
    final item = row as Json;
    final id = item['id'] as String;
    if (id.isEmpty || rows.containsKey(id)) throw const FormatException();
    rows[id] = item;
  }
  final visiting = <String>{};
  final visited = <String>{};
  void visit(String id) {
    if (visited.contains(id)) return;
    if (!visiting.add(id) || !rows.containsKey(id)) {
      throw const FormatException();
    }
    for (final parent in rows[id]!['parents'] as List) {
      visit(parent as String);
    }
    visiting.remove(id);
    visited.add(id);
  }

  for (final id in rows.keys) {
    visit(id);
  }
  return copy(document);
}

class Device {
  Device(this.document, [Set<String> confirmed = const {}])
    : confirmed = Set<String>.of(confirmed);

  Json document;
  Set<String> confirmed;
  int generation = 0;
  int commits = 0;
  int attempts = 0;
  bool configured = true;
  void Function()? beforeCommit;

  void edit(Json row) {
    (document['revisions'] as List).add(row);
    generation++;
  }

  Future<PackSnapshot<Json>> load() async {
    final expected = generation;
    return PackSnapshot<Json>(
      graph: copy(document),
      confirmedIds: confirmed,
      commit: (merged, confirmedIds) async {
        attempts++;
        beforeCommit?.call();
        if (expected != generation) return false;
        document = copy(merged);
        confirmed = Set<String>.of(confirmedIds);
        generation++;
        commits++;
        return true;
      },
    );
  }

  PackSync<Json> coordinator(Store store) => PackSync<Json>(
    datasetId: dataset,
    transport: store.transport,
    isConfigured: () => configured,
    load: load,
    exportGraph: copy,
    readGraph: readGraph,
  );
}

class Store {
  final objects = <String, Uint8List>{};
  final uploads = <String>[];
  final gets = <String>[];
  int sequence = 0;
  int listings = 0;
  int? failListing;
  bool hideUploads = false;
  bool failGet = false;
  bool wrongPutName = false;
  bool substituteReadback = false;
  Future<void> Function()? beforePut;
  void Function()? afterPut;
  List<String>? listingOverride;

  String name(String uuid) =>
      'pack-$uuid-${(++sequence).toRadixString(16).padLeft(64, '0')}.json';

  String seed(Json document, {String uuid = dataset}) {
    final key = name(uuid);
    objects[key] = Uint8List.fromList(utf8.encode(jsonEncode(document)));
    return key;
  }

  Json contents(String key) => jsonDecode(utf8.decode(objects[key]!)) as Json;

  PackTransport get transport => PackTransport(
    listNames: () async {
      listings++;
      if (listings == failListing) throw StateError('private diagnostic');
      if (listingOverride != null) return List.of(listingOverride!);
      return objects.keys
          .where((key) => !hideUploads || !uploads.contains(key))
          .toList()
          .reversed
          .toList();
    },
    getValidated: (key) async {
      gets.add(key);
      if (failGet) throw StateError('private diagnostic');
      if (substituteReadback && uploads.contains(key)) {
        return Uint8List.fromList(utf8.encode(jsonEncode(graph([]))));
      }
      return Uint8List.fromList(objects[key]!);
    },
    putVerified: (uuid, bytes) async {
      await beforePut?.call();
      final key = name(uuid);
      if (objects.containsKey(key)) throw StateError('overwrite');
      objects[key] = Uint8List.fromList(bytes);
      uploads.add(key);
      afterPut?.call();
      return wrongPutName ? '../invalid.json' : key;
    },
  );
}

void main() {
  test(
    'two simultaneous devices append distinct branches and converge',
    () async {
      final store = Store();
      final root = revision('root');
      final original = store.seed(graph([root]));
      final originalBytes = List<int>.of(store.objects[original]!);
      final a = Device(
        graph([
          root,
          revision('a', ['root'], 1),
        ]),
        {'root'},
      );
      final b = Device(
        graph([
          root,
          revision('b', ['root'], 2),
        ]),
        {'root'},
      );
      final ca = a.coordinator(store);
      final cb = b.coordinator(store);
      final bothWriting = Completer<void>();
      var waiting = 0;
      store.beforePut = () async {
        if (++waiting == 2) bothWriting.complete();
        await bothWriting.future;
      };

      final results = await Future.wait([ca.sync(), cb.sync()]);
      expect(results, everyElement(PackSyncOutcome.synced));
      expect(store.uploads.toSet(), hasLength(2));
      expect(store.objects, hasLength(3));
      expect(store.objects[original], orderedEquals(originalBytes));
      expect(
        store.uploads.map((key) => ids(store.contents(key)).single).toSet(),
        {'a', 'b'},
      );
      store.beforePut = null;
      expect(await ca.sync(), PackSyncOutcome.synced);
      expect(await cb.sync(), PackSyncOutcome.synced);
      expect(a.document, equals(b.document));
      expect(ids(a.document), {'root', 'a', 'b'});
      expect(a.confirmed, {'root', 'a', 'b'});
      expect(b.confirmed, a.confirmed);
      expect(store.uploads, hasLength(2));
    },
  );

  test(
    'identical duplicate revisions tolerate recursively reordered keys',
    () async {
      final store = Store();
      store.seed(graph([revision('r')]));
      store.seed(
        graph([
          <String, dynamic>{
            'payload': <String, dynamic>{'flag': true, 'value': 0},
            'parents': <String>[],
            'id': 'r',
          },
        ]),
      );
      final device = Device(graph([]));
      expect(await device.coordinator(store).sync(), PackSyncOutcome.synced);
      expect(device.confirmed, {'r'});
      expect(device.document['revisions'], hasLength(1));
      expect(store.uploads, isEmpty);
    },
  );

  test('duplicate primary key with different content fails closed', () async {
    final store = Store();
    store.seed(graph([revision('r', [], 1)]));
    store.seed(graph([revision('r', [], 2)]));
    final device = Device(graph([]));
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.invalidHistory,
    );
    expect(device.commits, 0);
    expect(store.uploads, isEmpty);
  });

  test('local and remote primary key collision cannot be confirmed', () async {
    final store = Store()..seed(graph([revision('r', [], 1)]));
    final device = Device(graph([revision('r', [], 2)]));
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.invalidHistory,
    );
    expect(device.confirmed, isEmpty);
    expect(device.commits, 0);
    expect(store.uploads, isEmpty);
  });

  test(
    'stale CAS reloads local edits and uploads only the new delta',
    () async {
      final store = Store()..seed(graph([revision('r')]));
      final device = Device(
        graph([
          revision('r'),
          revision('a', ['r']),
        ]),
        {'r'},
      );
      device.beforeCommit = () {
        device.beforeCommit = null;
        device.edit(revision('b', ['a']));
      };
      expect(await device.coordinator(store).sync(), PackSyncOutcome.synced);
      expect(device.attempts, 2);
      expect(device.commits, 1);
      expect(device.confirmed, {'r', 'a', 'b'});
      expect(store.uploads, hasLength(2));
      expect(ids(store.contents(store.uploads.first)), {'a'});
      expect(ids(store.contents(store.uploads.last)), {'b'});
    },
  );

  test('persistent CAS contention is bounded', () async {
    final store = Store()..seed(graph([revision('r')]));
    final device = Device(graph([revision('r')]), {'r'});
    device.beforeCommit = () => device.generation++;
    expect(await device.coordinator(store).sync(), PackSyncOutcome.contention);
    expect(device.attempts, PackSync.maxAttempts);
    expect(device.commits, 0);
    expect(store.uploads, isEmpty);
  });

  test('normal sync never creates an unseen workspace', () async {
    final store = Store();
    final device = Device(graph([revision('local')]))..configured = false;
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.missingDataset,
    );
    expect(store.uploads, isEmpty);
    expect(device.commits, 0);
  });

  test('configured missing workspace cannot be reinitialized', () async {
    final store = Store();
    final device = Device(graph([]));
    final coordinator = device.coordinator(store);
    expect(await coordinator.sync(), PackSyncOutcome.missingDataset);
    expect(await coordinator.initialize(), PackSyncOutcome.alreadyInitialized);
    expect(store.uploads, isEmpty);
    expect(device.commits, 0);
  });

  test(
    'explicit fresh initialization can publish an empty workspace',
    () async {
      final store = Store();
      final device = Device(graph([]))..configured = false;
      final coordinator = device.coordinator(store);
      expect(await coordinator.initialize(), PackSyncOutcome.synced);
      expect(store.uploads, hasLength(1));
      expect(ids(store.contents(store.uploads.single)), isEmpty);
      expect(store.gets, contains(store.uploads.single));
      expect(
        await coordinator.initialize(),
        PackSyncOutcome.alreadyInitialized,
      );
      expect(await coordinator.sync(), PackSyncOutcome.synced);
      expect(store.uploads, hasLength(1));
    },
  );

  test(
    'initialization refuses an existing dataset and confirmed history',
    () async {
      final store = Store()..seed(graph([revision('r')]));
      final fresh = Device(graph([]))..configured = false;
      expect(
        await fresh.coordinator(store).initialize(),
        PackSyncOutcome.alreadyInitialized,
      );
      final old = Device(graph([revision('r')]), {'r'})..configured = false;
      expect(
        await old.coordinator(Store()).initialize(),
        PackSyncOutcome.alreadyInitialized,
      );
      expect(store.uploads, isEmpty);
    },
  );

  test(
    'rollback cannot resurrect a previously confirmed missing revision',
    () async {
      final store = Store()..seed(graph([revision('r')]));
      final device = Device(
        graph([
          revision('r'),
          revision('lost', ['r']),
          revision('new', ['r']),
        ]),
        {'r', 'lost'},
      );
      final before = copy(device.document);
      expect(await device.coordinator(store).sync(), PackSyncOutcome.rollback);
      expect(device.document, before);
      expect(device.confirmed, {'r', 'lost'});
      expect(device.commits, 0);
      expect(store.uploads, isEmpty);
    },
  );

  test('foreign filenames are ignored and foreign payloads rejected', () async {
    final store = Store();
    final other = store.seed(
      graph([revision('x')], datasetId: foreign),
      uuid: foreign,
    );
    final device = Device(graph([]));
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.missingDataset,
    );
    expect(store.gets, isNot(contains(other)));
    store.seed(graph([revision('x')], datasetId: foreign));
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.invalidHistory,
    );
    expect(device.commits, 0);
    expect(store.uploads, isEmpty);
  });

  test('foreign local dataset fails before network access', () async {
    final store = Store();
    final device = Device(graph([], datasetId: foreign));
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.invalidHistory,
    );
    expect(store.listings, 0);
    expect(device.commits, 0);
  });

  test(
    'ancestor references resolve across packs independent of listing order',
    () async {
      final store = Store();
      store.seed(
        graph([
          revision('leaf', ['middle']),
        ]),
      );
      store.seed(
        graph([
          revision('middle', ['root']),
        ]),
      );
      store.seed(graph([revision('root')]));
      final device = Device(graph([]));
      expect(await device.coordinator(store).sync(), PackSyncOutcome.synced);
      expect(device.confirmed, {'root', 'middle', 'leaf'});
      expect(store.uploads, isEmpty);
    },
  );

  test(
    'missing parent cannot be hidden by an unconfirmed local revision',
    () async {
      final store = Store()
        ..seed(
          graph([
            revision('child', ['missing']),
          ]),
        );
      final device = Device(graph([revision('missing')]));
      expect(
        await device.coordinator(store).sync(),
        PackSyncOutcome.invalidHistory,
      );
      expect(store.uploads, isEmpty);
      expect(device.commits, 0);
    },
  );

  test('cycles spanning multiple packs are rejected', () async {
    final store = Store();
    store.seed(
      graph([
        revision('a', ['b']),
      ]),
    );
    store.seed(
      graph([
        revision('b', ['a']),
      ]),
    );
    final device = Device(graph([]));
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.invalidHistory,
    );
    expect(device.commits, 0);
  });

  test(
    'readback includes concurrent remote changes and confirms exact union',
    () async {
      final store = Store()..seed(graph([revision('r')]));
      final device = Device(
        graph([
          revision('r'),
          revision('mine', ['r']),
        ]),
        {'r'},
      );
      store.afterPut = () => store.seed(
        graph([
          revision('theirs', ['r']),
        ]),
      );
      expect(await device.coordinator(store).sync(), PackSyncOutcome.synced);
      expect(ids(store.contents(store.uploads.single)), {'mine'});
      expect(device.confirmed, {'r', 'mine', 'theirs'});
      expect(ids(device.document), device.confirmed);
      expect(store.gets, contains(store.uploads.single));
    },
  );

  test(
    'successful PUT without visibility does not confirm or project',
    () async {
      final store = Store()..seed(graph([revision('remote')]));
      store.hideUploads = true;
      final device = Device(graph([revision('mine')]));
      expect(
        await device.coordinator(store).sync(),
        PackSyncOutcome.unconfirmed,
      );
      expect(device.commits, 0);
      expect(device.confirmed, isEmpty);
      expect(ids(device.document), {'mine'});
      expect(store.listings, 1 + PackSync.maxConfirmationReads);
      expect(store.uploads, hasLength(1));
      store.hideUploads = false;
      expect(await device.coordinator(store).sync(), PackSyncOutcome.synced);
      expect(store.uploads, hasLength(1));
      expect(device.confirmed, {'mine', 'remote'});
    },
  );

  test('wrong returned name or substituted bytes never confirms', () async {
    for (final wrongName in [true, false]) {
      final store = Store()..seed(graph([]));
      store.wrongPutName = wrongName;
      store.substituteReadback = !wrongName;
      final device = Device(graph([revision('mine')]));
      expect(
        await device.coordinator(store).sync(),
        PackSyncOutcome.unconfirmed,
      );
      expect(device.commits, 0);
      expect(device.confirmed, isEmpty);
      expect(store.gets, isNot(contains('../invalid.json')));
    }
  });

  test(
    'network failure after publishing leaves local projection untouched',
    () async {
      final store = Store()..seed(graph([revision('other')]));
      store.failListing = 2;
      final device = Device(graph([revision('mine')]));
      final result = await device.coordinator(store).sync();
      expect(result, PackSyncOutcome.transportFailure);
      expect(result.toString(), isNot(contains('private diagnostic')));
      expect(device.commits, 0);
      expect(ids(device.document), {'mine'});
      expect(device.confirmed, isEmpty);
      expect(store.uploads, hasLength(1));
    },
  );

  test(
    'failed validated download cannot cause an upload or projection',
    () async {
      final store = Store()..seed(graph([revision('other')]));
      store.failGet = true;
      final device = Device(graph([revision('mine')]));
      expect(
        await device.coordinator(store).sync(),
        PackSyncOutcome.transportFailure,
      );
      expect(store.uploads, isEmpty);
      expect(device.commits, 0);
    },
  );

  test('malformed selected names never reach the download callback', () async {
    final store = Store();
    store.listingOverride = ['pack-$dataset-../../private.json'];
    final device = Device(graph([]));
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.invalidHistory,
    );
    expect(store.gets, isEmpty);
    expect(device.commits, 0);
  });

  test('listing and individual download limits fail closed', () async {
    final store = Store();
    final device = Device(graph([]));
    store.listingOverride = List.filled(PackSync.maxNames + 1, 'other');
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.limitExceeded,
    );
    expect(store.gets, isEmpty);
    store.listingOverride = null;
    store.objects[store.name(dataset)] = Uint8List(PackSync.maxPackBytes + 1);
    expect(
      await device.coordinator(store).sync(),
      PackSyncOutcome.limitExceeded,
    );
    expect(device.commits, 0);
    expect(store.uploads, isEmpty);
  });

  test(
    'aggregate transfer budget counts duplicate content across packs',
    () async {
      final store = Store();
      final encoded = utf8.encode(jsonEncode(graph([revision('root')])));
      final bytes = Uint8List(PackSync.maxPackBytes)
        ..fillRange(0, PackSync.maxPackBytes, 32);
      bytes.setRange(0, encoded.length, encoded);
      for (var i = 0; i < 17; i++) {
        store.objects[store.name(dataset)] = bytes;
      }
      final device = Device(graph([]));
      expect(
        await device.coordinator(store).sync(),
        PackSyncOutcome.limitExceeded,
      );
      expect(device.commits, 0);
      expect(store.uploads, isEmpty);
    },
  );
}

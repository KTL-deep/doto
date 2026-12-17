import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:doto/data/task_store.dart';
import 'package:doto/sync/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void _require(bool condition) {
  if (!condition) throw StateError('QA assertion failed');
}

class _FixtureHttp extends HttpOverrides {
  _FixtureHttp(this.origin, this.context);

  final Uri origin;
  final SecurityContext context;
  final List<HttpClient> clients = <HttpClient>[];
  int requests = 0;

  @override
  HttpClient createHttpClient(SecurityContext? ignored) {
    final client = super.createHttpClient(context);
    client.connectionTimeout = const Duration(seconds: 15);
    client.findProxy = (uri) {
      _require(
        uri.scheme == 'https' &&
            uri.host == '127.0.0.1' &&
            uri.port == origin.port &&
            uri.userInfo.isEmpty,
      );
      requests++;
      return 'DIRECT';
    };
    clients.add(client);
    return client;
  }

  void close() {
    for (final client in clients) {
      client.close(force: true);
    }
  }
}

Future<void> _checkPeer(Uri origin, String pem) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(origin.resolve('/status.php'));
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 20));
    final peer = response.certificate;
    _require(response.statusCode == 200 && peer != null);
    final expected = pem
        .replaceAll('-----BEGIN CERTIFICATE-----', '')
        .replaceAll('-----END CERTIFICATE-----', '')
        .replaceAll(RegExp(r'\s+'), '');
    _require(base64Encode(peer!.der) == expected);
    final status = jsonDecode(await utf8.decoder.bind(response).join());
    _require(
      status is Map &&
          status['installed'] == true &&
          status['maintenance'] == false,
    );
  } finally {
    client.close(force: true);
  }
}

Future<void> _checkTasks(TaskStore store, Set<String> expected) async {
  final tasks = await store.tasks();
  final titles = tasks.map((task) => task.title).toSet();
  _require(
    tasks.length == expected.length &&
        titles.length == expected.length &&
        titles.containsAll(expected),
  );
}

Future<void> _exercise(
  Directory root,
  Uri origin,
  String user,
  String password,
  _FixtureHttp http,
) async {
  final leftDir = await root.createTemp('device-a-');
  final rightDir = await root.createTemp('device-b-');
  final left = await TaskStore.open(
    databaseFactoryFfi,
    '${leftDir.path}${Platform.pathSeparator}tasks.sqlite',
  );
  try {
    final right = await TaskStore.open(
      databaseFactoryFfi,
      '${rightDir.path}${Platform.pathSeparator}tasks.sqlite',
    );
    try {
      final a = SyncSession(store: left, privateDirectory: leftDir);
      final b = SyncSession(store: right, privateDirectory: rightDir);
      final base = origin.toString();
      const seed = 'QA shared seed';
      const editA = 'QA independent task A';
      const editB = 'QA independent task B';

      Future<SyncSessionResult> online(
        Future<SyncSessionResult> Function() operation, {
        SyncSessionStatus expected = SyncSessionStatus.synced,
      }) async {
        final before = http.requests;
        final result = await operation().timeout(const Duration(seconds: 60));
        if (result.status != expected) {
          throw StateError("QA sync status: ${result.status.name}");
        }
        _require(http.requests > before);
        return result;
      }

      await _checkTasks(left, <String>{});
      await _checkTasks(right, <String>{});
      await left.createTask(title: seed);
      final created = await online(
        () => a.create(
          baseUrl: base,
          username: user,
          appPassword: password,
          createMissingCollection: true,
        ),
      );
      final id = created.datasetId;
      _require(id != null && id.isNotEmpty);

      final discovered = await online(
        () => b.discover(baseUrl: base, username: user, appPassword: password),
        expected: SyncSessionStatus.discovered,
      );
      _require(discovered.datasets.length == 1);
      final selectedId = discovered.datasets.single;
      _require(selectedId == id);
      final joined = await online(
        () => b.join(
          baseUrl: base,
          username: user,
          appPassword: password,
          datasetId: selectedId,
        ),
      );
      _require(joined.datasetId == id);
      await _checkTasks(right, {seed});

      // Both devices change independently before either publishes its edit.
      await left.createTask(title: editA);
      await right.createTask(title: editB);
      await _checkTasks(left, {seed, editA});
      await _checkTasks(right, {seed, editB});

      Future<void> sync(SyncSession session) async {
        final result = await online(
          () => session.syncNow(appPassword: password),
        );
        _require(result.datasetId == null || result.datasetId == id);
      }

      await sync(a);
      await sync(b);
      await sync(a);
      await sync(b);
      const converged = {seed, editA, editB};
      await _checkTasks(left, converged);
      await _checkTasks(right, converged);
      await sync(a);
      await _checkTasks(left, converged);
      await _checkTasks(right, converged);
    } finally {
      await right.close();
    }
  } finally {
    await left.close();
  }
}

void main() {
  test(
    'Disposable Nextcloud HTTPS synchronization',
    () async {
      try {
        await runZoned(
          () async {
            _require(Platform.isWindows);
            final env = Platform.environment;
            final base = env['DOTO_QA_LIVE_BASE'] ?? '';
            final user = env['DOTO_QA_LIVE_USER'] ?? '';
            final password = env['DOTO_QA_LIVE_PASS'] ?? '';
            final certPath = env['DOTO_QA_LIVE_CERT'] ?? '';
            _require(
              RegExp(r'^https://127\.0\.0\.1:[1-9][0-9]{0,4}$').hasMatch(base),
            );
            final origin = Uri.parse(base);
            _require(origin.port > 0 && origin.port <= 65535);
            _require(RegExp(r'^dotoqa[0-9a-f]{12}$').hasMatch(user));
            _require(RegExp(r'^[0-9A-F]{40}$').hasMatch(password));
            _require(certPath.isNotEmpty);
            final cert = File(certPath).absolute;
            final root = cert.parent;
            final marker = env['DOTO_QA_LIVE_MARKER'] ?? '';
            _require(RegExp(r'^[a-f0-9]{32}$').hasMatch(marker));
            _require(cert.uri.pathSegments.last == 'fixture-cert.pem');
            _require(root.path.endsWith('doto-tls-$marker'));
            _require(
              await FileSystemEntity.type(root.path, followLinks: false) ==
                  FileSystemEntityType.directory,
            );
            _require(
              await FileSystemEntity.type(cert.path, followLinks: false) ==
                  FileSystemEntityType.file,
            );
            final owner = File('${root.path}${Platform.pathSeparator}.owner');
            _require(
              await FileSystemEntity.type(owner.path, followLinks: false) ==
                  FileSystemEntityType.file,
            );
            _require(await owner.readAsString() == marker);
            _require(await cert.length() < 16384);
            final bytes = await cert.readAsBytes();
            final pem = ascii.decode(bytes);
            _require(
              RegExp(
                r'^-----BEGIN CERTIFICATE-----\s+[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----\s*$',
              ).hasMatch(pem),
            );
            final context = SecurityContext(withTrustedRoots: false)
              ..setTrustedCertificatesBytes(bytes);
            final http = _FixtureHttp(origin, context);
            try {
              sqfliteFfiInit();
              await HttpOverrides.runZoned(() async {
                await _checkPeer(origin, pem);
                await _exercise(root, origin, user, password, http);
              }, createHttpClient: http.createHttpClient);
            } finally {
              http.close();
            }
          },
          zoneSpecification: ZoneSpecification(
            print: (self, parent, zone, line) {},
          ),
        );
      } catch (error, stack) {
        final location = stack
            .toString()
            .split("\n")
            .where((line) => line.contains("nextcloud_tls_smoke_test.dart"))
            .take(4)
            .join("\n");
        final safe =
            error is StateError && error.message.toString().startsWith("QA ")
            ? error.message
            : error.runtimeType;
        fail("Disposable HTTPS synchronization failed ($safe)\n$location");
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}

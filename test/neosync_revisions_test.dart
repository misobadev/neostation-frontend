import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/neosync/neosync_device_info.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'database_test_helper.dart';
import 'fake_credential_backends.dart';

/// NeoSync save revisions: the server decides from the revision a device
/// last synced, never from file times, and refuses an upload over a copy the
/// device hasn't seen (409) instead of answering 200 and keeping its own.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  String md5Of(String s) => md5.convert(utf8.encode(s)).toString();

  group('revisionBase', () {
    test('no record: never synced', () {
      expect(revisionBase(null), (revision: 0, hash: null));
    });
    test('a record with a revision sends it', () {
      expect(revisionBase({'file_hash': 'abc', 'remote_revision': 7}), (
        revision: 7,
        hash: 'abc',
      ));
    });
    test('a record from before revisions sends only its hash', () {
      expect(revisionBase({'file_hash': 'abc'}), (revision: null, hash: 'abc'));
      expect(revisionBase({'file_hash': 'abc', 'remote_revision': null}), (
        revision: null,
        hash: 'abc',
      ));
    });
    test('a record without a hash (changed on both sides) is never synced', () {
      expect(revisionBase({'file_hash': null, 'remote_revision': 4}), (
        revision: 0,
        hash: null,
      ));
      expect(revisionBase({'file_hash': ''}), (revision: 0, hash: null));
    });
  });

  group('migration v199', () {
    test('adds remote_revision, keeps rows, and can run twice', () async {
      final db = sqlite.sqlite3.openInMemory();
      addTearDown(db.close);
      db.execute('''
        CREATE TABLE app_neo_sync_state (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          provider TEXT NOT NULL DEFAULT 'neosync',
          file_path TEXT NOT NULL,
          local_modified_at INTEGER NOT NULL,
          cloud_updated_at INTEGER NOT NULL,
          file_size INTEGER NOT NULL,
          file_hash TEXT,
          UNIQUE(provider, file_path)
        )''');
      db.execute(
        "INSERT INTO app_neo_sync_state (file_path, local_modified_at, "
        "cloud_updated_at, file_size, file_hash) VALUES ('a.srm', 1, 2, 3, 'h')",
      );
      await SqliteMigrations.migrateToVersion(db, 199);
      await SqliteMigrations.migrateToVersion(db, 199);
      final row = db.select('SELECT * FROM app_neo_sync_state').single;
      expect(row['file_hash'], 'h');
      expect(row['remote_revision'], isNull);
    });
  });

  group('syncFile on the revision path', () {
    final helper = DatabaseTestHelper();
    late Directory dir;
    late File file;
    const local = 'LOCAL SAVE';
    final localHash = md5Of(local);
    const cloud = 'CLOUD SAVE';
    final cloudHash = md5Of(cloud);
    const signedUrl = 'https://storage.test/save?sig=1';

    setUp(() async {
      final db = await helper.setUp();
      await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
      CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
      await CredentialStore.write('auth_token', 'stored-jwt');
      dir = await Directory.systemTemp.createTemp('neosync_revisions_');
      file = File('${dir.path}/Game.srm');
      await file.writeAsString(local);
    });

    tearDown(() async {
      CredentialStore.debugReset();
      await helper.tearDown();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    Future<Map<String, dynamic>?> recorded() =>
        SyncRepository.getSyncState('neosync', file.path);

    Future<void> record({String? hash, int? revision}) =>
        SyncRepository.saveSyncState(
          'neosync',
          file.path,
          1,
          1,
          local.length,
          fileHash: hash,
          remoteRevision: revision,
        );

    /// A NeoSync server. [check] answers /files/check (given its request
    /// body), [upload] answers each upload (given its form fields) as
    /// (status, body). Every request is logged in [sent].
    ({
      NeoSyncService service,
      List<http.BaseRequest> sent,
      List<Map<String, dynamic>> checks,
      List<Map<String, String>> uploads,
    })
    server({
      required Map<String, Object?> Function(Map<String, dynamic> body) check,
      (int, Map<String, Object?>) Function(Map<String, String> fields)? upload,
      Map<String, Object?> download = const {},
      String cloudBytes = cloud,
      (int, Map<String, Object?>) Function(int call)? register,
    }) {
      final sent = <http.BaseRequest>[];
      final checks = <Map<String, dynamic>>[];
      final uploads = <Map<String, String>>[];
      var registrations = 0;
      http.StreamedResponse respond(int status, Object body) =>
          http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode(body))),
            status,
          );
      final client = MockClient.streaming((request, body) async {
        sent.add(request);
        final bytes = await body.toBytes();
        switch (request.url.path) {
          case '/api/v2/devices':
            final (status, answer) =
                register?.call(registrations++) ??
                (201, {'device_id': 'device-1'});
            return respond(status, answer);
          case '/api/v2/files/check':
            final b = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
            checks.add(b);
            return respond(200, check(b));
          case '/api/v2/upload':
            final fields = (request as http.MultipartRequest).fields;
            uploads.add(Map.of(fields));
            final (status, answer) = upload!(fields);
            return respond(status, answer);
          case '/api/v2/download':
            return respond(200, {'download_url': signedUrl, ...download});
          case '/save':
            return http.StreamedResponse(
              Stream.value(utf8.encode(cloudBytes)),
              200,
            );
        }
        return respond(404, {'error': 'not found'});
      });
      final s = NeoSyncService(
        client: client,
        describeDevice: () async => const NeoSyncDeviceDescription(
          name: 'Test deck',
          platform: 'linux',
          appVersion: '1.0.0',
        ),
      );
      addTearDown(s.dispose);
      return (service: s, sent: sent, checks: checks, uploads: uploads);
    }

    Map<String, Object?> metadata({int revision = 2}) => {
      'id': 'save-1',
      'file_hash': cloudHash,
      'file_size': cloud.length,
      'file_modified_at_timestamp': 1700000000000,
      'revision': revision,
    };

    test('a save never synced is created from base 0', () async {
      final s = server(
        check: (_) => {
          'exists': false,
          'needs_sync': true,
          'remote_newer': false,
          'verdict': 'upload',
        },
        upload: (_) => (
          200,
          {'result': 'written', 'revision': 1, 'content_md5': localHash},
        ),
      );
      final result = await s.service.syncFile(file, 'Game');
      expect(result['success'], isTrue);
      expect(s.checks.single['base_revision'], 0);
      expect(s.uploads.single['base_revision'], '0');
      expect(s.uploads.single.containsKey('base_hash'), isFalse);
      final r = await recorded();
      expect(r?['remote_revision'], 1);
      expect(r?['file_hash'], localHash);
    });

    test('a known revision is the base of check and upload', () async {
      await record(hash: md5Of('base'), revision: 4);
      final s = server(
        check: (_) => {
          'exists': true,
          'needs_sync': true,
          'remote_newer': true, // file times say the cloud; revisions don't
          'verdict': 'upload',
          'revision': 4,
          'metadata': metadata(revision: 4),
        },
        upload: (_) => (200, {'result': 'written', 'revision': 5}),
      );
      final result = await s.service.syncFile(file, 'Game');
      expect(result['success'], isTrue);
      expect(result['downloaded'], isNot(true));
      expect(s.checks.single['base_revision'], 4);
      expect(s.checks.single['base_hash'], md5Of('base'));
      expect(s.uploads.single['base_revision'], '4');
      expect((await recorded())?['remote_revision'], 5);
    });

    test('a record from before revisions bridges with its hash', () async {
      await record(hash: md5Of('base'));
      final s = server(
        check: (_) => {
          'exists': true,
          'needs_sync': true,
          'remote_newer': false,
          'verdict': 'upload',
          'revision': 3,
        },
        upload: (_) => (200, {'result': 'written', 'revision': 4}),
      );
      await s.service.syncFile(file, 'Game');
      expect(s.checks.single.containsKey('base_revision'), isFalse);
      expect(s.checks.single['base_hash'], md5Of('base'));
      expect(s.uploads.single['base_hash'], md5Of('base'));
      expect(s.uploads.single.containsKey('base_revision'), isFalse);
      expect((await recorded())?['remote_revision'], 4);
    });

    test(
      'download verdict takes the cloud copy, whatever the file times say',
      () async {
        await file.writeAsString('base');
        await record(hash: md5Of('base'), revision: 1);
        final s = server(
          check: (_) => {
            'exists': true,
            'needs_sync': true,
            'remote_newer': false, // this device's clock is ahead
            'verdict': 'download',
            'revision': 2,
            'metadata': metadata(),
          },
          download: {'revision': 2, 'content_md5': cloudHash},
        );
        final result = await s.service.syncFile(file, 'Game');
        expect(result['downloaded'], isTrue);
        expect(await file.readAsString(), cloud);
        expect(s.uploads, isEmpty);
        final r = await recorded();
        expect(r?['remote_revision'], 2);
        expect(r?['file_hash'], cloudHash);
      },
    );

    test(
      'up to date records the server revision and uploads nothing',
      () async {
        final s = server(
          check: (_) => {
            'exists': true,
            'needs_sync': false,
            'remote_newer': false,
            'verdict': 'up_to_date',
            'revision': 6,
          },
        );
        final result = await s.service.syncFile(file, 'Game');
        expect(result['skipped'], isTrue);
        expect(s.uploads, isEmpty);
        expect((await recorded())?['remote_revision'], 6);
      },
    );

    test(
      'a refused upload keeps the cloud copy, then sends this one over it',
      () async {
        await record(hash: md5Of('base'), revision: 1);
        final s = server(
          check: (b) => b['base_revision'] == 0
              // The re-check after the 409.
              ? {
                  'exists': true,
                  'needs_sync': true,
                  'remote_newer': false,
                  'verdict': 'conflict',
                  'revision': 2,
                  'metadata': metadata(),
                }
              : {
                  'exists': true,
                  'needs_sync': true,
                  'remote_newer': false,
                  'verdict': 'upload',
                  'revision': 1,
                },
          upload: (fields) => fields['base_revision'] == '1'
              ? (
                  409,
                  {
                    'error': 'conflict',
                    'reason': 'stale',
                    'current': {'revision': 2},
                  },
                )
              : (200, {'result': 'written', 'revision': 3}),
        );
        final result = await s.service.syncFile(file, 'Game');
        expect(result['success'], isTrue);
        expect(s.uploads.map((u) => u['base_revision']), ['1', '2']);
        final kept = result['keptCloudPath'] as String;
        expect(kept, endsWith('.neosync.bak'));
        expect(await File(kept).readAsString(), cloud);
        expect(await file.readAsString(), local);
        expect((await recorded())?['remote_revision'], 3);
      },
    );

    test('a copy the caller already kept is not fetched again', () async {
      await record(hash: md5Of('base'), revision: 1);
      // Kept by the provider's pass before the upload.
      final keptBefore = File('${file.path}.cloud-20231114-221320.neosync.bak');
      await keptBefore.writeAsString(cloud);
      final s = server(
        check: (b) => b['base_revision'] == 0
            ? {
                'exists': true,
                'needs_sync': true,
                'verdict': 'conflict',
                'revision': 2,
                'metadata': metadata(),
              }
            : {'exists': true, 'needs_sync': true, 'verdict': 'upload'},
        upload: (fields) => fields['base_revision'] == '1'
            ? (409, {'error': 'conflict', 'reason': 'stale'})
            : (200, {'result': 'written', 'revision': 3}),
      );
      final result = await s.service.syncFile(file, 'Game');
      expect(result['keptCloudPath'], keptBefore.path);
      expect(s.sent.where((r) => r.url.path == '/api/v2/download'), isEmpty);
    });

    test('a save deleted meanwhile is created again', () async {
      await record(hash: md5Of('base'), revision: 1);
      final s = server(
        check: (_) => {'exists': true, 'needs_sync': true, 'verdict': 'upload'},
        upload: (fields) => fields['base_revision'] == '1'
            ? (409, {'error': 'conflict', 'reason': 'missing'})
            : (200, {'result': 'written', 'revision': 1}),
      );
      final result = await s.service.syncFile(file, 'Game');
      expect(result['success'], isTrue);
      expect(s.uploads.map((u) => u['base_revision']), ['1', '0']);
    });

    test('a missing verdict re-creates the save, as today', () async {
      await record(hash: localHash, revision: 3);
      final s = server(
        check: (_) => {
          'exists': false,
          'needs_sync': true,
          'verdict': 'missing',
        },
        upload: (_) => (200, {'result': 'written', 'revision': 1}),
      );
      await s.service.syncFile(file, 'Game');
      expect(s.uploads.single['base_revision'], '0');
      expect((await recorded())?['remote_revision'], 1);
    });

    test('a damaged upload (422) is a failure and records nothing', () async {
      await record(hash: md5Of('base'), revision: 1);
      final s = server(
        check: (_) => {'exists': true, 'needs_sync': true, 'verdict': 'upload'},
        upload: (_) =>
            (422, {'error': 'hash_mismatch', 'reason': 'hash_mismatch'}),
      );
      final result = await s.service.syncFile(file, 'Game');
      expect(result['success'], isFalse);
      final r = await recorded();
      expect(r?['file_hash'], md5Of('base'));
      expect(r?['remote_revision'], 1);
    });

    test(
      'a server without verdicts gets today\'s upload, with no base',
      () async {
        await record(hash: md5Of('base'), revision: 1);
        final s = server(
          check: (_) => {
            'exists': true,
            'needs_sync': true,
            'remote_newer': false,
          },
          upload: (_) => (200, {'result': 'written', 'revision': 2}),
        );
        await s.service.syncFile(file, 'Game');
        expect(s.uploads.single.containsKey('base_revision'), isFalse);
        expect(s.uploads.single.containsKey('base_hash'), isFalse);
        expect((await recorded())?['remote_revision'], isNull);
      },
    );

    group('device', () {
      test('registers once and sends its id on every sync request', () async {
        final s = server(
          check: (_) => {
            'exists': false,
            'needs_sync': true,
            'verdict': 'upload',
          },
          upload: (_) => (200, {'result': 'written', 'revision': 1}),
        );
        await s.service.syncFile(file, 'Game');
        await s.service.syncFile(file, 'Game');
        final paths = s.sent.map((r) => r.url.path).toList();
        expect(paths.where((p) => p == '/api/v2/devices'), hasLength(1));
        for (final r in s.sent.where((r) => r.url.path != '/api/v2/devices')) {
          expect(
            r.headers[NeoSyncService.deviceHeader],
            'device-1',
            reason: r.url.path,
          );
        }
        final reg = s.sent.firstWhere((r) => r.url.path == '/api/v2/devices');
        expect(reg.headers.containsKey(NeoSyncService.deviceHeader), isFalse);
        expect(
          await CredentialStore.read(NeoSyncService.deviceIdKey),
          'device-1',
        );
      });

      test(
        'an id NeoSync no longer knows is replaced and the request retried',
        () async {
          await CredentialStore.write(
            NeoSyncService.deviceIdKey,
            'removed-device',
          );
          // The check answers 403 for the removed id.
          final client = MockClient.streaming((request, body) async {
            await body.drain<void>();
            if (request.url.path == '/api/v2/devices') {
              return http.StreamedResponse(
                Stream.value(
                  utf8.encode(jsonEncode({'device_id': 'device-2'})),
                ),
                201,
              );
            }
            if (request.headers[NeoSyncService.deviceHeader] ==
                'removed-device') {
              return http.StreamedResponse(
                Stream.value(
                  utf8.encode(jsonEncode({'error': 'unknown_device'})),
                ),
                403,
              );
            }
            return http.StreamedResponse(
              Stream.value(
                utf8.encode(
                  jsonEncode({
                    'exists': true,
                    'needs_sync': false,
                    'verdict': 'up_to_date',
                    'revision': 1,
                  }),
                ),
              ),
              200,
            );
          });
          final service = NeoSyncService(
            client: client,
            describeDevice: () async => const NeoSyncDeviceDescription(
              name: 'Test deck',
              platform: 'linux',
              appVersion: '1.0.0',
            ),
          );
          addTearDown(service.dispose);
          final result = await service.syncFile(file, 'Game');
          expect(result['skipped'], isTrue);
          expect(
            await CredentialStore.read(NeoSyncService.deviceIdKey),
            'device-2',
          );
        },
      );

      test('a failed registration sends requests without an id', () async {
        final s = server(
          check: (_) => {
            'exists': false,
            'needs_sync': true,
            'verdict': 'upload',
          },
          upload: (_) => (200, {'result': 'written', 'revision': 1}),
          register: (_) => (500, {'error': 'down'}),
        );
        final result = await s.service.syncFile(file, 'Game');
        expect(result['success'], isTrue);
        for (final r in s.sent.where((r) => r.url.path != '/api/v2/devices')) {
          expect(r.headers.containsKey(NeoSyncService.deviceHeader), isFalse);
        }
        // Not tried again on every request.
        expect(
          s.sent.where((r) => r.url.path == '/api/v2/devices'),
          hasLength(1),
        );
      });
    });
  });
}

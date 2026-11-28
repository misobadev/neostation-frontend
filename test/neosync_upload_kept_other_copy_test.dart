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

import 'database_test_helper.dart';
import 'fake_credential_backends.dart';

/// NeoSync answers an upload it refuses (the cloud copy is newer, or another
/// device uploaded at the same moment) with 200 and the metadata of the copy
/// it kept. The app recorded that as synced with its own hash, so the newer
/// cloud copy was never downloaded and the next upload from this device could
/// replace it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const local = 'LOCAL SAVE';
  final localHash = md5.convert(utf8.encode(local)).toString();
  const otherHash = 'e4d909c290d0fb1ca068ffaddf22cbd0';

  group('uploadKeptOtherCopy', () {
    test('uses result when the server sends it', () {
      expect(
        uploadKeptOtherCopy({
          'result': 'skipped_remote_newer',
          'metadata': {'file_hash': otherHash},
        }, localHash),
        isTrue,
      );
      for (final result in ['written', 'unchanged']) {
        expect(
          uploadKeptOtherCopy({
            'result': result,
            'metadata': {'file_hash': localHash},
          }, localHash),
          isFalse,
          reason: result,
        );
      }
    });

    test('falls back to the hash of the kept copy on older servers', () {
      expect(
        uploadKeptOtherCopy({
          'metadata': {'file_hash': otherHash},
        }, localHash),
        isTrue,
      );
      expect(
        uploadKeptOtherCopy({
          'metadata': {'file_hash': localHash.toUpperCase()},
        }, localHash),
        isFalse,
      );
    });

    test('treats an answer without a hash as before', () {
      expect(uploadKeptOtherCopy({'metadata': {}}, localHash), isFalse);
      expect(uploadKeptOtherCopy({'success': true}, localHash), isFalse);
      expect(uploadKeptOtherCopy('not a map', localHash), isFalse);
    });
  });

  group('syncFile', () {
    final helper = DatabaseTestHelper();
    late Directory dir;
    late File file;

    setUp(() async {
      final db = await helper.setUp();
      await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
      CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
      await CredentialStore.write('auth_token', 'stored-jwt');
      dir = await Directory.systemTemp.createTemp('neosync_kept_other_');
      file = File('${dir.path}/Game.srm');
      await file.writeAsString(local);
    });

    tearDown(() async {
      CredentialStore.debugReset();
      await helper.tearDown();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    /// A server whose check asks for an upload and whose upload answers
    /// [upload] with 200.
    NeoSyncService service(Map<String, Object?> upload) {
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/api/v2/files/check':
            return http.Response(
              jsonEncode({
                'exists': true,
                'needs_sync': true,
                'remote_newer': false,
              }),
              200,
            );
          case '/api/v2/upload':
            return http.Response(jsonEncode(upload), 200);
        }
        return http.Response('not found', 404);
      });
      final s = NeoSyncService(client: client);
      addTearDown(s.dispose);
      return s;
    }

    Future<Map<String, dynamic>?> recorded() =>
        SyncRepository.getSyncState('neosync', file.path);

    for (final entry in {
      'a server that reports result': {
        'result': 'skipped_remote_newer',
        'metadata': {'id': 'save-1', 'file_hash': otherHash},
      },
      'a server without result': {
        'metadata': {'id': 'save-1', 'file_hash': otherHash},
      },
    }.entries) {
      test(
        'a refused upload is not recorded as synced, on ${entry.key}',
        () async {
          final result = await service(entry.value).syncFile(file, 'Game');

          expect(result['success'], isFalse);
          expect(result['remoteNewer'], isTrue);
          expect(await recorded(), isNull);
          expect(await file.readAsString(), local);
        },
      );
    }

    test('an upload the server kept is recorded with its hash', () async {
      final result = await service({
        'result': 'written',
        'metadata': {'id': 'save-1', 'file_hash': localHash},
      }).syncFile(file, 'Game');

      expect(result['success'], isTrue);
      expect((await recorded())?['file_hash'], localHash);
    });
  });
}

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/sync/retroarch_state_signature.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';

// The sync record of a cloud save state this device looked at and left
// alone, as another core wrote it (NEO-284).

Uint8List _fixture(String name) =>
    File('test/fixtures/$name').readAsBytesSync();

void main() {
  final helper = DatabaseTestHelper();
  late Directory dir;

  setUp(() async {
    await helper.setUp();
    dir = await Directory.systemTemp.createTemp('neosync_seen_record_');
  });

  tearDown(() async {
    await helper.tearDown();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  group('SyncRepository.recordCloudVersionSeen', () {
    test('a record kept only under the normalised path gets the seen hash, '
        'and no blank record is added under the path given', () async {
      // Relative, so its key differs from the normalised path's: NeoSync's
      // spellings of one absolute path share one record since NEO-320.
      final listed = p.join(
        p.relative(dir.path),
        'x',
        '..',
        'states',
        'Game.state',
      );
      final normalised = p.normalize(p.absolute(listed));
      await SyncRepository.saveSyncState(
        'neosync',
        normalised,
        1000,
        2000,
        682,
        fileHash: 'synced-hash',
        remoteRevision: 5,
      );

      await SyncRepository.recordCloudVersionSeen(
        'neosync',
        listed,
        'cloud-hash',
        localToken: '464353ff',
      );

      expect(await SyncRepository.getSyncState('neosync', listed), isNull);
      final record = await SyncRepository.getSyncState('neosync', normalised);
      expect(record?['seen_cloud_hash'], 'cloud-hash');
      expect(record?['seen_local_token'], '464353ff');
      expect(record?['local_modified_at'], 1000);
      expect(record?['file_hash'], 'synced-hash');
      expect(record?['remote_revision'], 5);
    });

    test('never moves the cloud time seen back', () async {
      final path = p.join(dir.path, 'Game.state');
      await SyncRepository.saveSyncState(
        'neosync',
        path,
        1000,
        200,
        682,
        fileHash: 'synced-hash',
      );

      await SyncRepository.recordCloudVersionSeen(
        'neosync',
        path,
        'cloud-hash',
        localToken: '464353ff',
        cloudUpdatedAt: 100,
      );

      final record = await SyncRepository.getSyncState('neosync', path);
      expect(record?['cloud_updated_at'], 200);
    });
  });

  group('seenCloudHashFor', () {
    test('a record with a seen hash but no token has no opinion', () {
      final fceumm = _fixture('fceumm_sample.state');
      expect(
        seenCloudHashFor({
          'seen_cloud_hash': 'cloud-hash',
          'seen_local_token': null,
        }, fceumm),
        isNull,
      );
    });

    test('the token is the whole of the core\'s magic', () {
      // Mesen's includes the version of its state format.
      expect(
        RetroArchStateSignature.token(_fixture('mesen_sample.state')),
        '4d535409',
      );
      expect(
        RetroArchStateSignature.token(_fixture('fceumm_sample.state')),
        '464353ff',
      );
    });
  });
}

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
import 'package:neostation/sync/engine/save_identity.dart';

import 'database_test_helper.dart';
import 'fake_credential_backends.dart';

/// What `syncFile` puts on the wire for each branch of its upload, request by
/// request: method, path, headers (the token as a placeholder), the form
/// fields in the order they are sent, the file part and its bytes.
///
/// It pins the upload's behaviour so the upload can be moved out of
/// `syncFile` without changing it: the same requests, in the same order,
/// with the same fields, before and after.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String md5Of(String s) => md5.convert(utf8.encode(s)).toString();

  final helper = DatabaseTestHelper();
  late Directory dir;
  late File file;
  const local = 'LOCAL SAVE';
  final localHash = md5Of(local);
  const cloud = 'CLOUD COPY!';
  final cloudHash = md5Of(cloud);
  const modifiedAt = 1700000000000;
  const cloudId = '0f6c1a5e-8f0b-4b8e-9d55-3c2b1a0e7d11';
  const signedUrl = 'https://r2.test/blob/cloud?X-Amz-Signature=abc';
  const placeholders = {'stored-jwt': '<token>', 'other-jwt': '<token-2>'};

  setUp(() async {
    final db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
    await CredentialStore.write('auth_token', 'stored-jwt');
    dir = await Directory.systemTemp.createTemp('neosync_upload_parity_');
    file = File('${dir.path}/Game.srm');
    await file.writeAsString(local);
    await file.setLastModified(DateTime.fromMillisecondsSinceEpoch(modifiedAt));
  });

  tearDown(() async {
    CredentialStore.debugReset();
    await helper.tearDown();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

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

  /// A NeoSync server that answers each kind of request by its number
  /// (from 0), and keeps every request it got in [sent], as data.
  ({NeoSyncService service, List<Map<String, Object?>> sent}) server({
    (int, Object?) Function(int n, Map<String, dynamic> body)? check,
    (int, Object?) Function(int n)? upload,
    (int, Object?) Function(int n)? download,
    (int, Object?) Function(int n)? register,
    Future<void> Function(String kind, int n)? after,
  }) {
    final sent = <Map<String, Object?>>[];
    final counts = <String, int>{};
    http.StreamedResponse respond((int, Object?) answer) =>
        http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(answer.$2))),
          answer.$1,
        );
    final client = MockClient.streaming((request, body) async {
      final bytes = await body.toBytes();
      final seen = <String, Object?>{
        'method': request.method,
        'path': request.url.path,
        if (request.url.query.isNotEmpty) 'query': request.url.query,
        'headers': _headers(request.headers, placeholders),
      };
      if (request is http.MultipartRequest) {
        seen.addAll(_multipart(request.headers['content-type']!, bytes));
      } else if (bytes.isNotEmpty) {
        seen['json'] = jsonDecode(utf8.decode(bytes));
      }
      sent.add(seen);
      String kind = switch (request.url.path) {
        '/api/v2/devices' => 'register',
        '/api/v2/files/check' => 'check',
        '/api/v2/upload' => 'upload',
        '/api/v2/download' => 'download',
        '/blob/cloud' => 'signed',
        _ => 'other',
      };
      final n = counts[kind] = (counts[kind] ?? -1) + 1;
      final http.StreamedResponse response = switch (kind) {
        'register' => respond(
          register?.call(n) ?? (201, {'device_id': 'device-${n + 1}'}),
        ),
        'check' => respond(check!(n, seen['json'] as Map<String, dynamic>)),
        'upload' => respond(upload!(n)),
        'download' => respond(
          download?.call(n) ?? (200, {'download_url': signedUrl}),
        ),
        'signed' => http.StreamedResponse(
          Stream.value(utf8.encode(cloud)),
          200,
        ),
        _ => respond((404, {'error': 'not found'})),
      };
      await after?.call(kind, n);
      return response;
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
    return (service: s, sent: sent);
  }

  Future<Map<String, dynamic>> sync(
    NeoSyncService service, {
    Future<SaveIdentity?> Function()? identity,
    String type = 'save',
  }) => service.syncFile(
    file,
    'Game',
    customFilename: 'snes/Game.srm',
    systemId: 'snes',
    emulatorId: 'retroarch.snes9x',
    gameHash: 'abc123',
    isState: false,
    scope: 'game',
    type: type,
    identity: identity,
  );

  // ── What each request looks like ────────────────────────────────────────

  Map<String, Object?> registered() => {
    'method': 'POST',
    'path': '/api/v2/devices',
    'headers': {
      'authorization': 'Bearer <token>',
      'content-type': 'application/json',
    },
    'json': {'name': 'Test deck', 'platform': 'linux', 'app_version': '1.0.0'},
  };

  Map<String, Object?> checked(Map<String, Object?> json) => {
    'method': 'POST',
    'path': '/api/v2/files/check',
    'headers': {
      'authorization': 'Bearer <token>',
      'content-type': 'application/json',
      'x-device-id': 'device-1',
    },
    'json': json,
  };

  Map<String, Object?> firstCheck(Map<String, Object?> base) => checked({
    'filename': 'snes/Game.srm',
    'hash': localHash,
    'size': local.length,
    ...base,
    'type': 'save',
    'local_modified_at_timestamp': modifiedAt,
  });

  // The check after a stale refusal: from base 0, with no file time.
  Map<String, Object?> recheck() => checked({
    'filename': 'snes/Game.srm',
    'hash': localHash,
    'size': local.length,
    'base_revision': 0,
    'type': 'save',
  });

  List<List<String>> fieldsWith(List<List<String>> base) => [
    ['file_path', 'snes/Game.srm'],
    ['type', 'save'],
    ['game_name', 'Game'],
    ['file_hash', localHash],
    ['file_size', '${local.length}'],
    ['file_modified_at_timestamp', '$modifiedAt'],
    ['system_id', 'snes'],
    ['emulator_id', 'retroarch.snes9x'],
    ['game_hash', 'abc123'],
    ['is_state', 'false'],
    ['scope', 'game'],
    ...base,
  ];

  Map<String, Object?> uploaded(
    List<List<String>> base, {
    String token = '<token>',
    String device = 'device-1',
  }) => {
    'method': 'POST',
    'path': '/api/v2/upload',
    'headers': {
      'authorization': 'Bearer $token',
      'content-type': 'multipart/form-data; boundary=<boundary>',
      'x-device-id': device,
    },
    'fields': fieldsWith(base),
    'file': {
      'name': 'file',
      'filename': 'snes/Game.srm',
      'content-type': 'application/octet-stream',
      'bytes': local,
    },
  };

  List<Map<String, Object?>> keptCloudCopy() => [
    {
      'method': 'POST',
      'path': '/api/v2/download',
      'headers': {
        'authorization': 'Bearer <token>',
        'content-type': 'application/json',
        'x-device-id': 'device-1',
      },
      'json': {'file_id': cloudId},
    },
    {
      'method': 'GET',
      'path': '/blob/cloud',
      'query': 'X-Amz-Signature=abc',
      'headers': <String, String>{},
    },
  ];

  // ── Answers ─────────────────────────────────────────────────────────────

  (int, Object?) verdict(String verdict, {int? revision}) => (
    200,
    {
      'exists': revision != null,
      'needs_sync': true,
      'remote_newer': false,
      'verdict': verdict,
      'revision': ?revision,
    },
  );

  Map<String, Object?> row({int revision = 6}) => {
    'id': cloudId,
    'file_path': 'snes/Game.srm',
    'file_hash': cloudHash,
    'file_size': cloud.length,
    'file_modified_at_timestamp': 1600000000000,
    'revision': revision,
  };

  (int, Object?) latest({int revision = 6}) => (
    200,
    {
      'exists': true,
      'needs_sync': true,
      'remote_newer': false,
      'verdict': 'conflict',
      'revision': revision,
      'content_md5': cloudHash,
      'metadata': row(revision: revision),
    },
  );

  (int, Object?) written(int revision) => (
    200,
    {
      'upload_url': '',
      'file_id': cloudId,
      'result': 'written',
      'revision': revision,
      'content_md5': localHash,
      'metadata': {...row(revision: revision), 'file_hash': localHash},
    },
  );

  const missing = (
    409,
    {'error': 'conflict', 'reason': 'missing', 'current': null},
  );
  final stale = (
    409,
    {
      'error': 'conflict',
      'reason': 'stale',
      'current': {
        'file_id': cloudId,
        'revision': 6,
        'content_md5': cloudHash,
        'file_size': cloud.length,
        'content_updated_at': '2026-12-09T10:00:00.1234Z',
      },
    },
  );

  // ── The branches ────────────────────────────────────────────────────────

  test('first send of a save never synced, written at a revision', () async {
    final s = server(
      check: (_, _) => verdict('upload'),
      upload: (_) => written(1),
    );

    final result = await sync(s.service);

    expect(result['success'], isTrue);
    expect(result.containsKey('keptCloudPath'), isFalse);
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 0}),
      uploaded([
        ['base_revision', '0'],
      ]),
    ]);
    final r = await SyncRepository.getSyncState('neosync', file.path);
    expect(r?['remote_revision'], 1);
    expect(r?['file_hash'], localHash);
  });

  test('a server without revisions: no base, written without one', () async {
    final s = server(
      check: (_, _) =>
          (200, {'exists': false, 'needs_sync': true, 'remote_newer': false}),
      upload: (_) => (200, {'message': 'ok'}),
    );

    final result = await sync(s.service);

    expect(result['success'], isTrue);
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 0}),
      uploaded([]),
    ]);
    final r = await SyncRepository.getSyncState('neosync', file.path);
    expect(r?['remote_revision'], isNull);
    expect(r?['file_hash'], localHash);
  });

  test('a known revision is the base; a hash is not sent beside it', () async {
    await record(hash: md5Of('base'), revision: 4);
    final s = server(
      check: (_, _) => verdict('upload', revision: 4),
      upload: (_) => written(5),
    );

    expect((await sync(s.service))['success'], isTrue);

    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 4, 'base_hash': md5Of('base')}),
      uploaded([
        ['base_revision', '4'],
      ]),
    ]);
  });

  test('a record from before revisions sends its hash as the base', () async {
    await record(hash: md5Of('base'));
    final s = server(
      check: (_, _) => verdict('upload', revision: 3),
      upload: (_) => written(4),
    );

    expect((await sync(s.service))['success'], isTrue);

    expect(s.sent, [
      registered(),
      firstCheck({'base_hash': md5Of('base')}),
      uploaded([
        ['base_hash', md5Of('base')],
      ]),
    ]);
  });

  test('409 missing: sent again from revision 0', () async {
    await record(hash: md5Of('base'), revision: 4);
    final s = server(
      check: (_, _) => verdict('upload', revision: 4),
      upload: (n) => n == 0 ? missing : written(1),
    );

    final result = await sync(s.service);

    expect(result['success'], isTrue);
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 4, 'base_hash': md5Of('base')}),
      uploaded([
        ['base_revision', '4'],
      ]),
      uploaded([
        ['base_revision', '0'],
      ]),
    ]);
  });

  test('409 stale: checked again, the cloud copy kept, sent again over the '
      'current revision', () async {
    await record(hash: md5Of('base'), revision: 4);
    final s = server(
      check: (n, _) => n == 0 ? verdict('upload', revision: 4) : latest(),
      upload: (n) => n == 0 ? stale : written(7),
    );

    final result = await sync(s.service);

    expect(result['success'], isTrue);
    final kept = result['keptCloudPath'] as String;
    expect(await File(kept).readAsString(), cloud);
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 4, 'base_hash': md5Of('base')}),
      uploaded([
        ['base_revision', '4'],
      ]),
      recheck(),
      ...keptCloudCopy(),
      uploaded([
        ['base_revision', '6'],
      ]),
    ]);
  });

  test(
    '409 stale from a hash base: the hash is dropped on the resend',
    () async {
      await record(hash: md5Of('base'));
      final s = server(
        check: (n, _) => n == 0 ? verdict('upload', revision: 3) : latest(),
        upload: (n) => n == 0 ? stale : written(7),
      );

      expect((await sync(s.service))['success'], isTrue);

      expect(s.sent, [
        registered(),
        firstCheck({'base_hash': md5Of('base')}),
        uploaded([
          ['base_hash', md5Of('base')],
        ]),
        recheck(),
        ...keptCloudCopy(),
        uploaded([
          ['base_revision', '6'],
        ]),
      ]);
    },
  );

  test(
    '409 missing from a hash base: the hash is dropped on the resend',
    () async {
      await record(hash: md5Of('base'));
      final s = server(
        check: (_, _) => verdict('upload', revision: 3),
        upload: (n) => n == 0 ? missing : written(1),
      );

      expect((await sync(s.service))['success'], isTrue);

      expect(s.sent, [
        registered(),
        firstCheck({'base_hash': md5Of('base')}),
        uploaded([
          ['base_hash', md5Of('base')],
        ]),
        uploaded([
          ['base_revision', '0'],
        ]),
      ]);
    },
  );

  // NEO-388: which save it is, for the server to keep with the row.
  group('the save\'s identity', () {
    final identity = GameSaveIdentity(
      GameKey.stem('sfc', 'Game (USA)'),
      SaveKind.save,
      '.srm',
    );
    const fields = [
      ['identity_system', 'snes'],
      ['identity_game', 'game (usa)'],
      ['identity_kind', 'save'],
      ['identity_suffix', '.srm'],
    ];
    var asked = 0;
    Future<SaveIdentity?> tell() async {
      asked++;
      return identity;
    }

    setUp(() => asked = 0);

    test('goes after today\'s fields, which stay as they are', () async {
      final s = server(
        check: (_, _) => verdict('upload'),
        upload: (_) => written(1),
      );

      final result = await sync(s.service, identity: tell);

      expect(result['success'], isTrue);
      expect(
        s.sent.last,
        uploaded([
          ...fields,
          ['base_revision', '0'],
        ]),
      );
    });

    test('goes again with an upload sent again', () async {
      final s = server(
        check: (_, _) => verdict('upload', revision: 4),
        upload: (n) => n == 0 ? missing : written(1),
      );
      await record(hash: cloudHash, revision: 4);

      await sync(s.service, identity: tell);

      final uploads = s.sent.where((r) => r['path'] == '/api/v2/upload');
      expect(uploads, hasLength(2));
      for (final upload in uploads) {
        expect(upload['fields'], containsAllInOrder(fields));
      }
      expect(asked, 1);
    });

    test('is not asked for a save that isn\'t sent', () async {
      final s = server(
        check: (_, _) => (
          200,
          {
            'exists': true,
            'needs_sync': false,
            'remote_newer': false,
            'verdict': 'up_to_date',
            'revision': 4,
            'content_md5': localHash,
            'metadata': row(revision: 4),
          },
        ),
      );

      final result = await sync(s.service, identity: tell);

      expect(result['skipped'], isTrue);
      expect(asked, 0);
    });

    test('a save that can\'t be told goes without, as does one whose '
        'identity failed', () async {
      for (final tell in <Future<SaveIdentity?> Function()>[
        () async => null,
        () async => throw StateError('no library'),
        () => throw StateError('no library'),
      ]) {
        await helper.tearDown();
        final db = await helper.setUp();
        await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
        final s = server(
          check: (_, _) => verdict('upload'),
          upload: (_) => written(1),
        );

        final result = await sync(s.service, identity: tell);

        expect(result['success'], isTrue);
        expect(
          s.sent.last['fields'],
          fieldsWith([
            ['base_revision', '0'],
          ]),
        );
      }
    });

    for (final type in ['shared', 'custom']) {
      test('a $type file goes without: NeoSync keeps it by path', () async {
        final s = server(
          check: (_, _) => verdict('upload'),
          upload: (_) => written(1),
        );

        await sync(s.service, identity: tell, type: type);

        expect(asked, 0);
        final sent = s.sent.last['fields']! as List<List<String>>;
        expect(sent, contains(equals(['type', type])));
        expect(sent.where((f) => f.first.startsWith('identity_')), isEmpty);
      });
    }
  });

  test('a second 409 is a failure, with the cloud copy kept', () async {
    await record(hash: md5Of('base'), revision: 4);
    final s = server(
      check: (n, _) => n == 0 ? verdict('upload', revision: 4) : latest(),
      upload: (_) => stale,
    );

    final result = await sync(s.service);

    expect(result['success'], isFalse);
    expect(
      result['message'],
      'NeoSync changed again during the upload; it will be sent on the next '
      'sync',
    );
    expect(await File(result['keptCloudPath'] as String).readAsString(), cloud);
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 4, 'base_hash': md5Of('base')}),
      uploaded([
        ['base_revision', '4'],
      ]),
      recheck(),
      ...keptCloudCopy(),
      uploaded([
        ['base_revision', '6'],
      ]),
    ]);
    expect(s.service.lastError, result['message']);
  });

  test('a second 409 after missing is a failure too', () async {
    await record(hash: md5Of('base'), revision: 4);
    final s = server(
      check: (_, _) => verdict('upload', revision: 4),
      upload: (_) => missing,
    );

    final result = await sync(s.service);

    expect(result['success'], isFalse);
    expect(result.containsKey('keptCloudPath'), isFalse);
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 4, 'base_hash': md5Of('base')}),
      uploaded([
        ['base_revision', '4'],
      ]),
      uploaded([
        ['base_revision', '0'],
      ]),
    ]);
  });

  test('409 stale with an unreadable re-check: a failure, nothing sent '
      'again', () async {
    await record(hash: md5Of('base'), revision: 4);
    final s = server(
      check: (n, _) =>
          n == 0 ? verdict('upload', revision: 4) : (500, {'error': 'boom'}),
      upload: (_) => stale,
    );

    final result = await sync(s.service);

    expect(result, {
      'success': false,
      'message':
          'NeoSync refused the upload and its cloud copy could not be read',
    });
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 4, 'base_hash': md5Of('base')}),
      uploaded([
        ['base_revision', '4'],
      ]),
      recheck(),
    ]);
  });

  test('409 stale when the cloud copy cannot be kept: a failure, nothing '
      'sent again', () async {
    await record(hash: md5Of('base'), revision: 4);
    final s = server(
      check: (n, _) => n == 0 ? verdict('upload', revision: 4) : latest(),
      upload: (_) => stale,
      download: (_) => (500, {'error': 'boom'}),
    );

    final result = await sync(s.service);

    expect(result, {
      'success': false,
      'message': "Not uploaded: the other device's copy could not be kept",
    });
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 4, 'base_hash': md5Of('base')}),
      uploaded([
        ['base_revision', '4'],
      ]),
      recheck(),
      keptCloudCopy().first,
    ]);
  });

  test('403 unknown_device: registers again and sends once more with the '
      'new id', () async {
    final s = server(
      check: (_, _) => verdict('upload'),
      upload: (n) => n == 0 ? (403, {'error': 'unknown_device'}) : written(1),
    );

    expect((await sync(s.service))['success'], isTrue);

    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 0}),
      uploaded([
        ['base_revision', '0'],
      ]),
      registered(),
      uploaded([
        ['base_revision', '0'],
      ], device: 'device-2'),
    ]);
  });

  test('403 unknown_device twice: sent again only once', () async {
    final s = server(
      check: (_, _) => verdict('upload'),
      upload: (n) => n < 2 ? (403, {'error': 'unknown_device'}) : written(1),
    );

    final result = await sync(s.service);

    expect(result, {'success': false, 'message': 'unknown_device'});
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 0}),
      uploaded([
        ['base_revision', '0'],
      ]),
      registered(),
      uploaded([
        ['base_revision', '0'],
      ], device: 'device-2'),
    ]);
  });

  test('422: the upload arrived damaged, a failure', () async {
    final s = server(
      check: (_, _) => verdict('upload'),
      upload: (_) => (
        422,
        {
          'error': 'hash_mismatch',
          'reason': 'hash_mismatch',
          'content_md5': md5Of('garbled'),
        },
      ),
    );

    final result = await sync(s.service);

    expect(result, {
      'success': false,
      'message':
          'The upload reached NeoSync damaged; it will be sent again on the '
          'next sync',
    });
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 0}),
      uploaded([
        ['base_revision', '0'],
      ]),
    ]);
    expect(await SyncRepository.getSyncState('neosync', file.path), isNull);
  });

  test('a full account: the server\'s message, a failure', () async {
    final s = server(
      check: (_, _) => verdict('upload'),
      upload: (_) => (413, {'error': 'Storage quota exceeded'}),
    );

    final result = await sync(s.service);

    expect(result, {'success': false, 'message': 'Storage quota exceeded'});
    expect(s.sent.last, {
      ...uploaded([
        ['base_revision', '0'],
      ]),
    });
    expect(s.sent, hasLength(3));
  });

  test(
    '200 skipped_remote_newer: the cloud kept its copy, a failure',
    () async {
      final s = server(
        check: (_, _) => verdict('upload'),
        upload: (_) =>
            (200, {'result': 'skipped_remote_newer', 'metadata': row()}),
      );

      final result = await sync(s.service);

      expect(result, {
        'success': false,
        'remoteNewer': true,
        'message': 'NeoSync kept a newer cloud copy of this file',
      });
      expect(s.sent, hasLength(3));
    },
  );

  test('no token at upload time: nothing is uploaded', () async {
    final s = server(
      check: (_, _) => verdict('upload'),
      upload: (_) => written(1),
      after: (kind, _) async {
        if (kind == 'check') await CredentialStore.delete('auth_token');
      },
    );

    final result = await sync(s.service);

    expect(result, {
      'success': false,
      'message': 'Network error: Exception: Not authenticated',
    });
    expect(s.sent, [
      registered(),
      firstCheck({'base_revision': 0}),
    ]);
  });

  test('the token is read once: a resend carries the one the first send '
      'did', () async {
    await record(hash: md5Of('base'), revision: 4);
    final s = server(
      check: (_, _) => verdict('upload', revision: 4),
      upload: (n) => n == 0 ? missing : written(1),
      after: (kind, n) async {
        if (kind == 'upload' && n == 0) {
          await CredentialStore.write('auth_token', 'other-jwt');
        }
      },
    );

    expect((await sync(s.service))['success'], isTrue);

    expect(s.sent.sublist(2), [
      uploaded([
        ['base_revision', '4'],
      ]),
      uploaded([
        ['base_revision', '0'],
      ]),
    ]);
  });
}

/// [headers] with lower-case names, the token replaced by its placeholder
/// and the multipart boundary by `<boundary>`.
Map<String, String> _headers(
  Map<String, String> headers,
  Map<String, String> placeholders,
) {
  final out = <String, String>{};
  for (final MapEntry(:key, :value) in headers.entries) {
    var v = value;
    final name = key.toLowerCase();
    if (name == 'authorization') {
      final token = v.replaceFirst('Bearer ', '');
      v = 'Bearer ${placeholders[token] ?? '<unknown token>'}';
    }
    if (name == 'content-type') {
      v = v.replaceFirst(RegExp(r'boundary=.*$'), 'boundary=<boundary>');
    }
    out[name] = v;
  }
  return out;
}

/// The form fields, in the order sent, and the file part of a multipart
/// body.
Map<String, Object?> _multipart(String contentType, List<int> body) {
  final boundary = RegExp(r'boundary=(.*)$').firstMatch(contentType)!.group(1)!;
  final text = latin1.decode(body);
  final fields = <List<String>>[];
  Map<String, Object?>? file;
  for (final part in text.split('--$boundary')) {
    if (!part.startsWith('\r\n')) continue; // before the first, after the last
    final headerEnd = part.indexOf('\r\n\r\n');
    final head = part.substring(2, headerEnd);
    final content = part.substring(headerEnd + 4, part.length - 2);
    final name = RegExp(r'name="([^"]*)"').firstMatch(head)!.group(1)!;
    final filename = RegExp(r'filename="([^"]*)"').firstMatch(head)?.group(1);
    if (filename == null) {
      fields.add([name, utf8.decode(latin1.encode(content))]);
    } else {
      file = {
        'name': name,
        'filename': filename,
        'content-type': RegExp(
          r'content-type: (.*)',
          caseSensitive: false,
        ).firstMatch(head)?.group(1),
        'bytes': utf8.decode(latin1.encode(content)),
      };
    }
  }
  return {'fields': fields, 'file': file};
}

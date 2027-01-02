import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/neosync/neosync_device_info.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../fake_credential_backends.dart';

/// One row a [FakeNeoSyncServer] holds.
class FakeNeoSyncRow {
  FakeNeoSyncRow({
    required this.id,
    required this.place,
    required this.filePath,
    required this.bytes,
    required this.createdAt,
    required this.contentUpdatedAt,
    this.gameName = '',
    this.gameHash = '',
    this.legacy = false,
  }) : updatedAt = contentUpdatedAt,
       modifiedAt = contentUpdatedAt.millisecondsSinceEpoch;

  final String id;
  final NeoSyncPlaceRef place;
  final String filePath;
  List<int> bytes;
  int revision = 1;
  final DateTime createdAt;
  DateTime updatedAt;
  DateTime contentUpdatedAt;
  int modifiedAt;
  String gameName;
  String gameHash;

  /// The identity fields the last upload that had any sent.
  Map<String, String> identity = const {};

  /// Written before revisions: listed without `content_md5`, which a write
  /// then adds.
  bool legacy;

  /// What a download's signed address serves instead of [bytes], when set.
  List<int>? servedBytes;

  /// The body a download's signed address streams, chunk by chunk, instead
  /// of [bytes] or [servedBytes], when set: one a test can watch being read.
  Stream<List<int>> Function()? servedStream;

  String get md5Hex => md5.convert(bytes).toString();

  /// The row as the live server lists it.
  Map<String, Object?> toJson() => {
    'id': id,
    'user_id': FakeNeoSyncServer.userId,
    'file_path': filePath,
    'original_name': filePath,
    'game_name': gameName,
    'mime_type': 'application/octet-stream',
    'emulator': place.emulator ?? '',
    'system_name': place.system,
    'type': place.scope,
    'status': 'uploaded',
    'file_size': bytes.length,
    'file_hash': md5Hex,
    'game_hash': gameHash,
    'file_modified_at_timestamp': modifiedAt,
    'revision': revision,
    'created_at': _iso(createdAt),
    'updated_at': _iso(updatedAt),
    'content_updated_at': _iso(contentUpdatedAt),
    if (!legacy) 'content_md5': md5Hex,
  };
}

/// ISO-8601 with `Z` and six fractional digits, as the live server writes.
String _iso(DateTime at) {
  final s = at.toUtc().toIso8601String();
  // Dart leaves out the microseconds when there are none.
  return s.contains(RegExp(r'\.\d{6}Z$')) ? s : s.replaceFirst('Z', '000Z');
}

/// A failure a [FakeNeoSyncServer] gives instead of an answer.
class FakeNeoSyncFault {
  /// The connection fails: no answer at all.
  const FakeNeoSyncFault.network() : status = null, body = null;

  /// An answer with [status] and [body].
  const FakeNeoSyncFault.answer(this.status, this.body);

  final int? status;
  final Object? body;
}

/// An in-memory NeoSync server with the live API's answers, shared by
/// several real [NeoSyncService]s, one per simulated device, each on a
/// `MockClient` of its own.
///
/// It answers as the live server did when checked:
///
/// * `GET /api/v2/files` lists every row (newest first), with `total`, and
///   filters `system`, `emulator` and `state` exactly.
/// * `POST /api/v2/upload` checks `base_revision` as it writes: 409 `stale`
///   with the current row's facts when it moved on (or, from 0, exists),
///   409 `missing` when it is gone, 422 when the bytes don't match
///   `file_hash`, and 200 `written` (or `unchanged`) with the row.
/// * The identity fields of an upload are kept with its row, whatever the
///   answer's `result`; an upload without any leaves the row's. The listing
///   doesn't show them. (From the API's contract: not checked live.)
/// * `POST /api/v2/download` names a signed address, the row, its revision
///   and `content_md5` (none for a row from before revisions).
/// * `DELETE /api/v2/files/<id>` deletes with no base.
/// * A download or delete of a row that is gone answers 400.
///
/// [CredentialStore] is global, so every device shares one token (one
/// account) and, once the first has registered, one device id. Tests must
/// run under `TestWidgetsFlutterBinding`, which the service needs.
class FakeNeoSyncServer {
  FakeNeoSyncServer();

  static const String token = 'jwt-fake-neosync';
  static const String userId = '7a1c2d3e-0000-4000-8000-00000000aaaa';

  /// The rows, in the order they were created.
  final Map<String, FakeNeoSyncRow> rows = {};

  /// Runs once, inside the next upload or delete, before the server looks
  /// at what it holds: another device acting in the race window.
  void Function()? beforeNextWrite;

  /// Runs once, after the next download is named and before its bytes are
  /// fetched.
  void Function()? afterNextDownloadNamed;

  /// When set, changes the next listing's answer before it is sent.
  Object? Function(Map<String, Object?> envelope)? rewriteNextListing;

  /// When set, changes the next upload's answer before it is sent.
  Object? Function(Map<String, Object?> answer)? rewriteNextUpload;

  /// Whether the account is full: every upload is refused.
  bool quotaFull = false;

  /// Every request, as `METHOD path`.
  final List<String> requests = [];

  /// The fields of every upload, in the order they were sent.
  final List<List<(String, String)>> uploads = [];

  /// The query of every listing.
  final List<Map<String, String>> listings = [];

  /// When set, changes the next download's answer before it is sent.
  Object? Function(Map<String, Object?> answer)? rewriteNextDownload;

  final Map<String, List<FakeNeoSyncFault>> _faults = {};
  DateTime _clock = DateTime.utc(2026, 12, 9, 10);
  int _nextId = 0;

  DateTime _tick() =>
      _clock = _clock.add(const Duration(seconds: 1, microseconds: 1234));

  /// Makes the next request of [endpoint] (`list`, `upload`, `download`,
  /// `blob` or `delete`) fail with [fault].
  void failNext(String endpoint, FakeNeoSyncFault fault) =>
      (_faults[endpoint] ??= []).add(fault);

  /// Puts the global credential store in a known state: the account's token
  /// stored, nothing else. Call from a test or its `setUp`.
  static void signIn() {
    SharedPreferences.setMockInitialValues({});
    CredentialStore.debugUseBackends(
      secure: MemoryBackend()..values['auth_token'] = token,
      file: null,
    );
  }

  /// A real [NeoSyncService] for one device, talking to this server.
  NeoSyncService serviceFor(String device) => NeoSyncService(
    client: MockClient.streaming(
      (request, body) => _answer(device, request, body),
    ),
    describeDevice: () async => NeoSyncDeviceDescription(
      name: 'Device $device',
      platform: 'linux',
      appVersion: '1.0.0',
    ),
  );

  /// Creates a row at [place], as another client would.
  FakeNeoSyncRow seed(
    NeoSyncPlaceRef place,
    String filePath,
    List<int> bytes, {
    bool legacy = false,
    String gameName = 'Game',
  }) {
    final at = _tick();
    final row = FakeNeoSyncRow(
      id: _uuid(++_nextId),
      place: place,
      filePath: filePath,
      bytes: List.of(bytes),
      createdAt: at,
      contentUpdatedAt: at,
      gameName: gameName,
      legacy: legacy,
    );
    rows[row.id] = row;
    return row;
  }

  /// Writes [bytes] over the row [id], as another device would.
  void write(String id, List<int> bytes) => _write(rows[id]!, bytes);

  void _write(FakeNeoSyncRow row, List<int> bytes) {
    final at = _tick();
    row
      ..bytes = List.of(bytes)
      ..servedBytes = null
      ..servedStream = null
      ..revision += 1
      ..updatedAt = at
      ..contentUpdatedAt = at
      ..modifiedAt = at.millisecondsSinceEpoch
      ..legacy = false;
  }

  static String _uuid(int n) =>
      '0f6c1a5e-8f0b-4b8e-9d55-${n.toRadixString(16).padLeft(12, '0')}';

  FakeNeoSyncRow? _atPath(String path) {
    for (final row in rows.values) {
      if (row.filePath == path) return row;
    }
    return null;
  }

  static const _gone = (
    400,
    {'error': 'failed to get file metadata: file not found'},
  );

  Future<http.StreamedResponse> _answer(
    String device,
    http.BaseRequest request,
    http.ByteStream body,
  ) async {
    final bytes = await body.toBytes();
    final path = request.url.path;
    requests.add('${request.method} $path');
    final endpoint = switch ((request.method, path)) {
      ('GET', '/api/v2/files') => 'list',
      ('POST', '/api/v2/upload') => 'upload',
      ('POST', '/api/v2/download') => 'download',
      ('DELETE', _) when path.startsWith('/api/v2/files/') => 'delete',
      ('GET', _) when path.startsWith('/blob/') => 'blob',
      ('POST', '/api/v2/devices') => 'devices',
      _ => 'other',
    };
    final queued = _faults[endpoint];
    if (queued != null && queued.isNotEmpty) {
      final fault = queued.removeAt(0);
      if (fault.status == null) {
        throw http.ClientException('injected', request.url);
      }
      return _json(fault.status!, fault.body);
    }
    if (endpoint == 'blob') {
      final row = rows[path.substring('/blob/'.length)];
      if (row == null) return _json(404, {'error': 'NoSuchKey'});
      return http.StreamedResponse(
        row.servedStream?.call() ?? Stream.value(row.servedBytes ?? row.bytes),
        200,
      );
    }
    if (request.headers['Authorization'] != 'Bearer $token') {
      return _json(401, {'error': 'unauthorized'});
    }
    switch (endpoint) {
      case 'devices':
        return _json(201, {'device_id': 'device-$device'});
      case 'list':
        listings.add(request.url.queryParameters);
        return _list(request.url.queryParameters);
      case 'upload':
        return _upload(request as http.MultipartRequest, bytes);
      case 'download':
        final json = jsonDecode(utf8.decode(bytes)) as Map;
        return _download(json['file_id'] as String);
      case 'delete':
        final hook = beforeNextWrite;
        beforeNextWrite = null;
        hook?.call();
        final id = Uri.decodeComponent(path.substring('/api/v2/files/'.length));
        if (rows.remove(id) == null) return _json(_gone.$1, _gone.$2);
        return _json(200, {'message': 'File deleted successfully'});
    }
    return _json(404, {'error': 'not found'});
  }

  http.StreamedResponse _list(Map<String, String> query) {
    final matching = rows.values.where((row) {
      if (query['system'] case final s? when row.place.system != s) {
        return false;
      }
      if (query['emulator'] case final e?
          when (row.place.emulator ?? '') != e) {
        return false;
      }
      return switch (query['state']) {
        'true' => row.place.scope == 'state',
        'false' => row.place.scope != 'state',
        _ => true,
      };
    }).toList()..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final offset = int.tryParse(query['offset'] ?? '') ?? 0;
    final limit = int.tryParse(query['limit'] ?? '') ?? 0;
    final page = matching.skip(offset);
    final envelope = <String, Object?>{
      'files': <Object?>[
        for (final row in limit > 0 ? page.take(limit) : page) row.toJson(),
      ],
      'total': matching.length,
      'limit': limit,
      'offset': offset,
      'counts': {
        'game_saves': rows.values.where((r) => r.place.scope == 'save').length,
        'states': rows.values.where((r) => r.place.scope == 'state').length,
        'shared': rows.values.where((r) => r.place.scope == 'shared').length,
      },
      'systems': {for (final r in rows.values) r.place.system}.toList(),
      'emulators': {for (final r in rows.values) ?r.place.emulator}.toList(),
      'used_quota': rows.values.fold<int>(0, (n, r) => n + r.bytes.length),
      'total_quota': 1 << 30,
    };
    final rewrite = rewriteNextListing;
    rewriteNextListing = null;
    return _json(200, rewrite == null ? envelope : rewrite(envelope));
  }

  http.StreamedResponse _upload(http.MultipartRequest request, List<int> body) {
    final hook = beforeNextWrite;
    beforeNextWrite = null;
    hook?.call();
    final fields = request.fields;
    uploads.add([for (final e in fields.entries) (e.key, e.value)]);
    final bytes = _filePart(request.headers['content-type']!, body);
    final sentMd5 = md5.convert(bytes).toString();
    if (quotaFull) return _json(413, {'error': 'Storage quota exceeded'});
    if (fields['file_hash'] != sentMd5) {
      return _json(422, {'error': 'hash_mismatch', 'content_md5': sentMd5});
    }
    final path = fields['file_path']!;
    final existing = _atPath(path);
    final base = int.tryParse(fields['base_revision'] ?? '');
    if (base != null) {
      if (existing == null && base != 0) {
        return _json(409, {
          'error': 'conflict',
          'reason': 'missing',
          'current': null,
        });
      }
      if (existing != null && existing.revision != base) {
        return _json(409, {
          'error': 'conflict',
          'reason': 'stale',
          'current': {
            'file_id': existing.id,
            'revision': existing.revision,
            'content_md5': existing.md5Hex,
            'file_size': existing.bytes.length,
            'content_updated_at': _iso(existing.contentUpdatedAt),
            'updated_by_device': {'id': 'device-x', 'name': 'Device X'},
          },
        });
      }
    }
    final String result;
    final FakeNeoSyncRow row;
    if (existing == null) {
      final scope = fields['type']!;
      row = seed(
        NeoSyncPlaceRef(
          scope,
          fields['system_id'] ?? '',
          fields['emulator_id'],
        ),
        path,
        bytes,
        gameName: fields['game_name'] ?? '',
      )..gameHash = fields['game_hash'] ?? '';
      result = 'written';
    } else if (!existing.legacy && existing.md5Hex == sentMd5) {
      row = existing;
      result = 'unchanged';
    } else {
      row = existing;
      _write(row, bytes);
      result = 'written';
    }
    final identity = {
      for (final MapEntry(:key, :value) in fields.entries)
        if (key.startsWith('identity_')) key: value,
    };
    if (identity.isNotEmpty) row.identity = identity;
    final answer = <String, Object?>{
      'upload_url': '',
      'file_id': row.id,
      'expires_at': _iso(_clock.add(const Duration(minutes: 15))),
      'metadata': row.toJson(),
      'result': result,
      'revision': row.revision,
      'content_md5': row.md5Hex,
    };
    final rewrite = rewriteNextUpload;
    rewriteNextUpload = null;
    return _json(200, rewrite == null ? answer : rewrite(answer));
  }

  http.StreamedResponse _download(String id) {
    final row = rows[id];
    if (row == null) return _json(_gone.$1, _gone.$2);
    final named = <String, Object?>{
      'download_url': 'https://r2.test/blob/${row.id}?X-Amz-Signature=s3cr3t',
      'expires_at': _iso(_clock.add(const Duration(minutes: 15))),
      'metadata': row.toJson(),
      'revision': row.revision,
      if (!row.legacy) 'content_md5': row.md5Hex,
    };
    final hook = afterNextDownloadNamed;
    afterNextDownloadNamed = null;
    hook?.call();
    final rewrite = rewriteNextDownload;
    rewriteNextDownload = null;
    return _json(200, rewrite == null ? named : rewrite(named));
  }

  static http.StreamedResponse _json(int status, Object? body) =>
      http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))),
        status,
        headers: {'content-type': 'application/json'},
      );

  /// The bytes of the file part of a multipart [body].
  static List<int> _filePart(String contentType, List<int> body) {
    final boundary = RegExp(r'boundary=(.*)$')
        .firstMatch(contentType)!
        .group(1)!;
    final text = latin1.decode(body);
    for (final part in text.split('--$boundary')) {
      if (!part.startsWith('\r\n')) continue;
      final headerEnd = part.indexOf('\r\n\r\n');
      if (!part.substring(0, headerEnd).contains('filename=')) continue;
      return latin1.encode(part.substring(headerEnd + 4, part.length - 2));
    }
    return const [];
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:neostation/utils/cloud_copy_backup_name.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:neostation/utils/save_changed_here.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/utils/app_config.dart';
import 'package:neostation/utils/bounded_body.dart';
import 'package:flutter/material.dart';
import 'package:crypto/crypto.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/neosync/neosync_device_info.dart';
import 'package:neostation/services/neosync/neosync_http.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/sync/engine/neosync_identity_fields.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/retroarch_state_signature.dart';
import 'package:neostation/utils/log_redaction.dart';

import '../../repositories/sync_repository.dart';

/// Whether an upload answered 200 left the cloud copy unchanged because the
/// server kept another one, so the copy sent is not in the cloud.
///
/// NeoSync answers a refused upload with 200 and the metadata of the copy it
/// kept. Newer servers also say so in `result` (`skipped_remote_newer`);
/// older ones only show it through a `file_hash` different from the one sent.
@visibleForTesting
bool uploadKeptOtherCopy(Object? data, String sentHash) {
  if (data is! Map) return false;
  final result = data['result'];
  if (result is String) return result == 'skipped_remote_newer';
  final metadata = data['metadata'];
  if (metadata is! Map) return false;
  final kept = metadata['file_hash'];
  if (kept is! String || kept.isEmpty) return false;
  return kept.toLowerCase() != sentHash.toLowerCase();
}

/// The base this device sends NeoSync for a save, from its sync record: the
/// revision it last synced ([revision]) or, for a record that predates
/// revisions, only the hash it had then ([hash], the bridge).
///
/// No record means never synced (revision 0). A record without a hash (see
/// [SyncRepository.markChangedOnBothSides]) counts as never synced too, so a
/// cloud copy that differs is a conflict and is kept before it is replaced.
@visibleForTesting
({int? revision, String? hash}) revisionBase(Map<String, dynamic>? record) {
  final hash = record?['file_hash'];
  if (hash is! String || hash.isEmpty) return (revision: 0, hash: null);
  final revision = record?['remote_revision'];
  if (revision is int && revision > 0) return (revision: revision, hash: hash);
  return (revision: null, hash: hash);
}

/// The hash of the cloud version of a save state this device looked at and
/// left alone, as [record] holds it ([SyncRepository.recordCloudVersionSeen]),
/// while [localState], this device's state now, still comes from the core it
/// came from then. Null when there is none, or once this device's state
/// comes from another core (its core was switched here, say): the version
/// left alone may load now, and is considered afresh.
String? seenCloudHashFor(Map<String, dynamic>? record, List<int> localState) {
  final seen = record?['seen_cloud_hash'];
  final token = record?['seen_local_token'];
  if (seen is! String || seen.isEmpty || token is! String) return null;
  return RetroArchStateSignature.token(localState) == token ? seen : null;
}

/// The int in [value], which JSON may give as a number or a string.
int? _asInt(Object? value) => switch (value) {
  int v => v,
  num v => v.toInt(),
  String v => int.tryParse(v),
  _ => null,
};

/// An answer from the NeoSync API as it came: its HTTP status, and its body
/// decoded as JSON (null when the body was not JSON).
@immutable
class NeoSyncAnswer {
  const NeoSyncAnswer(this.statusCode, this.json);

  final int statusCode;
  final Object? json;
}

/// No NeoSync token could be read: signed out, or a store that can't be read
/// now. Nothing was sent.
class NeoSyncNoToken implements Exception {
  const NeoSyncNoToken();

  @override
  String toString() => 'NeoSyncNoToken: no NeoSync token to send';
}

/// Whether [error] is the network failing (no answer, or no whole answer),
/// rather than the server answering.
bool isNeoSyncNetworkError(Object error) =>
    error is TimeoutException ||
    error is SocketException ||
    error is HandshakeException ||
    error is http.ClientException;

/// Service responsible for communicating with the NeoSync cloud synchronization API.
///
/// Handles file uploads, downloads, quota management, and synchronization
/// conflict resolution for game save states and configurations.
class NeoSyncService extends ChangeNotifier {
  NeoSyncService({
    http.Client? client,
    this.requestTimeout = defaultRequestTimeout,
    this.downloadStallTimeout = defaultDownloadStallTimeout,
    this.uploadStallTimeout = defaultUploadStallTimeout,
    this.uploadResponseTimeout = defaultUploadResponseTimeout,
    @visibleForTesting
    Future<NeoSyncDeviceDescription> Function()? describeDevice,
  }) : _client = client ?? neoSyncHttpClient(requestTimeout),
       _ownsClient = client == null,
       _describeDevice = describeDevice ?? NeoSyncDeviceDescription.current;

  static const String _tokenKey = 'auth_token';

  /// See [neoSyncDeviceIdKey].
  static const String deviceIdKey = neoSyncDeviceIdKey;

  /// The header that carries the device id on sync requests.
  static const String deviceHeader = 'X-Device-ID';

  /// How long a failed device registration waits before it is tried again,
  /// so an offline device doesn't add a timed-out request to every call.
  static const Duration deviceRetryDelay = Duration(minutes: 10);

  final Future<NeoSyncDeviceDescription> Function() _describeDevice;
  String? _deviceId;
  bool _deviceLoaded = false;
  Future<String?>? _registering;
  DateTime? _registerRetryAfter;
  final _log = LoggerService.instance;

  /// How long a request to the NeoSync API (listing, quota, delete, checks)
  /// may take. Without a limit, a server that takes the connection and then
  /// says nothing would keep the save list refreshing and a game's sync
  /// running for as long as the socket lived.
  static const Duration defaultRequestTimeout = Duration(seconds: 15);

  /// The limit for each API request (and for connecting, on the default
  /// client); see [defaultRequestTimeout].
  final Duration requestTimeout;

  /// How long a save download waits for the next chunk of the file once its
  /// headers are in (they get [requestTimeout]). There is no limit on the
  /// whole transfer: a large state over a slow link is fine, as long as it
  /// keeps arriving.
  static const Duration defaultDownloadStallTimeout = Duration(seconds: 60);

  /// How long an upload waits for the connection to take the next chunk of
  /// the file, and later for the next chunk of the answer. There is no limit
  /// on the whole transfer: a large state over a slow link is fine, as long
  /// as it keeps moving.
  ///
  /// The connection takes chunks in bursts, as the system's send buffer
  /// drains, not one by one: with a buffer of about 1 MB, at 64 KiB/s about
  /// every 15 s. So for a file larger than that buffer this sets a floor,
  /// roughly 8 KiB/s, below which an upload that is still moving fails as
  /// timed out — well under any link a save would sync over. A smaller file
  /// fits in the buffer at once and is bounded by
  /// [defaultUploadResponseTimeout] instead.
  static const Duration defaultUploadStallTimeout = Duration(seconds: 120);

  /// How long an upload waits for the answer's headers once the whole file
  /// has been taken. Longer than [defaultUploadStallTimeout]: the last chunk
  /// counts as taken once it reaches the send buffer, which can hold a few MB
  /// — a few minutes of a slow link — still to be sent.
  static const Duration defaultUploadResponseTimeout = Duration(seconds: 300);

  /// [defaultDownloadStallTimeout] for this service's downloads.
  final Duration downloadStallTimeout;

  /// [defaultUploadStallTimeout] for this service's uploads.
  final Duration uploadStallTimeout;

  /// [defaultUploadResponseTimeout] for this service's uploads.
  final Duration uploadResponseTimeout;

  /// The size of the pieces an upload feeds the file to the connection in.
  static const int _uploadChunkSize = 64 * 1024;

  final http.Client _client;
  final bool _ownsClient;

  bool _isLoading = false;
  String? _lastError;

  bool get isLoading => _isLoading;
  String? get lastError => _lastError;

  @override
  void dispose() {
    if (_ownsClient) _client.close();
    super.dispose();
  }

  void _safeNotifyListeners() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
  }

  /// Sends an API request within [requestTimeout]; see [sendWithTimeout].
  ///
  /// When NeoSync no longer knows the device id sent (removed from the web,
  /// or another account signed in here), the device registers again and the
  /// request is sent once more with the new id.
  Future<http.Response> _request(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async {
    Future<http.Response> send(Map<String, String> h) => sendWithTimeout(
      _client,
      method,
      uri,
      headers: h,
      body: body,
      timeout: requestTimeout,
    );
    final response = await send(headers);
    if (!_isUnknownDevice(response, headers)) return response;
    final retry = Map<String, String>.of(headers)..remove(deviceHeader);
    final id = await _replaceDevice();
    if (id != null) retry[deviceHeader] = id;
    return send(retry);
  }

  /// Whether [response] refused the device id in [headers].
  bool _isUnknownDevice(http.Response response, Map<String, String> headers) {
    if (response.statusCode != 403 || !headers.containsKey(deviceHeader)) {
      return false;
    }
    try {
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      return data is Map && data['error'] == 'unknown_device';
    } catch (_) {
      return false;
    }
  }

  /// This install's NeoSync device id, registering it on first use. Null
  /// when it isn't registered and can't be now (offline, signed out, a
  /// platform NeoSync doesn't know): requests then go without it, as before
  /// devices existed.
  Future<String?> _currentDeviceId() async {
    if (_deviceId != null) return _deviceId;
    if (!_deviceLoaded) {
      _deviceLoaded = true;
      try {
        final stored = await CredentialStore.read(deviceIdKey);
        if (stored != null && stored.isNotEmpty) return _deviceId = stored;
      } catch (e) {
        _log.w('Could not read the NeoSync device id: $e');
      }
    }
    final retryAfter = _registerRetryAfter;
    if (retryAfter != null && DateTime.now().isBefore(retryAfter)) return null;
    return _registering ??= _registerDevice().whenComplete(
      () => _registering = null,
    );
  }

  /// Forgets the device id NeoSync refused and registers a new one.
  Future<String?> _replaceDevice() async {
    _log.i('NeoSync no longer knows this device; registering it again');
    _deviceId = null;
    _deviceLoaded = true;
    _registerRetryAfter = null;
    try {
      await CredentialStore.delete(deviceIdKey);
    } catch (e) {
      _log.w('Could not remove the NeoSync device id: $e');
    }
    return _currentDeviceId();
  }

  Future<String?> _registerDevice() async {
    final token = await _getToken();
    if (token == null) return null;
    try {
      final device = await _describeDevice();
      if (device.platform == null) return null;
      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('${AppConfig.neoSyncBaseUrl}/api/v2/devices'),
        headers: {
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'name': device.name,
          'platform': device.platform,
          'app_version': device.appVersion,
        }),
        timeout: requestTimeout,
      );
      final data = response.statusCode == 201
          ? jsonDecode(utf8.decode(response.bodyBytes))
          : null;
      final id = data is Map ? data['device_id'] : null;
      if (id is! String || id.isEmpty) {
        throw Exception('HTTP ${response.statusCode}');
      }
      try {
        await CredentialStore.write(deviceIdKey, id);
      } catch (e) {
        // Kept for this session; registers again next time.
        _log.w('Could not store the NeoSync device id: $e');
      }
      _log.i(
        'Registered with NeoSync as "${device.name}" (${device.platform})',
      );
      return _deviceId = id;
    } catch (e) {
      _log.w('NeoSync device registration failed: ${redactSecrets('$e')}');
      _registerRetryAfter = DateTime.now().add(deviceRetryDelay);
      return null;
    }
  }

  /// Computes the MD5 hash of the given byte list.
  String _calculateFileHash(List<int> bytes) {
    return md5.convert(bytes).toString();
  }

  /// Computes the MD5 hash of the given byte list (public wrapper).
  String calculateFileHash(List<int> bytes) {
    return _calculateFileHash(bytes);
  }

  /// Strips the cloud envelope from a path so it holds the real on-disk path
  /// relative to the emulator's save/state directory, which is what the backend
  /// stores in `file_path`. Handles the legacy `saves/`/`states/` roots and the
  /// structured `v2/saves|states/<system>/<emulator>/<scope>[/<game>/]` layout.
  static String _stripCloudEnvelope(String raw) {
    var p = raw.replaceAll('\\', '/');
    if (p.startsWith('saves/')) return p.substring('saves/'.length);
    if (p.startsWith('states/')) return p.substring('states/'.length);
    if (p.startsWith('v2/')) {
      final m = RegExp(
        r'^v2/(saves|states)/[^/]+/[^/]+/(shared|game)(/[^/]+)?/(.+)$',
      ).firstMatch(p);
      if (m != null) return m.group(4)!;
    }
    return p;
  }

  /// Queries the API to check if a specific file exists on the server and
  /// determines if a synchronization is required.
  ///
  /// Considers file hash, size, and modification timestamps to detect changes.
  ///
  /// A check that gets no usable answer says nothing about the cloud copy,
  /// which may be newer, so it is marked: `timed_out` when the server never
  /// answered in time, `check_failed` when it answered with anything but a
  /// readable 200 (with the `status`) or the request failed some other way,
  /// such as no connection (NEO-337). Neither is a reason to upload.
  Future<Map<String, dynamic>> checkFileExists(
    String filename,
    String fileHash,
    int fileSize, {
    DateTime? localModifiedAt,
    String? type,
    int? baseRevision,
    String? baseHash,
  }) async {
    try {
      final headers = await _getHeaders();
      final baseUrl = AppConfig.neoSyncBaseUrl;
      final uri = Uri.parse('$baseUrl/api/v2/files/check');

      final requestBody = <String, Object>{
        'filename': filename,
        'hash': fileHash,
        'size': fileSize,
      };
      // Asks for a verdict (save revisions).
      if (baseRevision != null) requestBody['base_revision'] = baseRevision;
      if (baseHash != null && baseHash.isNotEmpty) {
        requestBody['base_hash'] = baseHash;
      }

      if (type != null && type.isNotEmpty) {
        requestBody['type'] = type;
      }

      if (localModifiedAt != null) {
        final timestampMillis = localModifiedAt.millisecondsSinceEpoch;
        requestBody['local_modified_at_timestamp'] = timestampMillis;
      }

      final response = await _request(
        'POST',
        uri,
        headers: headers,
        body: jsonEncode(requestBody),
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'exists': data['exists'] ?? false,
          'needs_sync': data['needs_sync'] ?? true,
          'remote_newer': data['remote_newer'] ?? false,
          'db_modified_at_timestamp': data['db_modified_at_timestamp'],
          'metadata': data['metadata'],
          // Save revisions; absent from a server without them.
          'verdict': data['verdict'],
          'revision': _asInt(data['revision']),
          'content_md5': data['content_md5'],
        };
      } else {
        _log.e('Check request failed with status: ${response.statusCode}');
        return {
          'exists': false,
          'needs_sync': true,
          'remote_newer': false,
          'check_failed': true,
          'status': response.statusCode,
        };
      }
    } on TimeoutException catch (e) {
      // No answer says nothing about the cloud copy, which may be newer: the
      // caller must not upload over it on a guess.
      _log.e('Check request timed out: $e');
      return {
        'exists': false,
        'needs_sync': true,
        'remote_newer': false,
        'timed_out': true,
      };
    } catch (e) {
      _log.e('Check request error: $e');
      return {
        'exists': false,
        'needs_sync': true,
        'remote_newer': false,
        'check_failed': true,
      };
    }
  }

  /// The identity fields of an upload of [type], or none when [identity]
  /// can't tell: that is never a reason to keep a save from the cloud.
  Future<Map<String, String>> _identityFields(
    Future<SaveIdentity?> Function()? identity, {
    required String type,
  }) async {
    if (identity == null || !neoSyncKeepsIdentity(type)) return const {};
    try {
      return neoSyncIdentityFields(await identity(), type: type);
    } catch (e) {
      _log.w('NeoSync: uploading without the save\'s identity: $e');
      return const {};
    }
  }

  /// Synchronizes a local file with the cloud.
  ///
  /// Performs a pre-flight check to avoid redundant uploads. Updates the local
  /// sync state in the database upon success.
  ///
  /// [systemId] and [emulatorId] are the NeoSync v2 structured metadata: they
  /// let the backend index files without parsing the cloud path. [isState] and
  /// [scope] (shared/game) describe the file kind.
  ///
  /// When the check finds a newer copy in the cloud, that copy is downloaded
  /// over [file] instead. A [file] changed here since its last sync
  /// ([saveChangedHere]) is first kept as its own dated copy ([keepLocalCopy],
  /// or [keepFirstSyncCopy] when it is known never to have synced here; its
  /// path is the result's `keptLocalPath`), and if it can't be, nothing
  /// is written; one that only fell behind gets the single
  /// `<file>.neosync.bak` slot. A failed download is a failure, not "in
  /// sync". [deadline] returns the deadline of a launch the file belongs to,
  /// if one is running; it is asked once the download is in and again once
  /// the copy is kept, and when it has passed nothing is written (a dated
  /// copy is removed) and the result is a failure marked `abandoned`, so the
  /// game's emulator never has its open save replaced.
  ///
  /// [identity] says which save [file] is, for the fields the server keeps
  /// with its row ([neoSyncIdentityFields]). It is asked only when [file] is
  /// about to be sent, and when it can't tell, or fails, the upload goes
  /// without them.
  Future<Map<String, dynamic>> syncFile(
    File file,
    String gameName, {
    String? customFilename,
    String? systemId,
    String? emulatorId,
    String? gameHash,
    bool? isState,
    String? scope,
    String? type,
    SyncDeadline? Function()? deadline,
    Future<SaveIdentity?> Function()? identity,
  }) async {
    _isLoading = true;
    _lastError = null;
    _safeNotifyListeners();

    try {
      final fileBytes = await file.readAsBytes();
      final fileHash = _calculateFileHash(fileBytes);
      // The backend stores the real on-disk path (relative to the emulator's
      // save/state dir) as file_path, so strip the cloud envelope (saves/,
      // states/, v2/...). The file kind is carried by the `type` column.
      final rawPath = customFilename ?? file.path;
      final filePath = _stripCloudEnvelope(rawPath);
      final fileType =
          type ??
          (isState == true ? 'state' : (scope == 'shared' ? 'shared' : 'save'));

      final fileStat = await file.stat();
      final localModifiedAt = fileStat.modified;

      // Save revisions: the server decides from the revision this device
      // last synced, never from file times. Its verdict replaces the
      // file-time comparison, except on a conflict (changed here and in the
      // cloud), where today's policy still picks the side: the newer copy is
      // taken, and an upload keeps the cloud's copy before replacing it.
      // Under the path given or, as a download placed by the resolver
      // records it, normalised.
      final record = await SyncRepository.getSyncRecord('neosync', file.path);
      final base = revisionBase(record);
      final checkResult = await checkFileExists(
        filePath,
        fileHash,
        fileBytes.length,
        localModifiedAt: localModifiedAt,
        type: fileType,
        baseRevision: base.revision,
        baseHash: base.hash,
      );

      if (checkResult['timed_out'] == true) {
        const error = 'Network error: NeoSync did not answer the file check';
        _lastError = error;
        return {'success': false, 'message': error};
      }
      // A failed check is no answer either: without the server's verdict an
      // upload would carry no base, and the server could no longer refuse it
      // over a newer copy from another device (NEO-337). The next sync tries
      // again.
      if (checkResult['check_failed'] == true) {
        final status = checkResult['status'];
        final error =
            'Network error: NeoSync could not check the file'
            '${status is int ? ' (HTTP $status)' : ''}';
        _lastError = error;
        return {'success': false, 'message': error};
      }

      final verdict = checkResult['verdict'];
      var needsSync = checkResult['needs_sync'] == true;
      var remoteNewer = checkResult['remote_newer'] == true;
      if (verdict is String) {
        switch (verdict) {
          case 'up_to_date':
            needsSync = false;
          case 'download':
            needsSync = true;
            remoteNewer = true;
          case 'upload' || 'missing':
            needsSync = true;
            remoteNewer = false;
          case 'conflict':
            needsSync = true;
        }
        _log.i(
          'NeoSync ${file.path}: revisions path, verdict $verdict, '
          'base ${base.revision ?? 'hash ${base.hash}'}, server revision '
          '${checkResult['revision'] ?? 'none'}'
          '${verdict == 'conflict' ? ', taking the ${remoteNewer ? 'cloud' : 'local'} copy' : ''}',
        );
      } else {
        _log.i(
          'NeoSync ${file.path}: legacy path (no verdict from the server)',
        );
      }

      // A save changed here since the last sync (or never synced) holds
      // progress the cloud copy doesn't.
      final changedHere = saveChangedHere(
        localTime: localModifiedAt.millisecondsSinceEpoch,
        localHash: fileHash,
        savedTime: record?['local_modified_at'] as int?,
        savedHash: record?['file_hash'] as String?,
      );
      // Another core's save state is never written over this one, and the
      // version this device left alone is never fetched again (NEO-284).
      // This device's state then goes up when it changes here, on top of the
      // server's revision: from the server's side it changed since this
      // device's base, which would otherwise make every upload a conflict,
      // keeping a copy of a state this device can't load.
      final stateFile = fileType == 'state';
      var uploadOnTop = false;
      int? onTopOf;
      if (stateFile &&
          needsSync &&
          verdict != 'upload' &&
          verdict != 'missing' &&
          _seenOnServer(record, fileBytes, checkResult)) {
        // A server without revisions keeps its newer copy whatever is sent,
        // so an upload over it would only send the whole state again on
        // every pass.
        if (!changedHere || (verdict == null && remoteNewer)) {
          _log.i(
            'NeoSync ${file.path}: the cloud copy is another core\'s state, '
            'left alone before; nothing to send',
          );
          return _leftOtherCoresState;
        }
        remoteNewer = false;
        uploadOnTop = true;
        onTopOf = _asInt(checkResult['revision']);
      }

      if (!needsSync) {
        int cloudTime = localModifiedAt.millisecondsSinceEpoch;
        if (checkResult['db_modified_at_timestamp'] != null) {
          final ts = checkResult['db_modified_at_timestamp'];
          if (ts is int) cloudTime = ts;
          if (ts is String) cloudTime = int.tryParse(ts) ?? cloudTime;
        }
        await SyncRepository.saveSyncState(
          'neosync', // NeoSync-owned row in app_neo_sync_state.
          file.path,
          localModifiedAt.millisecondsSinceEpoch,
          cloudTime,
          fileBytes.length,
          fileHash: fileHash,
          remoteRevision: verdict == 'up_to_date'
              ? checkResult['revision'] as int?
              : null,
        );
        return {
          'success': true,
          'skipped': true,
          'message': 'File already in sync',
        };
      }

      if (remoteNewer) {
        // The cloud copy is newer: pull it over the stale local file instead of
        // reporting a false success. The exact local path is known, so no game
        // context is needed and it behaves the same on every OS.
        //
        // A download that fails leaves the older local file in place, which is
        // not "in sync": it is reported as a failure, so the game or folder
        // shows the sync didn't complete and the next pass asks again.
        final metadata = checkResult['metadata'];
        final cloudId = metadata is Map ? metadata['id']?.toString() : null;
        if (cloudId == null || cloudId.isEmpty) {
          const error = 'NeoSync reported a newer cloud copy without its id';
          _lastError = error;
          return {'success': false, 'message': error};
        }
        // Already passed (a launch that went ahead, or a game that may still
        // be open in an emulator, which only its launch writes): nothing
        // would be written, so nothing is fetched.
        if (deadline?.call()?.isExpired ?? false) {
          _log.i(
            'Not fetching the newer cloud copy of ${file.path} (launch '
            'deadline passed)',
          );
          return {
            'success': false,
            'abandoned': true,
            'message': 'Launch deadline passed',
          };
        }
        final download = await downloadFile(cloudId);
        if (download['success'] != true || download['data'] == null) {
          const error =
              'Network error: the newer cloud copy could not be downloaded';
          _lastError = error;
          return {'success': false, 'message': error};
        }
        // Pre-launch deadline guard, as for the provider's own downloads: if
        // the launch has stopped waiting while the file came in, the game is
        // running on the local save. Abandon before any write, so the file
        // the emulator has open is never replaced and nothing is recorded.
        // Asked now, not when the sync began, so a launch that started during
        // the download counts.
        if (deadline?.call()?.isExpired ?? false) {
          _log.i(
            'Abandoning the newer cloud copy of ${file.path} '
            '(launch deadline passed)',
          );
          return {
            'success': false,
            'abandoned': true,
            'message': 'Launch deadline passed',
          };
        }
        final bytes = download['data'] as List<int>;
        if (stateFile &&
            await file.exists() &&
            RetroArchStateSignature.differ(fileBytes, bytes)) {
          // Written by another core: it would not load here, so this
          // device's state stays, and nothing is kept of the cloud's. The
          // version is recorded by the bytes judged, which the server's
          // `file_hash` for it is the MD5 of (an upload whose bytes don't
          // match the hash it names is refused as damaged).
          _log.w(
            'NeoSync ${file.path}: not writing the newer cloud copy over it: '
            'the cloud state was written by a different core and would not '
            'load here',
          );
          await SyncRepository.recordCloudVersionSeen(
            'neosync',
            file.path,
            _calculateFileHash(bytes),
            localToken: RetroArchStateSignature.token(fileBytes)!,
            // Named by no hash, the version is known by its time alone.
            cloudUpdatedAt: _serverCopyHashes(checkResult).isEmpty
                ? _asInt(
                    metadata is Map
                        ? metadata['file_modified_at_timestamp']
                        : null,
                  )
                : null,
          );
          // Not over a server without revisions: see above.
          if (!changedHere || verdict == null) return _leftOtherCoresState;
          uploadOnTop = true;
          onTopOf =
              _asInt(download['revision']) ?? _asInt(checkResult['revision']);
        }
        // Changed here, this device's state goes up below instead.
        if (!uploadOnTop) {
          // A save changed here since the last sync (or never synced) holds
          // progress the cloud copy doesn't: it is kept as its own dated
          // copy, listed in Save history, before the newer cloud copy is
          // written over it, and if it can't be kept nothing is written. A
          // save that only fell behind keeps the single before-download
          // slot, which the next download overwrites.
          String? keptLocalPath;
          if (await file.exists()) {
            if (changedHere) {
              try {
                keptLocalPath =
                    await SyncRepository.knownNeverSynced('neosync', file.path)
                    ? await keepFirstSyncCopy(file.path, bytes: fileBytes)
                    : await keepLocalCopy(file.path, bytes: fileBytes);
              } catch (e) {
                const error =
                    "Could not keep this device's copy before the newer cloud "
                    'copy';
                _log.w('$error of ${file.path}: $e');
                _lastError = error;
                return {'success': false, 'message': error};
              }
            } else {
              try {
                await file.copy('${file.path}.neosync.bak');
              } catch (e) {
                _log.w('Could not back up ${file.path}: $e');
              }
            }
          }
          // Asked again once the copy is kept, which can take a while for a
          // large card: a launch that went ahead meanwhile has the save open.
          if (deadline?.call()?.isExpired ?? false) {
            if (keptLocalPath != null) {
              try {
                await File(keptLocalPath).delete();
              } on FileSystemException {
                // Left for the tidy; nothing was written over the save.
              }
            }
            _log.i(
              'Abandoning the newer cloud copy of ${file.path} '
              '(launch deadline passed)',
            );
            return {
              'success': false,
              'abandoned': true,
              'message': 'Launch deadline passed',
            };
          }
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes, flush: true);

          int cloudTime = localModifiedAt.millisecondsSinceEpoch;
          if (metadata is Map &&
              metadata['file_modified_at_timestamp'] != null) {
            final ts = metadata['file_modified_at_timestamp'];
            if (ts is int) cloudTime = ts;
            if (ts is String) cloudTime = int.tryParse(ts) ?? cloudTime;
          }
          final stat = await file.stat();
          // The download says which revision its bytes are; the record then
          // holds their own hash, so the two describe the same copy.
          final downloadedRevision = download['revision'] as int?;
          await SyncRepository.saveSyncState(
            'neosync',
            file.path,
            stat.modified.millisecondsSinceEpoch,
            cloudTime,
            stat.size,
            fileHash: downloadedRevision != null
                ? _calculateFileHash(bytes)
                : (metadata is Map ? metadata['file_hash']?.toString() : null),
            remoteRevision: downloadedRevision,
          );
          return {
            'success': true,
            'skipped': true,
            'downloaded': true,
            'keptLocalPath': ?keptLocalPath,
            // What the file held before, and whether it had changed here
            // since its last sync: a launch of a game that may still be open
            // in an emulator records the download.
            'replacedHash': fileHash,
            'replacedChangedHere': changedHere,
            'message': 'Remote file is newer, downloaded',
          };
        }
      }

      // Over the other core's state only on top of the server's revision:
      // from this device's own base, the upload would be refused and the
      // other core's state kept here as a copy this device can't load.
      if (uploadOnTop && onTopOf == null && verdict is String) {
        _log.w(
          'NeoSync ${file.path}: not uploading over another core\'s state: '
          'the server named no revision to go on top of',
        );
        return _leftOtherCoresState;
      }

      final token = await _getToken();
      if (token == null) {
        throw Exception('Not authenticated');
      }

      final fileModifiedAtTimestamp = localModifiedAt.millisecondsSinceEpoch;

      final fields = <String, String>{
        'file_path': filePath,
        'type': fileType,
        'game_name': gameName,
        'file_hash': fileHash,
        'file_size': fileBytes.length.toString(),
        'file_modified_at_timestamp': fileModifiedAtTimestamp.toString(),
      };
      if (systemId != null && systemId.isNotEmpty) {
        fields['system_id'] = systemId;
      }
      if (emulatorId != null && emulatorId.isNotEmpty) {
        fields['emulator_id'] = emulatorId;
      }
      if (gameHash != null && gameHash.isNotEmpty) {
        fields['game_hash'] = gameHash;
      }
      if (isState != null) {
        fields['is_state'] = isState.toString();
      }
      if (scope != null && scope.isNotEmpty) {
        fields['scope'] = scope;
      }
      fields.addAll(await _identityFields(identity, type: fileType));

      // Revisions: the base this copy comes from. A save deleted on the
      // server is created again, as today.
      if (verdict is String) {
        if (uploadOnTop && onTopOf != null) {
          // Over the other core's state this device left alone.
          fields['base_revision'] = '$onTopOf';
        } else if (verdict == 'missing' || base.revision != null) {
          fields['base_revision'] = verdict == 'missing'
              ? '0'
              : '${base.revision}';
        } else {
          fields['base_hash'] = base.hash!;
        }
      }

      var response = await _sendUpload(token, fields, fileBytes, filePath);
      var data = jsonDecode(utf8.decode(response.bodyBytes));
      String? keptCloudPath;

      // A refused revision upload: the cloud copy moved on since this
      // device's base (another device wrote it), or was deleted. The cloud's
      // copy is kept beside this one, and this one is sent again over it,
      // once: after close, this device's copy wins, as it always has.
      if (response.statusCode == 409 && data is Map) {
        final reason = data['reason'];
        _log.w(
          'NeoSync ${file.path}: upload refused (409 $reason), base '
          '${fields['base_revision'] ?? 'hash ${fields['base_hash']}'}, server '
          'revision ${data['current'] is Map ? data['current']['revision'] : 'none'}',
        );
        fields.remove('base_hash');
        if (reason == 'missing') {
          fields['base_revision'] = '0';
        } else {
          final latest = await checkFileExists(
            filePath,
            fileHash,
            fileBytes.length,
            type: fileType,
            baseRevision: 0,
          );
          final metadata = latest['metadata'];
          final revision = latest['revision'];
          if (latest['exists'] != true ||
              metadata is! Map ||
              revision is! int) {
            const error =
                'NeoSync refused the upload and its cloud copy '
                'could not be read';
            _lastError = error;
            return {'success': false, 'message': error};
          }
          final kept = await keepCloudCopy(
            file.path,
            fileBytes,
            fileId: metadata['id']?.toString() ?? '',
            modifiedAt: _asInt(metadata['file_modified_at_timestamp']),
            checksum: metadata['file_hash']?.toString(),
            fileSize: _asInt(metadata['file_size']) ?? 0,
          );
          if (!kept.ok) {
            const error =
                "Not uploaded: the other device's copy could not be "
                'kept';
            _lastError = error;
            return {'success': false, 'message': error};
          }
          keptCloudPath = kept.keptPath;
          fields['base_revision'] = '$revision';
        }
        response = await _sendUpload(token, fields, fileBytes, filePath);
        data = jsonDecode(utf8.decode(response.bodyBytes));
        if (response.statusCode == 409) {
          const error =
              'NeoSync changed again during the upload; it will be '
              'sent on the next sync';
          _log.w('NeoSync ${file.path}: $error');
          _lastError = error;
          return {
            'success': false,
            'message': error,
            'keptCloudPath': ?keptCloudPath,
          };
        }
      }

      if (response.statusCode == 422) {
        const error =
            'The upload reached NeoSync damaged; it will be sent '
            'again on the next sync';
        _log.w('NeoSync ${file.path}: $error (sent $fileHash)');
        _lastError = error;
        return {'success': false, 'message': error};
      }

      if ((response.statusCode == 200 || response.statusCode == 201) &&
          uploadKeptOtherCopy(data, fileHash)) {
        // The server answered 200 but kept the copy it had: a newer one, or
        // one another device uploaded meanwhile. This device's copy is not in
        // the cloud, so nothing is recorded as synced; the next pass sees the
        // newer cloud copy and downloads it, keeping this one.
        const error = 'NeoSync kept a newer cloud copy of this file';
        _log.w(
          '$error: ${file.path} (sent $fileHash, cloud has '
          '${data is Map && data['metadata'] is Map ? data['metadata']['file_hash'] : '?'})',
        );
        _lastError = error;
        return {'success': false, 'remoteNewer': true, 'message': error};
      }

      if (response.statusCode == 200 || response.statusCode == 201) {
        int cloudTime = fileModifiedAtTimestamp;
        if (data['file_modified_at_timestamp'] != null) {
          final ts = data['file_modified_at_timestamp'];
          if (ts is int) cloudTime = ts;
          if (ts is String) cloudTime = int.tryParse(ts) ?? cloudTime;
        }
        final revision = data is Map && data['result'] is String
            ? _asInt(data['revision'])
            : null;
        if (verdict is String) {
          _log.i(
            'NeoSync ${file.path}: uploaded, ${data is Map ? data['result'] : '?'}'
            ' at revision ${revision ?? 'unknown'}',
          );
        }
        await SyncRepository.saveSyncState(
          'neosync', // NeoSync-owned row in app_neo_sync_state.
          file.path,
          localModifiedAt.millisecondsSinceEpoch,
          cloudTime,
          fileBytes.length,
          fileHash: fileHash,
          remoteRevision: verdict is String ? revision : null,
        );
        return {'success': true, 'data': data, 'keptCloudPath': ?keptCloudPath};
      } else {
        final error = redactSecrets(data['error'] ?? 'Upload failed');
        _log.e('Upload failed: $error');
        return {'success': false, 'message': error};
      }
    } catch (e) {
      final error = redactSecrets('Network error: $e');
      _log.e('Sync error: $error');
      _lastError = error;
      return {'success': false, 'message': error};
    } finally {
      _isLoading = false;
      _safeNotifyListeners();
    }
  }

  /// Sends one upload of [fileBytes] as [filePath], with [fields], under
  /// [token].
  ///
  /// [fields] is sent as it stands when this is called: a caller that sends
  /// again after a refusal changes the same map in between. When NeoSync no
  /// longer knows the device id sent, the device registers again and the
  /// upload is sent once more with the new id, never twice.
  Future<http.Response> _sendUpload(
    String token,
    Map<String, String> fields,
    Uint8List fileBytes,
    String filePath, {
    bool deviceReplaced = false,
  }) async {
    final headers = {'Authorization': 'Bearer $token'};
    final device = await _currentDeviceId();
    if (device != null) headers[deviceHeader] = device;
    final response = await _upload(
      Uri.parse('${AppConfig.neoSyncBaseUrl}/api/v2/upload'),
      headers: headers,
      fields: fields,
      fileBytes: fileBytes,
      filename: filePath,
    );
    if (deviceReplaced || !_isUnknownDevice(response, headers)) {
      return response;
    }
    await _replaceDevice();
    return _sendUpload(
      token,
      fields,
      fileBytes,
      filePath,
      deviceReplaced: true,
    );
  }

  /// Sends one upload of [bytes] as [filePath], with [fields], as
  /// [syncFile] sends its own: the token read once, the device id sent, and
  /// one resend when NeoSync no longer knows that id. Nothing else: no check
  /// first, no record, no [lastError], and no log lines of its own (a device
  /// registration logs as it always does).
  ///
  /// Throws [NeoSyncNoToken] when there is no token to send, with nothing
  /// sent, and whatever the network throws. Any answer the server gives is
  /// returned, whatever its status.
  Future<NeoSyncAnswer> uploadFile({
    required Map<String, String> fields,
    required Uint8List bytes,
    required String filePath,
  }) async {
    final token = await _getToken();
    if (token == null) throw const NeoSyncNoToken();
    final response = await _sendUpload(token, fields, bytes, filePath);
    return NeoSyncAnswer(response.statusCode, _jsonOrNull(response.bodyBytes));
  }

  /// The cloud file listing in one request, unpaged: every row the server
  /// holds that matches the filters given, as it answered.
  ///
  /// [system] and [emulator] match exactly, and [state] keeps one kind. Unlike
  /// [getFiles] and [getAllFiles], it never makes a partial listing look
  /// whole: the caller has the envelope and judges it (its `total`, its
  /// rows). No loading state or [lastError] is kept.
  ///
  /// Throws [NeoSyncNoToken] when there is no token to send, with nothing
  /// sent, and whatever the network throws.
  Future<NeoSyncAnswer> listFilesStrict({
    String? system,
    String? emulator,
    bool? state,
  }) async {
    final token = await _getToken();
    if (token == null) throw const NeoSyncNoToken();
    final device = await _currentDeviceId();
    final query = <String, String>{
      'system': ?system,
      'emulator': ?emulator,
      if (state != null) 'state': '$state',
    };
    var uri = Uri.parse('${AppConfig.neoSyncBaseUrl}/api/v2/files');
    if (query.isNotEmpty) uri = uri.replace(queryParameters: query);
    final response = await _request(
      'GET',
      uri,
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
        deviceHeader: ?device,
      },
    );
    return NeoSyncAnswer(response.statusCode, _jsonOrNull(response.bodyBytes));
  }

  /// Whether a token can be read now, so that a request would carry one.
  Future<bool> hasToken() async => await _getToken() != null;

  /// [bytes] decoded as JSON, or null when they are not JSON.
  static Object? _jsonOrNull(List<int> bytes) {
    try {
      return jsonDecode(utf8.decode(bytes));
    } catch (_) {
      return null;
    }
  }

  /// What [syncFile] answers when it leaves the cloud's copy, another core's
  /// save state, alone and has nothing to send.
  Map<String, dynamic> get _leftOtherCoresState => {
    'success': true,
    'skipped': true,
    'message': "Cloud copy is another core's state, left alone",
  };

  /// Whether the cloud's copy the check ([checkResult]) describes is the
  /// version this device looked at and left alone, by its sync [record],
  /// while [localState] still comes from the same core ([seenCloudHashFor]).
  bool _seenOnServer(
    Map<String, dynamic>? record,
    List<int> localState,
    Map<String, dynamic> checkResult,
  ) {
    final seen = seenCloudHashFor(record, localState);
    if (seen == null) return false;
    final hashes = _serverCopyHashes(checkResult);
    if (hashes.isEmpty) {
      // Named by no hash: by its time, as a game's sync goes by a listing
      // with no checksum.
      final metadata = checkResult['metadata'];
      final cloudTime = _asInt(
        metadata is Map ? metadata['file_modified_at_timestamp'] : null,
      );
      final seenTime = record?['cloud_updated_at'];
      return cloudTime != null && seenTime is int && cloudTime <= seenTime;
    }
    return hashes.contains(seen.toLowerCase());
  }

  /// The hashes the check ([checkResult]) names the cloud's copy by,
  /// lowercase: its `file_hash` and the server's `content_md5`.
  static Set<String> _serverCopyHashes(Map<String, dynamic> checkResult) {
    final metadata = checkResult['metadata'];
    return {
      for (final hash in [
        if (metadata is Map) metadata['file_hash'],
        checkResult['content_md5'],
      ])
        if (hash is String && hash.isNotEmpty) hash.toLowerCase(),
    };
  }

  /// Downloads the cloud's copy of the save at [savePath] (file [fileId]) to a
  /// file beside it ([cloudCopyBackupPath]) before this device's copy
  /// replaces it in the cloud. [ok] is false when it couldn't be kept, and
  /// the upload must wait; [keptPath] is where it went, or null when there
  /// was nothing to keep: the cloud's copy holds [localBytes], so no other
  /// progress is lost.
  ///
  /// A copy already kept for this cloud version (same name, same size) is
  /// reused, so a pass after a failed upload, or an upload refused right
  /// after its caller kept the copy, doesn't fetch it again. Not under the
  /// name without a time or checksum: that one is the same for every cloud
  /// version.
  Future<({bool ok, String? keptPath})> keepCloudCopy(
    String savePath,
    List<int> localBytes, {
    required String fileId,
    required int? modifiedAt,
    required String? checksum,
    required int fileSize,
  }) async {
    const failed = (ok: false, keptPath: null);
    try {
      final backupPath = cloudCopyBackupPath(
        savePath,
        modifiedAt: modifiedAt,
        checksum: checksum,
      );
      final backup = File(backupPath);
      // The name is predictable (the cloud copy's time), so a link someone
      // planted there would be written through, or taken for a copy already
      // kept: refused, and nothing is uploaded over the cloud copy.
      if (await FileSystemEntity.type(backupPath, followLinks: false) ==
          FileSystemEntityType.link) {
        _log.w(
          'Not keeping the cloud copy of $savePath: $backupPath is a link',
        );
        return failed;
      }
      if (fileSize > 0 &&
          !backupPath.endsWith('.cloud.neosync.bak') &&
          await backup.exists() &&
          await backup.length() == fileSize) {
        return (ok: true, keptPath: backupPath);
      }
      if (fileId.isEmpty) return failed;
      final download = await downloadFile(fileId);
      final data = download['data'];
      if (download['success'] != true || data is! List<int>) {
        _log.w(
          'Could not keep the cloud copy of $savePath: ${download['message']}',
        );
        return failed;
      }
      if (listEquals(data, localBytes)) {
        _log.i(
          '$savePath: the cloud copy holds the same bytes; nothing to keep',
        );
        return (ok: true, keptPath: null);
      }
      // Only a file this call creates is removed should the write fail.
      final created = !await backup.exists();
      try {
        await backup.writeAsBytes(data, flush: true);
      } catch (_) {
        // Cut short, it would be listed as a copy to restore.
        if (created) {
          try {
            await backup.delete();
          } on FileSystemException {
            // Nothing more to undo.
          }
        }
        rethrow;
      }
      _log.i(
        '$savePath changed here and in the cloud: kept the cloud copy as '
        '$backupPath',
      );
      return (ok: true, keptPath: backupPath);
    } catch (e) {
      _log.w('Could not keep the cloud copy of $savePath: $e');
      return failed;
    }
  }

  /// Retrieves the JWT authentication token from secure storage.
  Future<String?> _getToken() async {
    try {
      return await CredentialStore.read(_tokenKey);
    } catch (e) {
      // An unreadable store is not a signed-out user: report "no token" for
      // this call and leave the stored credential alone.
      _log.w('Could not read the NeoSync token: $e');
      return null;
    }
  }

  /// Generates the standard HTTP headers required for authenticated API requests.
  Future<Map<String, String>> _getHeaders() async {
    final token = await _getToken();
    final device = token == null ? null : await _currentDeviceId();
    return {
      'Authorization': 'Bearer $token',
      'Content-Type': 'application/json',
      deviceHeader: ?device,
    };
  }

  /// Sends [fileBytes] to [uri] as the multipart field `file`, named
  /// [filename], alongside [fields], and reads back the whole answer.
  ///
  /// The transfer fails as timed out when it stops moving, not when it takes
  /// long: when the connection takes no chunk of the file for
  /// [uploadStallTimeout] (a server that stops reading leaves the socket
  /// full, which pauses the file), when the headers take longer than
  /// [uploadResponseTimeout] after the last chunk, or when the answer goes
  /// [uploadStallTimeout] without a chunk. A timer measures that rather than
  /// `Stream.timeout`, which stops counting while its stream is paused — the
  /// very stall to catch.
  Future<http.Response> _upload(
    Uri uri, {
    required Map<String, String> headers,
    required Map<String, String> fields,
    required Uint8List fileBytes,
    required String filename,
  }) async {
    final abort = Completer<void>();
    final timedOut = Completer<Never>();
    Timer? watchdog;
    var answered = false;
    var finished = false;
    StreamSubscription<List<int>>? reading;
    StreamSubscription<List<int>>? receiving;

    void arm(Duration limit) {
      // A chunk can still land after the upload has ended.
      if (finished || timedOut.isCompleted) return;
      watchdog?.cancel();
      watchdog = Timer(limit, () {
        timedOut.completeError(
          TimeoutException('NeoSync upload stalled', limit),
        );
      });
    }

    Future<http.Response> exchange() async {
      // The file is fed to the connection a chunk at a time, and every chunk
      // it takes restarts the watchdog. The feed follows the request body's
      // pauses, so it stops when the socket does, and the watchdog, which
      // nothing pauses, fires.
      Iterable<List<int>> chunks() sync* {
        for (var i = 0; i < fileBytes.length; i += _uploadChunkSize) {
          final end = min(i + _uploadChunkSize, fileBytes.length);
          yield Uint8List.sublistView(fileBytes, i, end);
        }
      }

      late final StreamController<List<int>> content;
      content = StreamController<List<int>>(
        onListen: () => reading = Stream.fromIterable(chunks()).listen(
          (chunk) {
            if (!answered) arm(uploadStallTimeout);
            content.add(chunk);
          },
          onDone: () {
            if (!answered) arm(uploadResponseTimeout);
            content.close();
          },
        ),
        onPause: () => reading?.pause(),
        onResume: () => reading?.resume(),
        onCancel: () => reading?.cancel(),
      );
      final request =
          http.AbortableMultipartRequest(
              'POST',
              uri,
              abortTrigger: abort.future,
            )
            ..headers.addAll(headers)
            ..fields.addAll(fields)
            ..files.add(
              http.MultipartFile(
                'file',
                content.stream,
                fileBytes.length,
                filename: filename,
              ),
            );
      final response = await _client.send(request);
      answered = true;
      arm(uploadStallTimeout);

      final body = BytesBuilder(copy: false);
      final received = Completer<void>();
      receiving = response.stream.listen(
        (chunk) {
          arm(uploadStallTimeout);
          body.add(chunk);
        },
        onError: received.completeError,
        onDone: received.complete,
        cancelOnError: true,
      );
      await received.future;
      return http.Response.bytes(
        body.takeBytes(),
        response.statusCode,
        headers: response.headers,
        reasonPhrase: response.reasonPhrase,
        request: response.request,
      );
    }

    arm(uploadStallTimeout);
    try {
      return await Future.any([exchange(), timedOut.future]);
    } finally {
      finished = true;
      watchdog?.cancel();
      // Closes the connection of an upload that stopped moving; one answered
      // in full is unaffected.
      abort.complete();
      unawaited(receiving?.cancel());
      unawaited(reading?.cancel());
    }
  }

  /// Fetches the metadata list of the user's cloud files.
  ///
  /// Pass a [filter] to paginate and filter server-side. The result carries the
  /// page's [files], the filtered [total], the per-kind [counts] breakdown, and
  /// the distinct [systems]/[emulators] used to build the filter controls.
  Future<Map<String, dynamic>> getFiles({NeoSyncFileFilter? filter}) async {
    _isLoading = true;
    _lastError = null;
    _safeNotifyListeners();

    try {
      final headers = await _getHeaders();
      final baseUrl = AppConfig.neoSyncBaseUrl;

      final query = filter?.toQueryParameters() ?? <String, String>{};
      final uri = query.isEmpty
          ? Uri.parse('$baseUrl/api/v2/files')
          : Uri.parse('$baseUrl/api/v2/files').replace(queryParameters: query);

      final response = await _request('GET', uri, headers: headers);

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final files =
            (data['files'] as List?)
                ?.map((file) => NeoSyncFile.fromJson(file))
                .toList() ??
            [];
        return {
          'success': true,
          'files': files,
          'total': (data['total'] as num?)?.toInt() ?? files.length,
          'counts': data['counts'] is Map
              ? Map<String, dynamic>.from(data['counts'] as Map)
              : null,
          'systems':
              (data['systems'] as List?)?.map((e) => e.toString()).toList() ??
              const <String>[],
          'emulators':
              (data['emulators'] as List?)?.map((e) => e.toString()).toList() ??
              const <String>[],
        };
      } else {
        final data = jsonDecode(response.body);
        final error = redactSecrets(data['error'] ?? 'Failed to fetch files');
        _log.e('Fetch failed: $error (status: ${response.statusCode})');
        return {'success': false, 'message': error};
      }
    } catch (e) {
      final error = redactSecrets('Network error: $e');
      _log.e('Fetch error: $error');
      _lastError = error;
      return {'success': false, 'message': error};
    } finally {
      _isLoading = false;
      _safeNotifyListeners();
    }
  }

  /// Fetches every cloud file by walking the `limit`/`offset` pages.
  ///
  /// Background flows (auto-sync, downloads, migration jobs) operate on the
  /// full set, but `GET /api/v2/files` may paginate by default. This helper
  /// pages through the whole filtered set using the server-reported [total], so
  /// a user with more files than one page still gets every save processed.
  Future<Map<String, dynamic>> getAllFiles({NeoSyncFileFilter? filter}) async {
    const int pageSize = 200;
    final allFiles = <NeoSyncFile>[];
    Map<String, dynamic>? lastPage;

    try {
      var offset = 0;
      while (true) {
        final pageResult = await getFiles(
          filter: (filter ?? const NeoSyncFileFilter()).copyWith(
            limit: pageSize,
            offset: offset,
          ),
        );
        if (!pageResult['success']) return pageResult;

        final page = (pageResult['files'] as List<NeoSyncFile>?) ?? [];
        allFiles.addAll(page);
        final total = (pageResult['total'] as num?)?.toInt() ?? page.length;
        lastPage = pageResult;

        if (page.isEmpty || allFiles.length >= total) break;
        offset += page.length;
      }

      return {
        'success': true,
        'files': allFiles,
        'total': (lastPage['total'] as num?)?.toInt() ?? allFiles.length,
        'counts': lastPage['counts'],
        'systems': lastPage['systems'] ?? const <String>[],
        'emulators': lastPage['emulators'] ?? const <String>[],
      };
    } catch (e) {
      final error = redactSecrets('Network error: $e');
      _log.e('Get all files error: $error');
      _lastError = error;
      return {'success': false, 'message': error};
    }
  }

  /// Deletes a specific file from the cloud storage by its unique identifier.
  ///
  /// A failure also says, beside its message, the status the server
  /// answered with (`status_code`), when it answered, and whether the
  /// network failed (`network`).
  Future<Map<String, dynamic>> deleteFile(String fileId) async {
    _isLoading = true;
    _lastError = null;
    _safeNotifyListeners();
    int? status;

    try {
      final headers = await _getHeaders();
      final baseUrl = AppConfig.neoSyncBaseUrl;
      final uri = Uri.parse('$baseUrl/api/v2/files/$fileId');

      final response = await _request('DELETE', uri, headers: headers);
      status = response.statusCode;

      if (response.statusCode == 200 || response.statusCode == 204) {
        return {'success': true};
      } else {
        // A body that isn't JSON (a proxy's error page) is the server
        // answering, not the network failing.
        final data = _jsonOrNull(response.bodyBytes);
        final error = redactSecrets(
          (data is Map ? data['error'] : null) ?? 'Failed to delete file',
        );
        _log.e('Delete failed: $error');
        return {'success': false, 'message': error, 'status_code': status};
      }
    } catch (e) {
      final error = redactSecrets('Network error: $e');
      _log.e('Delete error: $error');
      _lastError = error;
      return {
        'success': false,
        'message': error,
        'status_code': ?status,
        'network': status == null && isNeoSyncNetworkError(e),
      };
    } finally {
      _isLoading = false;
      _safeNotifyListeners();
    }
  }

  /// The versions the server keeps of a save, newest first, the current one
  /// included. Null when they couldn't be read; `unsupported` when the server
  /// has no version history.
  Future<({List<NeoSyncSaveVersion>? versions, bool unsupported})>
  getSaveVersions(String fileId) async {
    try {
      final response = await _request(
        'GET',
        Uri.parse('${AppConfig.neoSyncBaseUrl}/api/v2/files/$fileId/versions'),
        headers: await _getHeaders(),
      );
      final data = _jsonOrNull(response.bodyBytes);
      if (response.statusCode == 200 &&
          data is Map &&
          data['versions'] is List) {
        return (
          versions: [
            for (final v in data['versions'] as List)
              ?NeoSyncSaveVersion.fromJson(v),
          ],
          unsupported: false,
        );
      }
      _log.e('Listing save versions failed: ${response.statusCode}');
      // A server without the route answers 404 with a plain page; one that has
      // it says in JSON that the save is gone.
      return (
        versions: null,
        unsupported: response.statusCode == 404 && data is! Map,
      );
    } catch (e) {
      _log.e('Listing save versions failed: ${redactSecrets('$e')}');
      return (versions: null, unsupported: false);
    }
  }

  /// Makes a kept version the save's newest one, if the save is still at
  /// [baseRevision] on the server.
  Future<NeoSyncRestoreResult> restoreSaveVersion(
    String fileId, {
    required int revision,
    required int baseRevision,
  }) async {
    try {
      final response = await _request(
        'POST',
        Uri.parse(
          '${AppConfig.neoSyncBaseUrl}/api/v2/files/$fileId'
          '/versions/$revision/restore',
        ),
        headers: await _getHeaders(),
        body: jsonEncode({'base_revision': baseRevision}),
      );
      if (response.statusCode == 200) return NeoSyncRestoreResult.restored;
      _log.e('Restoring a save version failed: ${response.statusCode}');
      return response.statusCode == 409 || response.statusCode == 404
          ? NeoSyncRestoreResult.changedElsewhere
          : NeoSyncRestoreResult.failed;
    } catch (e) {
      _log.e('Restoring a save version failed: ${redactSecrets('$e')}');
      return NeoSyncRestoreResult.failed;
    }
  }

  /// Fetches the user's current cloud storage quota and usage details.
  Future<Map<String, dynamic>> getQuota() async {
    _isLoading = true;
    _lastError = null;
    _safeNotifyListeners();

    try {
      final headers = await _getHeaders();
      final baseUrl = AppConfig.neoSyncBaseUrl;
      final uri = Uri.parse('$baseUrl/api/v2/quota');

      final response = await _request('GET', uri, headers: headers);

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final quota = NeoSyncQuota.fromJson(data);

        return {'success': true, 'quota': quota};
      } else {
        final data = jsonDecode(response.body);
        final error = redactSecrets(data['error'] ?? 'Failed to fetch quota');
        _log.e('Quota fetch failed: $error');
        return {'success': false, 'message': error};
      }
    } catch (e) {
      final error = redactSecrets('Network error: $e');
      _log.e('Quota fetch error: $error');
      _lastError = error;
      return {'success': false, 'message': error};
    } finally {
      _isLoading = false;
      _safeNotifyListeners();
    }
  }

  /// Downloads a file from cloud storage.
  ///
  /// The process involves requesting a signed URL from the API and then
  /// performing a GET request to that URL to retrieve the raw bytes.
  ///
  /// Beside the bytes, a success gives what the server said of them, as it
  /// said it: `content_md5`, `raw_revision` and the row's `metadata`. A
  /// failure says whether the network failed (`network`).
  Future<Map<String, dynamic>> downloadFile(String fileId) =>
      _downloadFile(fileId, null);

  /// [downloadFile], reading no more of the file than the smaller of
  /// [maxBytes] and the size the server names for it (its row's
  /// `file_size`), or than [maxBytes] when it names none. The version
  /// downloaded may be newer and larger than one listed earlier: it is read
  /// up to the size named with it.
  ///
  /// A file larger than that is not read past it, and the failure says so
  /// (`too_large`), with the row the server named (`metadata`) and `network`
  /// false. The body of a signed address that refuses is not read either.
  Future<Map<String, dynamic>> downloadFileWithin(
    String fileId, {
    required int maxBytes,
  }) => _downloadFile(fileId, maxBytes);

  Future<Map<String, dynamic>> _downloadFile(
    String fileId,
    int? maxBytes,
  ) async {
    _isLoading = true;
    _lastError = null;
    _safeNotifyListeners();

    try {
      final headers = await _getHeaders();
      final baseUrl = AppConfig.neoSyncBaseUrl;
      final uri = Uri.parse('$baseUrl/api/v2/download');

      final requestBody = {'file_id': fileId};

      final response = await _request(
        'POST',
        uri,
        headers: headers,
        body: jsonEncode(requestBody),
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final downloadUrl = data['download_url'];

        if (downloadUrl == null) {
          throw Exception('No download URL in response');
        }

        // With a limit, no more is read than the size named for the file.
        var limit = maxBytes;
        if (maxBytes != null && data['metadata'] is Map) {
          final named = (data['metadata'] as Map)['file_size'];
          if (named is int && named >= 0) limit = min(maxBytes, named);
        }

        // The URL is signed, so it goes without the account's token, through
        // the service's own client: the headers are held to the request limit
        // and each chunk of the file to the stall limit.
        final http.Response fileResponse;
        try {
          fileResponse = await readWithStallTimeout(
            _client,
            'GET',
            Uri.parse(downloadUrl),
            headerTimeout: requestTimeout,
            stallTimeout: downloadStallTimeout,
            maxBytes: limit,
          );
        } on BodyTooLargeException catch (e) {
          // Sizes only: the exception never names the signed address.
          final error = 'Download refused: $e';
          _log.e('Download error: $error');
          _lastError = error;
          return {
            'success': false,
            'message': error,
            'network': false,
            'too_large': true,
            'metadata': ?(data['metadata'] is Map ? data['metadata'] : null),
          };
        }

        if (fileResponse.statusCode == 200) {
          return {
            'success': true,
            'data': fileResponse.bodyBytes,
            // The revision of these bytes (save revisions), when the server
            // says and they are what it says they are.
            if (_asInt(data['revision']) case final revision?
                when revision > 0 &&
                    data['content_md5'] is String &&
                    (data['content_md5'] as String).toLowerCase() ==
                        _calculateFileHash(fileResponse.bodyBytes))
              'revision': revision,
            'content_md5': ?(data['content_md5'] is String
                ? data['content_md5'] as String
                : null),
            'raw_revision': ?_asInt(data['revision']),
            'metadata': ?(data['metadata'] is Map ? data['metadata'] : null),
          };
        } else {
          throw Exception(
            'Failed to download from signed URL: ${fileResponse.statusCode}',
          );
        }
      } else {
        String error;
        if (response.statusCode == 404) {
          error = 'File not found (404)';
          _log.e('File not found: $uri');
        } else if (response.statusCode == 401) {
          error = 'Unauthorized (401) - Authentication required';
          _log.e('Unauthorized access to: $uri');
        } else if (response.statusCode == 403) {
          error = 'Forbidden (403) - Access denied';
          _log.e('Access forbidden to: $uri');
        } else if (response.statusCode == 500) {
          error = 'Server error (500) - Internal server error';
          _log.e('Server error for: $uri');
        } else {
          try {
            final data = jsonDecode(response.body);
            error =
                data['error'] ??
                'HTTP ${response.statusCode}: ${response.reasonPhrase}';
          } catch (jsonError) {
            error =
                'HTTP ${response.statusCode}: ${response.body.length > 100 ? '${response.body.substring(0, 100)}...' : response.body}';
          }
          _log.e('Download failed (${response.statusCode}): $error');
        }

        return {
          'success': false,
          'message': redactSecrets(error),
          'status_code': response.statusCode,
        };
      }
    } catch (e) {
      final error = redactSecrets('Network error: $e');
      _log.e('Download error: $error');
      _lastError = error;
      return {
        'success': false,
        'message': error,
        'network': isNeoSyncNetworkError(e),
      };
    } finally {
      _isLoading = false;
      _safeNotifyListeners();
    }
  }

  /// Clears the last recorded error from the service state.
  void clearError() {
    _lastError = null;
    _safeNotifyListeners();
  }
}

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/services/neosync/neosync_device_info.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The preference the install id is kept in.
const String installIdPref = 'romm_install_id';

/// Two installs' ids.
const String installA = '000000000000000000000000000000aa';
const String installB = '000000000000000000000000000000bb';

/// Every scope NeoStation asks for, by tier.
const String baseScopes =
    'me.read roms.read platforms.read assets.read assets.write '
    'collections.read firmware.read';
const String playtimeScopes = 'roms.user.read roms.user.write';
const String allScopes =
    '$baseScopes $playtimeScopes devices.read devices.write';

/// One request the server received.
class RommRequest {
  RommRequest(this.method, this.uri, this.headers, this.body);

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int> body;

  String get path => uri.path;

  /// `POST /api/devices`.
  String get line => '$method $path';

  String? get deviceId => uri.queryParameters['device_id'];

  Map<String, dynamic> get json =>
      jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
}

/// A device a player's account has on the server.
class FakeRommDevice {
  FakeRommDevice(this.id, this.name, this.client, this.hostname, this.platform);

  final String id;
  String? name;
  final String? client;
  final String? hostname;
  final String? platform;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'client': client,
    'hostname': hostname,
    'platform': platform,
  };
}

/// A save or state the server holds.
class FakeRommRow {
  FakeRommRow(this.id, this.name, this.bytes, this.isState, this.updatedAt);

  final int id;
  final String name;
  List<int> bytes;
  final bool isState;
  DateTime updatedAt;

  /// The devices that hold a version of it, and whether that is the current
  /// one.
  final Map<String, bool> syncs = {};
}

/// A RomM server over HTTP, for one account, as RomM 5.4.1 and 5.5.1 answer
/// about devices (`POST`/`GET /api/devices`, `device_id` on play sessions,
/// saves and states), behind the real [RommService]:
///
/// * a token request is refused whole (403) when any scope is not allowed;
/// * registering gives the same id for the same host name and platform, and
///   keeps the name; without `devices.write` it is a 403, and on a server
///   without [hasDevices] a 404;
/// * "who am I" lists what the account may do, whatever the token may, and
///   the device the key in use is bound to, if any;
/// * a play session's batch takes any device id, and stores an unknown one as
///   none; a repeat is known by device, game and start. With a key bound to a
///   device (5.5.1), another id is a 404, none is that device, and
///   registering adds a device each time;
/// * an upload with an unknown device id answers 404 with a detail naming it,
///   and one without `devices.write` 403;
/// * a save's `device_syncs` marks who holds the current version, and is
///   empty unless asked for with a device id.
class FakeRommServer {
  FakeRommServer() {
    RommService.debugUseHttpClient(client);
  }

  late final http.Client client = MockClient((request) async {
    final received = RommRequest(
      request.method,
      request.url,
      request.headers,
      request.bodyBytes,
    );
    requests.add(received);
    await beforeAnswer?.call(received);
    final forced = _forced[received.line];
    if (forced != null && forced.isNotEmpty) {
      final answer = forced.removeAt(0);
      if (answer is http.Response) return answer;
      throw answer;
    }
    final answer = _answer(received);
    await afterAnswer?.call(received);
    return answer;
  });

  /// Every request, in order.
  final List<RommRequest> requests = [];

  List<String> get lines => [for (final r in requests) r.line];

  List<RommRequest> sent(String line) => [
    for (final r in requests)
      if (r.line == line) r,
  ];

  /// Runs when a request has arrived, before it is answered.
  Future<void> Function(RommRequest request)? beforeAnswer;

  /// Runs when a request has been acted on, before its answer goes out.
  Future<void> Function(RommRequest request)? afterAnswer;

  final Map<String, List<Object>> _forced = {};

  /// Makes the next request for [line] (`POST /api/devices`) answer [answer],
  /// or throw it when it is not a response.
  void force(String line, Object answer) => (_forced[line] ??= []).add(answer);

  /// RomM's own error.
  static http.Response error(int status, String detail) => http.Response(
    jsonEncode({'detail': detail}),
    status,
    headers: {'content-type': 'application/json'},
  );

  /// What the account may be granted.
  Set<String> allowed = allScopes.split(' ').toSet();

  /// Null for a server with no such account any more.
  Map<String, Object?> account = {
    'id': 1,
    'username': 'player',
    'created_at': '2026-01-01T00:00:00+00:00',
  };

  String password = 'secret';

  /// Whether "who am I" lists what the account may do.
  bool listsPermissions = true;

  /// Whether "who am I" names the device of the key in use.
  bool namesKeysDevice = true;

  /// The device each bound key belongs to, by key.
  final Map<String, String> boundTo = {};

  /// Whether the server has devices at all (RomM 4.7 on).
  bool hasDevices = true;

  /// The scopes of each token and key given out.
  final Map<String, Set<String>> tokens = {};
  int _tokenSeq = 0;

  /// A token with [scopes], as an earlier sign-in left it.
  String issue(String scopes) {
    final token = 'token-${++_tokenSeq}';
    tokens[token] = scopes.split(' ').toSet();
    return token;
  }

  /// The scopes of every password sign-in asked for, in order.
  List<String> get scopesAsked => [
    for (final r in sent('POST /api/token'))
      if (_form(r)['grant_type'] == 'password') _form(r)['scope']!,
  ];

  static Map<String, String> _form(RommRequest r) =>
      Uri.splitQueryString(utf8.decode(r.body));

  final List<FakeRommDevice> devices = [];
  int _deviceSeq = 0;

  /// Adds a device as another client registers it.
  FakeRommDevice addDevice({
    String? name = 'Device',
    String? client = 'NeoStation',
    String? hostname,
    String? platform = 'linux',
  }) {
    final n = '${++_deviceSeq}'.padLeft(12, '0');
    final device = FakeRommDevice(
      '00000000-0000-4000-8000-$n',
      name,
      client,
      hostname,
      platform,
    );
    devices.add(device);
    return device;
  }

  /// Deletes a device, as the player does in RomM.
  void deleteDevice(String id) {
    devices.removeWhere((d) => d.id == id);
    for (final row in rows) {
      row.syncs.remove(id);
    }
    for (final session in sessions) {
      if (session['device_id'] == id) session['device_id'] = null;
    }
  }

  bool _knows(Object? id) => devices.any((d) => d.id == id);

  /// The play sessions stored.
  final List<Map<String, dynamic>> sessions = [];

  /// The saves and states of the one game, id 7.
  final List<FakeRommRow> rows = [];
  int _rowSeq = 0;
  DateTime _clock = DateTime.utc(2026, 1, 1, 12);

  DateTime _tick() => _clock = _clock.add(const Duration(seconds: 1));

  FakeRommRow seed(String name, List<int> bytes, {bool isState = false}) {
    final row = FakeRommRow(++_rowSeq, name, bytes, isState, _tick());
    rows.add(row);
    return row;
  }

  /// Writes [bytes] over [row], from the device [by] or from none.
  void write(FakeRommRow row, List<int> bytes, {String? by}) {
    row
      ..bytes = bytes
      ..updatedAt = _tick();
    row.syncs.updateAll((_, _) => false);
    if (by != null) row.syncs[by] = true;
  }

  Map<String, Object?> _rowJson(FakeRommRow row, {bool syncs = false}) => {
    'id': row.id,
    'rom_id': 7,
    'file_name': row.name,
    'file_size_bytes': row.bytes.length,
    'created_at': row.updatedAt.toIso8601String(),
    'updated_at': row.updatedAt.toIso8601String(),
    'download_path': '/api/raw/assets/${row.id}',
    if (!row.isState) 'content_hash': md5.convert(row.bytes).toString(),
    if (!row.isState)
      'device_syncs': [
        if (syncs)
          for (final device in devices)
            if (row.syncs[device.id] case final current?)
              {
                'device_id': device.id,
                'device_name': device.name,
                'last_synced_at': row.updatedAt.toIso8601String(),
                'is_untracked': false,
                'is_current': current,
              },
      ],
  };

  static http.Response _json(Object? body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );

  static String _credential(String auth) => auth.replaceFirst('Bearer ', '');

  http.Response _answer(RommRequest r) {
    if (r.line == 'POST /api/token') return _token(r);
    final auth = r.headers['authorization'] ?? r.headers['Authorization'] ?? '';
    final granted = tokens[_credential(auth)];
    if (granted == null) return error(401, 'Could not validate credentials');
    bool may(String scope) => granted.contains(scope);
    final forbidden = error(403, 'Forbidden');
    final parts = r.uri.pathSegments;

    switch (r.line) {
      case 'GET /api/users/me':
        return may('me.read')
            ? _json({
                ...account,
                if (listsPermissions) 'oauth_scopes': allowed.toList(),
                if (namesKeysDevice)
                  'current_device_id': boundTo[_credential(auth)],
              })
            : forbidden;
      case 'GET /api/roms/7':
        return _json({'id': 7, 'name': 'Game', 'platform_id': 1});
      case 'POST /api/devices':
        if (!hasDevices) return error(404, 'Not Found');
        if (!may('devices.write')) return forbidden;
        return _register(r, bound: boundTo.containsKey(_credential(auth)));
      case 'GET /api/devices':
        if (!hasDevices) return error(404, 'Not Found');
        if (!may('devices.read')) return forbidden;
        return _json([for (final d in devices) d.toJson()]);
      case 'POST /api/play-sessions':
        if (!may('roms.user.write')) return forbidden;
        return _ingest(r, boundTo[_credential(auth)]);
    }
    if (parts.length < 2) return error(404, 'Not Found');
    final isState = parts[1] == 'states';
    if (!isState && parts[1] != 'saves') return error(404, 'Not Found');

    final device = r.deviceId;
    if (r.method == 'GET') {
      if (device != null && !may('devices.read')) return forbidden;
      if (device != null && !_knows(device)) return _unknownDevice(device);
      if (parts.length == 2) {
        return _json([
          for (final row in rows)
            if (row.isState == isState) _rowJson(row, syncs: device != null),
        ]);
      }
      final row = _row(parts[2], isState);
      return row == null
          ? _noSave(parts[2])
          : _json(_rowJson(row, syncs: device != null));
    }
    if (!may('assets.write')) return forbidden;
    if (device != null && !may('devices.write')) return forbidden;
    if (device != null && !_knows(device)) return _unknownDevice(device);
    final (name, bytes) = _file(r);
    if (r.method == 'POST') {
      final row = seed(name, bytes, isState: isState);
      if (device != null) row.syncs[device] = true;
      return _json(_rowJson(row), 201);
    }
    final row = _row(parts[2], isState);
    if (row == null) return _noSave(parts[2]);
    write(row, bytes, by: device);
    return _json(_rowJson(row));
  }

  static http.Response _unknownDevice(String id) =>
      error(404, 'Device with ID $id not found');

  static http.Response _noSave(String id) =>
      error(404, 'Save with ID $id not found');

  FakeRommRow? _row(String id, bool isState) {
    for (final row in rows) {
      if ('${row.id}' == id && row.isState == isState) return row;
    }
    return null;
  }

  http.Response _token(RommRequest r) {
    final form = _form(r);
    if (form['grant_type'] == 'refresh_token') {
      final scopes = tokens[form['refresh_token']];
      if (scopes == null) return error(401, 'Invalid refresh token');
      return _granted(scopes.join(' '));
    }
    if (form['password'] != password) {
      return error(401, 'Incorrect username or password');
    }
    if (!allowed.containsAll(form['scope']!.split(' '))) {
      return error(403, 'Insufficient scope');
    }
    return _granted(form['scope']!);
  }

  http.Response _granted(String scopes) => _json({
    'access_token': issue(scopes),
    'refresh_token': issue(scopes),
    'expires': 1800,
  });

  http.Response _register(RommRequest r, {required bool bound}) {
    final body = r.json;
    if ('${body['name']}'.length > 255) return error(500, 'Server error');
    final host = body['hostname'];
    for (final device in devices) {
      if (!bound &&
          host != null &&
          device.hostname == host &&
          device.platform == body['platform']) {
        return _json({'device_id': device.id, 'name': device.name});
      }
    }
    final device = addDevice(
      name: body['name'] as String?,
      client: body['client'] as String?,
      hostname: host as String?,
      platform: body['platform'] as String?,
    );
    return _json({'device_id': device.id, 'name': device.name}, 201);
  }

  http.Response _ingest(RommRequest r, [String? bound]) {
    final sent = r.json['device_id'] ?? bound;
    if (bound != null && sent != bound) return _unknownDevice('$sent');
    final device = _knows(sent) ? sent : null;
    final results = <Map<String, Object?>>[];
    for (final (i, s) in (r.json['sessions'] as List).indexed) {
      final repeat = sessions.any(
        (have) =>
            have['device_id'] == device &&
            have['rom_id'] == s['rom_id'] &&
            have['start_time'] == s['start_time'],
      );
      if (!repeat) sessions.add({...s as Map, 'device_id': device});
      results.add({'index': i, 'status': repeat ? 'duplicate' : 'created'});
    }
    return _json({'results': results, 'created_count': results.length}, 201);
  }

  /// The one file of a multipart body: its name and its bytes.
  static (String, List<int>) _file(RommRequest r) {
    final text = latin1.decode(r.body);
    final name = RegExp('filename="([^"]*)"').firstMatch(text)!.group(1)!;
    final start = text.indexOf('\r\n\r\n') + 4;
    return (name, r.body.sublist(start, text.lastIndexOf('\r\n--')));
  }

  /// This install, as [installId], with its preferences working.
  static void installAs(String installId) =>
      SharedPreferences.setMockInitialValues({installIdPref: installId});

  /// A service that describes itself as [name], not yet configured.
  static RommService service({
    String name = 'Device A',
    String? platform = 'linux',
    Duration requests = const Duration(seconds: 5),
  }) => RommService(
    apiRequestLimit: requests,
    describeDevice: () async => NeoSyncDeviceDescription(
      name: name,
      platform: platform,
      appVersion: '1.0.0',
    ),
  );

  /// Connects [service] with a password, holding a token with [scopes].
  void signIn(RommService service, {String scopes = allScopes}) =>
      service.configure(
        serverUrl: 'http://romm.test',
        username: 'player',
        password: 'secret',
        accessToken: issue(scopes),
        refreshToken: issue(scopes),
      );

  /// Connects [service] with an API key made with [scopes].
  void useKey(RommService service, {String scopes = allScopes}) =>
      service.configure(serverUrl: 'http://romm.test', apiKey: issue(scopes));
}

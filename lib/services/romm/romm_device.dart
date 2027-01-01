part of '../romm_service.dart';

/// What [bytes], a JSON error, gives as its `detail`; null when there is none.
Object? _errorDetail(List<int> bytes) {
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    return decoded is Map ? decoded['detail'] : null;
  } catch (_) {
    return null;
  }
}

/// Whether [resp] is RomM's 404 for the `device_id` [sentTo] carried
/// (`Device with ID … not found`), rather than for the save or game, which
/// answers the same status.
bool _isUnknownDevice(http.Response resp, Uri sentTo) {
  final id = sentTo.queryParameters['device_id'];
  if (id == null || resp.statusCode != 404) return false;
  final detail = _errorDetail(resp.bodyBytes);
  return detail is String && detail.contains(id);
}

/// A save as RomM holds it now, and the name of the NeoStation device that
/// wrote that version, ready to show.
typedef RommSaveWriter = ({RommAsset save, String device});

/// This install as a device on one RomM connection.
///
/// RomM gives the same id for the same host name and platform, and a new one
/// once the player has deleted the device there. So the id is asked for once a
/// connection, when first needed, and never stored. [RommService.configure]
/// makes a new one of these: an answer still on its way reaches nobody.
class _RommDevice {
  _RommDevice(this._service) : _session = _service._session;

  final RommService _service;
  final int _session;

  static final _log = LoggerService.instance;

  static const String _client = 'NeoStation';

  /// What every install's host name starts with; see [_hostName].
  static const String _hostPrefix = 'neostation-';

  /// Whether [status] says that RomM can't be reached now, as far as
  /// registering goes: what would be sent without a device would meet the
  /// same. 520 to 530 are Cloudflare's.
  static bool _notNow(int? status) =>
      const {408, 429, 502, 503, 504}.contains(status) ||
      (status != null && status >= 520 && status <= 530);

  /// RomM's ids are UUIDs; anything of a sane length is taken.
  static final RegExp _usableId = RegExp(r'^[A-Za-z0-9_-]{1,100}$');

  String? _id;

  /// The device the API key is bound to, as RomM's own sign-in for devices
  /// makes them; null for any other sign-in. From RomM 5.5 on such a key may
  /// name no other, and registering with it adds a device each time.
  String? _keys;

  /// Set once there is no device on this connection, for good.
  bool _none = false;

  /// Whether RomM already once didn't know an id it had given.
  bool _wasUnknown = false;

  /// The registration in flight, which every caller meanwhile shares.
  Future<String?>? _registering;

  void _check() => _service._checkSession(_session);

  /// See [RommService.deviceId].
  Future<String?> id() async {
    if (_none || _id != null) return _id;
    return _registering ??= _register().whenComplete(() => _registering = null);
  }

  /// Takes note of what "who am I" gives as the device of the key in use.
  void keyBelongsTo(Object? id) =>
      _keys = id is String && _usableId.hasMatch(id) ? id : null;

  /// See [RommService.forgetDeviceId].
  void forget(String unknown) {
    // Registered again since, for another upload.
    if (_id != unknown) return;
    _id = null;
    if (_wasUnknown) drop();
    _wasUnknown = true;
  }

  /// See [RommService.dropDeviceId].
  void drop() {
    _none = true;
    _id = null;
  }

  Future<String?> _register() async {
    final installId = await RommInstallIdRepository.getOrCreate();
    if (installId == null) return null;
    final described = await _service.describeDevice();
    _check();
    if (described.platform == null) {
      drop();
      return null;
    }
    http.Response resp;
    try {
      if (_service._account == null) await _service._readAccountFromUsersMe();
      _check();
      final account = _service._account;
      if (account == null) return _without('no account', forGood: false);
      if (_keys case final keys? when _service.usesApiKey) return _id = keys;
      // Asking would only cost a sign-in, each time the app runs.
      if (account.lacks(RommService._devicesWriteScope)) {
        return _without('the account may not', forGood: true);
      }
      final body = jsonEncode({
        'name': described.name,
        'platform': described.platform,
        'client': _client,
        'hostname': _hostName(installId, account),
      });
      final signIns = _service._signIns;
      Future<http.Response> post() => _service._sendWithAuthRetry(
        () => _service._send(
          'POST',
          _service._uri('/api/devices'),
          headers: {
            ..._service._authHeaders,
            'Content-Type': 'application/json',
          },
          body: body,
          timeout: _service.apiRequestLimit,
        ),
        statusOf: (r) => r.statusCode,
        signIn: _signInAgain,
      );
      resp = await post();
      _check();
      // A token that had run out was refreshed instead, which doesn't widen
      // what it may do.
      if (resp.statusCode == 403 &&
          !_service.usesApiKey &&
          _service._signIns == signIns) {
        resp = await post();
      }
    } on RommException catch (e) {
      _check();
      // No answer; the caller decides what that means for it.
      if (_notNow(e.statusCode) ||
          (e.statusCode == null && e.kind != RommFailure.notRomm)) {
        rethrow;
      }
      // The sign-in failed. A refused one isn't tried again for this.
      return _without(
        'signing in: ${e.statusCode ?? e.kind.name}',
        forGood:
            e.kind == RommFailure.invalidCredentials ||
            e.kind == RommFailure.invalidApiKey,
      );
    } catch (e) {
      _check();
      return _without('signing in: ${e.runtimeType}', forGood: false);
    }
    _check();

    final status = resp.statusCode;
    if (_notNow(status)) {
      throw RommException(
        'RomM did not register this device ($status)',
        statusCode: status,
        kind: RommFailure.serverError,
      );
    }
    if (status == 200 || status == 201) {
      final id = _idIn(resp.bodyBytes);
      if (id == null) return _without('no id in the answer', forGood: false);
      if (_none) return null;
      _log.i('RomM: registered this device');
      return _id = id;
    }
    // A RomM without devices answers 404 in JSON; a proxy's own page says
    // nothing about RomM.
    final tooOld = status == 404 && _errorDetail(resp.bodyBytes) != null;
    return _without(
      '$status',
      forGood: tooOld || status == 403 || status == 422,
    );
  }

  /// The host name RomM recognises this install by: the same for [account]
  /// wherever its server is, and another for other accounts, so it doesn't
  /// tell that two of them are one player's. A renamed computer stays the same
  /// device, and nothing of the player's is in it. Never change how it is made:
  /// every install would become a second device.
  static String _hostName(String installId, RommAccount account) {
    final own = crypto.Hmac(crypto.sha256, utf8.encode(installId));
    final digest = own.convert(utf8.encode(account.zonelessScope));
    return '$_hostPrefix${digest.toString().substring(0, 32)}';
  }

  /// No device: for the rest of this connection, or only until next asked.
  Null _without(String why, {required bool forGood}) {
    if (forGood) drop();
    _log.w(
      'RomM: this device is not registered ($why); '
      '${forGood ? 'going without on this connection' : 'asking again later'}',
    );
  }

  static String? _idIn(List<int> bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      final id = decoded is Map ? decoded['device_id'] : null;
      return id is String && _usableId.hasMatch(id) ? id : null;
    } catch (_) {
      return null;
    }
  }

  /// Signs in again for a token that lacks `devices.write`, as one from
  /// before NeoStation asked for it does.
  ///
  /// The sign-in counts, so the new tokens are saved, but
  /// [RommService.account] stays when the server still names the same one: a
  /// sync under way must not take registering for a change of account.
  Future<void> _signInAgain() async {
    final before = _service._account?.scope;
    await _service._authenticateWithPassword(forgetAccount: false);
    _check();
    final now = before == null ? null : await _accountNow();
    _check();
    _service._signIns++;
    if (now == before && now != null) return;
    _service._account = null;
    // Nothing more goes out for the account this began with.
    if (now != null) throw RommException('The RomM account changed');
  }

  /// The scope of the account the server names now, or null when it can't be
  /// told.
  Future<String?> _accountNow() async {
    try {
      final me = await _get('/api/users/me', _service.apiRequestLimit);
      return RommAccount.fromJson(me as Map<String, dynamic>)?.scope;
    } catch (_) {
      return null;
    }
  }

  /// The JSON RomM answers a GET with, asked once: no sign-in, and a refusal
  /// changes nothing for the connection.
  Future<Object?> _get(String pathAndQuery, Duration timeout) async {
    final resp = await _service._send(
      'GET',
      _service._uri(pathAndQuery),
      headers: _service._authHeaders,
      timeout: timeout,
    );
    if (resp.statusCode != 200) throw _service._getRefused(resp);
    return jsonDecode(utf8.decode(resp.bodyBytes));
  }

  /// See [RommService.saveWriter].
  Future<RommSaveWriter?> writerOf(int saveId, Duration limit) async {
    final spent = Stopwatch()..start();
    try {
      return await _writerOf(
        saveId,
        () => limit - spent.elapsed,
      ).timeout(limit);
    } catch (_) {
      _log.i('RomM: could not tell which device wrote a save');
      return null;
    }
  }

  /// RomM says which devices hold a save's current version: the one that
  /// wrote it, and each that downloaded it under its id. NeoStation sends no
  /// id with a download, so a NeoStation device among them wrote it.
  Future<RommSaveWriter?> _writerOf(
    int saveId,
    Duration Function() left,
  ) async {
    final ours = await id();
    if (ours == null) return null;
    await _service._ensureToken();
    _check();
    final time = left();
    if (time <= Duration.zero) return null;
    final (save, devices) = await (
      _get('/api/saves/$saveId?device_id=$ours', time),
      _get('/api/devices', time),
    ).wait;
    _check();

    final current = {
      for (final sync in (save as Map)['device_syncs'] as List)
        if (sync is Map && sync['is_current'] == true) sync['device_id'],
    };
    final writers = [
      for (final device in devices as List)
        if (device is Map &&
            current.contains(device['id']) &&
            device['client'] == _client &&
            '${device['hostname']}'.startsWith(_hostPrefix))
          device,
    ];
    if (writers.length != 1 || writers.single['id'] == ours) return null;
    final name = shownDeviceName(writers.single['name']);
    if (name == null) return null;
    return (
      save: RommAsset.fromJson(save.cast<String, dynamic>(), isState: false),
      device: name,
    );
  }
}

import 'dart:async';

import '../logger_service.dart';
import '../save_sync_engine_switch.dart';
import 'auth_service.dart';

/// Marks the signed-in NeoSync account as using the save sync engine once
/// this device's switch is on, so the account's other devices can tell.
///
/// Sent whichever provider is active, as the switch is one for all, and only
/// for an account the server doesn't show as marked. A failure is tried again
/// when the session or the switch next notifies (the next profile read), with
/// no timer of its own: [AuthService.markSaveSyncEngine] never notifies on a
/// failure, so it can't loop.
class SaveSyncEngineMark {
  SaveSyncEngineMark(this._auth, {SaveSyncEngineSwitch? engineSwitch})
    : _switch = engineSwitch ?? SaveSyncEngineSwitch.instance;

  static final _log = LoggerService.instance;

  final AuthService _auth;
  final SaveSyncEngineSwitch _switch;

  bool _sending = false;

  /// The user the request in flight is for.
  String? _sendingFor;

  /// The session changed hands while a request was in flight: whoever is
  /// signed in when it ends hasn't been looked at yet.
  bool _sessionChanged = false;

  /// Starts listening, and looks once at the session as it is now, without
  /// waiting for it. Call once.
  void attach() {
    _auth.addListener(_check);
    _switch.addListener(_check);
    _check();
  }

  void detach() {
    _auth.removeListener(_check);
    _switch.removeListener(_check);
  }

  bool get _isDue {
    final user = _auth.currentUser;
    return _switch.isOn &&
        _auth.isLoggedIn &&
        user != null &&
        !user.usesSaveSyncEngine;
  }

  void _check() {
    if (_sending) {
      if (_auth.currentUser?.id != _sendingFor) _sessionChanged = true;
      return;
    }
    if (_isDue) unawaited(_send());
  }

  Future<void> _send() async {
    _sending = true;
    try {
      do {
        _sessionChanged = false;
        _sendingFor = _auth.currentUser?.id;
        await _auth.markSaveSyncEngine();
      } while (_sessionChanged && _isDue);
    } catch (e) {
      _log.w('Could not mark the account: ${e.runtimeType}');
    } finally {
      _sending = false;
      _sendingFor = null;
    }
  }
}

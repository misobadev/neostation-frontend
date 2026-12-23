import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:neostation/models/user.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/neosync/neosync_device_info.dart';
import 'package:neostation/services/neosync/neosync_http.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:neostation/utils/app_config.dart';
import 'package:neostation/utils/log_redaction.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Service responsible for managing user authentication and profile synchronization.
///
/// Handles registration, login, email verification, password recovery, and
/// session persistence. Where the token is kept is [CredentialStore]'s problem,
/// including the platforms whose secure storage cannot hold it.
/// What a [AuthService.restoreSession] attempt found.
enum SessionRestore {
  /// The server accepted the stored token: the user is signed in.
  live,

  /// Nothing could be asked. No network yet, an unreadable credential store,
  /// or a server error — the token is untouched and the attempt is worth
  /// repeating.
  unreachable,

  /// There is nothing to restore: no token is stored, or the server rejected
  /// the one that was.
  none,
}

class AuthService extends ChangeNotifier {
  AuthService({
    this.requestTimeout = defaultRequestTimeout,
    this.profileTimeout = defaultProfileTimeout,
  });

  /// Storage key for the authentication JWT token.
  static const String _tokenKey = 'auth_token';

  static final _log = LoggerService.instance;

  /// How long a sign-in request (login, registration, the verification and
  /// password e-mails) may take. Without a limit, a server that takes the
  /// connection and then says nothing would keep the Login button spinning
  /// for as long as the socket lived.
  static const Duration defaultRequestTimeout = Duration(seconds: 15);

  /// How long the profile request may take before it counts as unreachable.
  /// `main` awaits [initialize], so an unbounded request on a handheld that
  /// powered on before its Wi-Fi associated would hold the whole app on the
  /// splash screen for as long as the socket took to give up.
  static const Duration defaultProfileTimeout = Duration(seconds: 10);

  /// The limit for each sign-in request (and for connecting, on the default
  /// client); see [defaultRequestTimeout].
  final Duration requestTimeout;

  /// The limit for the profile request; see [defaultProfileTimeout].
  final Duration profileTimeout;

  /// Background retry schedule for a session that could not be restored
  /// because nothing was reachable. Covers the cold-boot window in which a
  /// device running NeoStation as its launcher starts before the network:
  /// measured on an AYN Thor, Wi-Fi associated four and a half minutes after
  /// boot, so the schedule widens rather than repeating one short delay.
  /// Past the end of it, opening the tab and waking the device take over.
  static const List<Duration> _restoreRetryBackoff = [
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
    Duration(seconds: 120),
  ];

  /// HTTP client for every request. Null in the app, where the service uses
  /// its own; tests swap it between phases to take the network away and give
  /// it back.
  @visibleForTesting
  http.Client? httpClient;

  /// The service's own client, created on first use and closed in [dispose].
  http.Client? _defaultClient;

  http.Client get _client =>
      httpClient ?? (_defaultClient ??= neoSyncHttpClient(requestTimeout));

  /// Guards against two overlapping retry loops (one from [initialize], one
  /// from a caller that retried by hand).
  bool _restoreRetryRunning = false;

  /// Bumped by [logout]. A profile request already in flight when the user
  /// signs out comes back with a 200 the server was right to send, and
  /// marking the session live on it would sign them back in with a token that
  /// no longer exists. Comparing the epoch the request started with costs
  /// nothing and closes that window.
  int _sessionEpoch = 0;

  /// What [storedUserId] last found, or is finding, for the session
  /// ([_sessionEpoch]) it was asked in. It reads the token through the
  /// keyring, which on Linux can stall the window's thread, and record reads
  /// ask for it on every highlight while no profile read has named the user
  /// (offline): once per session is enough, since the token it is checked
  /// against only changes when the session does, or when the id is stored or
  /// the token removed (each clears it). A read in flight is shared, so a
  /// burst of highlights reads the keyring once; a read that failed is not
  /// kept.
  ({int epoch, Future<String?> id})? _storedUserIdCache;

  /// Whether a valid user session is currently active.
  bool _isLoggedIn = false;

  /// Metadata for the currently authenticated user.
  User? _currentUser;

  bool get isLoggedIn => _isLoggedIn;
  User? get currentUser => _currentUser;

  /// The last write of the stored user id that was started. Each runs on its
  /// own: the preferences apply changes in the order they were made.
  Future<void>? _userIdWrite;

  /// The write of the stored user id last started, for tests to wait on.
  @visibleForTesting
  Future<void>? get debugUserIdWrite => _userIdWrite;

  /// The id of the NeoSync user stored for the token this install holds now:
  /// the server named that user in its answer to that very token. The id is
  /// kept in the preferences beside a fingerprint of the token it came with,
  /// and is given only while that token is still the one held, so it never
  /// stands for another token or outlives its own. A token kept for the
  /// session only, gone after a restart, a newer token whose user's id was
  /// never written, and a rejected or removed token all give null, as do an
  /// unreadable token or preferences (logged, never thrown).
  ///
  /// Needs no network, but reads the token through [CredentialStore], which
  /// on Linux can wait on a stalled keyring. It is for syncing, which reads
  /// the token anyway: through [syncScope], NeoSync's sync records ask for
  /// it while no profile read has named the user (NEO-320). Nothing on the
  /// sign-in path calls it, and at start-up only Android's check of launch
  /// downloads may (a keystore read there, not a Linux keyring). What it
  /// finds is kept for the session until the id is stored or the token
  /// removed, so the keyring is read once, not at every record read; a read
  /// that failed is asked again.
  Future<String?> storedUserId() {
    final cached = _storedUserIdCache;
    if (cached != null && cached.epoch == _sessionEpoch) return cached.id;
    final epoch = _sessionEpoch;
    final answer = Completer<String?>();
    _storedUserIdCache = (epoch: epoch, id: answer.future);
    () async {
      final result = await _readStoredUserId();
      // A read that failed is asked again next time (a store not ready yet
      // after a cold boot, as restoreSession allows for), and one that
      // answered for a session since ended is never kept.
      if ((result.failed || epoch != _sessionEpoch) &&
          identical(_storedUserIdCache?.id, answer.future)) {
        _storedUserIdCache = null;
      }
      answer.complete(result.id);
    }();
    return answer.future;
  }

  /// Reads the stored id for the token held now; [failed] when the
  /// preferences or the token couldn't be read (logged).
  Future<({String? id, bool failed})> _readStoredUserId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = _parseStoredUserId(prefs.getString(neoSyncUserIdKey));
      if (stored == null) return (id: null, failed: false);
      final token = await CredentialStore.read(_tokenKey);
      if (token == null || _tokenFingerprint(token) != stored.fingerprint) {
        return (id: null, failed: false);
      }
      return (id: stored.id, failed: false);
    } catch (e) {
      _log.w('Could not read the NeoSync user id: $e');
      return (id: null, failed: true);
    }
  }

  /// The [SyncScope] of the records this session makes: the signed-in user's,
  /// otherwise [storedUserId]'s, such as while the server can't be reached.
  /// Null when there is neither, including once the token has been rejected
  /// or removed.
  Future<SyncScope?> syncScope() async {
    final current = _currentUser?.id;
    if (current != null && current.isNotEmpty) return _scopeOf(current);
    final stored = await storedUserId();
    return stored == null ? null : _scopeOf(stored);
  }

  SyncScope? _scopeOf(String id) {
    try {
      return SyncScope.neoSync(id);
    } on ArgumentError {
      _log.w('AuthService: the NeoSync user id is not one a scope can hold');
      return null;
    }
  }

  /// The first 16 hex digits of the SHA-256 of [token]: enough to tell this
  /// install's tokens apart, and no use for signing in.
  static String _tokenFingerprint(String token) =>
      sha256.convert(utf8.encode(token)).toString().substring(0, 16);

  /// How the preferences hold an id: the fingerprint of its token, a colon,
  /// then the id.
  static String _storedUserIdValue(String id, String token) =>
      '${_tokenFingerprint(token)}:$id';

  static final RegExp _storedUserIdPattern = RegExp(r'^([0-9a-f]{16}):(.+)$');

  static ({String fingerprint, String id})? _parseStoredUserId(String? value) {
    final match = value == null ? null : _storedUserIdPattern.firstMatch(value);
    if (match == null) return null;
    return (fingerprint: match.group(1)!, id: match.group(2)!);
  }

  /// Starts keeping [id], the user the server named in its answer to
  /// [token], in the preferences, without waiting for it, so signing in and
  /// the app's start (which awaits the profile read) never wait on storage.
  /// It is not a secret, so it stays out of the keyring, whose calls on Linux
  /// run on the window's thread and can stall it.
  ///
  /// Written only when it differs from what is stored. Never throws and never
  /// changes the session. If the preferences refuse the write or can't be
  /// reached, that is logged and what was stored stays; [storedUserId] then
  /// gives null unless it was stored for this same token, until the next
  /// server answer (a sign-in, or the profile read on every start) writes it.
  /// An answer overtaken by a sign-out is not written.
  void _rememberUserId(String? id, String token) {
    if (id == null || id.isEmpty) return;
    _storedUserIdCache = null;
    _userIdWrite = _writeUserId(_storedUserIdValue(id, token), _sessionEpoch);
  }

  Future<void> _writeUserId(String value, int epoch) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (epoch != _sessionEpoch) return;
      if (prefs.getString(neoSyncUserIdKey) == value) return;
      if (!await prefs.setString(neoSyncUserIdKey, value)) {
        _log.w('The preferences did not keep the NeoSync user id');
      }
    } catch (e) {
      _log.w('Could not store the NeoSync user id: $e');
    } finally {
      // A read between [_rememberUserId] and this write saw the old value.
      _storedUserIdCache = null;
    }
  }

  /// Removes the stored user id when its token is rejected or removed. Only
  /// tidiness: [storedUserId] already gives null without the token. Quick,
  /// and never touches the keyring. Never throws: if the preferences refuse
  /// or can't be reached, that is logged and the value stays, unused.
  Future<void> _removeStoredUserId() async {
    _storedUserIdCache = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.remove(neoSyncUserIdKey)) {
        _log.w('The preferences did not remove the NeoSync user id');
      }
    } catch (e) {
      _log.w('Could not remove the NeoSync user id: $e');
    } finally {
      // A read between the clear above and this removal saw the old value.
      _storedUserIdCache = null;
    }
  }

  /// Initializes the service by attempting to restore a previous session from
  /// storage, and keeps trying in the background while nothing is reachable.
  ///
  /// `main` awaits this, so only the first attempt is on the startup path; the
  /// retries are not. They exist because a device that powers on with
  /// NeoStation as its launcher reaches this line before Wi-Fi has associated.
  /// The token survived that (it always did), but nothing ever re-checked it,
  /// so the user stayed signed out — websocket included — until they typed
  /// their password again, however long the network had been back (issue
  /// #482).
  Future<void> initialize() async {
    final result = await restoreSession();
    if (result == SessionRestore.unreachable) {
      unawaited(_retryRestoreSession());
    }
  }

  /// Validates the stored token against the server and updates the session.
  ///
  /// Preserves the token on anything that is not an outright rejection: a
  /// network failure, an unreadable credential store (a cold boot can reach
  /// this before the database's volume is mounted) and a server error all
  /// leave the account alone, because treating any of them as "signed out"
  /// deletes a perfectly good session.
  Future<SessionRestore> restoreSession() async {
    try {
      final token = await CredentialStore.read(_tokenKey);
      if (token == null) {
        _isLoggedIn = false;
        _currentUser = null;
        notifyListeners();
        return SessionRestore.none;
      }

      final profileResult = await getProfile();
      if (profileResult['success'] == true) {
        // getProfile has already set _isLoggedIn and notified: a server that
        // answers the profile call has accepted the token.
        return SessionRestore.live;
      }

      if (profileResult['isNetworkError'] == true) {
        _log.i('AuthService: network unreachable. Token preserved.');
        return SessionRestore.unreachable;
      }

      final statusCode = profileResult['statusCode'];
      if (statusCode == 401 || statusCode == 403) {
        _log.w(
          'AuthService: Token invalid or expired ($statusCode). Clearing storage.',
        );
        await _removeStoredUserId();
        await CredentialStore.delete(_tokenKey);
        // A read while the token was being removed may have kept its user.
        _storedUserIdCache = null;
        _isLoggedIn = false;
        _currentUser = null;
        notifyListeners();
        return SessionRestore.none;
      }

      _log.i(
        'AuthService: Unexpected server error ($statusCode). Token preserved.',
      );
      return SessionRestore.unreachable;
    } catch (e) {
      // Includes an unreadable credential store, which is not a signed-out
      // user: change nothing and let the caller try again.
      _log.e('Error restoring the NeoSync session: $e');
      return SessionRestore.unreachable;
    }
  }

  Future<void> _retryRestoreSession() async {
    if (_restoreRetryRunning) return;
    _restoreRetryRunning = true;
    try {
      for (final delay in _restoreRetryBackoff) {
        await Future<void>.delayed(delay);
        final result = await restoreSession();
        if (result == SessionRestore.live) {
          _log.i('AuthService: session restored once the network came back');
          return;
        }
        if (result == SessionRestore.none) return;
        _log.i(
          'AuthService: nothing reachable yet; retrying the session restore',
        );
      }
    } finally {
      _restoreRetryRunning = false;
    }
  }

  /// Registers a new user account with the remote authentication server.
  ///
  /// Returns a status map indicating success or failure with a descriptive message.
  Future<Map<String, dynamic>> register(
    String username,
    String email,
    String password,
  ) async {
    try {
      final baseUrl = AppConfig.authBaseUrl;
      _log.i('Attempting registration to: $baseUrl/register');

      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('$baseUrl/register'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'username': username,
          'email': email,
          'password': password,
        }),
        timeout: requestTimeout,
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 201) {
        return {
          'success': true,
          'message': 'Registration successful. Please check your email to verify your account.',
        };
      } else {
        return {
          'success': false,
          'message': redactSecrets(data['error'] ?? 'Registration failed'),
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': redactSecrets('Network error: $e'),
        'isNetworkError': true,
      };
    }
  }

  /// Authenticates a user using their email and password.
  ///
  /// Upon successful authentication, it stores the JWT token securely,
  /// updates the internal [_currentUser] state, and notifies listeners.
  Future<Map<String, dynamic>> login(String email, String password) async {
    try {
      final baseUrl = AppConfig.authBaseUrl;
      _log.i('Attempting login to: $baseUrl/login');

      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('$baseUrl/login'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'email': email, 'password': password}),
        timeout: requestTimeout,
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        // A new session: a profile request sent with the previous token, still
        // in flight, answers for the previous user and is dropped as stale.
        _sessionEpoch++;
        final token = data['token'];
        final userData = data['user'];

        final storage = await CredentialStore.write(_tokenKey, token);
        final tokenPersisted = storage != CredentialWriteOutcome.sessionOnly;
        if (!tokenPersisted) {
          _log.w(
            'Login succeeded but the token could not be persisted; the '
            'session ends when the app closes',
          );
        }

        _currentUser = User.fromJson(userData);
        _isLoggedIn = true;
        _rememberUserId(_currentUser?.id, token);
        notifyListeners();

        final user = User.fromJson(userData);
        if (!user.emailVerified) {
          return {
            'success': true,
            'message': 'Login successful, but email not verified',
            'emailVerified': false,
            'user': user,
            'tokenPersisted': tokenPersisted,
          };
        }

        return {
          'success': true,
          'message': 'Login successful',
          'emailVerified': true,
          'user': user,
          'tokenPersisted': tokenPersisted,
        };
      } else {
        String errorMessage = redactSecrets(data['error'] ?? 'Login failed');
        return {
          'success': false,
          'message': errorMessage,
          'emailNotVerified': errorMessage.toLowerCase().contains(
            'email not verified',
          ),
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': redactSecrets('Network error: $e'),
        'isNetworkError': true,
      };
    }
  }

  /// Verifies a user's email using a verification [token] sent via email.
  Future<Map<String, dynamic>> verifyEmail(String token) async {
    try {
      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('${AppConfig.authBaseUrl}/verify-email'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'token': token}),
        timeout: requestTimeout,
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        return {'success': true, 'message': 'Email verified successfully'};
      } else {
        String errorMessage = 'Verification failed';
        if (data['error'] != null) {
          errorMessage = redactSecrets(data['error']);
        } else if (data['message'] != null) {
          errorMessage = redactSecrets(data['message']);
        }

        return {'success': false, 'message': errorMessage};
      }
    } catch (e) {
      return {
        'success': false,
        'message': redactSecrets('Network error: $e'),
        'isNetworkError': true,
      };
    }
  }

  /// Checks the current verification status of an email address.
  Future<Map<String, dynamic>> checkEmailVerificationStatus(
    String email,
  ) async {
    try {
      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('${AppConfig.authBaseUrl}/check-email-status'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'email': email}),
        timeout: requestTimeout,
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        return {
          'success': true,
          'email_verified': data['email_verified'] ?? false,
          'username': data['username'],
        };
      } else {
        return {
          'success': false,
          'message': redactSecrets(data['error'] ?? 'Failed to check status'),
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': redactSecrets('Network error: $e'),
        'isNetworkError': true,
      };
    }
  }

  /// Triggers a resend of the account verification email to the specified address.
  Future<Map<String, dynamic>> resendVerificationEmail(String email) async {
    try {
      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('${AppConfig.authBaseUrl}/resend-verification'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'email': email}),
        timeout: requestTimeout,
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        return {'success': true, 'message': 'Verification email sent'};
      } else {
        return {
          'success': false,
          'message': redactSecrets(
            data['error'] ?? 'Failed to send verification email',
          ),
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': redactSecrets('Network error: $e'),
        'isNetworkError': true,
      };
    }
  }

  /// Fetches the detailed user profile for the current authenticated session.
  ///
  /// Automatically updates the internal [_currentUser] state on success — and
  /// marks the session live, because a server that answers this call has
  /// accepted the stored token. That is what makes opening the NeoSync tab
  /// enough to recover a session that started offline: the screen already
  /// calls this on entry, and used to throw the answer away and go on showing
  /// the login form.
  Future<Map<String, dynamic>> getProfile() async {
    // Captured before the first await, not next to the request: the token read
    // below is itself a suspension point, and a logout landing during it would
    // otherwise be invisible to the check.
    final epoch = _sessionEpoch;
    try {
      final token = await CredentialStore.read(_tokenKey);
      if (token == null) {
        return {'success': false, 'message': 'Not authenticated'};
      }

      final url = Uri.parse('${AppConfig.authBaseUrl}/auth/me');
      final headers = {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      };
      final response = await sendWithTimeout(
        _client,
        'GET',
        url,
        headers: headers,
        timeout: profileTimeout,
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        if (epoch != _sessionEpoch) {
          // Signed out while this was in flight; the answer is stale.
          return {'success': false, 'message': 'Not authenticated'};
        }
        _currentUser = User.fromJson(data);
        _isLoggedIn = true;
        _rememberUserId(_currentUser?.id, token);
        notifyListeners();
        return {'success': true, 'user': _currentUser};
      } else {
        return {
          'success': false,
          'message': redactSecrets(data['error'] ?? 'Failed to get profile'),
          'statusCode': response.statusCode,
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': redactSecrets('Network error: $e'),
        'isNetworkError': true,
      };
    }
  }

  /// Marks the signed-in account as using the save sync engine, which the
  /// server never undoes. True once the mark is set for the user signed in
  /// now; [currentUser] then has it, and the listeners are told.
  ///
  /// A failure is logged and changes nothing: whatever the server answers (a
  /// 401 too, which [restoreSession] is there to judge), the session stays.
  /// Nor are the listeners told, as one of them is what calls this
  /// (`SaveSyncEngineMark`), and it would call again at once.
  Future<bool> markSaveSyncEngine() async {
    // Before the token read, as in [getProfile].
    final epoch = _sessionEpoch;
    final user = _currentUser;
    if (user == null) return false;
    try {
      final token = await CredentialStore.read(_tokenKey);
      if (token == null || epoch != _sessionEpoch) return false;

      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('${AppConfig.authBaseUrl}/auth/me/save-sync-engine'),
        headers: {
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/json',
        },
        timeout: requestTimeout,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        _log.w(
          'The account could not be marked as using the save sync engine '
          '(${response.statusCode})',
        );
        return false;
      }

      final current = _currentUser;
      if (epoch != _sessionEpoch || current == null || current.id != user.id) {
        // Another session by now: its own profile says whether it is marked.
        return false;
      }
      if (!current.usesSaveSyncEngine) {
        _currentUser = current.withSaveSyncEngineAt(
          _markedAt(response.body) ?? DateTime.now().toUtc().toIso8601String(),
        );
        notifyListeners();
      }
      return true;
    } catch (e) {
      // The type only: the error may quote the answer or the request.
      _log.w(
        'The account could not be marked as using the save sync engine '
        '(${e.runtimeType})',
      );
      return false;
    }
  }

  /// The time of the mark in the server's answer [body], or null when it
  /// gives none.
  static String? _markedAt(String body) {
    try {
      final data = jsonDecode(body);
      final at = data is Map ? data['save_sync_engine_at'] : null;
      return at is String && at.isNotEmpty ? at : null;
    } on FormatException {
      return null;
    }
  }

  /// Initiates a password recovery request for the specified email address.
  Future<Map<String, dynamic>> forgotPassword(String email) async {
    try {
      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('${AppConfig.authBaseUrl}/forgot-password'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'email': email}),
        timeout: requestTimeout,
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        return {
          'success': true,
          'message': data['message'] ?? 'Password reset email sent',
        };
      } else {
        return {
          'success': false,
          'message': redactSecrets(
            data['error'] ??
                data['message'] ??
                'Failed to send password reset email',
          ),
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': redactSecrets('Network error: $e'),
        'isNetworkError': true,
      };
    }
  }

  /// Resets a user's password using a recovery [token] and a [newPassword].
  Future<Map<String, dynamic>> resetPassword(
    String token,
    String newPassword,
  ) async {
    try {
      final response = await sendWithTimeout(
        _client,
        'POST',
        Uri.parse('${AppConfig.authBaseUrl}/reset-password'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'token': token, 'new_password': newPassword}),
        timeout: requestTimeout,
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        return {
          'success': true,
          'message': data['message'] ?? 'Password reset successfully',
        };
      } else {
        return {
          'success': false,
          'message': redactSecrets(
            data['error'] ?? data['message'] ?? 'Failed to reset password',
          ),
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': redactSecrets('Network error: $e'),
        'isNetworkError': true,
      };
    }
  }

  @override
  void dispose() {
    _defaultClient?.close();
    super.dispose();
  }

  /// Terminates the current user session and purges the stored authentication token.
  Future<void> logout() async {
    _sessionEpoch++;
    // Tidiness: without the token, the stored id is never given anyway.
    await _removeStoredUserId();
    await CredentialStore.delete(_tokenKey);
    // A read while the token was being removed may have kept its user.
    _storedUserIdCache = null;
    // The device was registered under this account.
    try {
      await CredentialStore.delete(neoSyncDeviceIdKey);
    } catch (_) {
      // A stale id is refused with 403 and replaced on the next sync.
    }
    _isLoggedIn = false;
    _currentUser = null;
    notifyListeners();
  }
}

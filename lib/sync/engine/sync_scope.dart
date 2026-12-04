import 'package:neostation/models/romm_account.dart';

/// The service a [SyncScope] belongs to.
enum SyncScopeProvider { romm, neoSync }

/// Which account or server a sync record was made with, so a record made
/// under one is never taken for another's.
///
/// Its [key] is what a record stores:
///
/// - **RomM:** [RommAccount.scope] exactly (`romm-account:<id>` or
///   `romm-account:<id>@<seconds>`), the string the RomM links and the rows
///   set aside under `app_romm_link_scope` already hold, so they carry over
///   unchanged.
/// - **NeoSync:** `neosync-user:<id>`, the signed-in user's id under a prefix
///   no RomM scope starts with.
///
/// `==` and [hashCode] compare the key, so two scopes are equal only when
/// spelled the same. [sameAs] is the comparison to use when deciding whether
/// a record belongs to an account: it allows RomM's time-zone shifts. It is
/// not what `==` does because it is not transitive (with no time, an account
/// matches two times that do not match each other), which would break sets
/// and maps keyed by scope.
class SyncScope {
  const SyncScope._(this.provider, this.key);

  /// The scope of records made with the RomM [account].
  SyncScope.romm(RommAccount account)
    : this._(SyncScopeProvider.romm, account.scope);

  /// The scope of records made while signed in to NeoSync as [userId].
  ///
  /// Throws an [ArgumentError] when [userId] is empty or holds white space:
  /// no NeoSync id does, and such a key could not be read back. The error
  /// leaves the id out, since it may be logged.
  factory SyncScope.neoSync(String userId) {
    if (!_neoSyncUserId.hasMatch(userId)) {
      throw ArgumentError('Not a NeoSync user id', 'userId');
    }
    return SyncScope._(SyncScopeProvider.neoSync, '$_neoSyncPrefix$userId');
  }

  /// The scope [key] spells, or null when it is not one this class writes.
  static SyncScope? parse(String key) {
    if (key.startsWith(_neoSyncPrefix)) {
      final id = key.substring(_neoSyncPrefix.length);
      if (!_neoSyncUserId.hasMatch(id)) return null;
      return SyncScope._(SyncScopeProvider.neoSync, key);
    }
    if (RommAccount.isScope(key)) {
      return SyncScope._(SyncScopeProvider.romm, key);
    }
    return null;
  }

  static const String _neoSyncPrefix = 'neosync-user:';

  /// A NeoSync user id: anything without white space.
  static final RegExp _neoSyncUserId = RegExp(r'^\S+$');

  /// The service the records belong to.
  final SyncScopeProvider provider;

  /// The scope as a record stores it.
  final String key;

  /// Whether [other] names the same account: the same provider and, for
  /// RomM, [RommAccount.sameAccount] (which allows the creation times to be
  /// whole quarter hours apart, or missing); for NeoSync, the same user id.
  bool sameAs(SyncScope other) {
    if (provider != other.provider) return false;
    return switch (provider) {
      SyncScopeProvider.romm => RommAccount.sameAccount(key, other.key),
      SyncScopeProvider.neoSync => key == other.key,
    };
  }

  @override
  bool operator ==(Object other) => other is SyncScope && other.key == key;

  @override
  int get hashCode => key.hashCode;

  /// Names the provider only: the key holds an account id, and this may be
  /// logged.
  @override
  String toString() => 'SyncScope(${provider.name})';
}

import '../../models/sync_record.dart';
import '../../repositories/sync_record_repository.dart';
import '../../services/logger_service.dart';
import 'save_identity.dart';
import 'save_identity_columns.dart';
import 'save_path_key.dart';
import 'sync_record_store.dart';

/// The [SyncRecordStore] over the app's database ([SyncRecordRepository]),
/// which today's provider code reads and writes too.
class DatabaseSyncRecordStore implements SyncRecordStore {
  /// Paths are keyed as [platform] keys them, the running one by default.
  const DatabaseSyncRecordStore({this.platform});

  static final _log = LoggerService.instance;

  final SavePathPlatform? platform;

  @override
  Future<SyncItemLookup> findItem(String path) =>
      SyncRecordRepository.findItem(path, platform: platform);

  @override
  Future<SyncItemLookup> createItem(String path) =>
      SyncRecordRepository.createEngineItem(path, platform: platform);

  @override
  Future<bool> setIdentity(int itemId, SaveIdentity? identity) {
    final (:system, :game, :kind, :suffix) = saveIdentityColumns(identity);
    return SyncRecordRepository.setEngineIdentity(
      itemId,
      system: system,
      game: game,
      kind: kind,
      suffix: suffix,
    );
  }

  @override
  Future<SaveIdentity?> identityOf(int itemId) async {
    final item = await SyncRecordRepository.itemById(itemId);
    return item == null ? null : _identityOf(item);
  }

  @override
  Future<bool> setFileCheck(
    int itemId, {
    required int? fileTime,
    required int? fileSize,
    required String? fileHash,
  }) => SyncRecordRepository.setEngineFileCheck(
    itemId,
    fileTime: fileTime,
    fileSize: fileSize,
    fileHash: fileHash,
  );

  @override
  Future<Map<SaveIdentity, List<SyncItem>>> itemsOfGame(GameKey game) async =>
      _byIdentity<GameSaveIdentity>(
        await SyncRecordRepository.itemsOfKinds(
          const [gameSaveKind, gameStateKind],
          system: storedSaveText(game.system),
          game: storedSaveText(game.name),
        ),
      );

  @override
  Future<List<SyncItem>> itemsOf(SaveIdentity identity) {
    final (:system, :game, :kind, :suffix) = saveIdentityColumns(identity);
    return SyncRecordRepository.itemsOfKinds(
      [kind!],
      system: system,
      game: game!,
      suffix: suffix,
    );
  }

  @override
  Future<Map<FolderFileIdentity, List<SyncItem>>> itemsOfFolder(
    String emulator,
  ) async => _byIdentity<FolderFileIdentity>(
    await SyncRecordRepository.itemsOfKinds(
      const [folderFileKind],
      system: null,
      game: storedSaveText(emulator.toLowerCase()),
    ),
  );

  @override
  Future<List<({SyncItem item, SaveIdentity? identity})>> itemsUnder(
    Iterable<String> folders,
  ) async => [
    for (final item in await SyncRecordRepository.itemsUnder(
      folders,
      platform: platform,
    ))
      (item: item, identity: _identityOf(item)),
  ];

  @override
  Future<List<({SyncItem item, SyncRemote? remote})>> remotesUnder(
    Iterable<String> folders,
    SyncConnection connection,
  ) async {
    final remotes = await SyncRecordRepository.remotesUnder(
      folders,
      platform: platform,
    );
    return [
      for (final item in await SyncRecordRepository.itemsUnder(
        folders,
        platform: platform,
      ))
        (item: item, remote: _own(remotes[item.id] ?? const [], connection)),
    ];
  }

  @override
  Future<SyncRemote?> remoteOf(int itemId, SyncConnection connection) async =>
      _own(await SyncRecordRepository.remotesOf(itemId), connection);

  @override
  Future<List<SyncRemote>> otherRemotes(
    int itemId,
    SyncConnection connection,
  ) async {
    final remotes = await SyncRecordRepository.remotesOf(itemId);
    final own = _own(remotes, connection);
    return [
      for (final remote in remotes)
        if (remote.id != own?.id) remote,
    ];
  }

  @override
  Future<int> saveRemote(SyncConnection connection, SyncRemote remote) {
    if (remote.provider != connection.provider ||
        remote.scope != connection.scopeKey) {
      // The account is left out: it may be logged.
      throw ArgumentError('Not the connection\'s remote', 'remote');
    }
    return SyncRecordRepository.saveEngineRemote(remote);
  }

  @override
  Future<RemoteDrop> dropRemote(int itemId, SyncConnection connection) =>
      SyncRecordRepository.dropEngineRemote(
        itemId,
        connection.provider,
        connection.scopeKey,
      );

  @override
  Future<SyncItemMove> moveItem(int itemId, String newPath) =>
      SyncRecordRepository.moveEngineItem(itemId, newPath, platform: platform);

  static SyncRemote? _own(
    List<SyncRemote> remotes,
    SyncConnection connection,
  ) => SyncRecordRepository.engineRemoteAmong(
    remotes,
    connection.provider,
    connection.scopeKey,
  );

  /// [items] by their identity, those with none that can be read left out.
  static Map<T, List<SyncItem>> _byIdentity<T extends SaveIdentity>(
    List<SyncItem> items,
  ) {
    final found = <T, List<SyncItem>>{};
    for (final item in items) {
      final identity = _identityOf(item);
      if (identity is T) (found[identity] ??= []).add(item);
    }
    return found;
  }

  /// What [item]'s columns say its save is. Columns that can't be read are
  /// no identity, so the engine can set it anew.
  static SaveIdentity? _identityOf(SyncItem item) {
    final identity = saveIdentityOfColumns((
      system: item.system,
      game: item.game,
      kind: item.kind,
      suffix: item.suffix,
    ));
    if (identity == null && item.kind != null) {
      _log.w('Sync record: the identity of item ${item.id} can\'t be read');
    }
    return identity;
  }
}

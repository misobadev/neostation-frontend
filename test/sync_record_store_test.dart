import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/sync_record_repository.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:neostation/models/romm_account.dart';

import 'support/memory_sync_record_store.dart';
import 'support/sync_record_store_contract.dart';

class _MemoryHarness implements SyncRecordStoreHarness {
  final MemorySyncRecordStore _store = MemorySyncRecordStore();

  @override
  SyncRecordStore get store => _store;

  @override
  SyncRecordStore storeOn(SavePathPlatform platform) =>
      MemorySyncRecordStore(platform: platform);

  @override
  String path(String name) => '/storage/emulated/0/RetroArch/$name';

  @override
  void failNext() => _store.failNext();

  @override
  Future<SyncItem> addItemBeside(String path) => _store.addItemBeside(path);

  @override
  Future<int> addRawRemote(SyncRemote remote) => _store.addRawRemote(remote);
}

void main() {
  syncRecordStoreContract('The in-memory store', _MemoryHarness.new);

  group('The in-memory store', () {
    test('keys paths as its platform does: one file in two letter cases on '
        'Windows', () async {
      final store = MemorySyncRecordStore(platform: SavePathPlatform.windows);
      final created = await store.createItem(r'C:\Saves\Zelda.srm');
      final item = (created as SyncItemOne).item;

      // Spelt with other letters' case, the key is the same but the item may
      // be another file: the disk isn't asked here, so it can't be told.
      expect(
        await store.findItem(r'c:/saves/zelda.srm'),
        isA<SyncItemAmbiguous>(),
      );
      // The same spelling with other separators is surely the same file.
      final found = await store.findItem(r'C:/Saves/Zelda.srm');
      expect((found as SyncItemOne).item.id, item.id);
    });

    test('a move to the item\'s own key in another letter case is not '
        'refused', () async {
      final store = MemorySyncRecordStore(platform: SavePathPlatform.windows);
      final created = await store.createItem(r'C:\Saves\Zelda.srm');
      final item = (created as SyncItemOne).item;
      final move = await store.moveItem(item.id, r'C:\Saves\ZELDA.srm');
      expect((move as SyncItemMoved).item.path, r'C:\Saves\ZELDA.srm');
    });

    test('a failed claim leaves the unscoped remote where it was', () async {
      final store = MemorySyncRecordStore();
      final item =
          ((await store.createItem('/saves/Zelda.srm')) as SyncItemOne).item;
      final none = SyncConnection.romm();
      final account = SyncConnection.romm(
        SyncScope.romm(const RommAccount(id: 3)),
      );
      await store.saveRemote(
        none,
        SyncRemote(itemId: item.id, provider: 'romm', baseHash: 'aa'),
      );
      store.failNext();
      await expectLater(
        () => store.saveRemote(
          account,
          SyncRemote(
            itemId: item.id,
            provider: 'romm',
            scope: account.scopeKey,
            baseHash: 'bb',
          ),
        ),
        throwsA(isA<SyncRecordException>()),
      );
      expect(store.allRemotes(item.id).single.scope, '');
      expect(store.allRemotes(item.id).single.baseHash, 'aa');
    });
  });

  test('the provider ids are the ones the sync record\'s repository '
      'stores', () {
    expect(SyncRemote.neoSync, SyncRecordRepository.neoSync);
    expect(SyncRemote.romm, SyncRecordRepository.romm);
  });

  group('A connection', () {
    test('refuses an account of the other provider', () {
      expect(
        () => SyncConnection.romm(SyncScope.neoSync('alice')),
        throwsArgumentError,
      );
      expect(
        () => SyncConnection.neoSync(SyncScope.romm(const RommAccount(id: 1))),
        throwsArgumentError,
      );
    });

    test('stores the account\'s key exactly, or none', () {
      expect(SyncConnection.neoSync().scopeKey, '');
      expect(
        SyncConnection.romm(
          SyncScope.romm(
            RommAccount(id: 1, createdAt: DateTime.utc(2024, 3, 1)),
          ),
        ).scopeKey,
        'romm-account:1@1709251200',
      );
    });

    test('names no account when logged', () {
      final c = SyncConnection.neoSync(SyncScope.neoSync('alice'));
      expect(c.toString(), isNot(contains('alice')));
    });
  });
}

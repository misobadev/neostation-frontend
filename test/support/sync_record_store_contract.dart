import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/romm_account.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';

/// What the contract suite needs from a store under test, beyond the store.
abstract class SyncRecordStoreHarness {
  SyncRecordStore get store;

  /// A store that keys paths as [platform] does, for [path]s of its own.
  SyncRecordStore storeOn(SavePathPlatform platform);

  /// An absolute path to a save named [name], for this store's platform.
  String path(String name);

  /// Makes the next call to [store] fail as its database would.
  void failNext();

  /// Adds an item for [path] beside any already under its key, as the
  /// record's copy can, and returns it. A store that holds a path only once
  /// spells it another way with the same key.
  Future<SyncItem> addItemBeside(String path);

  /// Adds [remote] with its scope exactly as given, one no connection
  /// spells included, and returns its id.
  Future<int> addRawRemote(SyncRemote remote);
}

/// The behaviour every [SyncRecordStore] must show, run against the harness
/// [makeHarness] builds afresh for each test.
void syncRecordStoreContract(
  String name,
  SyncRecordStoreHarness Function() makeHarness,
) {
  group('$name honours the sync record store contract:', () {
    late SyncRecordStoreHarness h;
    late SyncRecordStore store;

    setUp(() {
      h = makeHarness();
      store = h.store;
    });

    final alice = SyncConnection.neoSync(SyncScope.neoSync('alice'));
    final bob = SyncConnection.neoSync(SyncScope.neoSync('bob'));
    final neoSyncNone = SyncConnection.neoSync();
    final rommNoTime = SyncConnection.romm(
      SyncScope.romm(const RommAccount(id: 1)),
    );
    final rommTimed = SyncConnection.romm(
      SyncScope.romm(RommAccount(id: 1, createdAt: DateTime.utc(2024, 3, 1))),
    );
    final rommNone = SyncConnection.romm();

    Future<SyncItem> item(String name) async {
      final found = await store.createItem(h.path(name));
      return (found as SyncItemOne).item;
    }

    SyncRemote remote(
      SyncItem item,
      SyncConnection c, {
      String? baseHash,
      String? serverId,
      String? seenHash,
      String? seenLocalToken,
      String? seenServerId,
      int? seenServerTime,
      int? seenServerSize,
      int syncedFileTime = 0,
      int syncedFileSize = 0,
      int syncedCloudTime = 0,
    }) => SyncRemote(
      itemId: item.id,
      provider: c.provider,
      scope: c.scopeKey,
      baseHash: baseHash,
      serverId: serverId,
      seenHash: seenHash,
      seenLocalToken: seenLocalToken,
      seenServerId: seenServerId,
      seenServerTime: seenServerTime,
      seenServerSize: seenServerSize,
      syncedFileTime: syncedFileTime,
      syncedFileSize: syncedFileSize,
      syncedCloudTime: syncedCloudTime,
    );

    group('items', () {
      test('a path with no item finds none', () async {
        expect(await store.findItem(h.path('Zelda.srm')), isA<SyncItemNone>());
      });

      test('creating an item makes it found by its path', () async {
        final created = await item('Zelda.srm');
        final found = await store.findItem(h.path('Zelda.srm'));
        expect((found as SyncItemOne).item.id, created.id);
        expect(found.item.path, h.path('Zelda.srm'));
      });

      test('creating it again gives the same item', () async {
        final first = await item('Zelda.srm');
        final again = await item('Zelda.srm');
        expect(again.id, first.id);
      });

      test('two items under one key are ambiguous, and create and move '
          'refuse', () async {
        final first = await h.addItemBeside(h.path('Zelda.srm'));
        final second = await h.addItemBeside(h.path('Zelda.srm'));
        final found = await store.findItem(h.path('Zelda.srm'));
        expect(
          (found as SyncItemAmbiguous).items.map((i) => i.id),
          unorderedEquals([first.id, second.id]),
        );

        final created = await store.createItem(h.path('Zelda.srm'));
        expect(created, isA<SyncItemAmbiguous>());

        final other = await item('Mario.srm');
        final move = await store.moveItem(other.id, h.path('Zelda.srm'));
        expect(
          (move as SyncItemMoveRefused).others.map((i) => i.id),
          unorderedEquals([first.id, second.id]),
        );
        final mario = await store.findItem(h.path('Mario.srm'));
        expect((mario as SyncItemOne).item.id, other.id);
      });

      test('a move onto a key another item holds is refused', () async {
        final zelda = await item('Zelda.srm');
        final mario = await item('Mario.srm');
        final move = await store.moveItem(mario.id, h.path('Zelda.srm'));
        expect((move as SyncItemMoveRefused).others.map((i) => i.id), [
          zelda.id,
        ]);
        expect(
          ((await store.findItem(h.path('Mario.srm'))) as SyncItemOne).item.id,
          mario.id,
        );
        expect(
          ((await store.findItem(h.path('Zelda.srm'))) as SyncItemOne).item.id,
          zelda.id,
        );
      });

      test('a move takes the item, its identity and its remotes to the new '
          'path, and clears its file check', () async {
        final old = await item('Zelda.srm');
        final identity = GameSaveIdentity(
          GameKey.stem('snes', 'Zelda'),
          SaveKind.save,
          '.srm',
        );
        await store.setIdentity(old.id, identity);
        await store.saveRemote(alice, remote(old, alice, baseHash: 'aa'));
        expect(
          await store.setFileCheck(
            old.id,
            fileTime: 1700000000000,
            fileSize: 8192,
            fileHash: 'ab12',
          ),
          isTrue,
        );
        final checked =
            ((await store.findItem(h.path('Zelda.srm'))) as SyncItemOne).item;
        expect(checked.fileTime, 1700000000000);
        expect(checked.fileSize, 8192);
        expect(checked.fileHash, 'ab12');

        final move = await store.moveItem(old.id, h.path('Zelda (USA).srm'));
        final moved = (move as SyncItemMoved).item;
        expect(moved.id, old.id);
        expect(moved.path, h.path('Zelda (USA).srm'));
        expect(moved.fileTime, isNull);
        expect(moved.fileSize, isNull);
        expect(moved.fileHash, isNull);

        expect(await store.findItem(h.path('Zelda.srm')), isA<SyncItemNone>());
        final found = await store.findItem(h.path('Zelda (USA).srm'));
        expect((found as SyncItemOne).item.id, old.id);
        expect(found.item.fileTime, isNull);
        expect(found.item.fileSize, isNull);
        expect(found.item.fileHash, isNull);
        expect((await store.itemsOf(identity)).single.id, old.id);
        expect(await store.identityOf(old.id), identity);
        expect((await store.remoteOf(old.id, alice))!.baseHash, 'aa');
      });

      test(
        'a file check is set whole, null clearing it, and not on no item',
        () async {
          final zelda = await item('Zelda.srm');
          await store.setFileCheck(
            zelda.id,
            fileTime: 1,
            fileSize: 2,
            fileHash: 'aa',
          );
          await store.setFileCheck(
            zelda.id,
            fileTime: 3,
            fileSize: null,
            fileHash: null,
          );
          final read =
              ((await store.findItem(h.path('Zelda.srm'))) as SyncItemOne).item;
          expect(
            (read.fileTime, read.fileSize, read.fileHash),
            (3, null, null),
          );
          expect(
            await store.setFileCheck(
              999,
              fileTime: 1,
              fileSize: 1,
              fileHash: 'aa',
            ),
            isFalse,
          );
        },
      );

      test('a move to another spelling of the item\'s own path is not '
          'refused', () async {
        final zelda = await item('Zelda.srm');
        final move = await store.moveItem(zelda.id, h.path('./Zelda.srm'));
        expect((move as SyncItemMoved).item.path, h.path('./Zelda.srm'));
        expect(
          ((await store.findItem(h.path('Zelda.srm'))) as SyncItemOne).item.id,
          zelda.id,
        );
      });

      test('a move of no item moves nothing', () async {
        expect(
          await store.moveItem(999, h.path('Zelda.srm')),
          isA<SyncItemMoveNoItem>(),
        );
      });
    });

    group('identities', () {
      final zeldaGame = GameKey.stem('snes', 'Zelda');
      final srm = GameSaveIdentity(zeldaGame, SaveKind.save, '.srm');
      final state = GameSaveIdentity(zeldaGame, SaveKind.state, '.state');
      final card = SharedCardIdentity('ps2', retroArchCardHome, 'mcd001.ps2');

      test('a game\'s items come by identity, and no other game\'s', () async {
        final a = await item('saves/Zelda.srm');
        final b = await item('saves/FCEUmm/Zelda.srm');
        final c = await item('states/Zelda.state');
        final d = await item('saves/Mario.srm');
        final e = await item('Mcd001.ps2');
        await store.setIdentity(a.id, srm);
        await store.setIdentity(b.id, srm);
        await store.setIdentity(c.id, state);
        await store.setIdentity(
          d.id,
          GameSaveIdentity(
            GameKey.stem('snes', 'Mario'),
            SaveKind.save,
            '.srm',
          ),
        );
        await store.setIdentity(e.id, card);

        final byIdentity = await store.itemsOfGame(zeldaGame);
        expect(byIdentity.keys, unorderedEquals([srm, state]));
        expect(
          byIdentity[srm]!.map((i) => i.id),
          unorderedEquals([a.id, b.id]),
        );
        expect(byIdentity[state]!.map((i) => i.id), [c.id]);
        expect((await store.itemsOf(card)).map((i) => i.id), [e.id]);
      });

      test('a folder\'s items come by identity, its emulator\'s only, '
          'whatever the letter case it is asked in', () async {
        const card = FolderFileIdentity('dolphin', 'card/gzle.gci');
        const other = FolderFileIdentity('dolphin', 'gmse.gci');
        final a = await item('GC/Card/GZLE.gci');
        final b = await item('Other/GC/Card/GZLE.gci');
        final c = await item('GC/GMSE.gci');
        final d = await item('PSP/DATA.BIN');
        final e = await item('saves/Zelda.srm');
        await store.setIdentity(a.id, card);
        await store.setIdentity(b.id, card);
        await store.setIdentity(c.id, other);
        await store.setIdentity(
          d.id,
          const FolderFileIdentity('ppsspp', 'data.bin'),
        );
        await store.setIdentity(e.id, srm);

        final byIdentity = await store.itemsOfFolder('Dolphin');
        expect(byIdentity.keys, unorderedEquals([card, other]));
        expect(
          byIdentity[card]!.map((i) => i.id),
          unorderedEquals([a.id, b.id]),
        );
        expect(byIdentity[other]!.map((i) => i.id), [c.id]);
        expect(await store.itemsOfFolder('melonds'), isEmpty);
      });

      test('a game named like a card\'s home isn\'t given the card, nor the '
          'card the game\'s save', () async {
        final game = GameKey.stem('ps2', retroArchCardHome);
        final save = GameSaveIdentity(game, SaveKind.save, card.cardName);
        final folder = FolderFileIdentity(retroArchCardHome, card.cardName);
        final a = await item('Mcd001.ps2');
        final b = await item('saves/RetroArch.ps2');
        final c = await item('GC/Mcd001.ps2');
        await store.setIdentity(a.id, card);
        await store.setIdentity(b.id, save);
        await store.setIdentity(c.id, folder);

        expect((await store.itemsOfGame(game)).keys, [save]);
        expect((await store.itemsOf(card)).map((i) => i.id), [a.id]);
        expect((await store.itemsOf(save)).map((i) => i.id), [b.id]);
        expect((await store.itemsOf(folder)).map((i) => i.id), [c.id]);
        expect((await store.itemsOfFolder(retroArchCardHome)).keys, [folder]);
      });

      test('saves that differ in their system or suffix alone are '
          'apart', () async {
        final identities = [
          srm,
          GameSaveIdentity(GameKey.stem('nes', 'Zelda'), SaveKind.save, '.srm'),
          GameSaveIdentity(zeldaGame, SaveKind.save, '.rtc'),
          GameSaveIdentity(zeldaGame, SaveKind.save, '_1.mcd'),
          GameSaveIdentity(zeldaGame, SaveKind.save, '-1.mcd'),
        ];
        final ids = <int>[];
        for (final identity in identities) {
          final made = await item('${ids.length}.srm');
          await store.setIdentity(made.id, identity);
          ids.add(made.id);
        }
        for (final (i, identity) in identities.indexed) {
          expect((await store.itemsOf(identity)).map((i) => i.id), [ids[i]]);
        }
        expect(
          (await store.itemsOfGame(zeldaGame)).keys,
          unorderedEquals([...identities]..removeAt(1)),
        );
      });

      // Each name beside one it could be taken for: read as a pattern, cut
      // at the character, or (the last) with its accent dropped.
      const names = {
        'an underscore': ('mario_kart', 'mario-kart'),
        'a percent sign': ('100%', '100 percent'),
        'an apostrophe': ("link's quest", 'links quest'),
        'double quotes': ('the "best" game', 'the best game'),
        'a slash': ('a/b', 'a'),
        'letters outside ASCII': ('pokémon ゼルダ', 'pokemon ゼルダ'),
      };
      for (final MapEntry(key: what, value: (name, other)) in names.entries) {
        test('a name with $what is only itself', () async {
          List<SaveIdentity> all(String name) => [
            GameSaveIdentity(GameKey.stem('nes', name), SaveKind.save, name),
            SharedCardIdentity('ps2', name, name),
            FolderFileIdentity(name, name),
          ];
          final ids = <SaveIdentity, int>{};
          for (final identity in [...all(name), ...all(other)]) {
            final made = await item('${ids.length}.srm');
            await store.setIdentity(made.id, identity);
            ids[identity] = made.id;
          }
          for (final MapEntry(key: identity, value: id) in ids.entries) {
            expect(await store.identityOf(id), identity);
            expect((await store.itemsOf(identity)).map((i) => i.id), [id]);
          }
          final [save, _, file] = all(name);
          expect((await store.itemsOfGame(GameKey.stem('nes', name))).keys, [
            save,
          ]);
          expect((await store.itemsOfFolder(name)).keys, [file]);
        });
      }

      test('an item\'s identity reads back as set', () async {
        final a = await item('Zelda.srm');
        final b = await item('Mcd001.ps2');
        expect(await store.identityOf(a.id), isNull);
        await store.setIdentity(a.id, srm);
        await store.setIdentity(b.id, card);
        expect(await store.identityOf(a.id), srm);
        expect(await store.identityOf(b.id), card);
        expect(await store.identityOf(999), isNull);
      });

      test(
        'an item dropped with its last remote takes its identity with it',
        () async {
          final a = await item('Zelda.srm');
          await store.setIdentity(a.id, srm);
          await store.saveRemote(alice, remote(a, alice));
          expect(await store.dropRemote(a.id, alice), RemoteDrop.remoteAndItem);
          expect(await store.identityOf(a.id), isNull);
          expect(await store.itemsOf(srm), isEmpty);
          expect(await store.itemsOfGame(zeldaGame), isEmpty);
        },
      );

      test('a cleared identity is no game\'s', () async {
        final a = await item('Zelda.srm');
        await store.setIdentity(a.id, srm);
        expect(await store.setIdentity(a.id, null), isTrue);
        expect(await store.identityOf(a.id), isNull);
        expect(await store.itemsOfGame(zeldaGame), isEmpty);
        expect(await store.itemsOf(srm), isEmpty);
      });

      test('setting the identity of no item is false', () async {
        expect(await store.setIdentity(999, srm), isFalse);
      });
    });

    group('the items under folders', () {
      /// The ids of [items] on [on], each once.
      Future<Map<int, SaveIdentity?>> under(
        SyncRecordStore on,
        List<String> folders,
      ) async {
        final items = await on.itemsUnder(folders);
        final byId = {
          for (final (:item, :identity) in items) item.id: identity,
        };
        expect(items, hasLength(byId.length), reason: 'each once');
        return byId;
      }

      test('come at any depth, with what their save is, and no other '
          'folder\'s', () async {
        final srm = GameSaveIdentity(
          GameKey.stem('snes', 'Zelda'),
          SaveKind.save,
          '.srm',
        );
        final a = await item('saves/Zelda.srm');
        final b = await item('saves/Snes9x/Zelda.srm');
        for (final other in [
          'saves2/a.srm',
          'saves0/a.srm',
          'saves.old/a.srm',
          'saves',
          'save/a.srm',
        ]) {
          await item(other);
        }
        await store.setIdentity(b.id, srm);

        expect(await under(store, [h.path('saves')]), {a.id: null, b.id: srm});
        final found = (await store.itemsUnder([h.path('saves')])).first.item;
        expect(found.path, a.path);
        // The same folder, spelt another way.
        expect(
          (await under(store, [h.path('x/../saves/')])).keys,
          unorderedEquals([a.id, b.id]),
        );
        expect(await under(store, [h.path('none')]), isEmpty);
      });

      test('come with the connection\'s remote of each, as remoteOf gives '
          'it', () async {
        final own = await item('saves/own.srm');
        final unscoped = await item('saves/deep/unscoped.srm');
        final both = await item('saves/both.srm');
        final none = await item('saves/none.srm');
        final outside = await item('saves2/x.srm');
        SyncRemote remote(SyncItem of, SyncConnection by, String hash) =>
            SyncRemote(
              itemId: of.id,
              provider: by.provider,
              scope: by.scopeKey,
              baseHash: hash,
            );
        final nobody = SyncConnection.romm();
        for (final of in [own, outside]) {
          await store.saveRemote(alice, remote(of, alice, 'alice'));
        }
        await store.saveRemote(nobody, remote(unscoped, nobody, 'unscoped'));
        await store.saveRemote(alice, remote(both, alice, 'alice both'));
        await store.saveRemote(bob, remote(both, bob, 'bob both'));
        for (final by in [alice, bob, nobody]) {
          final found = await store.remotesUnder([
            h.path('saves'),
            h.path('saves/deep'),
          ], by);
          expect(found, hasLength(4), reason: 'each once');
          for (final (:item, remote: remote) in found) {
            expect(
              remote?.baseHash,
              (await store.remoteOf(item.id, by))?.baseHash,
              reason: '${item.path} ${by.scopeKey}',
            );
          }
          expect(found.singleWhere((f) => f.item.id == none.id).remote, isNull);
        }
        expect(await store.remotesUnder([h.path('none')], alice), isEmpty);
      });

      for (final (name, other) in [('a_b', 'axb'), ('a%b', 'axxb')]) {
        test('of a folder named $name are only its own', () async {
          final own = await item('$name/Zelda.srm');
          await item('$other/Zelda.srm');
          expect(await under(store, [h.path(name)]), {own.id: null});
        });
      }

      test('of nested or repeated folders come once', () async {
        final a = await item('saves/Zelda.srm');
        final b = await item('saves/Snes9x/Zelda.srm');
        final c = await item('states/Zelda.state');
        expect(
          (await under(store, [
            h.path('saves'),
            h.path('saves/Snes9x'),
            h.path('saves'),
            h.path('states'),
          ])).keys,
          unorderedEquals([a.id, b.id, c.id]),
        );
      });

      test('of the root are all, and of an empty path none', () async {
        final a = await item('saves/Zelda.srm');
        await store.createItem('/');
        expect(await under(store, ['/']), {a.id: null});
        expect(await under(store, ['']), isEmpty);
        expect(await under(store, []), isEmpty);
      });

      for (final (platform, folder, within, others) in [
        (
          SavePathPlatform.windows,
          'C:/Games/SAVES',
          r'c:\games\Saves\Snes9x\Zelda.srm',
          [r'C:\Games\Saves2\Zelda.srm', r'D:\Games\Saves\Zelda.srm'],
        ),
        (
          SavePathPlatform.windows,
          r'C:\',
          r'c:\Zelda.srm',
          [r'D:\Zelda.srm', r'\\nas\share\Zelda.srm'],
        ),
        (
          SavePathPlatform.android,
          '/storage/emulated/0/RetroArch/saves',
          '/sdcard/RetroArch/Saves/Zelda.srm',
          ['/sdcard/RetroArch/saves2/Zelda.srm', '/sdcard2/RetroArch/saves/a'],
        ),
        (
          SavePathPlatform.android,
          '/sdcard/RetroArch/saves',
          '/storage/emulated/0/RetroArch/saves/Zelda.srm',
          ['/storage/ABCD-1234/RetroArch/saves/Zelda.srm'],
        ),
      ]) {
        test('go by the paths\' keys: $within is under $folder on '
            '${platform.name}', () async {
          final on = h.storeOn(platform);
          final own = await on.createItem(within);
          for (final other in others) {
            await on.createItem(other);
          }
          expect(await under(on, [folder]), {
            (own as SyncItemOne).item.id: null,
          });
        });
      }
    });

    group('remotes', () {
      test('providers and accounts are kept apart', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(alice, remote(zelda, alice, baseHash: 'alice'));
        await store.saveRemote(bob, remote(zelda, bob, baseHash: 'bob'));
        await store.saveRemote(
          rommNoTime,
          remote(zelda, rommNoTime, baseHash: 'romm 1'),
        );

        expect((await store.remoteOf(zelda.id, alice))!.baseHash, 'alice');
        expect((await store.remoteOf(zelda.id, bob))!.baseHash, 'bob');
        expect(
          (await store.remoteOf(zelda.id, rommNoTime))!.baseHash,
          'romm 1',
        );
        expect(await store.remoteOf(zelda.id, rommNone), isNull);
        expect(await store.remoteOf(zelda.id, neoSyncNone), isNull);
      });

      test('a RomM account read by its exact key only: one with a time is not '
          'one without', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(
          rommNoTime,
          remote(zelda, rommNoTime, baseHash: 'no time'),
        );
        expect(await store.remoteOf(zelda.id, rommTimed), isNull);

        await store.saveRemote(
          rommTimed,
          remote(zelda, rommTimed, baseHash: 'timed'),
        );
        expect((await store.remoteOf(zelda.id, rommTimed))!.baseHash, 'timed');
        expect(
          (await store.remoteOf(zelda.id, rommNoTime))!.baseHash,
          'no time',
        );
        expect(
          (await store.otherRemotes(zelda.id, rommTimed)).map((r) => r.scope),
          [rommNoTime.scopeKey],
        );
      });

      test(
        'a connection with no account has the unscoped remote only',
        () async {
          final zelda = await item('Zelda.srm');
          await store.saveRemote(
            alice,
            remote(zelda, alice, baseHash: 'alice'),
          );
          expect(await store.remoteOf(zelda.id, neoSyncNone), isNull);
          await store.saveRemote(
            neoSyncNone,
            remote(zelda, neoSyncNone, baseHash: 'carried over'),
          );
          expect(
            (await store.remoteOf(zelda.id, neoSyncNone))!.baseHash,
            'carried over',
          );
        },
      );

      test(
        'an account with no remote of its own reads the unscoped one',
        () async {
          final zelda = await item('Zelda.srm');
          await store.saveRemote(
            neoSyncNone,
            remote(zelda, neoSyncNone, baseHash: 'carried over'),
          );
          final read = await store.remoteOf(zelda.id, alice);
          expect(read!.baseHash, 'carried over');
          expect(read.scope, '');
          // Not another provider's.
          expect(await store.remoteOf(zelda.id, rommNoTime), isNull);
        },
      );

      test('an account\'s own remote wins over the unscoped one', () async {
        final zelda = await item('Zelda.srm');
        await h.addRawRemote(remote(zelda, neoSyncNone, baseHash: 'old'));
        await h.addRawRemote(remote(zelda, alice, baseHash: 'own'));
        expect((await store.remoteOf(zelda.id, alice))!.baseHash, 'own');
      });

      test(
        'a whole write claims the unscoped remote, leaving none over',
        () async {
          final zelda = await item('Zelda.srm');
          final carried = await store.saveRemote(
            neoSyncNone,
            remote(zelda, neoSyncNone, baseHash: 'carried over'),
          );
          final id = await store.saveRemote(
            alice,
            remote(zelda, alice, baseHash: 'new'),
          );
          expect(id, carried);

          expect(await store.remoteOf(zelda.id, neoSyncNone), isNull);
          expect(await store.otherRemotes(zelda.id, alice), isEmpty);
          final read = await store.remoteOf(zelda.id, alice);
          expect(read!.id, carried);
          expect(read.scope, alice.scopeKey);
          expect(read.baseHash, 'new');
          // Another account now finds nothing to claim.
          expect(await store.remoteOf(zelda.id, bob), isNull);
        },
      );

      test('a whole write sets a leftover unscoped remote aside: no account '
          'reads it, this one included once its own is dropped', () async {
        final zelda = await item('Zelda.srm');
        final leftover = await h.addRawRemote(
          remote(zelda, neoSyncNone, baseHash: 'carried over'),
        );
        await h.addRawRemote(remote(zelda, alice, baseHash: 'own'));
        // Before the write the fallback still reads it.
        expect((await store.remoteOf(zelda.id, bob))!.id, leftover);

        await store.saveRemote(alice, remote(zelda, alice, baseHash: 'new'));

        expect((await store.remoteOf(zelda.id, alice))!.baseHash, 'new');
        expect(await store.remoteOf(zelda.id, bob), isNull);
        expect(await store.remoteOf(zelda.id, neoSyncNone), isNull);
        final others = await store.otherRemotes(zelda.id, alice);
        expect(others.map((r) => (r.id, r.provider, r.scope, r.baseHash)), [
          (
            leftover,
            'neosync',
            '$setAsideScopePrefix$leftover',
            'carried over',
          ),
        ]);
        expect(SyncScope.parse(others.single.scope), isNull);

        expect(await store.dropRemote(zelda.id, alice), RemoteDrop.remote);
        expect(await store.remoteOf(zelda.id, alice), isNull);
        expect(await store.findItem(h.path('Zelda.srm')), isA<SyncItemOne>());
        expect(
          (await store.otherRemotes(zelda.id, alice)).map((r) => r.scope),
          ['$setAsideScopePrefix$leftover'],
        );
      });

      test('a whole write with no account sets nothing aside', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(alice, remote(zelda, alice));
        await store.saveRemote(neoSyncNone, remote(zelda, neoSyncNone));
        expect((await store.remoteOf(zelda.id, neoSyncNone))!.scope, '');
        expect((await store.remoteOf(zelda.id, alice))!.scope, alice.scopeKey);
      });

      test(
        'a whole write by one provider sets none of the other\'s aside',
        () async {
          final zelda = await item('Zelda.srm');
          await store.saveRemote(rommNone, remote(zelda, rommNone));
          await store.saveRemote(alice, remote(zelda, alice));
          await store.saveRemote(alice, remote(zelda, alice));
          expect((await store.remoteOf(zelda.id, rommNoTime))!.scope, '');
        },
      );

      test('a whole write replaces every field, the provider\'s own file '
          'time, size and cloud time kept as given', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(
          alice,
          remote(
            zelda,
            alice,
            baseHash: 'aa',
            serverId: '7',
            seenHash: 'cc',
            seenLocalToken: 'core',
            seenServerId: '8',
            seenServerTime: 4,
            seenServerSize: 0,
            syncedFileTime: 1,
            syncedFileSize: 2,
            syncedCloudTime: 3,
          ),
        );
        final first = (await store.remoteOf(zelda.id, alice))!;
        expect(first.seenHash, 'cc');
        expect(first.seenLocalToken, 'core');
        expect(first.seenServerId, '8');
        expect(first.seenServerTime, 4);
        expect(first.seenServerSize, 0);
        await store.saveRemote(
          alice,
          remote(
            zelda,
            alice,
            baseHash: 'bb',
            syncedFileTime: 10,
            syncedFileSize: 20,
            syncedCloudTime: 30,
          ),
        );
        final read = (await store.remoteOf(zelda.id, alice))!;
        expect(read.baseHash, 'bb');
        expect(read.serverId, isNull);
        expect(read.seenHash, isNull);
        expect(read.seenLocalToken, isNull);
        expect(read.seenServerId, isNull);
        expect(read.seenServerTime, isNull);
        expect(read.seenServerSize, isNull);
        expect(read.syncedFileTime, 10);
        expect(read.syncedFileSize, 20);
        expect(read.syncedCloudTime, 30);
      });

      test('every field reads back as given, in a new remote and in one '
          'written over', () async {
        final zelda = await item('Zelda.srm');
        for (final n in [100, 200]) {
          final id = await store.saveRemote(
            alice,
            SyncRemote(
              itemId: zelda.id,
              provider: alice.provider,
              scope: alice.scopeKey,
              serverId: '${n + 1}',
              baseRevision: n + 2,
              baseHash: '${n + 3}',
              serverTime: n + 4,
              state: '${n + 5}',
              seenHash: '${n + 6}',
              seenLocalToken: '${n + 7}',
              seenServerId: '${n + 8}',
              seenServerTime: n + 9,
              seenServerSize: n + 10,
              syncedFileTime: n + 11,
              syncedFileSize: n + 12,
              syncedCloudTime: n + 13,
            ),
          );
          final r = (await store.remoteOf(zelda.id, alice))!;
          expect(
            [r.id, r.itemId, r.provider, r.scope],
            [id, zelda.id, alice.provider, alice.scopeKey],
          );
          expect(
            [
              r.serverId,
              r.baseRevision,
              r.baseHash,
              r.serverTime,
              r.state,
              r.seenHash,
              r.seenLocalToken,
              r.seenServerId,
              r.seenServerTime,
              r.seenServerSize,
              r.syncedFileTime,
              r.syncedFileSize,
              r.syncedCloudTime,
            ].map((value) => '$value'),
            [for (var i = 1; i <= 13; i++) '${n + i}'],
          );
        }
      });

      test('a remote of another provider or account is refused', () async {
        final zelda = await item('Zelda.srm');
        await expectLater(
          () => store.saveRemote(alice, remote(zelda, bob)),
          throwsArgumentError,
        );
        await expectLater(
          () => store.saveRemote(rommNoTime, remote(zelda, alice)),
          throwsArgumentError,
        );
        expect(await store.remoteOf(zelda.id, alice), isNull);
        expect(await store.remoteOf(zelda.id, bob), isNull);
      });

      test('a remote of no item is a store error', () async {
        await expectLater(
          () => store.saveRemote(
            alice,
            SyncRemote(itemId: 999, provider: 'neosync', scope: alice.scopeKey),
          ),
          throwsA(isA<SyncRecordException>()),
        );
      });

      for (final (what, scope) in [
        ('given to another account', bob.scopeKey),
        ('set aside', '${setAsideScopePrefix}4'),
      ]) {
        test('a remote $what since it was read is not written over, nor '
            'another added', () async {
          final zelda = await item('Zelda.srm');
          final id = await h.addRawRemote(
            SyncRemote(
              itemId: zelda.id,
              provider: 'neosync',
              scope: scope,
              baseHash: 'aa',
            ),
          );
          await expectLater(
            () => store.saveRemote(
              alice,
              SyncRemote(
                id: id,
                itemId: zelda.id,
                provider: 'neosync',
                scope: alice.scopeKey,
                baseHash: 'bb',
              ),
            ),
            throwsA(isA<SyncRecordException>()),
          );
          expect(await store.remoteOf(zelda.id, alice), isNull);
          expect(
            (await store.otherRemotes(
              zelda.id,
              alice,
            )).map((r) => (r.id, r.scope, r.baseHash)),
            [(id, scope, 'aa')],
          );
        });
      }

      test('a remote read as unscoped, or as the account\'s own, is written '
          'over', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(neoSyncNone, remote(zelda, neoSyncNone));
        for (final hash in ['aa', 'bb']) {
          final read = (await store.remoteOf(zelda.id, alice))!;
          final id = await store.saveRemote(
            alice,
            SyncRemote(
              id: read.id,
              itemId: zelda.id,
              provider: 'neosync',
              scope: alice.scopeKey,
              baseHash: hash,
            ),
          );
          expect(id, read.id);
          expect((await store.remoteOf(zelda.id, alice))!.baseHash, hash);
        }
      });

      test('the other remotes are every other provider\'s and account\'s, '
          'set-aside ones included, with their keys as stored', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(alice, remote(zelda, alice));
        await store.saveRemote(bob, remote(zelda, bob));
        await store.saveRemote(rommNoTime, remote(zelda, rommNoTime));
        await h.addRawRemote(
          SyncRemote(itemId: zelda.id, provider: 'romm', scope: 'set-aside:4'),
        );
        await store.saveRemote(rommNone, remote(zelda, rommNone));
        expect(SyncScope.parse('set-aside:4'), isNull);

        final others = await store.otherRemotes(zelda.id, alice);
        expect(
          others.map((r) => (r.provider, r.scope)),
          unorderedEquals([
            ('neosync', bob.scopeKey),
            ('romm', rommNoTime.scopeKey),
            ('romm', 'set-aside:4'),
            ('romm', ''),
          ]),
        );
      });

      test('when the account reads the unscoped remote, that one is not '
          '"other"', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(neoSyncNone, remote(zelda, neoSyncNone));
        await store.saveRemote(bob, remote(zelda, bob));
        expect(
          (await store.otherRemotes(zelda.id, alice)).map((r) => r.scope),
          [bob.scopeKey],
        );
      });

      test('dropping a remote leaves the others, and the item while it has '
          'any', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(alice, remote(zelda, alice));
        await store.saveRemote(bob, remote(zelda, bob));
        await store.saveRemote(rommNoTime, remote(zelda, rommNoTime));
        await h.addRawRemote(
          SyncRemote(itemId: zelda.id, provider: 'romm', scope: 'set-aside:4'),
        );

        expect(await store.dropRemote(zelda.id, alice), RemoteDrop.remote);
        expect(await store.remoteOf(zelda.id, alice), isNull);
        expect(await store.remoteOf(zelda.id, bob), isNotNull);
        expect(await store.remoteOf(zelda.id, rommNoTime), isNotNull);
        expect(
          (await store.otherRemotes(zelda.id, alice)).map((r) => r.scope),
          unorderedEquals([bob.scopeKey, rommNoTime.scopeKey, 'set-aside:4']),
        );
        expect(await store.findItem(h.path('Zelda.srm')), isA<SyncItemOne>());
        expect(await store.dropRemote(zelda.id, alice), RemoteDrop.none);
      });

      test('dropping the last remote drops the item', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(alice, remote(zelda, alice));
        expect(
          await store.dropRemote(zelda.id, alice),
          RemoteDrop.remoteAndItem,
        );
        expect(await store.findItem(h.path('Zelda.srm')), isA<SyncItemNone>());
      });

      test('a remote set aside keeps its item', () async {
        final zelda = await item('Zelda.srm');
        await store.saveRemote(rommNoTime, remote(zelda, rommNoTime));
        await h.addRawRemote(
          SyncRemote(itemId: zelda.id, provider: 'romm', scope: 'set-aside:4'),
        );
        expect(await store.dropRemote(zelda.id, rommNoTime), RemoteDrop.remote);
        expect(await store.findItem(h.path('Zelda.srm')), isA<SyncItemOne>());
      });
    });

    group('when the record can\'t be reached', () {
      late SyncItem zelda;

      setUp(() async {
        zelda = await item('Zelda.srm');
        await store.setIdentity(
          zelda.id,
          GameSaveIdentity(
            GameKey.stem('snes', 'Zelda'),
            SaveKind.save,
            '.srm',
          ),
        );
        await store.saveRemote(alice, remote(zelda, alice, baseHash: 'aa'));
      });

      final reads = <String, Future<Object?> Function(SyncRecordStore)>{
        'finding an item': (s) => s.findItem(h.path('Zelda.srm')),
        'the items of a game': (s) =>
            s.itemsOfGame(GameKey.stem('snes', 'Zelda')),
        'the items of an identity': (s) => s.itemsOf(
          GameSaveIdentity(
            GameKey.stem('snes', 'Zelda'),
            SaveKind.save,
            '.srm',
          ),
        ),
        'the items of a folder': (s) => s.itemsOfFolder('dolphin'),
        'the items under a folder': (s) => s.itemsUnder([h.path('')]),
        'the remotes under a folder': (s) =>
            s.remotesUnder([h.path('')], alice),
        'the connection\'s remote': (s) => s.remoteOf(zelda.id, alice),
        'the other remotes': (s) => s.otherRemotes(zelda.id, alice),
        'the identity of an item': (s) => s.identityOf(zelda.id),
      };
      for (final MapEntry(key: what, value: read) in reads.entries) {
        test('$what throws, never "no record"', () async {
          h.failNext();
          await expectLater(
            () => read(store),
            throwsA(isA<SyncRecordException>()),
          );
          // The next call reaches it again.
          await read(store);
        });
      }

      final writes = <String, Future<Object?> Function(SyncRecordStore)>{
        'creating an item': (s) => s.createItem(h.path('Mario.srm')),
        'setting an identity': (s) => s.setIdentity(zelda.id, null),
        'setting a file check': (s) =>
            s.setFileCheck(zelda.id, fileTime: 9, fileSize: 9, fileHash: 'ff'),
        'saving a remote': (s) =>
            s.saveRemote(alice, remote(zelda, alice, baseHash: 'bb')),
        'claiming the unscoped remote': (s) =>
            s.saveRemote(bob, remote(zelda, bob, baseHash: 'bb')),
        'dropping a remote': (s) => s.dropRemote(zelda.id, alice),
        'moving an item': (s) => s.moveItem(zelda.id, h.path('Zelda2.srm')),
      };
      for (final MapEntry(key: what, value: write) in writes.entries) {
        test('$what throws and changes nothing', () async {
          if (what == 'claiming the unscoped remote') {
            await store.saveRemote(neoSyncNone, remote(zelda, neoSyncNone));
          }
          Future<Object> snapshot() async {
            final lookups = <String>[];
            for (final name in ['Zelda.srm', 'Zelda2.srm', 'Mario.srm']) {
              final found = await store.findItem(h.path(name));
              lookups.add(switch (found) {
                SyncItemNone() => 'none',
                SyncItemOne(:final item) =>
                  '${item.id} ${item.path} ${item.fileTime} ${item.fileHash}',
                SyncItemAmbiguous() => 'ambiguous',
              });
            }
            String describe(SyncRemote? r) => r == null
                ? 'none'
                : '${r.id} ${r.provider} ${r.scope} ${r.baseHash}';
            return [
              ...lookups,
              describe(await store.remoteOf(zelda.id, alice)),
              describe(await store.remoteOf(zelda.id, bob)),
              describe(await store.remoteOf(zelda.id, neoSyncNone)),
              (await store.otherRemotes(zelda.id, alice)).map(describe).join(),
              '${await store.identityOf(zelda.id)}',
              (await store.itemsOfGame(GameKey.stem('snes', 'Zelda'))).values
                  .expand((items) => items)
                  .map((i) => i.id)
                  .join(','),
            ].join('\n');
          }

          final before = await snapshot();
          h.failNext();
          await expectLater(
            () => write(store),
            throwsA(isA<SyncRecordException>()),
          );
          expect(await snapshot(), before);
        });
      }
    });
  });
}

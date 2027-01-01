import 'package:neostation/utils/addon_folder.dart';
import 'package:test/test.dart';

void main() {
  group('isAddOnFolderName', () {
    test('matches conventional add-on folder names case-insensitively', () {
      for (final name in [
        'dlc',
        'DLC',
        'dlcs',
        'update',
        'Updates',
        'patch',
        'Patches',
        'addon',
        'add-on',
        'Add-Ons',
        'addons',
        'mod',
        'Mods',
      ]) {
        expect(isAddOnFolderName(name), isTrue, reason: name);
      }
    });

    test('does not match game folders whose title contains add-on words', () {
      for (final name in [
        'DLC Quest',
        'Mario Kart 8',
        'Update Simulator',
        'ModNation Racers',
        'switch',
      ]) {
        expect(isAddOnFolderName(name), isFalse, reason: name);
      }
    });
  });

  group('isInAddOnSubfolder', () {
    test('detects add-on subfolders strictly below systemRoots', () {
      const roots = ['/roms/switch'];
      expect(
        isInAddOnSubfolder(
          '/roms/switch/Mario/dlc/pack.nsp',
          systemRoots: roots,
        ),
        isTrue,
      );
      expect(
        isInAddOnSubfolder(
          '/roms/switch/Mario/update/v1.2.nsz',
          systemRoots: roots,
        ),
        isTrue,
      );
      expect(
        isInAddOnSubfolder(
          '/roms/switch/updates/patch.nsp',
          systemRoots: roots,
        ),
        isTrue,
      );
      expect(
        isInAddOnSubfolder('/roms/switch/Mario/game.nsp', systemRoots: roots),
        isFalse,
      );
      expect(
        isInAddOnSubfolder('/roms/switch/DLC Quest.nsp', systemRoots: roots),
        isFalse,
      );
    });

    test('ignores ancestor folders outside systemRoots', () {
      expect(
        isInAddOnSubfolder(
          '/home/alice/updates/roms/switch/Zelda.nsp',
          systemRoots: const ['/home/alice/updates/roms/switch'],
        ),
        isFalse,
      );
      expect(
        isInAddOnSubfolder(
          '/home/alice/dlc/roms/switch/Mario/game.nsp',
          systemRoots: const ['/home/alice/dlc/roms/switch'],
        ),
        isFalse,
      );
    });

    test('handles Windows paths and URL-encoded Android SAF content URIs', () {
      expect(
        isInAddOnSubfolder(
          r'D:\ROMs\Nintendo Switch\Zelda\Updates\v1.2.nsp',
          systemRoots: const [r'd:\ROMs\Nintendo Switch'],
        ),
        isTrue,
      );

      const safRoot =
          'content://com.android.externalstorage.documents/tree/'
          'primary%3AROMs/document/primary%3AROMs%2Fswitch';
      const safUpdate =
          'content://com.android.externalstorage.documents/tree/'
          'primary%3AROMs/document/'
          'primary%3AROMs%2Fswitch%2FMario%2Fupdate%2Fpatch.nsz';
      const safBase =
          'content://com.android.externalstorage.documents/tree/'
          'primary%3AROMs/document/'
          'primary%3AROMs%2Fswitch%2FMario%2Fgame.nsp';

      expect(
        isInAddOnSubfolder(safUpdate, systemRoots: const [safRoot]),
        isTrue,
      );
      expect(
        isInAddOnSubfolder(safBase, systemRoots: const [safRoot]),
        isFalse,
      );
    });

    test('uses fallbackSystemFolders when systemRoots is omitted', () {
      const fallback = ['switch', 'nintendo switch'];
      expect(
        isInAddOnSubfolder(
          '/mnt/updates/switch/Mario/dlc/pack.nsz',
          fallbackSystemFolders: fallback,
        ),
        isTrue,
      );
      expect(
        isInAddOnSubfolder(
          '/mnt/updates/switch/Mario/game.nsp',
          fallbackSystemFolders: fallback,
        ),
        isFalse,
      );
    });
  });
}

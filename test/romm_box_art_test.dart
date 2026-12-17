import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/screens/romm_screen/romm_rom_grid.dart';
import 'package:neostation/services/romm/romm_box_art.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/utils/cover_decode.dart';

RommService _service() {
  final s = RommService();
  s.configure(
    serverUrl: 'https://romm.local',
    username: 'testuser',
    password: 's3cret',
  );
  return s;
}

RommRom _rom({
  int id = 1,
  String platformSlug = 'snes',
  String? box2dPath,
  String? urlCover,
  String? pathCoverLarge,
  String? pathCoverSmall,
}) => RommRom(
  id: id,
  name: 'Game $id',
  platformId: 1,
  platformSlug: platformSlug,
  fsName: 'game$id.sfc',
  fsNameNoExt: 'game$id',
  fsExtension: 'sfc',
  box2dPath: box2dPath,
  urlCover: urlCover,
  pathCoverLarge: pathCoverLarge,
  pathCoverSmall: pathCoverSmall,
);

const _box = '/assets/romm/resources/roms/1/1/box2d/box2d.png';

void main() {
  group('RommRom.box2dPathFrom', () {
    test('reads ScreenScraper box art and serves it from the resources '
        'folder', () {
      expect(
        RommRom.box2dPathFrom({
          'ss_metadata': {'box2d_path': 'roms/1/1/box2d/box2d.png'},
        }),
        _box,
      );
    });

    test('prefers ScreenScraper, then the gamelist, then LaunchBox', () {
      expect(
        RommRom.box2dPathFrom({
          'launchbox_metadata': {'box2d_path': 'lb.png'},
          'gamelist_metadata': {'box2d_path': 'gl.png'},
          'ss_metadata': {'box2d_path': 'ss.png'},
        }),
        '/assets/romm/resources/ss.png',
      );
      expect(
        RommRom.box2dPathFrom({
          'launchbox_metadata': {'box2d_path': 'lb.png'},
          'gamelist_metadata': {'box2d_path': 'gl.png'},
          'ss_metadata': {'box2d_path': null},
        }),
        '/assets/romm/resources/gl.png',
      );
      expect(
        RommRom.box2dPathFrom({
          'launchbox_metadata': {'box2d_path': 'lb.png'},
          'ss_metadata': {'box2d_path': '  '},
        }),
        '/assets/romm/resources/lb.png',
      );
    });

    test('leaves absolute paths and URLs as they are', () {
      expect(
        RommRom.box2dPathFrom({
          'ss_metadata': {'box2d_path': _box},
        }),
        _box,
      );
      expect(
        RommRom.box2dPathFrom({
          'ss_metadata': {'box2d_path': 'https://cdn.example/box.png'},
        }),
        'https://cdn.example/box.png',
      );
    });

    test('is null for a ROM with no box art, or an older server that sends '
        'no metadata blocks', () {
      expect(RommRom.box2dPathFrom({}), isNull);
      expect(RommRom.box2dPathFrom({'ss_metadata': null}), isNull);
      expect(
        RommRom.box2dPathFrom({
          'ss_metadata': {'box2d_url': 'https://screenscraper.fr/x'},
        }),
        isNull,
      );
    });

    test('fromJson keeps it on the ROM', () {
      final rom = RommRom.fromJson({
        'id': 7,
        'name': 'Super Game',
        'ss_metadata': {'box2d_path': 'roms/1/1/box2d/box2d.png'},
      });
      expect(rom.box2dPath, _box);
    });
  });

  group('RommService.gridCoverUrlCandidates', () {
    test('tries the box art first, then the usual tile covers', () {
      final s = _service();
      final rom = _rom(
        box2dPath: _box,
        urlCover: 'https://images.igdb.com/cover.jpg',
        pathCoverLarge: '/assets/large.png',
        pathCoverSmall: '/assets/small.png',
      );
      expect(s.gridCoverUrlCandidates(rom), [
        'https://romm.local$_box',
        ...s.tileCoverUrlCandidates(rom),
      ]);
    });

    test('is the tile covers alone for a ROM with no box art', () {
      final s = _service();
      final rom = _rom(pathCoverSmall: '/assets/small.png');
      expect(s.gridCoverUrlCandidates(rom), s.tileCoverUrlCandidates(rom));
    });
  });

  group('RommBoxArt.tileHOverW', () {
    List<RommRom> roms(int n, {String slug = 'snes', bool box = true}) => [
      for (var i = 0; i < n; i++)
        _rom(id: i, platformSlug: slug, box2dPath: box ? _box : null),
    ];

    test('an empty view keeps the cover shape', () {
      expect(RommBoxArt.tileHOverW(const []), RommBoxArt.coverHOverW);
    });

    test('games with box art take their system\'s box shape', () {
      expect(RommBoxArt.tileHOverW(roms(10)), 0.72); // SNES: wide
      expect(RommBoxArt.tileHOverW(roms(10, slug: 'gb')), 1.0);
      expect(RommBoxArt.tileHOverW(roms(10, slug: 'switch')), 1.6);
    });

    test('a system with no entry uses the cover shape', () {
      expect(
        RommBoxArt.tileHOverW(roms(10, slug: 'genesis')),
        RommBoxArt.coverHOverW,
      );
    });

    test('games without box art keep the cover shape whatever the system, '
        'since their covers are all tall', () {
      expect(
        RommBoxArt.tileHOverW(roms(10, box: false)),
        RommBoxArt.coverHOverW,
      );
    });

    test('needs box art on at least half of the view', () {
      final half = [...roms(5), ...roms(5, box: false)];
      expect(RommBoxArt.tileHOverW(half), 0.72);
      final fewer = [...roms(4), ...roms(6, box: false)];
      expect(RommBoxArt.tileHOverW(fewer), RommBoxArt.coverHOverW);
    });

    test('a mixed collection takes its most common system', () {
      final mixed = [...roms(3, slug: 'gb'), ...roms(5, slug: 'snes')];
      expect(RommBoxArt.tileHOverW(mixed), 0.72);
    });

    test('only the first page decides, so more pages never reshape the '
        'rows already shown', () {
      final first = roms(RommBoxArt.sampleSize);
      final more = [...first, ...roms(RommBoxArt.sampleSize * 3, slug: 'gb')];
      expect(RommBoxArt.tileHOverW(more), RommBoxArt.tileHOverW(first));
    });
  });

  group('RommBoxArt.listThumbHOverW', () {
    test('is null for a view without box art, so the list keeps its square '
        'thumbnail', () {
      expect(RommBoxArt.listThumbHOverW(const []), isNull);
      expect(
        RommBoxArt.listThumbHOverW([for (var i = 1; i <= 4; i++) _rom(id: i)]),
        isNull,
      );
    });

    test('matches the grid tile shape for a view of box art', () {
      final roms = [for (var i = 1; i <= 4; i++) _rom(id: i, box2dPath: _box)];
      expect(RommBoxArt.listThumbHOverW(roms), 0.72);
      expect(RommBoxArt.tileHOverW(roms), 0.72);
    });
  });

  group('rommGridColumns', () {
    test('shows one column fewer than the library at each card size', () {
      expect(rommGridColumns('XS'), 7);
      expect(rommGridColumns('S'), 6);
      expect(rommGridColumns('M'), 5);
      expect(rommGridColumns('L'), 4);
      expect(rommGridColumns('XL'), 3);
    });

    test('an unknown size gets the default size\'s columns', () {
      expect(rommGridColumns('?'), 5);
    });
  });

  group('coverDecodeHint under BoxFit.contain', () {
    // Contain paints a source of aspect a (w/h) into a W x H box at
    // min(W, H*a) x min(H, W/a). The hint must never decode below that, or
    // the box art would be upscaled and blur.
    void expectSharp(double w, double h, double srcW, double srcH) {
      final hint = coverDecodeHint(
        logicalWidth: w,
        logicalHeight: h,
        devicePixelRatio: 1,
      );
      final a = srcW / srcH;
      final paintedW = math.min(w, h * a);
      final decodedW = hint.cacheWidth?.toDouble() ?? hint.cacheHeight! * a;
      expect(
        decodedW,
        greaterThanOrEqualTo(paintedW - 1e-6),
        reason: '${srcW}x$srcH in ${w}x$h',
      );
    }

    test('a wide SNES tile never decodes art below its painted size', () {
      const w = 200.0, h = 144.0; // 0.72 h/w
      for (final (sw, sh) in [
        (1000.0, 700.0),
        (264.0, 374.0),
        (500.0, 500.0),
      ]) {
        expectSharp(w, h, sw, sh);
      }
    });

    test('a tall Switch tile never decodes art below its painted size', () {
      const w = 200.0, h = 320.0; // 1.6 h/w
      for (final (sw, sh) in [
        (1000.0, 700.0),
        (264.0, 374.0),
        (300.0, 600.0),
      ]) {
        expectSharp(w, h, sw, sh);
      }
    });
  });
}

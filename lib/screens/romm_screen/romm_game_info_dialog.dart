import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../l10n/app_locale.dart';
import '../../models/romm_rom.dart';
import '../../models/romm_rom_detail.dart';
import '../../providers/romm_provider.dart';
import '../../services/gamepad/gamepad_navigation_manager.dart';
import '../../services/romm/romm_cover_image_provider.dart';
import '../../utils/gamepad_nav.dart';
import '../../widgets/core_footer.dart' show GamepadControl;
import '../../widgets/romm_sync_banner.dart' show rommFormatBytes;
import '../secondary_screen/now_playing_helpers.dart' show formatPlayTime;
import 'romm_rom_card.dart' show rommFocusDecoration;

/// The game info panel of the RomM browser: what RomM knows about one game,
/// shown before the user decides to download it (#894).
///
/// It opens from Start on a ROM tile. The tile's own fields (name, platform,
/// genres, year, size) show at once, and the rest arrives with one request to
/// RomM's detail endpoint: description, companies, series, modes, players,
/// ratings, HowLongToBeat times, other names and screenshots. Anything RomM
/// has no value for is left out rather than shown blank. The user's RomM
/// playtime across devices is fetched alongside it.
///
/// Controls: up and down scroll the details; past the end, down moves the
/// focus onto the screenshots (left and right pick one, A enlarges it) and
/// then onto the Close and Download buttons. While no screenshot or button
/// has the focus, A runs [onConfirm] (download, or cancel one in flight) and
/// closes the panel. B always closes it. Like every dialog in the app it
/// pushes its own gamepad layer, so the grid behind it stays still.
class RommGameInfoDialog extends StatefulWidget {
  final RommRom rom;
  final RommProvider provider;

  /// The browser's download action for [rom]: starts a download, links a
  /// copy already on disk, or cancels a download in flight.
  final VoidCallback onConfirm;

  /// The user's ROM folders, to tell whether [rom] is already on disk.
  final List<String> romFolders;

  const RommGameInfoDialog({
    super.key,
    required this.rom,
    required this.provider,
    required this.onConfirm,
    required this.romFolders,
  });

  /// Opens the panel for [rom] over the browser.
  static Future<void> show(
    BuildContext context, {
    required RommRom rom,
    required RommProvider provider,
    required VoidCallback onConfirm,
    required List<String> romFolders,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => RommGameInfoDialog(
        rom: rom,
        provider: provider,
        onConfirm: onConfirm,
        romFolders: romFolders,
      ),
    );
  }

  @override
  State<RommGameInfoDialog> createState() => _RommGameInfoDialogState();
}

/// Where the controller's focus is in the panel.
enum _InfoFocus { body, media, actions }

class _RommGameInfoDialogState extends State<RommGameInfoDialog> {
  static const _layerId = 'romm_game_info_dialog';

  /// The most screenshots the panel shows.
  static const _maxShots = 6;

  _InfoFocus _focus = _InfoFocus.body;
  int _shotIndex = 0;

  /// In the button row: Close (true) or Download (false).
  bool _closeFocused = false;

  /// The detail's screenshots once it answers, with a key each so the focused
  /// one can be scrolled into view.
  List<String> _shots = const [];
  List<GlobalKey> _shotKeys = const [];

  late final GamepadNavigation _gamepadNav;
  final ScrollController _scroll = ScrollController();
  late final Future<RommRomDetail?> _detail;
  late final Future<int?> _playtime;
  late final Future<bool> _onDisk;

  @override
  void initState() {
    super.initState();
    // Both requests start once, when the panel opens. Kept in State so a
    // rebuild (a download tick, say) never asks the server again.
    _detail = widget.provider.loadRomInfo(widget.rom);
    _playtime = widget.provider.rommPlaytimeSeconds(widget.rom);
    // The same on-disk check the tile makes, so the button matches its tick.
    _onDisk = widget.provider.isDownloadedCached(widget.rom, widget.romFolders);
    _detail.then<void>((detail) {
      if (!mounted || detail == null || detail.screenshots.isEmpty) return;
      setState(() {
        _shots = detail.screenshots.take(_maxShots).toList();
        _shotKeys = [for (final _ in _shots) GlobalKey()];
      });
    }, onError: (Object _) {});
    _gamepadNav = GamepadNavigation(
      onNavigateUp: _navigateUp,
      onNavigateDown: _navigateDown,
      onNavigateLeft: () => _navigateSideways(-1),
      onNavigateRight: () => _navigateSideways(1),
      onSelectItem: _activate,
      onBack: _close,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _layerId,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(_layerId);
    _gamepadNav.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Scrolls the details a third of the visible height, so a long description
  /// can be read with the D-pad.
  void _scrollBy(int direction) {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final target = (pos.pixels + direction * pos.viewportDimension / 3).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  bool get _scrolledToEnd =>
      !_scroll.hasClients ||
      _scroll.position.pixels >= _scroll.position.maxScrollExtent - 1;

  /// Down scrolls the details; at their end it steps onto the screenshots,
  /// then onto the buttons.
  void _navigateDown() {
    switch (_focus) {
      case _InfoFocus.body:
        if (!_scrolledToEnd) {
          _scrollBy(1);
        } else if (_shots.isNotEmpty) {
          _focusShot(_shotIndex);
        } else {
          setState(() => _focus = _InfoFocus.actions);
        }
      case _InfoFocus.media:
        setState(() => _focus = _InfoFocus.actions);
      case _InfoFocus.actions:
        break;
    }
  }

  void _navigateUp() {
    switch (_focus) {
      case _InfoFocus.body:
        _scrollBy(-1);
      case _InfoFocus.media:
        setState(() => _focus = _InfoFocus.body);
      case _InfoFocus.actions:
        if (_shots.isNotEmpty) {
          _focusShot(_shotIndex);
        } else {
          setState(() => _focus = _InfoFocus.body);
        }
    }
  }

  void _navigateSideways(int direction) {
    switch (_focus) {
      case _InfoFocus.body:
        break;
      case _InfoFocus.media:
        _focusShot((_shotIndex + direction).clamp(0, _shots.length - 1));
      case _InfoFocus.actions:
        setState(() => _closeFocused = direction < 0);
    }
  }

  /// A: enlarges the focused screenshot, presses the focused button, or
  /// downloads while the details have the focus.
  void _activate() {
    switch (_focus) {
      case _InfoFocus.media:
        _openShot(_shotIndex);
      case _InfoFocus.actions:
        _closeFocused ? _close() : _confirm();
      case _InfoFocus.body:
        _confirm();
    }
  }

  void _focusShot(int index) {
    setState(() {
      _focus = _InfoFocus.media;
      _shotIndex = index;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _shotKeys[index].currentContext;
      if (target == null || !target.mounted) return;
      // Walks every scrollable above it: the strip and the details.
      Scrollable.ensureVisible(
        target,
        alignment: 0.5,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  String _shotUrl(String pathOrUrl) {
    if (pathOrUrl.startsWith('http')) return pathOrUrl;
    final base = widget.provider.service.baseUrl;
    return '$base${pathOrUrl.startsWith('/') ? '' : '/'}$pathOrUrl';
  }

  void _openShot(int index) {
    if (index < 0 || index >= _shots.length) return;
    _RommScreenshotViewer.show(
      context,
      urls: [for (final s in _shots) _shotUrl(s)],
      provider: widget.provider,
      initialIndex: index,
    );
  }

  void _close() {
    if (mounted) Navigator.of(context).pop();
  }

  /// Closes the panel first, then runs the download action, so its progress
  /// shows on the tile the user returns to.
  void _confirm() {
    if (!mounted) return;
    Navigator.of(context).pop();
    widget.onConfirm();
  }

  String _t(String key) => key.getString(context);

  // The ROM's own name, else the provider's platform with its id, else the slug.
  String get _platformLabel {
    final rom = widget.rom;
    final provider = widget.provider;
    final named = rom.platformName;
    if (named != null && named.isNotEmpty) return named;
    for (final platform in provider.platforms) {
      if (platform.id == rom.platformId) return platform.name;
    }
    final current = provider.currentPlatform;
    if (current != null && current.id == rom.platformId) return current.name;
    return rom.platformSlug;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Dialog(
      backgroundColor: theme.cardColor,
      insetPadding: EdgeInsets.symmetric(horizontal: 32.r, vertical: 20.r),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12.r),
        side: BorderSide(color: scheme.primary.withValues(alpha: 0.3)),
      ),
      child: Padding(
        padding: EdgeInsets.all(14.r),
        child: Column(
          children: [
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 200.r,
                    child: _BoxArt(rom: widget.rom, provider: widget.provider),
                  ),
                  SizedBox(width: 16.r),
                  Expanded(
                    child: FutureBuilder<RommRomDetail?>(
                      future: _detail,
                      builder: (context, snapshot) => _buildDetails(
                        theme,
                        snapshot.data,
                        loading:
                            snapshot.connectionState != ConnectionState.done,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(height: 10.r),
            _buildActions(theme),
          ],
        ),
      ),
    );
  }

  Widget _buildDetails(
    ThemeData theme,
    RommRomDetail? detail, {
    required bool loading,
  }) {
    final scheme = theme.colorScheme;
    final rom = widget.rom;
    final muted = scheme.onSurface.withValues(alpha: 0.7);

    // The tile's own fields fill in until (or if) the detail answers.
    final genres = detail?.genres.isNotEmpty == true
        ? detail!.genres
        : rom.genres;
    final companies = detail?.companies.isNotEmpty == true
        ? detail!.companies
        : rom.companies;
    final year = detail?.releaseDate != null
        ? detail!.releaseDate!.year.toString()
        : rom.releaseYear;

    final subtitle = [
      _platformLabel,
      ?year,
      if (rom.fsSizeBytes > 0) rommFormatBytes(rom.fsSizeBytes),
      if (detail != null && detail.regions.isNotEmpty)
        detail.regions.join(', '),
    ].join(' · ');

    final facts = <(String, String)>[
      if (companies.isNotEmpty) (_t(AppLocale.developer), companies.join(', ')),
      if (detail?.playerCount != null)
        (_t(AppLocale.rommInfoPlayers), detail!.playerCount!),
      if (detail != null && detail.gameModes.isNotEmpty)
        (_t(AppLocale.rommInfoModes), detail.gameModes.join(', ')),
      if (detail?.averageRating != null)
        (
          _t(AppLocale.rommInfoRating),
          '${detail!.averageRating!.toStringAsFixed(1)} / 10',
        ),
      if (detail != null && detail.ageRatings.isNotEmpty)
        (_t(AppLocale.rommInfoAgeRating), detail.ageRatings.join(', ')),
      if (detail != null && detail.franchises.isNotEmpty)
        (_t(AppLocale.rommInfoSeries), detail.franchises.join(', ')),
      if (detail != null && detail.hasTimeToBeat)
        (_t(AppLocale.rommInfoTimeToBeat), _timeToBeat(detail)),
      if (rom.hasRetroAchievements)
        (_t(AppLocale.achievements), '${rom.raTotalAchievements}'),
      if (detail != null && detail.alternativeNames.isNotEmpty)
        (_t(AppLocale.rommInfoAlsoKnownAs), detail.alternativeNames.join(', ')),
    ];

    return SingleChildScrollView(
      controller: _scroll,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            rom.name,
            style: theme.textTheme.titleMedium?.copyWith(
              fontSize: 16.r,
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
            ),
          ),
          SizedBox(height: 4.r),
          Text(
            subtitle,
            style: TextStyle(fontSize: 11.r, color: muted),
          ),
          if (genres.isNotEmpty) ...[
            SizedBox(height: 8.r),
            Wrap(
              spacing: 6.r,
              runSpacing: 6.r,
              children: [for (final g in genres) _chip(theme, g)],
            ),
          ],
          SizedBox(height: 10.r),
          for (final (label, value) in facts) _factRow(theme, label, value),
          // Keyed: the fact rows above it come and go as the detail loads,
          // and the key keeps this the same element (and its answer) when
          // its position in the column moves.
          FutureBuilder<int?>(
            key: const ValueKey('romm-info-playtime'),
            future: _playtime,
            builder: (context, snapshot) {
              final seconds = snapshot.data;
              if (seconds == null || seconds <= 0) {
                return const SizedBox.shrink();
              }
              return _factRow(
                theme,
                _t(AppLocale.playTime),
                formatPlayTime(seconds, _t),
              );
            },
          ),
          SizedBox(height: 10.r),
          if (loading)
            Padding(
              padding: EdgeInsets.symmetric(vertical: 12.r),
              child: Center(
                child: SizedBox(
                  width: 20.r,
                  height: 20.r,
                  child: const CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else
            Text(
              detail?.summary ??
                  (detail == null
                      ? _t(AppLocale.rommInfoUnavailable)
                      : _t(AppLocale.rommInfoNoDescription)),
              style: TextStyle(fontSize: 11.r, color: muted, height: 1.4),
            ),
          if (_shots.isNotEmpty) ...[
            SizedBox(height: 12.r),
            SizedBox(
              height: 100.r,
              // A plain row, not a lazy list: every screenshot is built, so
              // the focused one can always be scrolled into view.
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (var i = 0; i < _shots.length; i++) ...[
                      if (i > 0) SizedBox(width: 8.r),
                      _screenshot(theme, i),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// "Main 12h · +Extras 18h · 100% 30h", for whichever HowLongToBeat gave.
  String _timeToBeat(RommRomDetail detail) {
    String part(String key, int? seconds) =>
        '${_t(key)} ${formatPlayTime(seconds, _t)}';
    return [
      if (detail.hltbMainSeconds != null)
        part(AppLocale.rommInfoHltbMain, detail.hltbMainSeconds),
      if (detail.hltbExtraSeconds != null)
        part(AppLocale.rommInfoHltbExtra, detail.hltbExtraSeconds),
      if (detail.hltbCompletionistSeconds != null)
        part(
          AppLocale.rommInfoHltbCompletionist,
          detail.hltbCompletionistSeconds,
        ),
    ].join(' · ');
  }

  Widget _chip(ThemeData theme, String text) {
    final scheme = theme.colorScheme;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8.r, vertical: 3.r),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(10.r),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 10.r, color: scheme.primary),
      ),
    );
  }

  Widget _factRow(ThemeData theme, String label, String value) {
    final scheme = theme.colorScheme;
    return Padding(
      padding: EdgeInsets.only(bottom: 4.r),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110.r,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11.r,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface.withValues(alpha: 0.55),
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(fontSize: 11.r, color: scheme.onSurface),
            ),
          ),
        ],
      ),
    );
  }

  /// One screenshot in the strip, ringed while the controller is on it; A
  /// or a tap enlarges it.
  Widget _screenshot(ThemeData theme, int index) {
    final service = widget.provider.service;
    final focused = _focus == _InfoFocus.media && _shotIndex == index;
    return GestureDetector(
      key: _shotKeys[index],
      onTap: () => _openShot(index),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: EdgeInsets.all(2.r),
        decoration: rommFocusDecoration(
          theme.colorScheme,
          focused,
          radius: 8,
          fill: false,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6.r),
          child: AspectRatio(
            aspectRatio: 4 / 3,
            child: Container(
              color: theme.colorScheme.surface,
              child: Image(
                image: ResizeImage(
                  RommCoverImage(_shotUrl(_shots[index]), service),
                  height: (96.r * MediaQuery.devicePixelRatioOf(context))
                      .ceil(),
                ),
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// A button of the action row, ringed while the controller is on it.
  Widget _focusRing(ThemeData theme, bool focused, Widget child) =>
      AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: EdgeInsets.all(2.r),
        decoration: rommFocusDecoration(
          theme.colorScheme,
          focused,
          radius: 8,
          fill: false,
        ),
        child: child,
      );

  Widget _buildActions(ThemeData theme) {
    final scheme = theme.colorScheme;
    return ListenableBuilder(
      listenable: widget.provider,
      builder: (context, _) => FutureBuilder<bool>(
        future: _onDisk,
        builder: (context, onDisk) {
          final download = widget.provider.downloadFor(widget.rom.id);
          final String confirmLabel;
          if (download?.status == RommDownloadStatus.downloading) {
            confirmLabel = _t(AppLocale.cancel);
          } else if (download?.status == RommDownloadStatus.completed ||
              onDisk.data == true) {
            // A still runs _confirm: the browser links an on-disk copy or
            // says it is already downloaded.
            confirmLabel = _t(AppLocale.rommDownloaded);
          } else {
            confirmLabel = _t(AppLocale.download);
          }
          return Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              _focusRing(
                theme,
                _focus == _InfoFocus.actions && _closeFocused,
                GamepadControl(
                  label: _t(AppLocale.close),
                  iconPath: 'assets/images/gamepad/Xbox_B_button.png',
                  onTap: _close,
                  textColor: scheme.onSurface,
                  backgroundColor: scheme.surfaceContainerHighest.withValues(
                    alpha: 0.3,
                  ),
                ),
              ),
              SizedBox(width: 6.r),
              _focusRing(
                theme,
                _focus == _InfoFocus.actions && !_closeFocused,
                GamepadControl(
                  label: confirmLabel,
                  iconPath: 'assets/images/gamepad/Xbox_A_button.png',
                  onTap: _confirm,
                  textColor: scheme.onTertiary,
                  backgroundColor: scheme.tertiary,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// The game's box art, the real box first (see
/// `RommService.gridCoverUrlCandidates`), falling through the regular covers
/// when a source has no file.
class _BoxArt extends StatefulWidget {
  final RommRom rom;
  final RommProvider provider;

  const _BoxArt({required this.rom, required this.provider});

  @override
  State<_BoxArt> createState() => _BoxArtState();
}

class _BoxArtState extends State<_BoxArt> {
  int _attempt = 0;

  @override
  Widget build(BuildContext context) {
    final service = widget.provider.service;
    final covers = service.gridCoverUrlCandidates(widget.rom);
    var attempt = _attempt;
    while (attempt < covers.length && service.isDeadCover(covers[attempt])) {
      attempt++;
    }
    final placeholder = Center(
      child: Icon(
        Symbols.videogame_asset_rounded,
        size: 40.r,
        color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.3),
      ),
    );
    if (attempt >= covers.length) return placeholder;
    return Align(
      alignment: Alignment.topCenter,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8.r),
        child: Image(
          image: ResizeImage(
            RommCoverImage(covers[attempt], service),
            width: (200.r * MediaQuery.devicePixelRatioOf(context)).ceil(),
          ),
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) {
            // Try the next source after this frame, as the tile does.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) setState(() => _attempt = attempt + 1);
            });
            return placeholder;
          },
        ),
      ),
    );
  }
}

/// A screenshot from the info panel at full size. Left and right (or a swipe)
/// step through the panel's screenshots; A, B or a tap closes it. It pushes
/// its own gamepad layer, so the panel underneath stays still.
class _RommScreenshotViewer extends StatefulWidget {
  final List<String> urls;
  final RommProvider provider;
  final int initialIndex;

  const _RommScreenshotViewer({
    required this.urls,
    required this.provider,
    required this.initialIndex,
  });

  static Future<void> show(
    BuildContext context, {
    required List<String> urls,
    required RommProvider provider,
    required int initialIndex,
  }) {
    return showDialog<void>(
      context: context,
      barrierColor: Colors.black,
      builder: (_) => _RommScreenshotViewer(
        urls: urls,
        provider: provider,
        initialIndex: initialIndex,
      ),
    );
  }

  @override
  State<_RommScreenshotViewer> createState() => _RommScreenshotViewerState();
}

class _RommScreenshotViewerState extends State<_RommScreenshotViewer> {
  static const _layerId = 'romm_screenshot_viewer';

  late final GamepadNavigation _gamepadNav;
  late int _index = widget.initialIndex;

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onNavigateLeft: () => _step(-1),
      onNavigateRight: () => _step(1),
      onSelectItem: _close,
      onBack: _close,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _layerId,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(_layerId);
    _gamepadNav.dispose();
    super.dispose();
  }

  void _step(int direction) {
    final next = (_index + direction).clamp(0, widget.urls.length - 1);
    if (next != _index) setState(() => _index = next);
  }

  void _close() {
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Dialog.fullscreen(
      backgroundColor: Colors.black,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _close,
        onHorizontalDragEnd: (details) {
          final v = details.primaryVelocity ?? 0;
          if (v.abs() > 200) _step(v < 0 ? 1 : -1);
        },
        child: Stack(
          children: [
            Positioned.fill(
              child: Image(
                key: ValueKey(_index),
                image: RommCoverImage(
                  widget.urls[_index],
                  widget.provider.service,
                ),
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => Icon(
                  Symbols.broken_image,
                  size: 48.r,
                  color: Colors.white54,
                ),
              ),
            ),
            Positioned(
              right: 16.r,
              bottom: 14.r,
              child: Row(
                children: [
                  if (widget.urls.length > 1) ...[
                    Text(
                      '${_index + 1} / ${widget.urls.length}',
                      style: TextStyle(fontSize: 12.r, color: Colors.white70),
                    ),
                    SizedBox(width: 12.r),
                  ],
                  GamepadControl(
                    label: AppLocale.close.getString(context),
                    iconPath: 'assets/images/gamepad/Xbox_B_button.png',
                    onTap: _close,
                    textColor: scheme.onSurface,
                    backgroundColor: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.6,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

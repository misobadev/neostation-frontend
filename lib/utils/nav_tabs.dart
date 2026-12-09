import 'dart:io';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/config_model.dart';

/// Identity of a top-level navigation tab (the L1/R1 strip in the header).
///
/// The ordinal **is** the canonical tab index used by `AppScreenState`
/// (`_selectedTabIndex`, `_buildCurrentTabContent`, the secondary-display tab
/// names). Moving or inserting a tab renumbers every tab after it, so `AppTabs`
/// has to be renumbered in the same commit — nothing persists a tab index, but
/// the two must agree or the dispatch silently repoints.
enum NavTab {
  systems,
  discovery,
  statistics,
  sync,
  achievements,
  romm,
  settings,
  androidApps,
}

/// Static description of one navigation tab: how it is drawn, whether the user
/// may hide it, and how that preference is read and written.
class NavTabSpec {
  const NavTabSpec({
    required this.icon,
    required this.labelKey,
    this.iconData,
    this.hidden,
    this.withHidden,
    this.settingsTitleKey,
    this.settingsSubtitleKey,
  });

  /// Asset drawn in the header strip. Use [iconData] when no asset exists.
  final String icon;

  /// Material symbol fallback for tabs with no webp asset.
  final IconData? iconData;

  /// [AppLocale] key for the tab's display name.
  final String labelKey;

  /// Reads this tab's "hidden" preference. `null` means the tab can never be
  /// hidden — that is the default for any tab not wired up here.
  final bool Function(ConfigModel config)? hidden;

  /// Returns a copy of [config] with this tab's "hidden" preference set.
  final ConfigModel Function(ConfigModel config, bool hidden)? withHidden;

  /// [AppLocale] keys for this tab's row in General settings.
  final String? settingsTitleKey;
  final String? settingsSubtitleKey;

  /// Whether the user can toggle this tab's visibility.
  bool get isHidable => hidden != null && withHidden != null;
}

/// Fallback for a [NavTab] with no entry in [navTabSpecs].
///
/// It has no [NavTabSpec.hidden] predicate, so an unregistered tab renders and
/// stays permanently visible rather than disappearing — the safe failure for a
/// tab added in a future version before its toggle is wired up.
const NavTabSpec _fallbackSpec = NavTabSpec(
  icon: 'assets/images/icons/grids.webp',
  labelKey: AppLocale.systems,
);

/// Systems and Settings are deliberately absent a [NavTabSpec.hidden]
/// predicate: Systems is the home tab, and Settings must stay reachable or a
/// user who hid everything else could never turn it back on.
const Map<NavTab, NavTabSpec> navTabSpecs = {
  NavTab.systems: NavTabSpec(
    icon: 'assets/images/icons/grids.webp',
    labelKey: AppLocale.systems,
  ),
  NavTab.discovery: NavTabSpec(
    icon: '',
    labelKey: AppLocale.discovery,
    iconData: Symbols.storefront_rounded,
    hidden: _hideTabDiscovery,
    withHidden: _withHideTabDiscovery,
    settingsTitleKey: AppLocale.showDiscoveryTab,
    settingsSubtitleKey: AppLocale.showDiscoveryTabSubtitle,
  ),
  NavTab.statistics: NavTabSpec(
    icon: '',
    labelKey: AppLocale.statistics,
    iconData: Symbols.query_stats_rounded,
    hidden: _hideTabStatistics,
    withHidden: _withHideTabStatistics,
    settingsTitleKey: AppLocale.showStatisticsTab,
    settingsSubtitleKey: AppLocale.showStatisticsTabSubtitle,
  ),
  NavTab.sync: NavTabSpec(
    icon: 'assets/images/icons/cloud-add.webp',
    labelKey: AppLocale.statSaves,
    hidden: _hideTabSync,
    withHidden: _withHideTabSync,
    settingsTitleKey: AppLocale.showSyncTab,
    settingsSubtitleKey: AppLocale.showSyncTabSubtitle,
  ),
  NavTab.achievements: NavTabSpec(
    icon: 'assets/images/icons/enhance-prize.webp',
    labelKey: AppLocale.achievements,
    hidden: _hideTabAchievements,
    withHidden: _withHideTabAchievements,
    settingsTitleKey: AppLocale.showAchievementsTab,
    settingsSubtitleKey: AppLocale.showAchievementsTabSubtitle,
  ),
  NavTab.romm: NavTabSpec(
    icon: 'assets/images/icons/romm-light.svg',
    labelKey: AppLocale.rommLibrary,
    hidden: _hideTabRomm,
    withHidden: _withHideTabRomm,
    settingsTitleKey: AppLocale.showRommTab,
    settingsSubtitleKey: AppLocale.showRommTabSubtitle,
  ),
  NavTab.settings: NavTabSpec(
    icon: 'assets/images/icons/setting.webp',
    labelKey: AppLocale.settings,
  ),
  NavTab.androidApps: NavTabSpec(
    icon: '',
    labelKey: AppLocale.androidApps,
    iconData: Symbols.android_rounded,
  ),
};

// Torn out as top-level functions so [navTabSpecs] can stay `const`.
bool _hideTabSync(ConfigModel c) => c.hideTabSync;
bool _hideTabAchievements(ConfigModel c) => c.hideTabAchievements;
bool _hideTabRomm(ConfigModel c) => c.hideTabRomm;
bool _hideTabDiscovery(ConfigModel c) => c.hideTabDiscovery;
bool _hideTabStatistics(ConfigModel c) => c.hideTabStatistics;

ConfigModel _withHideTabSync(ConfigModel c, bool hidden) =>
    c.copyWith(hideTabSync: hidden);
ConfigModel _withHideTabAchievements(ConfigModel c, bool hidden) =>
    c.copyWith(hideTabAchievements: hidden);
ConfigModel _withHideTabRomm(ConfigModel c, bool hidden) =>
    c.copyWith(hideTabRomm: hidden);
ConfigModel _withHideTabDiscovery(ConfigModel c, bool hidden) =>
    c.copyWith(hideTabDiscovery: hidden);
ConfigModel _withHideTabStatistics(ConfigModel c, bool hidden) =>
    c.copyWith(hideTabStatistics: hidden);

/// Description of [tab], never null — see [_fallbackSpec].
NavTabSpec navTabSpec(NavTab tab) => navTabSpecs[tab] ?? _fallbackSpec;

/// Tabs the user should see, in canonical order.
///
/// A tab is visible unless it has a registered hide-predicate that says
/// otherwise, so an unregistered (i.e. newly added) tab is visible by default.
List<NavTab> visibleNavTabs(ConfigModel config) {
  final visible = NavTab.values
      .where((tab) {
        if (tab == NavTab.androidApps) {
          // Installed apps live only in this tab on Android; the Systems
          // grid shows just the Android Games the user picked.
          return Platform.isAndroid;
        }
        return !(navTabSpec(tab).hidden?.call(config) ?? false);
      })
      .toList(growable: true);
  return orderNavTabs(visible);
}

/// Places Android Apps right after Discovery, or after Systems when Discovery
/// is hidden, without changing tab identities.
List<NavTab> orderNavTabs(List<NavTab> tabs) {
  final ordered = List<NavTab>.of(tabs);
  if (ordered.remove(NavTab.androidApps)) {
    final discoveryIndex = ordered.indexOf(NavTab.discovery);
    ordered.insert(
      discoveryIndex >= 0 ? discoveryIndex + 1 : 1,
      NavTab.androidApps,
    );
  }
  return ordered;
}

/// Tabs the user can toggle, in canonical order. Drives the General settings
/// rows, so wiring a future tab's spec is all it takes to give it a toggle.
List<NavTab> hidableNavTabs() => NavTab.values
    .where((tab) => navTabSpec(tab).isHidable)
    .toList(growable: false);

/// Fewest tab slots the header strip will show.
///
/// The strip normally shows as many slots as fit beside the status pill, which
/// varies with the screen and with whether the device reports a battery — see
/// `navStripMaxSlots` in `header_layout.dart`. This is the floor for screens
/// too narrow even for that, where the pill scales itself down instead. With
/// more visible tabs than the strip has slots it scrolls; with that many or
/// fewer it renders as a static strip and never scrolls.
const int minNavTabSlots = 5;

/// First slot shown by the scrolling strip after selection moves to
/// [selectedSlot].
///
/// Centered windowing: the selection sits in the window's middle slot (the
/// left-of-middle slot when [maxSlots] is even), clamped at both ends of the
/// strip — so the selection only reaches an edge slot when it is genuinely
/// near the first or last tab, and everywhere else the strip scrolls under a
/// stationary highlight. A [selectedSlot] of -1 (selected tab hidden by a
/// config change) keeps the current [windowStart] rather than snapping
/// anywhere. The result is always clamped so the window never shows blank
/// slots past either end.
int navTabWindowStart({
  required int windowStart,
  required int selectedSlot,
  required int tabCount,
  int maxSlots = minNavTabSlots,
}) {
  if (tabCount <= maxSlots) return 0;
  final start = selectedSlot >= 0
      ? selectedSlot - (maxSlots - 1) ~/ 2
      : windowStart;
  return start.clamp(0, tabCount - maxSlots);
}

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/app_locale.dart';
import '../../providers/romm_provider.dart';
import '../../providers/sqlite_config_provider.dart';
import '../../services/game_service.dart' show GamepadNavigationManager;
import '../../services/neosync/auth_service.dart';
import '../../services/romm_service.dart' show RommException, RommFailure;
import '../../sync/providers/neo_sync_adapter.dart';
import '../../sync/providers/romm_provider.dart';
import '../../sync/sync_manager.dart';
import '../../utils/gamepad_nav.dart';
import '../../utils/login_form_selection.dart';
import '../../utils/romm_download_concurrency.dart';
import '../../utils/romm_failure_message.dart';
import '../../themes/corner_radii.dart';
import '../../widgets/core_footer.dart';
import '../../widgets/custom_notification.dart';
import '../../widgets/neo_glass.dart';
import '../app_screen.dart';

/// Self-contained RomM connect / account panel for the top-level RomM tab.
///
/// When disconnected it shows the server credential form: the server URL, an
/// authentication mode switch (username + password, or a RomM Client API
/// Token), the fields that mode needs, and connect. The URL leads because both
/// modes need it — the switch only changes how you prove who you are, not which
/// server you are proving it to. While RomM owns save sync without a connection
/// — a disconnect leaves it in charge — the form also carries the save-sync
/// toggle, below connect, and says that saves wait until one or the other is
/// used. When connected it shows the server status plus
/// the save-sync toggle, a disconnect action, and — when [onBrowse] is provided
/// — a shortcut back to the library browser. Unlike the old settings panel this
/// widget owns its own gamepad navigation layer so it works as a standalone tab.
class RommConnectContent extends StatefulWidget {
  /// Invoked by the "back to library" action while connected. Null when the
  /// panel is shown as the disconnected landing view (nothing to go back to).
  final VoidCallback? onBrowse;

  /// Where B goes once no field is focused, when that isn't [onBrowse]: the
  /// Saves tab has no library to return to, so it leaves for Systems instead.
  final VoidCallback? onBack;

  const RommConnectContent({super.key, this.onBrowse, this.onBack});

  @override
  State<RommConnectContent> createState() => _RommConnectContentState();
}

class _RommConnectContentState extends State<RommConnectContent>
    with LoginFormSelection<RommConnectContent> {
  final ScrollController _scrollController = ScrollController();

  /// One per slot of the longest state: the password form with connect and
  /// the save-sync toggle.
  final List<GlobalKey> _itemKeys = List.generate(6, (_) => GlobalKey());

  final TextEditingController _urlController = TextEditingController();
  final TextEditingController _userController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _apiKeyController = TextEditingController();
  final FocusNode _urlFocus = FocusNode();
  final FocusNode _userFocus = FocusNode();
  final FocusNode _passwordFocus = FocusNode();
  final FocusNode _apiKeyFocus = FocusNode();

  late final GamepadNavigation _gamepadNav;
  bool _busy = false;

  /// Whether the form is collecting a Client API Token instead of a username
  /// and password. Purely a property of the login form — a connection remembers
  /// its own mode in the database.
  bool _useApiKey = false;

  /// The slots the D-pad walks, which change with the connection state, the
  /// authentication mode and the save provider: connected it is three action
  /// rows and no field at all, disconnected it is the server URL, the mode
  /// switch, that mode's secret(s), connect, and — while RomM owns save sync —
  /// the save-sync toggle. Read live, so the cursor is clamped into range the
  /// moment any of that changes — including by something other than this
  /// panel's own buttons.
  @override
  List<FocusNode?> get selectionSlots {
    if (context.read<RommProvider>().isConnected) {
      return const [null, null, null, null];
    }
    return [
      _urlFocus,
      null,
      if (_useApiKey) _apiKeyFocus else ...[_userFocus, _passwordFocus],
      null,
      if (_offersSaveSyncToggle) null,
    ];
  }

  /// Every node the panel owns, not just the ones the current state shows, so
  /// focus tracking survives the switch to the connected view or between the
  /// two authentication modes.
  @override
  List<FocusNode> get ownedFocusNodes => [
    _urlFocus,
    _userFocus,
    _passwordFocus,
    _apiKeyFocus,
  ];

  /// Slot the mode switch sits on: under the server URL, which both modes need,
  /// and above the fields it actually decides. Left/Right pick a half directly
  /// (see [_setAuthMode]); A flips it, for anyone who reaches it that way.
  static const int _authModeSlot = 1;

  /// Connect's slot on the disconnected form: after the mode's secret(s).
  int get _connectSlot => _useApiKey ? 3 : 4;

  /// The disconnected form's save-sync toggle, right after connect. Only a
  /// slot while [_offersSaveSyncToggle].
  int get _saveSyncSlot => _connectSlot + 1;

  /// Whether the disconnected form carries the save-sync toggle: RomM owns
  /// save sync, so with no connection the user's saves are waiting, and this
  /// is where they either reconnect or turn RomM off to choose another
  /// provider. A RomM that does not own save sync has nothing waiting, and the
  /// form is just the sign-in it always was.
  bool get _offersSaveSyncToggle =>
      !context.read<RommProvider>().isConnected && _isSaveSyncActive;

  @override
  void initState() {
    super.initState();
    attachFocusSelectionListeners();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: _navigateUp,
      onNavigateDown: _navigateDown,
      onNavigateLeft: () =>
          _stepRommDownloadConcurrency(-1) || _setAuthMode(useApiKey: false),
      onNavigateRight: () =>
          _stepRommDownloadConcurrency(1) || _setAuthMode(useApiKey: true),
      onSelectItem: _selectCurrent,
      onBack: _handleBack,
      onPreviousTab: AppNavigation.previousTab,
      onNextTab: AppNavigation.nextTab,
      onLeftBumper: AppNavigation.previousTab,
      onRightBumper: AppNavigation.nextTab,
      allowRepeat: false,
      isTextFieldFocused: isAnyFieldFocused,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final provider = context.read<RommProvider>();
      _urlController.text = provider.serverUrl;
      _userController.text = provider.username;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        'romm_connect',
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer('romm_connect');
    _gamepadNav.dispose();
    detachFocusSelectionListeners();
    _scrollController.dispose();
    _urlController.dispose();
    _userController.dispose();
    _passwordController.dispose();
    _apiKeyController.dispose();
    _urlFocus.dispose();
    _userFocus.dispose();
    _passwordFocus.dispose();
    _apiKeyFocus.dispose();
    super.dispose();
  }

  // ── Gamepad navigation ──────────────────────────────────────────────────────

  /// Returns whether the cursor actually moved, so the gamepad handler can
  /// suppress the nav sound when the move was refused.
  bool _navigateUp() => _moveAndScroll(-1);

  bool _navigateDown() => _moveAndScroll(1);

  bool _moveAndScroll(int delta) {
    if (!moveSelection(delta)) return false;
    _scrollToIndex(selectedSlot);
    return true;
  }

  void _selectCurrent() {
    if (context.read<RommProvider>().isConnected) {
      if (isSelected(0)) {
        widget.onBrowse?.call();
      } else if (isSelected(1)) {
        _toggleSaveSync();
      } else if (isSelected(2)) {
        unawaited(_cycleRommDownloadConcurrency());
      } else if (isSelected(3)) {
        _disconnect();
      }
      return;
    }
    if (isSelected(_authModeSlot)) {
      _toggleAuthMode();
      return;
    }
    if (_offersSaveSyncToggle && isSelected(_saveSyncSlot)) {
      _toggleSaveSync();
      return;
    }
    if (focusSelectedField()) return;
    if (isSelected(_connectSlot)) _connect();
  }

  /// Flips between the two login modes. Nothing at or above the switch moves,
  /// so the cursor is left where it is; only the rows below are replaced, and
  /// the mixin clamps a cursor that was parked on one of them.
  void _toggleAuthMode() => _applyAuthMode(!_useApiKey);

  /// Picks a mode outright rather than cycling, which is what Left and Right
  /// do while the cursor is on the switch: Left is the left half (password),
  /// Right is the right half (API key). A two-option control reads as a pair of
  /// positions, not a list to step through, so pointing at one should choose it.
  ///
  /// Returns whether anything changed, so the gamepad handler stays silent when
  /// the mode asked for is already the current one — the same "refused moves
  /// make no sound" contract [moveSelection] follows.
  bool _setAuthMode({required bool useApiKey}) {
    if (context.read<RommProvider>().isConnected) return false;
    if (!isSelected(_authModeSlot)) return false;
    if (isAnyFieldFocused()) return false;
    if (_useApiKey == useApiKey) return false;
    _applyAuthMode(useApiKey);
    return true;
  }

  Future<void> _changeRommDownloadConcurrency(int delta) async {
    if (!context.read<RommProvider>().isConnected) return;
    final config = context.read<SqliteConfigProvider>();
    final next = RommDownloadConcurrency.normalize(
      config.config.rommDownloadConcurrency + delta,
    );
    await config.updateRommDownloadConcurrency(next);
  }

  Future<void> _cycleRommDownloadConcurrency() async {
    final config = context.read<SqliteConfigProvider>();
    final current = config.config.rommDownloadConcurrency;
    final next = current >= RommDownloadConcurrency.max
        ? RommDownloadConcurrency.min
        : current + 1;
    await config.updateRommDownloadConcurrency(next);
  }

  bool _stepRommDownloadConcurrency(int delta) {
    if (!context.read<RommProvider>().isConnected || !isSelected(2)) {
      return false;
    }
    unawaited(_changeRommDownloadConcurrency(delta));
    return true;
  }

  void _applyAuthMode(bool useApiKey) {
    setState(() => _useApiKey = useApiKey);
  }

  /// B leaves a focused field first — that is what it does everywhere else in
  /// the app — and only steps back once nothing is focused.
  void _handleBack() {
    if (isAnyFieldFocused()) {
      exitTextEntry();
      return;
    }
    (widget.onBack ?? widget.onBrowse)?.call();
  }

  void _scrollToIndex(int index) {
    if (index < 0 || index >= _itemKeys.length) return;
    final ctx = _itemKeys[index].currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
      alignment: 0.5,
    );
  }

  // ── Actions ─────────────────────────────────────────────────────────────────

  bool _validateInputs() {
    final urlMissing = _urlController.text.trim().isEmpty;
    final secretMissing = _useApiKey
        ? _apiKeyController.text.trim().isEmpty
        : _userController.text.trim().isEmpty ||
              _passwordController.text.isEmpty;
    if (urlMissing || secretMissing) {
      AppNotification.showNotification(
        context,
        (_useApiKey
                ? AppLocale.rommApiKeyRequired
                : AppLocale.rommCredentialsRequired)
            .getString(context),
        type: NotificationType.error,
      );
      return false;
    }
    return true;
  }

  Future<void> _connect() async {
    if (_busy || !_validateInputs()) return;
    setState(() => _busy = true);
    final provider = context.read<RommProvider>();
    // Both captured before the await: the context can't be read across the gap.
    final neoSyncLoggedIn = context.read<AuthService>().isLoggedIn;
    final persist = context
        .read<SqliteConfigProvider>()
        .updateActiveSyncProvider;
    final error = await provider.connect(
      serverUrl: _urlController.text.trim(),
      username: _useApiKey ? '' : _userController.text.trim(),
      password: _useApiKey ? '' : _passwordController.text,
      apiKey: _useApiKey ? _apiKeyController.text.trim() : '',
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (error != null) {
      AppNotification.showNotification(
        context,
        rommFailureMessage(error, (key) => key.getString(context)),
        type: NotificationType.error,
      );
    } else {
      // Adopt save sync only when NeoSync isn't signed in. Save sync is one
      // provider at a time, so switching unconditionally would quietly move it
      // off a NeoSync account the user is still using. With NeoSync logged out
      // there is nothing to take away, and leaving it pointed there means a
      // freshly connected server syncs nowhere at all.
      if (!neoSyncLoggedIn && !_isSaveSyncActive) {
        await SyncManager.instance.setActive(
          RomMSyncProvider.kProviderId,
          persist: persist,
        );
      }
      if (!mounted) return;
      _clearSecretFields();
      // Reset selection so the connected view starts on the first row.
      resetSelection();
      AppNotification.showNotification(
        context,
        AppLocale.rommConnectionSuccess.getString(context),
        type: NotificationType.success,
      );
    }
  }

  /// Save sync stays with whichever provider has it. If that is RomM, the form
  /// this panel turns into says its saves are waiting and offers the toggle.
  Future<void> _disconnect() async {
    await context.read<RommProvider>().disconnect();
    if (!mounted) return;
    _clearSecretFields();
    resetSelection();
  }

  /// Wipes both modes' secrets out of the form once they have been handed to
  /// the provider (or thrown away by a disconnect), so neither lingers on
  /// screen — nor in memory — while the panel stays mounted.
  void _clearSecretFields() {
    _passwordController.clear();
    _apiKeyController.clear();
  }

  bool get _isSaveSyncActive =>
      SyncManager.instance.activeProviderId == RomMSyncProvider.kProviderId;

  /// Toggles whether RomM is the active save-sync provider (vs NeoSync).
  ///
  /// Not while a connect is under way: touch is already off then, and from
  /// the controller a switch to NeoSync would be undone when the connect
  /// finished and adopted RomM again (see [_connect]).
  Future<void> _toggleSaveSync() async {
    if (_busy) return;
    final persist = context
        .read<SqliteConfigProvider>()
        .updateActiveSyncProvider;
    final target = _isSaveSyncActive
        ? NeoSyncAdapter.kProviderId
        : RomMSyncProvider.kProviderId;
    await SyncManager.instance.setActive(target, persist: persist);
    if (!mounted) return;
    setState(() {});
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final provider = context.watch<RommProvider>();
    // Rebuilt when save sync changes hands, wherever that happens: the
    // disconnected form's toggle and its slot come and go with it. Nullable
    // because a host without the manager above it shows the plain form.
    context.select<SyncManager?, String?>(
      (manager) => manager?.activeProviderId,
    );
    final radii = theme.extension<CornerRadii>() ?? CornerRadii.m();
    final line = theme.colorScheme.outline.withValues(alpha: 0.15);
    final connected = provider.isConnected;

    // The NeoSync sign-in layout: one NeoGlass panel, RomM introduced on the
    // left and the form on the right; once connected, the panel holds just
    // the library's actions. Moving through the form with the D-pad scrolls
    // the selected row into view on a short screen (see _scrollToIndex).
    return Column(
      children: [
        // Clears the top dock: the same 52.r as the other sign-in panels.
        SizedBox(height: 52.r),
        // Anchored to the top, like the NeoSync and RetroAchievements
        // sign-in panels, so the three start at the same height.
        Expanded(
          child: Align(
            alignment: Alignment.topCenter,
            child: SingleChildScrollView(
              controller: _scrollController,
              padding: EdgeInsets.fromLTRB(16.r, 0, 16.r, 10.r),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: connected ? 320.r : 600.r,
                ),
                child: NeoGlassRim(
                  cornerRadius: radii.radiusExternalRadius,
                  child: Container(
                    padding: EdgeInsets.all(14.r),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surface,
                      borderRadius: radii.radiusExternal,
                      border: Border.all(color: line),
                    ),
                    child: connected
                        ? _buildFormCard(theme, provider)
                        : Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: _buildInfoBox(theme)),
                              Container(
                                width: 1,
                                height: 200.r,
                                margin: EdgeInsets.symmetric(horizontal: 16.r),
                                color: line,
                              ),
                              Expanded(child: _buildFormCard(theme, provider)),
                            ],
                          ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildFormCard(ThemeData theme, RommProvider provider) {
    final connected = provider.isConnected;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                (connected ? AppLocale.rommLibrary : AppLocale.rommLogin)
                    .getString(context),
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.onSurface,
                  fontSize: 14.r,
                ),
              ),
            ),
          ],
        ),
        // The status line is redundant on the login form (you are visibly
        // disconnected); show it only once connected, mirroring the peers —
        // or when the saved account was turned away, to say why the form is
        // back.
        if (connected || _rejectedAtRestore(provider) != null) ...[
          SizedBox(height: 8.r),
          _buildStatusLine(theme, provider),
        ],
        SizedBox(height: 10.r),
        if (connected)
          ..._buildConnectedRows(theme)
        else
          ..._buildCredentialRows(theme),
      ],
    );
  }

  Widget _buildInfoBox(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            SvgPicture.asset(
              'assets/images/icons/romm-light.svg',
              width: 24.r,
              height: 24.r,
              colorFilter: ColorFilter.mode(
                theme.colorScheme.onSurface,
                BlendMode.srcIn,
              ),
              fit: BoxFit.contain,
            ),
            SizedBox(width: 12.r),
            Expanded(
              child: Text(
                // The service's name beside its logo, as the NeoSync and
                // RetroAchievements panels do.
                'RomM',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.onSurface,
                  fontSize: 14.r,
                ),
              ),
            ),
          ],
        ),
        SizedBox(height: 14.r),
        Text(
          AppLocale.rommDescription.getString(context),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.9),
            fontSize: 10.r,
          ),
          softWrap: true,
        ),
        SizedBox(height: 6.r),
        _buildInfoItem(
          theme,
          Symbols.grid_view_rounded,
          AppLocale.rommInfoBrowse.getString(context),
        ),
        _buildInfoItem(
          theme,
          Symbols.cloud_sync_rounded,
          AppLocale.rommInfoSaveSync.getString(context),
        ),
        _buildInfoItem(
          theme,
          Symbols.dns_rounded,
          AppLocale.rommInfoSelfHosted.getString(context),
        ),
        SizedBox(height: 6.r),
        RichText(
          softWrap: true,
          text: TextSpan(
            style: theme.textTheme.bodySmall?.copyWith(
              fontStyle: FontStyle.italic,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
              fontSize: 10.r,
            ),
            children: [
              TextSpan(text: AppLocale.rommLearnMoreAt.getString(context)),
              TextSpan(
                text: 'romm.app',
                style: TextStyle(
                  color: theme.colorScheme.primary,
                  decoration: TextDecoration.underline,
                ),
                recognizer: TapGestureRecognizer()
                  ..onTap = () async {
                    final url = Uri.parse('https://romm.app');
                    if (await canLaunchUrl(url)) {
                      await launchUrl(
                        url,
                        mode: LaunchMode.externalApplication,
                      );
                    }
                  },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildInfoItem(ThemeData theme, IconData icon, String text) {
    return Padding(
      padding: EdgeInsets.only(bottom: 8.r),
      child: Row(
        children: [
          Icon(
            icon,
            size: 14.r,
            color: theme.colorScheme.primary.withValues(alpha: 0.7),
          ),
          SizedBox(width: 8.r),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                fontSize: 10.r,
              ),
              softWrap: true,
            ),
          ),
        ],
      ),
    );
  }

  /// Why the server turned the saved account away at start-up, while that is
  /// still the reason this form is showing instead of the library.
  RommException? _rejectedAtRestore(RommProvider provider) =>
      provider.status == RommConnectionStatus.error
      ? provider.restoreFailure
      : null;

  Widget _buildStatusLine(ThemeData theme, RommProvider provider) {
    final connected = provider.isConnected;
    final rejected = _rejectedAtRestore(provider);
    final String text;
    if (connected) {
      text = AppLocale.rommConnectedAs
          .getString(context)
          .replaceAll('{user}', provider.username);
    } else if (provider.status == RommConnectionStatus.connecting) {
      text = AppLocale.rommConnecting.getString(context);
    } else if (rejected != null) {
      text = switch (rejected.kind) {
        RommFailure.invalidCredentials || RommFailure.invalidApiKey =>
          AppLocale.rommErrorSignInRejected.getString(context),
        _ => rommFailureMessage(rejected, (key) => key.getString(context)),
      };
    } else {
      text = AppLocale.rommStatusDisconnected.getString(context);
    }
    final error = theme.colorScheme.error;
    return Row(
      children: [
        Icon(
          connected
              ? Symbols.cloud_done_rounded
              : rejected != null
              ? Symbols.error_rounded
              : Symbols.cloud_off_rounded,
          size: 16.r,
          color: connected
              ? Colors.greenAccent
              : rejected != null
              ? error
              : theme.colorScheme.onSurface.withValues(alpha: 0.5),
        ),
        SizedBox(width: 8.r),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontSize: 11.r,
              color: rejected != null
                  ? error
                  : theme.colorScheme.onSurface.withValues(alpha: 0.8),
            ),
          ),
        ),
      ],
    );
  }

  List<Widget> _buildCredentialRows(ThemeData theme) {
    return [
      _buildFieldRow(
        theme,
        index: 0,
        label: AppLocale.rommServerUrl.getString(context),
        hint: AppLocale.rommServerUrlHint.getString(context),
        controller: _urlController,
        focusNode: _urlFocus,
      ),
      SizedBox(height: 6.r),
      _buildAuthModeRow(theme),
      SizedBox(height: 6.r),
      if (_useApiKey) ...[
        _buildFieldRow(
          theme,
          index: 2,
          label: AppLocale.rommApiKey.getString(context),
          hint: AppLocale.rommApiKeyHint.getString(context),
          controller: _apiKeyController,
          focusNode: _apiKeyFocus,
          obscure: true,
        ),
      ] else ...[
        _buildFieldRow(
          theme,
          index: 2,
          label: AppLocale.username.getString(context),
          hint: AppLocale.enterUsername.getString(context),
          controller: _userController,
          focusNode: _userFocus,
        ),
        SizedBox(height: 6.r),
        _buildFieldRow(
          theme,
          index: 3,
          label: AppLocale.password.getString(context),
          hint: AppLocale.enterPassword.getString(context),
          controller: _passwordController,
          focusNode: _passwordFocus,
          obscure: true,
        ),
      ],
      SizedBox(height: 8.r),
      _buildConnectButton(theme),
      if (_offersSaveSyncToggle) ...[
        SizedBox(height: 10.r),
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 240.r),
          child: _buildActionRow(
            theme,
            index: _saveSyncSlot,
            icon: Symbols.cloud_sync_rounded,
            label: AppLocale.rommUseForSaveSync.getString(context),
            primary: true,
            toggleValue: true,
            onTap: _toggleSaveSync,
          ),
        ),
        _buildSaveSyncWaitingCaption(theme),
      ],
    ];
  }

  /// Caption under the disconnected form's save-sync toggle: why nothing is
  /// syncing, and the two ways out of it. Not focusable — it is a label for
  /// the row above it.
  Widget _buildSaveSyncWaitingCaption(ThemeData theme) {
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: 240.r),
      child: Padding(
        padding: EdgeInsets.only(top: 4.r, left: 12.r, right: 12.r),
        child: Text(
          AppLocale.rommSaveSyncWaiting.getString(context),
          style: TextStyle(
            fontSize: 9.r,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
          ),
        ),
      ),
    );
  }

  /// Two-option switch choosing how to authenticate. A (or a tap on either
  /// half) flips it, so the gamepad needs one slot rather than two.
  Widget _buildAuthModeRow(ThemeData theme) {
    final selected = isSelected(_authModeSlot);
    final scheme = theme.colorScheme;
    // A border participates in layout, so thickening it on selection would grow
    // this row and shove every field below it down — 6px on an AYN Thor, which
    // reads as the form twitching as the cursor passes through. The fields
    // opposite don't do that because their border sits inside a fixed-height
    // box; here the padding gives back exactly what the border takes, so the
    // row occupies the same space selected or not.
    final borderWidth = selected ? 2.r : 1.r;
    return Container(
      key: _itemKeys[_authModeSlot],
      constraints: BoxConstraints(maxWidth: 240.r),
      padding: EdgeInsets.all(4.r - borderWidth),
      decoration: BoxDecoration(
        color: theme.scaffoldBackgroundColor,
        borderRadius:
            (theme.extension<CornerRadii>() ?? CornerRadii.m()).radiusInternal,
        border: Border.all(
          color: selected
              ? scheme.onSurface
              : scheme.outline.withValues(alpha: 0.15),
          width: borderWidth,
        ),
      ),
      child: Row(
        children: [
          _buildAuthModeOption(
            theme,
            label: AppLocale.rommAuthPassword.getString(context),
            active: !_useApiKey,
          ),
          _buildAuthModeOption(
            theme,
            label: AppLocale.rommAuthApiKey.getString(context),
            active: _useApiKey,
          ),
        ],
      ),
    );
  }

  Widget _buildAuthModeOption(
    ThemeData theme, {
    required String label,
    required bool active,
  }) {
    final scheme = theme.colorScheme;
    return Expanded(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          // Either half flips the switch: tapping the half already active is a
          // no-op the user never notices, and this keeps the hit targets even.
          onTap: _busy ? null : _toggleAuthMode,
          borderRadius: BorderRadius.circular(6.r),
          child: Container(
            padding: EdgeInsets.symmetric(vertical: 6.r),
            decoration: BoxDecoration(
              color: active ? scheme.onSurface : Colors.transparent,
              borderRadius: (theme.extension<CornerRadii>() ?? CornerRadii.m())
                  .radiusInternal,
            ),
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10.r,
                fontWeight: active ? FontWeight.bold : FontWeight.normal,
                color: active
                    ? scheme.surface
                    : scheme.onSurface.withValues(alpha: 0.7),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildConnectedRows(ThemeData theme) {
    return [
      _buildActionRow(
        theme,
        index: 0,
        icon: Symbols.grid_view_rounded,
        label: AppLocale.rommBrowseLibrary.getString(context),
        primary: true,
        onTap: () => widget.onBrowse?.call(),
      ),
      SizedBox(height: 10.r),
      _buildActionRow(
        theme,
        index: 1,
        icon: Symbols.cloud_sync_rounded,
        label: AppLocale.rommUseForSaveSync.getString(context),
        primary: _isSaveSyncActive,
        toggleValue: _isSaveSyncActive,
        onTap: _toggleSaveSync,
      ),
      _buildSaveSyncCaption(theme),
      SizedBox(height: 10.r),
      _buildActionRow(
        theme,
        index: 2,
        icon: Symbols.speed_rounded,
        label: AppLocale.rommDownloadConcurrency.getString(context),
        trailing: Text(
          '${context.watch<SqliteConfigProvider>().config.rommDownloadConcurrency}',
          style: theme.textTheme.titleSmall?.copyWith(
            color: theme.colorScheme.primary,
            fontWeight: FontWeight.bold,
          ),
        ),
        onTap: () => unawaited(_cycleRommDownloadConcurrency()),
      ),
      Padding(
        padding: EdgeInsets.only(top: 4.r, left: 12.r, right: 12.r),
        child: Text(
          AppLocale.rommDownloadConcurrencyHint.getString(context),
          style: TextStyle(
            fontSize: 9.r,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
          ),
        ),
      ),
      SizedBox(height: 10.r),
      _buildActionRow(
        theme,
        index: 3,
        icon: Symbols.logout_rounded,
        label: AppLocale.rommDisconnect.getString(context),
        onTap: _disconnect,
      ),
    ];
  }

  /// Caption under the save-sync toggle naming who currently owns save sync.
  ///
  /// Connecting a RomM server does not take save sync off a NeoSync account
  /// that is still signed in (see [_connect]), so a connected server plus
  /// downloads plus playtime can all look healthy while saves go elsewhere.
  /// Not focusable — it is a label for the row above it.
  Widget _buildSaveSyncCaption(ThemeData theme) {
    final scheme = theme.colorScheme;
    final owner = SyncManager.instance.active;
    // Same rule as the library header: a provider that owns save sync while
    // signed out is not handling it, so report that nothing is rather than
    // name it.
    final ownerSignedIn = owner != null && owner.isAuthenticated;
    final String text;
    if (_isSaveSyncActive) {
      text = AppLocale.rommSaveSyncActive.getString(context);
    } else if (!ownerSignedIn) {
      text = AppLocale.saveSyncNoneActive.getString(context);
    } else {
      text =
          '${AppLocale.saveSyncHandledBy.getString(context).replaceFirst('{provider}', owner.meta.name)} · '
          '${AppLocale.saveSyncSingleProvider.getString(context)}';
    }
    return Padding(
      padding: EdgeInsets.only(top: 4.r, left: 12.r, right: 12.r),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 9.r,
          color: scheme.onSurface.withValues(alpha: 0.7),
        ),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  Widget _buildFieldRow(
    ThemeData theme, {
    required int index,
    required String label,
    required String hint,
    required TextEditingController controller,
    required FocusNode focusNode,
    bool obscure = false,
  }) {
    final selected = isSelected(index);
    final radius =
        (theme.extension<CornerRadii>() ?? CornerRadii.m()).radiusInternal;
    final scheme = theme.colorScheme;
    // The NeoSync field: sunk into the panel (the screen's background with
    // the panel's faint outline), the label inside as its placeholder, and
    // the selection ring drawn as the field's own border, solid, no glow.
    return Container(
      key: _itemKeys[index],
      constraints: BoxConstraints(maxWidth: 240.r),
      child: SizedBox(
        height: 34.r,
        child: TextField(
          controller: controller,
          focusNode: focusNode,
          obscureText: obscure,
          enabled: !_busy,
          style: TextStyle(fontSize: 12.r),
          decoration: InputDecoration(
            labelText: label,
            floatingLabelBehavior: FloatingLabelBehavior.never,
            labelStyle: TextStyle(
              color: scheme.onSurface.withValues(alpha: 0.7),
              fontSize: 11.r,
            ),
            hintText: hint,
            hintStyle: TextStyle(
              fontSize: 10.r,
              color: scheme.onSurface.withValues(alpha: 0.4),
            ),
            contentPadding: EdgeInsets.symmetric(
              horizontal: 12.r,
              vertical: 8.r,
            ),
            filled: true,
            fillColor: theme.scaffoldBackgroundColor,
            border: OutlineInputBorder(
              borderRadius: radius,
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: radius,
              borderSide: BorderSide(
                color: selected
                    ? scheme.onSurface
                    : scheme.outline.withValues(alpha: 0.15),
                width: selected ? 2.r : 1.r,
              ),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: radius,
              borderSide: BorderSide(
                color: selected ? scheme.onSurface : scheme.primary,
                width: selected ? 2.r : 1.r,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The form's main action, as NeoSync's Login: the app's own button in
  /// the theme's accent, with the A glyph and a solid ring while the D-pad is
  /// on it.
  Widget _buildConnectButton(ThemeData theme) {
    // After the mode's secret(s), so its number depends on the mode.
    final index = _connectSlot;
    final selected = isSelected(index);
    final radius =
        (theme.extension<CornerRadii>() ?? CornerRadii.m()).radiusInternal;
    final button = FittedBox(
      fit: BoxFit.scaleDown,
      child: GamepadControl(
        iconPath: selected ? 'assets/images/gamepad/Xbox_A_button.png' : null,
        // Same label the RetroAchievements and ScreenScraper login buttons
        // use, so the forms read as one family.
        label: AppLocale.login.getString(context),
        onTap: _busy ? null : _connect,
        busy: _busy,
        backgroundColor: theme.colorScheme.tertiary,
        textColor: theme.colorScheme.onTertiary,
      ),
    );
    return Container(
      key: _itemKeys[index],
      padding: EdgeInsets.all(2.r),
      decoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(
          color: selected ? theme.colorScheme.onSurface : Colors.transparent,
          width: 2.r,
        ),
      ),
      child: button,
    );
  }

  Widget _buildActionRow(
    ThemeData theme, {
    required int index,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool primary = false,
    bool? toggleValue,
    Widget? trailing,
  }) {
    final selected = isSelected(index);
    final scheme = theme.colorScheme;
    final borderColor = selected ? scheme.primary : scheme.outline;
    final bgColor = primary
        ? scheme.primary.withValues(alpha: selected ? 0.22 : 0.12)
        : scheme.onSurface.withValues(alpha: selected ? 0.10 : 0.04);
    final labelText = Text(
      label,
      style: TextStyle(
        fontSize: 12.r,
        fontWeight: FontWeight.w600,
        color: scheme.onSurface,
      ),
    );
    return Container(
      key: _itemKeys[index],
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: _busy ? null : onTap,
          borderRadius: BorderRadius.circular(8.r),
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 12.r, vertical: 12.r),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(8.r),
              border: Border.all(
                color: borderColor,
                width: selected ? 2.r : 1.r,
              ),
            ),
            child: Row(
              children: [
                Icon(icon, size: 18.r, color: scheme.primary),
                SizedBox(width: 10.r),
                // Beside a switch the label takes the room left and wraps,
                // rather than pushing the switch off a narrow row (the
                // disconnected form's half of the panel).
                if (toggleValue != null || trailing != null)
                  Expanded(child: labelText)
                else
                  labelText,
                if (_busy) ...[
                  SizedBox(width: 10.r),
                  SizedBox(
                    width: 12.r,
                    height: 12.r,
                    child: CircularProgressIndicator(strokeWidth: 2.r),
                  ),
                ],
                if (toggleValue != null) ...[
                  Switch(
                    value: toggleValue,
                    onChanged: _busy ? null : (_) => onTap(),
                  ),
                ],
                ?trailing,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

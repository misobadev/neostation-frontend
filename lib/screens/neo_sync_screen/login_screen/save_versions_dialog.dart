import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/services/gamepad/gamepad_navigation_manager.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/corner_radii.dart';
import 'package:neostation/utils/gamepad_nav.dart';
import 'package:neostation/widgets/core_footer.dart';

import 'neo_sync_dialogs.dart';
import 'neo_sync_shared.dart';

/// What the player did in a [SaveVersionsDialog].
enum SaveVersionsOutcome {
  /// An earlier version is the save's newest one now.
  restored,

  /// They asked to delete the save; the caller confirms and deletes it.
  delete,
}

/// A cloud save's details: where it is kept, which device wrote it, and the
/// versions NeoSync keeps of it, any of which can be restored.
///
/// The rows are the versions, newest first, then Delete. Restoring is
/// confirmed in place, so the dialogue keeps a single navigation layer.
class SaveVersionsDialog extends StatefulWidget {
  const SaveVersionsDialog({
    super.key,
    required this.file,
    required this.provider,
  });

  final NeoSyncFile file;
  final NeoSyncProvider provider;

  @override
  State<SaveVersionsDialog> createState() => _SaveVersionsDialogState();
}

class _SaveVersionsDialogState extends State<SaveVersionsDialog> {
  late final GamepadNavigation _gamepadNav;
  late final String _layerId = 'neo_sync_versions#${identityHashCode(this)}';
  final ScrollController _scroll = ScrollController();

  /// Null while loading, and when there is nothing to list ([_message]).
  List<NeoSyncSaveVersion>? _versions;
  String? _message;
  int _selected = 0;

  /// The version waiting for the player's yes.
  NeoSyncSaveVersion? _confirming;
  bool _restoring = false;
  bool _closing = false;

  double get _rowExtent => 26.r;

  int get _deleteIndex => _versions?.length ?? 0;

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _move(-1),
      onNavigateDown: () => _move(1),
      onSelectItem: _select,
      onSelectButton: () {
        if (_confirming == null) _close(SaveVersionsOutcome.delete);
      },
      onBack: _back,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _layerId,
        onActivate: _gamepadNav.activate,
        onDeactivate: _gamepadNav.deactivate,
        modal: true,
      );
    });
    _load();
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(_layerId);
    _gamepadNav.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final result = await widget.provider.loadSaveVersions(widget.file.id);
    if (!mounted) return;
    setState(() {
      _versions = result.versions;
      _message = switch (result) {
        (versions: _?, unsupported: _) => null,
        (versions: _, unsupported: true) => AppLocale.saveVersionsUnsupported,
        _ => AppLocale.saveVersionsFailed,
      };
    });
  }

  /// Whether the selection moved: an edge plays no navigation sound.
  bool _move(int delta) {
    if (_confirming != null || _restoring) return false;
    final next = _selected + delta;
    if (next < 0 || next > _deleteIndex) return false;
    setState(() => _selected = next);
    if (_scroll.hasClients && next < _deleteIndex) {
      final position = _scroll.position;
      final top = next * _rowExtent;
      if (top < position.pixels) {
        _scroll.jumpTo(top);
      } else if (top + _rowExtent >
          position.pixels + position.viewportDimension) {
        _scroll.jumpTo(top + _rowExtent - position.viewportDimension);
      }
    }
    return true;
  }

  void _select() {
    if (_restoring) return;
    if (_confirming != null) {
      _restore();
      return;
    }
    if (_selected == _deleteIndex) {
      // Before the versions are in, the only row is Delete, but nobody chose
      // it: A pressed that soon was meant for the list behind.
      if (_versions != null || _message != null) {
        _close(SaveVersionsOutcome.delete);
      }
      return;
    }
    final version = _versions![_selected];
    if (version.current) return;
    SfxService().playNavSound();
    setState(() => _confirming = version);
  }

  void _back() {
    if (_restoring) return;
    if (_confirming != null) {
      setState(() => _confirming = null);
      return;
    }
    _close(null);
  }

  void _close(SaveVersionsOutcome? outcome) {
    if (_closing || _restoring) return;
    _closing = true;
    Navigator.of(context).pop(outcome);
  }

  Future<void> _restore() async {
    final version = _confirming!;
    // The base is the revision on screen: if another device has written the
    // save since, the server refuses, and the list is read again.
    final base = _versions!.first.revision;
    setState(() => _restoring = true);
    final result = await widget.provider.restoreSaveVersion(
      widget.file.id,
      revision: version.revision,
      baseRevision: base,
    );
    if (!mounted) return;
    setState(() {
      _restoring = false;
      _confirming = null;
    });
    switch (result) {
      case NeoSyncRestoreResult.restored:
        _close(SaveVersionsOutcome.restored);
      case NeoSyncRestoreResult.changedElsewhere:
        setState(() {
          _versions = null;
          _selected = 0;
        });
        await _load();
        if (mounted) _notice(AppLocale.saveVersionsChanged);
      case NeoSyncRestoreResult.failed:
        _notice(AppLocale.keptCopyRestoreFailed);
    }
  }

  /// A line above the versions; cleared by nothing but closing.
  String? _noticeKey;
  void _notice(String key) => setState(() => _noticeKey = key);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = scheme.onSurface.withValues(alpha: 0.6);
    final file = widget.file;
    final confirming = _confirming;
    // Escape, a tap outside and the system's Back do what B does: leave the
    // question first, and nothing while a restore is under way.
    return PopScope(
      canPop: confirming == null && !_restoring,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: _buildDialog(theme, scheme, muted, file, confirming),
    );
  }

  Widget _buildDialog(
    ThemeData theme,
    ColorScheme scheme,
    Color muted,
    NeoSyncFile file,
    NeoSyncSaveVersion? confirming,
  ) {
    return AlertDialog(
      backgroundColor: scheme.surface,
      surfaceTintColor: scheme.surface,
      shape: neoSyncDialogShape(context),
      titlePadding: EdgeInsets.fromLTRB(14.r, 12.r, 14.r, 0),
      contentPadding: EdgeInsets.fromLTRB(14.r, 8.r, 14.r, 8.r),
      actionsPadding: EdgeInsets.fromLTRB(14.r, 0, 14.r, 10.r),
      title: Text(
        neoSyncSaveTitle(file),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 13.r,
          fontWeight: FontWeight.w700,
          color: scheme.onSurface,
        ),
      ),
      content: SizedBox(
        width: 340.r,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              [
                neoSyncSaveKind(context, file),
                ?file.systemName,
                ?file.emulator,
                file.fileSizeFormatted,
              ].join('  ·  '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 9.r, color: muted),
            ),
            Text(
              file.filePath,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 8.r, color: muted),
            ),
            SizedBox(height: 8.r),
            if (_noticeKey case final key?) ...[
              Text(
                key.getString(context),
                style: TextStyle(fontSize: 9.r, color: scheme.error),
              ),
              SizedBox(height: 6.r),
            ],
            if (confirming != null)
              _buildConfirm(theme, confirming)
            else ...[
              _buildVersions(theme, muted),
              SizedBox(height: 4.r),
              _buildDeleteRow(theme),
            ],
          ],
        ),
      ),
      actions: [
        if (confirming != null)
          GamepadControl(
            label: AppLocale.keptCopyRestore.getString(context),
            iconPath: 'assets/images/gamepad/Xbox_A_button.png',
            onTap: _restoring ? null : _restore,
            textColor: scheme.onTertiaryFixed,
            backgroundColor: scheme.tertiaryFixed,
          ),
        GamepadControl(
          label: (confirming != null ? AppLocale.cancel : AppLocale.back)
              .getString(context),
          iconPath: 'assets/images/gamepad/Xbox_B_button.png',
          onTap: _back,
          textColor: scheme.onTertiary,
          backgroundColor: scheme.tertiary,
        ),
      ],
    );
  }

  Widget _buildVersions(ThemeData theme, Color muted) {
    final versions = _versions;
    if (versions == null) {
      final message = _message;
      return SizedBox(
        height: _rowExtent * 2,
        child: Center(
          child: message == null
              ? SizedBox.square(
                  dimension: 16.r,
                  child: CircularProgressIndicator(strokeWidth: 2.r),
                )
              : Text(
                  message.getString(context),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 9.r, color: muted),
                ),
        ),
      );
    }
    return SizedBox(
      // Up to four rows, so the dialogue fits the shortest screens.
      height: _rowExtent * versions.length.clamp(1, 4),
      child: ListView.builder(
        controller: _scroll,
        padding: EdgeInsets.zero,
        itemExtent: _rowExtent,
        itemCount: versions.length,
        itemBuilder: (context, index) => _buildRow(
          theme,
          index: index,
          icon: versions[index].current
              ? Symbols.cloud_done_rounded
              : Symbols.history_rounded,
          title: formatSaveDate(versions[index].createdAt),
          detail: [
            ?versions[index].deviceName,
            formatSaveSize(versions[index].fileSize),
          ].join('  ·  '),
          trailing: versions[index].current
              ? AppLocale.saveVersionCurrent.getString(context)
              : null,
        ),
      ),
    );
  }

  Widget _buildDeleteRow(ThemeData theme) => SizedBox(
    height: _rowExtent,
    child: _buildRow(
      theme,
      index: _deleteIndex,
      icon: Symbols.delete_rounded,
      title: AppLocale.deleteCloudSave.getString(context),
      color: theme.colorScheme.error,
    ),
  );

  Widget _buildRow(
    ThemeData theme, {
    required int index,
    required IconData icon,
    required String title,
    String? detail,
    String? trailing,
    Color? color,
  }) {
    final scheme = theme.colorScheme;
    final selected = index == _selected;
    final foreground = selected ? scheme.surface : color ?? scheme.onSurface;
    final small = TextStyle(
      fontSize: 8.r,
      color: foreground.withValues(alpha: 0.75),
    );
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() => _selected = index);
        _select();
      },
      child: Container(
        margin: EdgeInsets.symmetric(vertical: 1.r),
        padding: EdgeInsets.symmetric(horizontal: 8.r),
        decoration: BoxDecoration(
          color: selected
              ? scheme.onSurface
              : scheme.onSurface.withValues(alpha: 0.05),
          borderRadius: (theme.extension<CornerRadii>() ?? CornerRadii.m())
              .radiusInternal,
        ),
        child: Row(
          children: [
            Icon(icon, size: 12.r, color: foreground),
            SizedBox(width: 6.r),
            Text(
              title,
              style: TextStyle(
                fontSize: 9.r,
                fontWeight: FontWeight.w600,
                color: foreground,
              ),
            ),
            SizedBox(width: 8.r),
            Expanded(
              child: Text(
                detail ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: small,
              ),
            ),
            if (trailing != null) Text(trailing, style: small),
          ],
        ),
      ),
    );
  }

  Widget _buildConfirm(ThemeData theme, NeoSyncSaveVersion version) {
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          AppLocale.keptCopyRestoreTitle.getString(context),
          style: TextStyle(
            fontSize: 11.r,
            fontWeight: FontWeight.w700,
            color: scheme.onSurface,
          ),
        ),
        SizedBox(height: 4.r),
        Text(
          AppLocale.saveVersionRestoreBody
              .getString(context)
              .replaceFirst('{date}', formatSaveDate(version.createdAt)),
          style: TextStyle(
            fontSize: 9.r,
            height: 1.35,
            color: scheme.onSurface.withValues(alpha: 0.8),
          ),
        ),
        SizedBox(height: 6.r),
        if (_restoring) LinearProgressIndicator(minHeight: 2.r),
      ],
    );
  }
}

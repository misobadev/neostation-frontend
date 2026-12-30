import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/custom_emulator_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/repositories/emulator_repository.dart';
import 'package:neostation/services/android_service.dart';
import 'package:neostation/services/gamepad/gamepad_navigation_manager.dart';
import 'package:neostation/services/launcher_service.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/utils/custom_emulator_launch.dart';
import 'package:neostation/utils/gamepad_nav.dart';
import 'package:path/path.dart' as path;

import '../../themes/corner_radii.dart';
import '../confirm_action_dialog.dart';
import '../tv_directory_picker.dart';
import 'choice_picker_dialog.dart';

/// What the form did, so the list behind it can refresh and say so.
typedef CustomEmulatorResult = ({CustomEmulatorModel emulator, bool deleted});

/// Form that adds a custom emulator to a system, or edits and deletes one.
///
/// The stops are driven with the D-pad like the rest of the app: up/down walk
/// the fields and the button row, left/right move along the buttons. A focused
/// text field keeps the D-pad to itself and B leaves it.
class CustomEmulatorDialog extends StatefulWidget {
  final SystemModel system;

  /// The emulator to edit; null adds a new one.
  final CustomEmulatorModel? existing;

  /// Whether to show the Android form (pick an installed app).
  final bool isAndroid;

  const CustomEmulatorDialog({
    super.key,
    required this.system,
    this.existing,
    required this.isAndroid,
  });

  static Future<CustomEmulatorResult?> show(
    BuildContext context, {
    required SystemModel system,
    CustomEmulatorModel? existing,
    bool? isAndroid,
  }) => showDialog<CustomEmulatorResult>(
    context: context,
    barrierDismissible: false,
    builder: (_) => CustomEmulatorDialog(
      system: system,
      existing: existing,
      isAndroid: isAndroid ?? Platform.isAndroid,
    ),
  );

  @override
  State<CustomEmulatorDialog> createState() => _CustomEmulatorDialogState();
}

enum _Stop { target, name, launchLike, arguments, delete, cancel, save }

class _CustomEmulatorDialogState extends State<CustomEmulatorDialog> {
  static final _log = LoggerService.instance;
  static int _navLayerSeq = 0;
  late final String _navLayerId = 'custom_emulator_dialog#${++_navLayerSeq}';

  late final GamepadNavigation _gamepadNav;
  final _name = TextEditingController();
  final _arguments = TextEditingController();
  // Out of Flutter's own arrow-key traversal, which would otherwise open the
  // field the D-pad passes over and hold it there.
  final _nameFocus = FocusNode(skipTraversal: true);
  final _argumentsFocus = FocusNode(skipTraversal: true);
  final Map<_Stop, GlobalKey> _stopKeys = {
    for (final stop in _Stop.values) stop: GlobalKey(),
  };

  _Stop _stop = _Stop.target;

  /// Package name on Android, program path on desktop.
  String? _target;

  /// App label shown for [_target]; null on desktop.
  String? _targetLabel;

  List<AppActivity> _activities = const [];
  List<LaunchTemplate> _shipped = const [];
  late final Future<void> _shippedLoaded;
  LaunchTemplate? _template;

  /// Name filled in for the user, replaced again if they pick another app.
  String _autoName = '';
  bool _detected = false;
  bool _busy = false;

  /// `AppLocale` key of the problem that stopped the last save.
  String? _error;

  bool get _isEditing => widget.existing != null;

  List<_Stop> get _buttons => [
    if (_isEditing) _Stop.delete,
    _Stop.cancel,
    _Stop.save,
  ];

  /// The stops as rows, for the D-pad.
  List<List<_Stop>> get _rows => [
    [_Stop.target],
    [_Stop.name],
    [_Stop.launchLike],
    [_Stop.arguments],
    _buttons,
  ];

  bool get _isTyping => _nameFocus.hasFocus || _argumentsFocus.hasFocus;

  @override
  void initState() {
    super.initState();
    _fillFromExisting();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _moveRow(-1),
      onNavigateDown: () => _moveRow(1),
      onNavigateLeft: () => _moveInRow(-1),
      onNavigateRight: () => _moveInRow(1),
      onSelectItem: _activate,
      onBack: _handleBack,
      isTextFieldFocused: () => _isTyping,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _navLayerId,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
    _shippedLoaded = _loadShipped();
    _loadExistingActivities();
  }

  /// Opens the form on what was saved. The saved launch stands in for the
  /// template, so saving again without touching it changes nothing, even if
  /// the emulator it was copied from has since changed or gone.
  void _fillFromExisting() {
    final existing = widget.existing;
    if (existing == null) return;
    _name.text = existing.name;
    _template = existing.basedOn == null
        ? null
        : (
            uniqueId: existing.basedOn!,
            name: existing.basedOn!,
            config: existing.launchConfig,
          );
    if (widget.isAndroid) {
      final component = existing.androidComponent;
      _target = component?.package;
      _targetLabel = component?.package;
      _arguments.text = CustomEmulatorLaunch.editableArguments(
        existing.launchConfig['launch_arguments']?.toString() ?? '',
      );
      if (component != null) {
        _activities = [
          (name: component.activity, isLauncher: false, opensFiles: true),
        ];
      }
    } else {
      _target = existing.executable;
      _arguments.text = existing.launchConfig['args']?.toString() ?? '';
    }
  }

  /// Looks the saved app's screens up again, so another "Launch like" can find
  /// its own one.
  Future<void> _loadExistingActivities() async {
    final component = widget.existing?.androidComponent;
    if (!widget.isAndroid || component == null) return;
    final activities = await AndroidService.getPackageActivities(
      component.package,
      extensions: widget.system.extensions,
    );
    // Uninstalled, or another app was picked meanwhile.
    if (!mounted || activities.isEmpty || _target != component.package) return;
    setState(() {
      _activities = activities;
      // The user named the screen themselves: show that, or saving would
      // quietly swap it for the one the form finds.
      final found = CustomEmulatorLaunch.resolveActivity(
        _template,
        activities,
        component.package,
      );
      if (found != component.activity &&
          !CustomEmulatorLaunch.namesComponent(_arguments.text)) {
        _arguments.text =
            '-n ${component.package}/${component.activity} ${_arguments.text}';
      }
    });
  }

  Future<void> _loadShipped() async {
    final launcher = LauncherService.instance;
    await launcher.loadSystemConfig('${widget.system.folderName}.json');
    if (!mounted) return;
    setState(() {
      _shipped = launcher.getShippedLaunchConfigs(widget.system.folderName);
      final template = _template;
      if (template == null) return;
      for (final shipped in _shipped) {
        if (shipped.uniqueId != template.uniqueId) continue;
        _template = (
          uniqueId: template.uniqueId,
          name: shipped.name,
          config: template.config,
        );
      }
    });
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(_navLayerId);
    _gamepadNav.dispose();
    _name.dispose();
    _arguments.dispose();
    _nameFocus.dispose();
    _argumentsFocus.dispose();
    super.dispose();
  }

  // ── Navigation ────────────────────────────────────────────────────────────

  void _select(_Stop stop) {
    setState(() => _stop = stop);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _stopKeys[stop]?.currentContext;
      if (target == null || !target.mounted) return;
      Scrollable.maybeOf(target)?.position.ensureVisible(
        target.findRenderObject()!,
        alignment: 0.5,
        duration: const Duration(milliseconds: 150),
      );
    });
  }

  void _moveRow(int delta) {
    if (_isTyping || _busy) return;
    final rows = _rows;
    final row = rows.indexWhere((stops) => stops.contains(_stop));
    final next = (row + delta).clamp(0, rows.length - 1);
    if (next == row) return;
    _select(rows[next].last);
  }

  void _moveInRow(int delta) {
    if (_isTyping || _busy) return;
    final row = _rows.firstWhere((stops) => stops.contains(_stop));
    final next = (row.indexOf(_stop) + delta).clamp(0, row.length - 1);
    if (row[next] != _stop) _select(row[next]);
  }

  void _activate() {
    if (_busy) return;
    if (_isTyping) {
      _unfocus();
      _moveRow(1);
      return;
    }
    _activateStop();
  }

  void _unfocus() {
    _nameFocus.unfocus();
    _argumentsFocus.unfocus();
  }

  void _handleBack() {
    if (_isTyping) {
      _unfocus();
      return;
    }
    if (!_busy) _close();
  }

  void _close() {
    if (mounted) Navigator.of(context).pop();
  }

  // ── Choices ───────────────────────────────────────────────────────────────

  Future<void> _pickTarget() async {
    setState(() => _busy = true);
    try {
      // The suggestion for the picked app is made from these.
      await _shippedLoaded;
      await (widget.isAndroid ? _pickApp() : _pickProgram());
    } catch (e) {
      _log.e('Picking a custom emulator failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickApp() async {
    final apps = await AndroidService.getInstalledApps();
    if (!mounted) return;
    final packages = [for (final app in apps) app['package'].toString()];
    final choice = await ChoicePickerDialog.show<String>(
      context,
      title: AppLocale.customEmulatorApp.getString(context),
      initialIndex: _target == null ? 0 : packages.indexOf(_target!),
      choices: [
        for (final app in apps)
          PickerChoice(
            value: app['package'].toString(),
            label: app['name'].toString(),
            subtitle: app['package'].toString(),
            leading: (_) => _AppIcon(package: app['package'].toString()),
          ),
      ],
    );
    if (choice == null || !mounted) return;

    final activities = await AndroidService.getPackageActivities(
      choice.value,
      extensions: widget.system.extensions,
    );
    if (!mounted) return;
    _activities = activities;
    _applyTarget(choice.value, choice.label);
  }

  Future<void> _pickProgram() async {
    final picked = Platform.isLinux
        ? await TvDirectoryPicker.showExecutablePicker(context)
        : (await FilePicker.pickFile(
            dialogTitle: AppLocale.selectExecutablePath.getString(context),
            type: Platform.isWindows ? FileType.custom : FileType.any,
            allowedExtensions: Platform.isWindows ? ['exe'] : null,
            windowsOptions: const WindowsOptions(lockParentWindow: true),
          ))?.path;
    if (picked == null) return;
    final program = await EmulatorRepository.resolveProgramPath(
      Platform.isLinux
          ? TvDirectoryPicker.persistedExecutablePath(picked)
          : picked,
    );
    if (!mounted) return;
    _applyTarget(program, null, name: path.basenameWithoutExtension(picked));
  }

  /// Takes the picked app or program and proposes the rest of the form for it.
  void _applyTarget(String target, String? label, {String? name}) {
    final templates = CustomEmulatorLaunch.templatesFor(
      target,
      _shipped,
      isAndroid: widget.isAndroid,
    );
    final suggested = widget.isAndroid
        ? CustomEmulatorLaunch.suggestTemplate(templates, _activities)
        : null;
    setState(() {
      _target = target;
      _targetLabel = label;
      _error = null;
      _detected = suggested != null;
      final proposed = name ?? label ?? '';
      if (_name.text.trim().isEmpty || _name.text == _autoName) {
        _name.text = proposed;
        _autoName = proposed;
      }
      _setTemplate(suggested);
    });
  }

  void _setTemplate(LaunchTemplate? template) {
    _template = template;
    _arguments.text = CustomEmulatorLaunch.argumentsFor(
      template,
      isAndroid: widget.isAndroid,
      package: _target,
    );
  }

  Future<void> _pickTemplate() async {
    final target = _target;
    if (target == null) {
      setState(() => _error = AppLocale.customEmulatorPickFirst);
      return;
    }
    final templates = CustomEmulatorLaunch.templatesFor(
      target,
      _shipped,
      isAndroid: widget.isAndroid,
    );
    final choice = await ChoicePickerDialog.show<LaunchTemplate?>(
      context,
      title: AppLocale.customEmulatorLaunchLike.getString(context),
      initialIndex:
          1 + templates.indexWhere((t) => t.uniqueId == _template?.uniqueId),
      choices: [
        PickerChoice(
          value: null,
          label: AppLocale.customEmulatorStandard.getString(context),
        ),
        for (final template in templates)
          PickerChoice(value: template, label: template.name),
      ],
    );
    if (choice == null || !mounted) return;
    setState(() {
      _error = null;
      _detected = false;
      _setTemplate(choice.value);
    });
  }

  // ── Saving ────────────────────────────────────────────────────────────────

  Future<void> _save() async {
    final target = _target;
    final name = _name.text.trim();
    final arguments = _arguments.text.trim();
    final activity = widget.isAndroid && target != null
        ? CustomEmulatorLaunch.resolveActivity(_template, _activities, target)
        : null;

    String? problem;
    var stop = _stop;
    if (target == null) {
      (problem, stop) = (AppLocale.customEmulatorPickFirst, _Stop.target);
    } else if (name.isEmpty) {
      (problem, stop) = (AppLocale.customEmulatorNameMissing, _Stop.name);
    } else if (!CustomEmulatorLaunch.passesGame(arguments)) {
      (problem, stop) = (AppLocale.customEmulatorNoGame, _Stop.arguments);
    } else if (widget.isAndroid &&
        activity == null &&
        !CustomEmulatorLaunch.namesComponent(arguments)) {
      (problem, stop) = (AppLocale.customEmulatorNoActivity, _Stop.target);
    }
    if (problem != null) {
      setState(() => _error = problem);
      _select(stop);
      return;
    }

    final emulator = CustomEmulatorModel(
      uniqueId:
          widget.existing?.uniqueId ??
          CustomEmulatorModel.createId(
            widget.system.folderName,
            name,
            DateTime.now(),
          ),
      systemFolderName: widget.system.folderName,
      osName:
          widget.existing?.osName ??
          (widget.isAndroid ? 'android' : EmulatorRepository.currentOsName),
      name: name,
      basedOn: _template?.uniqueId,
      launchConfig: widget.isAndroid
          ? CustomEmulatorLaunch.androidConfig(
              package: target!,
              activity: activity,
              arguments: arguments,
              template: _template,
            )
          : CustomEmulatorLaunch.desktopConfig(
              executable: target!,
              arguments: arguments,
              template: _template,
            ),
    );
    await _persist(
      () => EmulatorRepository.saveCustomEmulator(widget.system.id!, emulator),
      (emulator: emulator, deleted: false),
    );
  }

  Future<void> _delete() async {
    final existing = widget.existing!;
    final confirmed = await ConfirmActionDialog.show(
      context,
      title: AppLocale.customEmulatorDeleteTitle.getString(context),
      body: AppLocale.customEmulatorDeleteBody
          .getString(context)
          .replaceFirst('{name}', existing.name),
      confirmLabel: AppLocale.delete.getString(context),
      icon: Symbols.delete_rounded,
      maxWidth: 320.r,
    );
    if (!confirmed || !mounted) return;
    await _persist(
      () => EmulatorRepository.deleteCustomEmulator(existing.uniqueId),
      (emulator: existing, deleted: true),
    );
  }

  Future<void> _persist(
    Future<void> Function() write,
    CustomEmulatorResult result,
  ) async {
    setState(() => _busy = true);
    try {
      await write();
      if (mounted) Navigator.of(context).pop(result);
    } catch (e) {
      _log.e('Writing custom emulator failed: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = AppLocale.customEmulatorSaveError;
      });
    }
  }

  // ── UI ────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final choose = AppLocale.customEmulatorChoose.getString(context);

    return AlertDialog(
      backgroundColor: theme.cardColor,
      insetPadding: EdgeInsets.all(16.r),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12.r),
        side: BorderSide(
          color: theme.colorScheme.primary.withValues(alpha: 0.3),
        ),
      ),
      title: Text(
        (_isEditing
                ? AppLocale.editCustomEmulator
                : AppLocale.addCustomEmulator)
            .getString(context),
        style: theme.textTheme.titleMedium?.copyWith(
          fontSize: 14.r,
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
      contentPadding: EdgeInsets.symmetric(horizontal: 16.r, vertical: 8.r),
      content: SizedBox(
        width: 420.r,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildChoice(
                _Stop.target,
                label:
                    (widget.isAndroid
                            ? AppLocale.customEmulatorApp
                            : AppLocale.customEmulatorProgram)
                        .getString(context),
                value: _targetLabel ?? _target ?? choose,
              ),
              _buildField(
                _Stop.name,
                label: AppLocale.customEmulatorName.getString(context),
                controller: _name,
                focusNode: _nameFocus,
              ),
              _buildChoice(
                _Stop.launchLike,
                label: AppLocale.customEmulatorLaunchLike.getString(context),
                value:
                    _template?.name ??
                    AppLocale.customEmulatorStandard.getString(context),
              ),
              _buildField(
                _Stop.arguments,
                label: AppLocale.customEmulatorArguments.getString(context),
                controller: _arguments,
                focusNode: _argumentsFocus,
                maxLines: 3,
              ),
              _buildMessage(theme),
            ],
          ),
        ),
      ),
      actions: [for (final stop in _buttons) _buildButton(theme, stop)],
    );
  }

  /// The line under the fields: a problem first, then what was found out
  /// about the picked app.
  Widget _buildMessage(ThemeData theme) {
    final error = _error;
    String text;
    var color = theme.colorScheme.onSurface.withValues(alpha: 0.7);
    if (error != null) {
      text = error.getString(context);
      color = theme.colorScheme.error;
    } else if (_detected && _template != null) {
      text = AppLocale.customEmulatorDetected
          .getString(context)
          .replaceFirst('{name}', _template!.name);
    } else if (widget.isAndroid &&
        _target != null &&
        _template == null &&
        !_activities.any((activity) => activity.opensFiles)) {
      text = AppLocale.customEmulatorNoFileSupport.getString(context);
    } else {
      text = AppLocale.customEmulatorArgumentsHint.getString(context);
    }
    return Padding(
      padding: EdgeInsets.only(top: 4.r),
      child: Text(
        text,
        style: TextStyle(fontSize: 10.r, color: color),
      ),
    );
  }

  Widget _frame(_Stop stop, {required String label, required Widget child}) {
    final theme = Theme.of(context);
    return Padding(
      key: _stopKeys[stop],
      padding: EdgeInsets.only(bottom: 6.r),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10.r,
              fontWeight: FontWeight.w600,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
          SizedBox(height: 2.r),
          Container(
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest.withValues(
                alpha: 0.5,
              ),
              borderRadius:
                  theme.extension<CornerRadii>()?.radiusInternal ??
                  BorderRadius.circular(9.r),
              border: Border.all(
                color: _stop == stop
                    ? theme.colorScheme.primary
                    : Colors.transparent,
                width: 2.r,
              ),
            ),
            child: child,
          ),
        ],
      ),
    );
  }

  Widget _buildChoice(
    _Stop stop, {
    required String label,
    required String value,
  }) {
    final theme = Theme.of(context);
    return _frame(
      stop,
      label: label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: ValueKey(stop.name),
          canRequestFocus: false,
          onTap: () => _tap(stop),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 7.r),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.r,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
                Icon(
                  Symbols.expand_more_rounded,
                  size: 16.r,
                  color: theme.colorScheme.onSurface,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildField(
    _Stop stop, {
    required String label,
    required TextEditingController controller,
    required FocusNode focusNode,
    int maxLines = 1,
  }) {
    final theme = Theme.of(context);
    return _frame(
      stop,
      label: label,
      child: TextField(
        key: ValueKey(stop.name),
        controller: controller,
        focusNode: focusNode,
        minLines: 1,
        maxLines: maxLines,
        keyboardType: TextInputType.text,
        textInputAction: TextInputAction.done,
        autocorrect: false,
        enableSuggestions: false,
        onTap: () => setState(() => _stop = stop),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => focusNode.unfocus(),
        style: TextStyle(fontSize: 12.r, color: theme.colorScheme.onSurface),
        decoration: InputDecoration(
          isDense: true,
          border: InputBorder.none,
          contentPadding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 8.r),
        ),
      ),
    );
  }

  Widget _buildButton(ThemeData theme, _Stop stop) {
    final (label, background, foreground) = switch (stop) {
      _Stop.delete => (
        AppLocale.delete,
        theme.colorScheme.error,
        theme.colorScheme.onError,
      ),
      _Stop.save => (
        AppLocale.save,
        theme.colorScheme.primary,
        theme.colorScheme.onPrimary,
      ),
      _ => (
        AppLocale.cancel,
        theme.colorScheme.onSurface.withValues(alpha: 0.1),
        theme.colorScheme.onSurface,
      ),
    };
    return Container(
      padding: EdgeInsets.all(2.r),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(9.r),
        border: Border.all(
          color: _stop == stop ? theme.colorScheme.primary : Colors.transparent,
          width: 2.r,
        ),
      ),
      child: Material(
        color: background,
        borderRadius: BorderRadius.circular(6.r),
        child: InkWell(
          key: ValueKey(stop.name),
          canRequestFocus: false,
          borderRadius: BorderRadius.circular(6.r),
          onTap: () => _tap(stop),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 14.r, vertical: 7.r),
            child: Text(
              label.getString(context),
              style: TextStyle(
                fontSize: 12.r,
                fontWeight: FontWeight.w600,
                color: foreground,
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _tap(_Stop stop) {
    if (_busy) return;
    SfxService().playNavSound();
    _unfocus();
    setState(() => _stop = stop);
    _activateStop();
  }

  void _activateStop() {
    switch (_stop) {
      case _Stop.target:
        _pickTarget();
      case _Stop.launchLike:
        _pickTemplate();
      case _Stop.delete:
        _delete();
      case _Stop.cancel:
        _close();
      case _Stop.save:
        _save();
      case _Stop.name:
        _nameFocus.requestFocus();
      case _Stop.arguments:
        _argumentsFocus.requestFocus();
    }
  }
}

/// Launcher icon of an installed app, with a placeholder while it loads.
class _AppIcon extends StatefulWidget {
  final String package;

  const _AppIcon({required this.package});

  @override
  State<_AppIcon> createState() => _AppIconState();
}

class _AppIconState extends State<_AppIcon> {
  late final Future<Uint8List?> _icon = AndroidService.getAppIcon(
    widget.package,
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _icon,
    builder: (context, snapshot) => snapshot.data == null
        ? Icon(Symbols.apps_rounded, size: 20.r)
        : Image.memory(snapshot.data!, gaplessPlayback: true),
  );
}

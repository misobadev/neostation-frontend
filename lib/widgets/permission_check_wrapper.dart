import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/save_sync_engine_switch.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/sqlite_config_provider.dart';
import 'setup_wizard.dart';
import 'splash_status_layout.dart';

/// Widget that checks the initial configuration and shows the wizard if necessary
class PermissionCheckWrapper extends StatefulWidget {
  final Widget child;

  static const String setupCompletedKey = 'setup_completed_prefs';

  const PermissionCheckWrapper({super.key, required this.child});

  @override
  State<PermissionCheckWrapper> createState() => _PermissionCheckWrapperState();
}

class _PermissionCheckWrapperState extends State<PermissionCheckWrapper> {
  bool _needsSetup = false;
  bool _isChecking = true;

  static final _log = LoggerService.instance;

  @override
  void initState() {
    super.initState();

    // Check whether initial configuration is needed
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkInitialSetup();
    });
  }

  static const String setupCompletedKey = 'setup_completed_prefs';

  Future<void> _checkInitialSetup() async {
    try {
      // Fast-path: SharedPreferences flag survives SD-card unavailability and
      // early-launcher boot races. If set, skip the wizard unconditionally.
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(PermissionCheckWrapper.setupCompletedKey) == true) {
        _pushWizardActive(false);
        setState(() {
          _needsSetup = false;
          _isChecking = false;
        });
        return;
      }

      if (!mounted) return;
      final configProvider = Provider.of<SqliteConfigProvider>(
        context,
        listen: false,
      );

      if (!configProvider.initialized) {
        await configProvider.initialize();
      }

      // Only the wizard's own finish marks setup as done. Having a ROM folder
      // used to count too, but the folder is picked halfway through: an app
      // closed or restarted after that step skipped the scan, the ES-DE
      // import and the art pack, and opened on an empty library. Every
      // released version saves this flag when the wizard finishes.
      final setupCompleted = configProvider.config.setupCompleted;

      if (setupCompleted) {
        // The database may have opened only now, after the start-up's look.
        await SaveSyncEngineSwitch.instance.load();
        // Backfill the SharedPreferences flag, which this check reads first.
        await prefs.setBool(PermissionCheckWrapper.setupCompletedKey, true);
        _pushWizardActive(false);
        setState(() {
          _needsSetup = false;
          _isChecking = false;
        });
      } else {
        _pushWizardActive(true);
        setState(() {
          _needsSetup = true;
          _isChecking = false;
        });
      }
    } catch (e) {
      _log.e('Error checking initial setup: $e');
      _pushWizardActive(false);
      setState(() {
        _needsSetup = false;
        _isChecking = false;
      });
    }
  }

  /// Mirrors "the wizard is on screen" to the secondary display, which parks
  /// its app dock and launcher while setup runs. Pushed from here — the single
  /// place that decides whether the wizard shows — so a normal boot also clears
  /// a flag left behind by a run that was killed mid-wizard.
  void _pushWizardActive(bool active) {
    if (!mounted) return;
    Provider.of<SqliteConfigProvider>(
      context,
      listen: false,
    ).setSetupWizardActive(active);
  }

  Future<void> _completeSetup() async {
    final configProvider = Provider.of<SqliteConfigProvider>(
      context,
      listen: false,
    );
    // A failure here reaches the wizard, which says so and lets the user try
    // again.
    await configProvider.completeSetup();

    // After a reinstall the folder picked can hold the record of a save sync
    // engine the lost preferences no longer know of, and no restart follows.
    // Only now, as the switch can't be undone: a folder tried in the wizard
    // and then changed must not turn it on.
    await SaveSyncEngineSwitch.instance.load();

    // Setup is done — let the secondary display bring in the dock/launcher.
    configProvider.setSetupWizardActive(false);

    // Persist flag to SharedPreferences so the wizard is never shown again
    // even if the SQLite DB is temporarily inaccessible (e.g. SD card not ready).
    // Setup is already saved as completed in the database, which restores
    // this flag at the next start if it can't be written now.
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(setupCompletedKey, true);
    } catch (e) {
      _log.w('Could not save the setup flag to preferences: $e');
    }

    if (!mounted) return;
    setState(() {
      _needsSetup = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_isChecking) {
      // Show loading while checking — same shimmering logo as the rest of the
      // startup chain, so this gate doesn't read as a separate plain screen.
      // Laid out by SplashStatusLayout (with no status block) rather than a
      // bare centred logo: that keeps the glyph at the same size and centre as
      // the screens on either side of this gate, so it doesn't jump.
      return const Scaffold(body: SplashStatusLayout(children: []));
    }

    if (_needsSetup) {
      // Show configuration wizard
      return SetupWizard(onComplete: _completeSetup);
    }

    // Show the normal app
    return widget.child;
  }
}

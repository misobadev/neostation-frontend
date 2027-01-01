import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../models/game_model.dart';
import '../models/system_model.dart';
import '../providers/file_provider.dart';
import '../sync/engine/sync_decision.dart' show PlayerChoice;
import '../sync/i_sync_provider.dart';
import '../sync/launch_sync.dart';
import '../sync/open_game_return.dart';
import '../services/game/game_session_manager.dart';
import '../services/game_service.dart';
import '../services/game_launch_manager.dart';
import '../services/logger_service.dart';
import '../widgets/game_launch_dialog.dart';
import 'save_notices.dart';

/// Asks the player [question] over the launch dialog, from [context] (the
/// launching screen's). Null: the player cancelled the launch.
///
/// [withdrawn] completes when the launch is over before the player answered
/// (its dialog dismissed, its screen gone, another game started): the question
/// must then close itself, and its answer is no longer read.
///
/// The question's navigation layer must be pushed with `modal: true`: the
/// launch dialog's is modal, and any other would land beneath it and never get
/// the controller. It must be released before the question answers, and as soon
/// as [withdrawn] completes, not after an exit animation: a layer released
/// later gives the controller back to the launch dialog, whose A and B then end
/// the session of a game that started meanwhile.
typedef AskPlayerAtLaunch = Future<PlayerChoice?> Function(
  BuildContext context,
  LaunchQuestion question,
  Future<void> withdrawn,
);

/// Tells the player that the server's save, which they chose, didn't arrive, and
/// asks whether to launch with this device's: true to launch, false or null not
/// to. Asked over the launch dialog, under the same rules as
/// [AskPlayerAtLaunch].
typedef AskPlayerToLaunchAnyway = Future<bool?> Function(
  BuildContext context,
  Future<void> withdrawn,
);

/// The launch started last. An earlier one still finishing (its dialog
/// dismissed meanwhile) leaves the state all launches share alone.
Object? _latestLaunch;

/// Standardizes the game launch workflow: Session initialization -> Progress Dialog -> Delay -> Execution -> Monitoring.
///
/// Workflow details:
/// 1. Initializes a new session via [GameLaunchManager].
/// 2. Displays the [GameLaunchDialog] to show loading progress and metadata.
/// 3. Introduces a brief delay (2s) to ensure the UI has settled and provide feedback.
/// 4. Executes the emulator/game via [GameService.launchGame].
///
/// Responsibility requirements for the caller:
/// - Deactivate gamepad/keyboard navigation BEFORE calling this function.
/// - Implement [onGameClosed] to reactive navigation and refresh application state (DB, sync status, etc.).
/// - Handle [onLaunchFailed] to display error messages and perform state cleanup.
///
/// [askPlayer] asks the player when the save sync has a question
/// ([LaunchPass.question]). When the player cancels, or the launch dialog is
/// dismissed or the launching screen gone before the answer, nothing is
/// launched: [onGameClosed] is called, [onLaunchFailed] isn't. Without
/// [askPlayer] such a launch goes on without syncing.
///
/// [askToLaunchAnyway] asks whether to go on when the player chose the server's
/// save and it wasn't synced ([ChoiceNotSynced]); a no ends the launch as a
/// cancel does. Without it such a launch goes on. When this device's save was
/// chosen and not synced, the launch goes on and the bell says so.
///
/// A game started before the answer (an earlier launch, dismissed, that went
/// on) also ends this launch. Its dialog then stays, as that game's: the two
/// share one session, which closing the dialog would end while the game runs.
///
/// Throws:
/// - Exceptions from [GameService.launchGame] are propagated to the caller.
Future<void> launchGameWithDialog({
  required BuildContext context,
  required GameModel game,
  required SystemModel system,
  required FileProvider fileProvider,
  required ISyncProvider syncProvider,
  required VoidCallback onGameClosed,
  Future<void> Function(BuildContext context, GameLaunchResult result)?
  onLaunchFailed,
  AskPlayerAtLaunch? askPlayer,
  AskPlayerToLaunchAnyway? askToLaunchAnyway,
}) async {
  final launch = _latestLaunch = Object();
  final gamesStarted = GameSessionManager.gamesStarted.value;
  bool otherGameStarted() =>
      GameSessionManager.gamesStarted.value != gamesStarted;
  // Open the launch-pending window immediately so a transient app resume during
  // the dialog/handoff can't clear the Now Playing state (see
  // GameService.isGameLaunchInProgress). Closed by _registerGameLaunch on
  // success, or below on failure.
  GameService.beginLaunchPending();
  await GameLaunchManager().beginSession();
  if (!context.mounted) {
    GameService.clearLaunchPending();
    return;
  }

  // Display the launch overlay.
  showDialog(
    context: context,
    barrierDismissible: true,
    builder: (_) => GameLaunchDialog(
      game: game,
      system: system,
      fileProvider: fileProvider,
      syncProvider: syncProvider,
      onGameClosed: onGameClosed,
    ),
  );
  final dialog = _topRoute(Navigator.of(context, rootNavigator: true));

  // Ends the launch with no game started. Whatever asked the player has
  // released its navigation layer by now: the dialog's goes with its route,
  // and [onGameClosed], which its dispose calls once, gives the controller
  // back to the launching screen.
  void endLaunch() {
    if (identical(_latestLaunch, launch)) {
      GameService.clearLaunchPending();
      GameLaunchManager().onDialogDisposed();
    }
    _removeRoute(dialog);
  }

  // Pull newer cloud saves before the emulator starts, alongside the UX settle
  // delay so the two waits don't stack. The download is best-effort: a sync
  // failure, timeout, or unsupported provider must never block the launch.
  // Saves are small, so a reachable server resolves this in well under a
  // second; the timeout only bites on a slow/half-reachable server, where we
  // bound the launch-blocking wait at 8s and start the game on the local save.
  // The timeout below bounds only how long the launch waits — it does not
  // cancel the download. Hand the provider a matching deadline so a late
  // download that finishes after we've launched on the local save abandons its
  // write instead of clobbering the .srm the emulator now has open.
  // The sync waits first, 5s at most, for a return sync of this game still
  // running (if it still is, this launch syncs nothing), so the launch waits
  // 5s + 8s at worst, and it checks the saves earlier launches downloaded
  // while the game may have been open (see OpenGameReturn.syncBeforeLaunch).
  // When the player is asked, their time comes on top, and after the answer
  // 5s + 8s at worst once more.
  final settled = Future<void>.delayed(const Duration(seconds: 2));
  var synced = await OpenGameReturn.syncBeforeLaunch(
    game,
    syncProvider,
    systemFolder: system.folderName,
    ask: askPlayer == null
        ? null
        : (question) => _askOverDialog(
            context,
            dialog,
            (context, withdrawn) => askPlayer(context, question, withdrawn),
            otherGameStarted: otherGameStarted,
          ),
  );
  if (synced is ChoiceNotSynced) {
    if (synced.choice == PlayerChoice.thisDevice) {
      reportChoiceNotSynced(
        synced.missed,
        gameName: game.name.isNotEmpty ? game.name : game.romname,
        systemName: system.realName,
      );
    } else if (askToLaunchAnyway != null &&
        (!context.mounted ||
            !await _launchesAnyway(
              context,
              dialog,
              askToLaunchAnyway,
              otherGameStarted: otherGameStarted,
            ))) {
      synced = const LaunchCancelled();
    }
  }
  if (synced is LaunchCancelled) {
    if (otherGameStarted()) {
      // The question's layer gave the controller back to the dialog, where A
      // and B end the session. While a game runs no layer has it on desktop,
      // as the launch of an emulator leaves it (GameLaunchService). Not on
      // Android: the dialog can't be dismissed there until the player returns
      // (GameLaunchManager.canDismiss), and nothing would wake it then. With
      // the dialog gone, the controller is another screen's or launch's.
      if (!Platform.isAndroid &&
          dialog.isActive &&
          GameService.isGameLaunched) {
        GamepadNavigationManager.deactivateAll();
      }
      return;
    }
    endLaunch();
    // One due while this launch was pending did nothing.
    OpenGameReturn.scheduleReturnSync();
    return;
  }
  await settled;
  if (!context.mounted) {
    endLaunch();
    return;
  }

  final result = await GameService.launchGame(context, system, game);

  if (result.success) {
    // Notify manager to begin background process monitoring. On success
    // _registerGameLaunch has already closed the launch-pending window
    // (isGameLaunched now covers it).
    GameLaunchManager().onGameStarted(
      emulatorExe: GameService.launchedEmulatorExe,
    );
  } else {
    // Clean up session and close dialog on failure.
    endLaunch();
    if (onLaunchFailed != null && context.mounted) {
      await onLaunchFailed(context, result);
    }
  }
}

/// Whether the player, asked with [ask], launches without the server's save they
/// chose. A question that fails doesn't stop the launch, as for the first one.
Future<bool> _launchesAnyway(
  BuildContext context,
  Route<Object?> dialog,
  AskPlayerToLaunchAnyway ask, {
  required bool Function() otherGameStarted,
}) async {
  try {
    return await _askOverDialog(
          context,
          dialog,
          ask,
          otherGameStarted: otherGameStarted,
        ) ??
        false;
  } catch (e) {
    LoggerService.instance.e(
      'Asking whether to launch anyway failed: ${e.runtimeType}',
    );
    return true;
  }
}

/// Asks the player with [ask] over the launch [dialog]. Null, the launch
/// cancelled, also when the dialog is dismissed, the launching screen
/// ([context]) is gone or another game started: before the question, nothing
/// is asked; during it, the question is withdrawn.
Future<T?> _askOverDialog<T extends Object>(
  BuildContext context,
  Route<Object?> dialog,
  Future<T?> Function(BuildContext context, Future<void> withdrawn) ask, {
  required bool Function() otherGameStarted,
}) async {
  bool isOver() => !context.mounted || !dialog.isActive || otherGameStarted();
  if (isOver()) return null;

  var open = true;
  final withdrawn = Completer<void>();
  void withdraw() {
    if (!withdrawn.isCompleted) withdrawn.complete();
  }

  // The dialog and the screen both go during a frame, so looking after each
  // one is enough; no frame is asked for. A game starts without one.
  void watch(Duration _) {
    if (!open) return;
    if (isOver()) {
      withdraw();
    } else {
      WidgetsBinding.instance.addPostFrameCallback(watch);
    }
  }

  final manager = GameLaunchManager()..questionOpened(withdrawn);
  try {
    // The dialog takes the controller after its first frame; the question
    // must come after that, or it would end up beneath the dialog.
    if (dialog is ModalRoute && dialog.subtreeContext == null) {
      await WidgetsBinding.instance.endOfFrame;
    }
    if (!context.mounted || isOver()) return null;
    WidgetsBinding.instance.addPostFrameCallback(watch);
    GameSessionManager.gamesStarted.addListener(withdraw);
    final choice = await Future.any([
      ask(context, withdrawn.future),
      withdrawn.future.then((_) => null),
    ]);
    return isOver() ? null : choice;
  } catch (_) {
    if (isOver()) return null;
    rethrow;
  } finally {
    open = false;
    GameSessionManager.gamesStarted.removeListener(withdraw);
    manager.questionClosed(withdrawn);
  }
}

/// The route on top of [navigator].
Route<Object?> _topRoute(NavigatorState navigator) {
  late Route<Object?> top;
  // Stops at the first route it is given, the top one: nothing is popped.
  navigator.popUntil((route) {
    top = route;
    return true;
  });
  return top;
}

/// Removes [route] alone, whatever is over it; nothing when it is gone
/// already.
void _removeRoute(Route<Object?> route) {
  final navigator = route.navigator;
  if (navigator == null || !route.isActive) return;
  if (route.isCurrent) {
    navigator.pop();
  } else {
    navigator.removeRoute(route);
  }
}

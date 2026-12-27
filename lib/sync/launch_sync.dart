/// The steps of a launch's save sync for a provider that can ask the player:
/// plan, ask, run. A provider without them is synced at the launch by
/// [ISyncProvider.syncGameSavesBeforeLaunch], as always; no provider of the
/// app has them yet.
library;

import 'dart:async';

import 'package:neostation/models/game_model.dart';
import 'package:neostation/services/logger_service.dart';

import 'engine/game_pass_plan.dart';
import 'engine/sync_decision.dart';
import 'i_sync_provider.dart';

/// A sync provider that plans a launch's sync before it runs it, so the
/// player can be asked in between. Optional, beside [ISyncProvider].
abstract interface class LaunchPassProvider {
  /// Plans the sync of [game]'s saves before its launch, and writes nothing.
  /// Null: this launch is synced by
  /// [ISyncProvider.syncGameSavesBeforeLaunch], on the same [deadline].
  ///
  /// [deadline] is the launch's wait. It is cancelled when the wait ends,
  /// which it also does when the plan asks: the run is then given its own.
  Future<LaunchPass?> planLaunch(
    GameModel game, {
    required SyncDeadline deadline,
  });
}

/// A launch's sync, planned.
abstract interface class LaunchPass {
  /// What to ask the player before [run]; null when there is nothing to ask.
  LaunchQuestion? get question;

  /// Runs the plan, with the player's [choice] ([PlayerChoice.none] when
  /// there was no [question]). Called once at most, and never when the player
  /// cancelled the launch or couldn't be asked.
  ///
  /// Once [deadline] has expired, the game may be starting: no write of a
  /// save may begin.
  ///
  /// The question may have been open for hours. Meanwhile the player may have
  /// signed in to another account or picked another provider, and the files
  /// here and on the server may have changed: the plan is then out of date.
  /// Nothing checks this for the implementer, who must do so before each
  /// write.
  Future<SyncResult> run(PlayerChoice choice, {required SyncDeadline deadline});
}

/// What the player is asked at a launch: which side to keep, one answer for
/// all of [saves].
final class LaunchQuestion {
  LaunchQuestion(Iterable<SavePlan> saves) : saves = List.unmodifiable(saves);

  /// The saves the answer covers ([GamePassPlan.dialogSaves]).
  final List<SavePlan> saves;
}

/// Asks the player [question]. Null: the player cancelled the launch.
typedef AskPlayer = Future<PlayerChoice?> Function(LaunchQuestion question);

/// The launch's sync ended with the launch cancelled: nothing was run, and
/// the game must not start.
final class LaunchCancelled extends SyncResult {
  const LaunchCancelled() : super(success: false, message: 'Launch cancelled');
}

/// Syncs [game]'s saves with [provider] without launching it: the provider's
/// pre-launch sync with no deadline, as no game is about to start. Never
/// plans, so it can never ask.
Future<SyncResult> syncWithoutLaunch(GameModel game, ISyncProvider provider) =>
    provider.syncGameSavesBeforeLaunch(game);

/// The first part of a launch's sync with [planner], within the launch's wait
/// ([deadline]): plans, and runs a plan that doesn't ask. Null when the
/// provider's own pre-launch sync is to be used, and a [LaunchToAsk] when the
/// player has to be asked, which is done outside the wait.
///
/// A plan that ends after the wait neither asks nor runs.
Future<SyncResult?> planLaunchSync(
  GameModel game,
  LaunchPassProvider planner, {
  required SyncDeadline deadline,
}) async {
  final pass = await planner.planLaunch(game, deadline: deadline);
  if (deadline.isExpired) return SyncResult.fail(SyncError.networkError);
  if (pass == null) return null;
  final question = pass.question;
  if (question != null) return LaunchToAsk._(pass, question);
  return pass.run(PlayerChoice.none, deadline: deadline);
}

/// A launch's sync that waits for the player's answer.
final class LaunchToAsk extends SyncResult {
  const LaunchToAsk._(this._pass, this._question)
    : super(success: false, error: SyncError.conflictDetected);

  final LaunchPass _pass;
  final LaunchQuestion _question;

  static final _log = LoggerService.instance;

  /// Asks the player, for as long as it takes, then runs the plan with the
  /// answer within a wait of its own of [budget]. [LaunchCancelled] when the
  /// player cancels. When the player can't be asked ([ask] is null, or it
  /// fails), nothing is run and the launch goes on without syncing. Never
  /// throws.
  ///
  /// [beforeRun] is called after the answer, before that wait starts: what it
  /// returns, unless null, is the result, and nothing is run.
  Future<SyncResult> askThenRun(
    AskPlayer? ask, {
    required Duration budget,
    required Future<SyncResult?> Function() beforeRun,
  }) async {
    if (ask == null) {
      _log.w('Pre-launch sync skipped: nothing to ask the player with');
      return SyncResult.fail(SyncError.conflictDetected);
    }
    final PlayerChoice? choice;
    try {
      choice = await ask(_question);
    } catch (e) {
      _log.e(
        'Pre-launch sync skipped: asking the player failed: ${e.runtimeType}',
      );
      return SyncResult.fail(SyncError.conflictDetected);
    }
    if (choice == null) return const LaunchCancelled();
    // Not an answer: the question stays open for the next launch.
    if (choice == PlayerChoice.none) {
      return SyncResult.fail(SyncError.conflictDetected);
    }
    return await beforeRun() ?? await _run(choice, budget);
  }

  Future<SyncResult> _run(PlayerChoice choice, Duration budget) async {
    final deadline = SyncDeadline(budget);
    Future<SyncResult> run() async => _pass.run(choice, deadline: deadline);
    try {
      return await run().timeout(
        budget,
        onTimeout: () => SyncResult.fail(SyncError.networkError),
      );
    } catch (e) {
      _log.e(
        'Pre-launch sync failed after the player\'s choice: ${e.runtimeType}',
      );
      return SyncResult.fail(SyncError.unknown);
    } finally {
      deadline.cancel();
    }
  }
}

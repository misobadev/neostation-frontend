/// How a game's saves stand, for its icon and its settings, from what the save
/// sync engine says of each save. The words are in `game_sync_status_text.dart`.
library;

import '../models/neo_sync_models.dart';
import 'engine/game_pass_plan.dart';
import 'engine/game_pass_run.dart';
import 'engine/sync_decision.dart';

/// How [save] stands once a pass has run it. Its decision's own status is how
/// it stood before.
SyncStatus statusAfterRun(SaveRunResult save) {
  final decided = save.decision?.status ?? SyncStatus.unknown;
  bool noted(SaveRunNote note) => save.notes.contains(note);
  return switch (save.outcome) {
    SaveRunOutcome.downloaded ||
    SaveRunOutcome.uploaded ||
    SaveRunOutcome.uploadedAsNew ||
    SaveRunOutcome.adopted => SyncStatus.inSync,
    SaveRunOutcome.reset =>
      save.notOnServer ? SyncStatus.deletedOnServer : SyncStatus.downloadAgain,
    SaveRunOutcome.waiting =>
      noted(SaveRunNote.uploadFailed) || noted(SaveRunNote.stillWriting)
          ? SyncStatus.uploadDue
          : SyncStatus.conflict,
    SaveRunOutcome.dropped => SyncStatus.noSave,
    SaveRunOutcome.left when noted(SaveRunNote.otherCore) =>
      SyncStatus.otherCore,
    // Nothing moved, so it stands as it did.
    SaveRunOutcome.nothing ||
    SaveRunOutcome.recorded ||
    SaveRunOutcome.left ||
    SaveRunOutcome.didNotSync => decided,
  };
}

/// How a game stands, from how each of its [saves] does: the first that holds
/// of [_order]. One save gone from the server says nothing of a game whose
/// other saves are in sync.
GameSyncStatus gameStatusOf(Iterable<SyncStatus> saves) {
  final all = saves.toSet();
  for (final status in _order) {
    if (all.contains(status)) return _gameStatus(status);
  }
  return GameSyncStatus.noSaveFound;
}

/// What the player has to know first comes first.
const _order = [
  SyncStatus.conflict,
  SyncStatus.downloadAgain,
  SyncStatus.newerOnServer,
  SyncStatus.uploadDue,
  SyncStatus.unknown,
  SyncStatus.inSync,
  SyncStatus.otherCore,
  SyncStatus.deletedOnServer,
  SyncStatus.noSave,
];

GameSyncStatus _gameStatus(SyncStatus status) => switch (status) {
  SyncStatus.inSync || SyncStatus.otherCore => GameSyncStatus.upToDate,
  SyncStatus.uploadDue => GameSyncStatus.localOnly,
  SyncStatus.newerOnServer => GameSyncStatus.newerOnServer,
  SyncStatus.conflict => GameSyncStatus.waitingForLaunch,
  SyncStatus.deletedOnServer => GameSyncStatus.deletedOnServer,
  SyncStatus.downloadAgain => GameSyncStatus.downloadAgain,
  SyncStatus.unknown => GameSyncStatus.unknown,
  SyncStatus.noSave => GameSyncStatus.noSaveFound,
};

/// How the game [plan] was made for stands, nothing having been run: for a
/// status-only plan, and for a launch the player cancelled.
GameSyncStatus gameStatusOfPlan(GamePassPlan plan) => plan.failure != null
    ? GameSyncStatus.unknown
    : gameStatusOf([
        for (final save in plan.saves)
          save.decision?.status ?? SyncStatus.unknown,
      ]);

/// How the game [pass] was run for stands now. A pass that was refused can't
/// tell: its plan may ([gameStatusOfPlan]).
GameSyncStatus gameStatusOfRun(GamePassResult pass) => pass.refusal != null
    ? GameSyncStatus.unknown
    : gameStatusOf(pass.saves.map(statusAfterRun));

/// What the notification bell says after a pass of the save sync engine.
/// Nothing in the app runs the engine yet: today's sync has its own texts
/// (`kept_cloud_copy_notice.dart`).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';

import '../l10n/app_locale.dart';
import '../services/global_notification_service.dart';
import '../sync/engine/game_pass_plan.dart';
import '../sync/engine/game_pass_run.dart';
import '../sync/engine/save_identity.dart';
import '../sync/engine/sync_decision.dart';
import '../sync/launch_sync.dart';
import '../sync/save_sync_status.dart';

/// What a notice says, with the [AppLocale] key of its text.
enum SaveNoticeKind {
  /// The two sides differ and wait for a launch, which may ask. It promises no
  /// question: a launch can settle some of these cases by itself.
  waitsForLaunch(AppLocale.saveNoticeWaits),

  /// Changed on both sides during play: uploaded on return, the server's kept.
  uploadedOnReturn(AppLocale.saveNoticeUploadedOnReturn),

  /// The player chose this device's save: uploaded, the server's kept.
  deviceSaveChosen(AppLocale.saveNoticeDeviceChosen),

  /// The player chose the server's save: downloaded, this device's kept.
  serverSaveChosen(AppLocale.saveNoticeServerChosen),

  /// Met for the first time, or gone and back: a launch took the server's save
  /// unasked, and kept this device's.
  serverSaveTaken(AppLocale.saveNoticeServerTaken),

  /// The same in the pass of an emulator's own folder, which has no launch.
  serverSaveTakenInFolder(AppLocale.saveNoticeServerTakenFolder),

  /// The emulator ignored a launch's download, and the next launch downloads
  /// again.
  downloadIgnored(AppLocale.openGameIgnoredDownload),

  /// As [downloadIgnored], and it is already downloaded again.
  ignoredThenDownloaded(AppLocale.saveNoticeIgnoredDownloaded),

  /// As [downloadIgnored], and the server has no copy left to download.
  ignoredNotOnServer(AppLocale.saveNoticeIgnoredNotOnServer),

  /// A file of an emulator's own folder differs, and is left alone: no launch
  /// will ever ask about it.
  folderSaveDiffers(AppLocale.saveNoticeFolderDiffers),

  /// The player chose this device's save, and it didn't go up.
  choiceNotSynced(AppLocale.saveNoticeChoiceNotSynced);

  const SaveNoticeKind(this.textKey);

  final String textKey;
}

/// What the bell says about [save], as a pass at [moment] with the player's
/// [choice] left it; null for nothing. [asked] is whether the choice covers it.
///
/// What was moved goes by the outcome and what was decided, not by
/// [SaveRunResult.bell], which stays quiet when the record couldn't be written
/// after a save was replaced. A folder's file that waits has its kind at every
/// pass: how often it is said is [showSaveNotices]' to know.
SaveNoticeKind? saveNoticeOf(
  SaveRunResult save, {
  required SyncMoment moment,
  PlayerChoice choice = PlayerChoice.none,
  bool asked = false,
}) {
  if (choice == PlayerChoice.thisDevice && _missed(save, choice, asked)) {
    return SaveNoticeKind.choiceNotSynced;
  }
  final decision = save.decision;
  if (decision == null) return null;
  final inFolder = moment == SyncMoment.folderPass;
  switch (save.outcome) {
    case SaveRunOutcome.downloaded:
      if (!decision.bell) return null;
      if (decision.action == SyncAction.resetThenDownload) {
        return SaveNoticeKind.ignoredThenDownloaded;
      }
      if (inFolder) return SaveNoticeKind.serverSaveTakenInFolder;
      return choice == PlayerChoice.server
          ? SaveNoticeKind.serverSaveChosen
          : SaveNoticeKind.serverSaveTaken;
    case SaveRunOutcome.uploaded:
    case SaveRunOutcome.uploadedAsNew:
      if (!decision.bell) return null;
      return choice == PlayerChoice.thisDevice
          ? SaveNoticeKind.deviceSaveChosen
          : SaveNoticeKind.uploadedOnReturn;
    case SaveRunOutcome.reset:
      return save.notOnServer
          ? SaveNoticeKind.ignoredNotOnServer
          : SaveNoticeKind.downloadIgnored;
    case SaveRunOutcome.waiting:
    // A save gone here whose file is back waits in its record's state alone.
    case SaveRunOutcome.recorded:
      if (statusAfterRun(save) != SyncStatus.conflict) return null;
      if (inFolder) return SaveNoticeKind.folderSaveDiffers;
      return save.bell ? SaveNoticeKind.waitsForLaunch : null;
    case SaveRunOutcome.nothing:
    case SaveRunOutcome.adopted:
    case SaveRunOutcome.dropped:
    case SaveRunOutcome.left:
    case SaveRunOutcome.didNotSync:
      return null;
  }
}

/// The saves [question] covers for which [pass], run with the player's answer
/// [choice], didn't carry it out ([ReportsChoice.choiceMissed]).
List<SaveIdentity> choiceMissedBy(
  GamePassResult pass,
  LaunchQuestion question,
  PlayerChoice choice,
) => [
  for (final SavePlan(:identity) in question.saves)
    if (pass[identity] case final save
        when save == null || _missed(save, choice, true))
      identity,
];

/// Whether what was decided for [save] was done, as far as the save itself goes.
bool _carriedOut(SaveRunResult save) {
  final decision = save.decision;
  if (decision == null || save.outcome.unfinished) return false;
  return switch (save.outcome) {
    SaveRunOutcome.waiting => false,
    // Reset, but the download that was to follow didn't land.
    SaveRunOutcome.reset => decision.action != SyncAction.resetThenDownload,
    _ => true,
  };
}

/// Whether [save] was to move as the player chose, and didn't. With no decision,
/// as after a pass that was refused or stopped, only the question tells whether
/// it was to move at all ([asked]).
bool _missed(SaveRunResult save, PlayerChoice choice, bool asked) {
  final decision = save.decision;
  if (decision == null) return asked;
  final moves = switch (decision.action) {
    SyncAction.upload ||
    SyncAction.uploadAsNew => choice == PlayerChoice.thisDevice,
    SyncAction.download ||
    SyncAction.resetThenDownload => choice == PlayerChoice.server,
    // Decided again after the server refused, and not settled.
    SyncAction.ask || SyncAction.fetch => true,
    _ => false,
  };
  return moves && !_carriedOut(save);
}

/// Whose pass it was, for [showSaveNotices].
sealed class SaveNoticeScope {
  const SaveNoticeScope();
}

/// [game]'s pass. [gameName] and [systemName], as the player knows them, are
/// the titles: the system's for a memory card its games share.
final class GameNoticeScope extends SaveNoticeScope {
  const GameNoticeScope(
    this.game, {
    required this.gameName,
    required this.systemName,
  });

  final GameKey game;
  final String gameName;
  final String systemName;
}

/// The pass of the emulator's save folder at [folder], titled [name]. The path
/// only tells folders apart: it is never shown.
final class FolderNoticeScope extends SaveNoticeScope {
  const FolderNoticeScope(this.folder, {required this.name});

  final String folder;
  final String name;
}

/// Tells the player what [pass] did, with the [choice] it was run with and the
/// [question] that was the answer to, and takes away what it shows to be over.
///
/// One entry per game and kind, or per shared card and kind, as any game that
/// uses the card can settle it; one per folder and kind. The reminder that a
/// folder's save differs comes once per folder until the app starts again.
///
/// An entry that says a save waits, or that a choice wasn't synced, goes once a
/// pass that told every save of the game finds that no longer so. A pass that
/// failed, or was held back, takes nothing away. One run with a choice settles
/// by itself whether that was synced, whatever the game's other saves say: a
/// launch that stopped waiting for it may have said it wasn't.
void showSaveNotices(
  GamePassResult pass, {
  required SaveNoticeScope scope,
  PlayerChoice choice = PlayerChoice.none,
  LaunchQuestion? question,
  GlobalNotificationService? notifications,
}) {
  final bell = notifications ?? GlobalNotificationService();
  final asked = {...?question?.saves.map((save) => save.identity)};
  final toldEvery =
      pass.refusal == null && pass.saves.every((s) => s.decision != null);
  final about = <_Subject, List<SaveRunResult>>{
    // A game with no save left has nothing waiting either.
    if (scope case GameNoticeScope(:final game, :final gameName))
      _Subject.game(game, gameName): [],
    if (scope case FolderNoticeScope(:final folder, :final name))
      _Subject.folder(folder, name): [],
  };
  final own = about.keys.single;
  for (final save in pass.saves) {
    final subject = switch ((save.identity, scope)) {
      (final SharedCardIdentity card, GameNoticeScope(:final systemName)) =>
        _Subject.card(card, systemName),
      _ => own,
    };
    (about[subject] ??= []).add(save);
  }

  about.forEach((subject, saves) {
    final kinds = {
      for (final save in saves)
        ?saveNoticeOf(
          save,
          moment: pass.moment,
          choice: choice,
          asked: asked.contains(save.identity),
        ),
    };
    // Some of it went up: that the rest didn't is what matters.
    if (kinds.contains(SaveNoticeKind.choiceNotSynced)) {
      kinds.remove(SaveNoticeKind.deviceSaveChosen);
    }
    final over = toldEvery && !saves.any(_stillWaits);
    if (over) {
      bell.dismiss(subject.idOf(SaveNoticeKind.waitsForLaunch));
      bell.dismiss(subject.idOf(SaveNoticeKind.folderSaveDiffers));
    }
    final chosenHere =
        choice == PlayerChoice.thisDevice &&
        saves.any((save) => asked.contains(save.identity));
    if (chosenHere
        ? !kinds.contains(SaveNoticeKind.choiceNotSynced)
        : over && !saves.any(_mayStillGoUp)) {
      bell.dismiss(subject.idOf(SaveNoticeKind.choiceNotSynced));
    }
    if (kinds.contains(SaveNoticeKind.folderSaveDiffers) &&
        !_foldersTold.add(subject.key)) {
      kinds.remove(SaveNoticeKind.folderSaveDiffers);
    }
    for (final kind in SaveNoticeKind.values) {
      if (kinds.contains(kind)) subject.show(kind, bell);
    }
  });
}

/// Whether [save] still waits for a launch. Its record's state counts too:
/// while it says so, no later pass rings the bell again.
bool _stillWaits(SaveRunResult save) =>
    statusAfterRun(save) == SyncStatus.conflict ||
    const {
      SyncRecordState.conflictWaiting,
      SyncRecordState.goneHereTold,
    }.contains(save.decision?.state);

/// Whether [save] still has to go up, or that can't be told.
bool _mayStillGoUp(SaveRunResult save) =>
    const {
      SyncStatus.uploadDue,
      SyncStatus.unknown,
    }.contains(statusAfterRun(save)) ||
    save.decision?.state == SyncRecordState.uploadWaiting;

/// The folders whose reminder was given since the app started.
final Set<String> _foldersTold = {};

/// Forgets which folders' reminders were given, as a start of the app does.
@visibleForTesting
void resetFolderReminders() => _foldersTold.clear();

/// Tells the player that this device's save, which they chose at a launch,
/// wasn't synced for those [missed]: for the launch, which may know no more than
/// that (the run took too long, or never began). A shared card is named only
/// when no save of the game is among them.
void reportChoiceNotSynced(
  Iterable<SaveIdentity> missed, {
  required String gameName,
  required String systemName,
  GlobalNotificationService? notifications,
}) {
  _Subject? subject;
  for (final identity in missed) {
    switch (identity) {
      case GameSaveIdentity(:final game):
        subject = _Subject.game(game, gameName);
      case final SharedCardIdentity card:
        subject ??= _Subject.card(card, systemName);
      case FolderFileIdentity():
        break;
    }
  }
  subject?.show(
    SaveNoticeKind.choiceNotSynced,
    notifications ?? GlobalNotificationService(),
  );
}

/// What an entry is about.
@immutable
final class _Subject {
  const _Subject._(this.key, this.title, {this.isCard = false});

  _Subject.game(GameKey game, String title)
    : this._(_keyOf(['game', game.system, game.name]), title);

  _Subject.card(SharedCardIdentity card, String title)
    : this._(
        _keyOf(['card', card.system, card.home, card.cardName]),
        title,
        isCard: true,
      );

  _Subject.folder(String folder, String title)
    : this._(_keyOf(['folder', folder]), title);

  /// Tells subjects apart without naming a game, a file or a folder.
  final String key;
  final String title;
  final bool isCard;

  static String _keyOf(List<String> parts) =>
      crypto.md5.convert(utf8.encode(jsonEncode(parts))).toString();

  String idOf(SaveNoticeKind kind) => 'save-sync-${kind.name}-$key';

  void show(SaveNoticeKind kind, GlobalNotificationService bell) {
    final text = kind.textKey.getStringForCurrentLocale();
    bell.show(
      id: idOf(kind),
      title: title,
      message: isCard
          ? '$text ${AppLocale.keptCopySharedCard.getStringForCurrentLocale()}'
          : text,
    );
  }

  @override
  bool operator ==(Object other) => other is _Subject && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

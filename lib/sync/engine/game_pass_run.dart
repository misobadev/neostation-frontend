/// The run of one game's pass through the save sync engine, at one moment:
/// it carries out a [GamePassPlan] (NEO-341). Downloads (at a launch only),
/// uploads, kept copies and record writes, and what happened to each save.
/// A standalone emulator's save folder's pass runs the same way
/// ([GamePassRunner.runFolder]), downloads included. Nothing calls it yet.
library;

import 'dart:io' show FileSystemException;

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import '../../models/sync_models.dart';
import '../../models/sync_record.dart';
import '../retroarch_state_signature.dart';
import 'game_pass_plan.dart';
import 'game_pass_seams.dart';
import 'kept_copy_writer.dart';
import 'local_file_facts.dart';
import 'save_disk.dart';
import 'save_identity.dart';
import 'save_pairing.dart';
import 'save_transport.dart';
import 'sync_decision.dart';
import 'sync_record_store.dart';

/// The most bytes one save may hold to be downloaded: 256 MiB, as much as a
/// transport reads of one ([defaultMaxFetchBytes]). A bigger row is never
/// fetched, and bigger fetched bytes are never written.
const int defaultMaxDownloadBytes = defaultMaxFetchBytes;

/// The most server copies one game's pass takes: downloads and the server's
/// copies kept before uploads, together. A server that lists many names
/// can't make one pass fetch or write more than this.
const int defaultMaxServerCopies = 32;

/// Why the run of a game's pass didn't carry its plan out: nothing is
/// transferred or kept, and no record written, but for one thing. The
/// records of a plan that failed ([planFailed]) or was held back ([held])
/// whose file is gone here are still marked so ([SavePlan.goneRecords]), and
/// the record of a file found moved is still moved ([SavePlan.moveItem]).
enum GamePassRefusal {
  /// The plan has a failure ([GamePassPlan.failure]).
  planFailed,

  /// The connection has no account: nothing is written under none.
  noAccount,

  /// The plan read records of another provider or account than the
  /// connection's: its facts are not this connection's to write.
  otherConnection,

  /// The plan held the game back ([GamePassPlan.hold]).
  held,

  /// The launch dialog was shown and the player cancelled: no choice.
  cancelled,

  /// A choice was given for a plan whose launch shows no dialog.
  choiceWithoutDialog,

  /// The moment is not the plan's, or is one that never writes
  /// ([SyncMoment.statusOnly]) or has a pass of its own
  /// ([SyncMoment.folderPass], run by [GamePassRunner.runFolder] only).
  otherMoment,

  /// A folder's pass: the emulator may be open, so nothing of the folder is
  /// written.
  emulatorMayBeOpen,

  /// A folder's pass: a save's file, or where a download of it would go, is
  /// not inside the folder, so the plan is not this folder's.
  outsideFolder,
}

/// What happened to one save.
enum SaveRunOutcome {
  /// Nothing needed doing; at most the record's file check or state moved.
  nothing,

  /// The server's copy was written over this device's (or as a new file).
  downloaded,

  /// This device's file replaced the server's row.
  uploaded,

  /// This device's file was created on the server as a new row.
  uploadedAsNew,

  /// Both sides held the same bytes: the row was recorded as the base.
  adopted,

  /// Only the record was written: a row learnt, a version seen, a state.
  recorded,

  /// It waits: for a launch (`conflict_waiting`), or to upload
  /// (`upload_waiting`).
  waiting,

  /// The record was reset after an ignored launch download, and nothing
  /// downloaded now.
  reset,

  /// This connection's record of the save was dropped.
  dropped,

  /// Left as it is for a later pass, nothing written: it changed since the
  /// plan, or what to do with it can't be told now. Only its records whose
  /// file is gone here may have been marked so ([SaveRunNote.goneHere]).
  left,

  /// It didn't sync: something failed or was refused, nothing written. Only
  /// its records whose file is gone here may have been marked so
  /// ([SaveRunNote.goneHere]), and the record of a file that moved carried to
  /// it.
  didNotSync;

  /// Whether nothing was done of what the save's decision asked.
  bool get unfinished => this == left || this == didNotSync;
}

/// Why a save's step didn't finish as decided.
enum SaveRunNote {
  /// The whole game was refused ([GamePassResult.refusal]).
  refused,

  /// The plan has no decision for it under the choice made.
  notPlanned,

  /// An earlier save's record write failed: the run stopped.
  stopped,

  /// A download outside a launch (or a folder's pass).
  notAtLaunch,

  /// There is nowhere to download it, or its folder can't be made.
  noPlace,

  /// The plan asked to move the record's item first, and it can't be.
  moveRefused,

  /// The launch's wait (or a folder pass's) ran out first.
  deadline,

  /// A folder's pass: the emulator may be open, so the run stopped there,
  /// and nothing more was written.
  emulatorMayBeOpen,

  /// The row is bigger than one download may be, or the pass already took
  /// as many server copies as it may ([GamePassRunner.maxServerCopies]).
  capped,

  /// Fetching the server's copy failed.
  fetchFailed,

  /// The fetched state came from another core than this device's.
  otherCore,

  /// This device's file isn't what the plan read: changed, gone, or
  /// something other than a file is there now.
  changedSincePlan,

  /// The copy to keep first couldn't be kept.
  copyRefused,

  /// The download couldn't be written beside the save, or renamed in.
  writeFailed,

  /// The file is still being written: it uploads at a later pass.
  stillWriting,

  /// The server refused or failed the upload.
  uploadFailed,

  /// A folder's pass: the file is bigger than one download may be
  /// ([GamePassRunner.maxDownloadBytes]), so it isn't uploaded either.
  uploadTooLarge,

  /// The server refused a write twice.
  refusedTwice,

  /// Decided again after a refusal, the answer needs the player or a fetch;
  /// or there were no facts to decide again from.
  unresolved,

  /// The action needs the server's row, and the plan has none.
  noRow,

  /// The action needs the record's item and remote, and the plan has none.
  noRecord,

  /// A record write failed.
  recordWriteFailed,

  /// The download is in place, but the copy staged before it couldn't be
  /// put in Save history's slot. The step still finished.
  copyNotCommitted,

  /// The file of a record of the save is gone here: this pass marked it so
  /// ([SyncRecordState.goneHere]), so a file that appears there later is
  /// settled at a launch (case 10b) and never uploaded over the server's copy.
  /// Said beside the note of why the save's step didn't finish.
  goneHere;

  /// Whether the note leaves the step finished: it says something about a
  /// kept copy, or about the record, not about the save. Beside a note
  /// that isn't, the step is unfinished all the same.
  bool get isInformational => this == copyNotCommitted || this == goneHere;
}

/// What happened to one save of the game.
final class SaveRunResult {
  const SaveRunResult({
    required this.identity,
    required this.kind,
    required this.outcome,
    this.notes = const [],
    this.decision,
    this.keptCopy,
    this.bell = false,
    this.notOnServer = false,
    this.launchSynced = false,
    this.launchDownload,
  });

  final SaveIdentity identity;
  final SyncFileKind kind;
  final SaveRunOutcome outcome;
  final List<SaveRunNote> notes;

  /// The decision acted on: the plan's under the choice, or the one made
  /// again after a refusal. Null when none was.
  final SyncDecision? decision;

  /// Where the copy kept in Save history is. Internal: never logged.
  final String? keptCopy;

  /// Whether the bell tells the player about it.
  final bool bell;

  /// Whether the server surely held no copy of the save when [decision] was
  /// made: after a [SaveRunOutcome.reset], there is then nothing for the next
  /// launch to download.
  final bool notOnServer;

  /// Whether this launch synced the save ([SavePlan.syncsAtLaunch], and its
  /// step finished). Only a launch syncs a save; never true otherwise.
  final bool launchSynced;

  /// What a launch download wrote over a file here (case 12's facts), for
  /// the caller to keep; nothing stores them yet.
  final LaunchDownloadFacts? launchDownload;

  /// The kind, outcome and notes only.
  @override
  String toString() =>
      'SaveRunResult(${kind.name}, ${outcome.name}, '
      'notes ${notes.map((n) => n.name).join('+')})';
}

/// What the run of one game's pass did.
final class GamePassResult {
  const GamePassResult({
    required this.moment,
    this.refusal,
    this.saves = const [],
    this.wroteAnything = false,
    this.stoppedEarly = false,
  });

  final SyncMoment moment;

  /// Why the plan wasn't carried out; null when it was. Even then, a
  /// failed or held plan may have recorded saves as gone here
  /// ([GamePassRefusal]).
  final GamePassRefusal? refusal;

  /// One per save of the plan, in its order.
  final List<SaveRunResult> saves;

  /// Whether anything was written: a save, a copy, a server row or the
  /// record.
  final bool wroteAnything;

  /// Whether the run stopped before the last save: a record write failed,
  /// or, in a folder's pass, the emulator may have been opened.
  final bool stoppedEarly;

  /// The saves this launch synced.
  Set<SaveIdentity> get launchSynced => {
    for (final save in saves)
      if (save.launchSynced) save.identity,
  };

  /// The saves the bell tells about.
  Iterable<SaveRunResult> get notices => saves.where((s) => s.bell);

  /// The result of [identity], or null.
  SaveRunResult? operator [](SaveIdentity identity) {
    for (final save in saves) {
      if (save.identity == identity) return save;
    }
    return null;
  }

  /// Counts and reasons only.
  @override
  String toString() =>
      'GamePassResult(${moment.name}, ${refusal?.name ?? 'run'}, '
      '${saves.length} saves, wrote $wroteAnything, '
      'stopped $stoppedEarly)';
}

/// Carries out a [GamePassPlan] over the same collaborators the planner had,
/// with the kept copies ([KeptCopyWriter]) and the disk ([SaveDisk]) beside.
///
/// **Refused up front,** nothing written and every save "didn't sync": a
/// plan with a failure, a connection with no account (or not the one the
/// plan read the record under), a plan held back, a
/// dialog the player cancelled (no choice), a choice with no dialog, and a
/// moment other than the plan's. The one write: the records of a plan that
/// failed (its listing, offline) or was held back whose file is gone here
/// are marked so, as below, a record whose file the launch couldn't see is
/// marked as waiting, and the record of a file found moved is moved
/// with it, on the plan's own connection and moment, with no choice.
///
/// **A save gone here.** Each of a save's records whose own file is gone
/// ([SavePlan.goneRecords]) is marked so ([SyncRecordState.goneHere]) before
/// anything else is done with the save: the state alone, in this one place,
/// whatever the decision says of the state. So it holds whatever comes of
/// the step: no download now (on return, offline), one that doesn't land
/// (the wait, a fetch failed or capped, the target, the side file, the
/// rename), or a record that can't be moved. A download that lands records
/// the save synced. Known limits:
///
/// * a record write that fails after a download landed leaves the mark, so
///   progress made next is met as case 10b: it waits, with the bell, and the
///   next launch takes the server's copy and keeps this device's for good;
/// * a folder's pass whose listing failed marks nothing ([GamePassPlanner]);
/// * two games sharing one file can still mix up their saves, as nothing says
///   which of them last wrote it: one game's sweep uploads what the other
///   played offline, a game with no row takes the file's bytes as its own, and
///   so may either after an account switch in between. Where their cores
///   differ, a state of the one whose record the file doesn't have waits, and
///   the other's next state is written over it. And a launch of a game with no
///   row can make the others be asked though nothing is unsynced.
///
/// **A save a launch couldn't see** (its card isn't mounted, say, or it may
/// not read the file) has its record marked as waiting for a launch, with no
/// bell, at the launch only ([SavePlan.unseenRecords]). A file found there
/// later never goes up as a change made here. When it holds what the server
/// does, or what was last synced, nothing is asked; else the next launch asks.
/// **The bell never rings for that file,** a blank one or real progress alike:
/// the record waits already, so until that launch nothing tells the player the
/// progress isn't synced.
///
/// **A download** (at a launch only) goes, never skipping a step: the
/// launch's wait → the plan's fetched copy, else a fetch (a state whose
/// core differs from this device's is left) → the caps → the wait → the
/// target read again (the bytes the plan hashed, or still nothing there) →
/// the copy kept first (one per download: the decision's copy of this
/// device's save, else the before-download slot, staged) → a side file,
/// created exclusively → the wait, and the target checked again → the
/// rename into place → the staged slot committed → the record → the file
/// check cleared. A failure before the rename removes the side file, the
/// staged slot and a copy just kept; once a rename was tried, no kept copy
/// is removed. After a rename the record is always written, wait or not.
///
/// **An upload** goes from a file that has settled (on return and in the
/// sweep, not at a launch), with the same bytes as the plan's; the server's
/// copy is fetched and kept first where the decision says so, and the
/// update then based on what was fetched. A write the server refuses is
/// decided again once, from the server's current facts
/// ([SaveWriteStale.current]); a row gone on update is created; a create
/// that finds the name taken is a first meeting.
///
/// **Record writes** are whole remotes under the connection's scope, built
/// from the record as read: from the fetched or written row (never the
/// listed one) for a transfer; the state only for a wait, an upload waiting,
/// a save deleted on the server and a record gone here. The item's file
/// check is recorded only when the file's time was at least [fileTimeStep]
/// older than its hash. An item with no identity (the old provider code makes
/// such, and so did the copy of its records) is given its save's before
/// anything else, at every pass that finds its file, in sync or not: that is
/// how the record is found once the file is moved or gone. A save moved before
/// its first such pass is a first meeting. One deleted before it is found by
/// its path, anywhere under the game's folders.
/// A record write that fails stops the run: no later save is touched, and
/// nothing already renamed is undone.
///
/// **A folder's pass** ([runFolder]) runs the same way at
/// [SyncMoment.folderPass], which stands in for a launch: it downloads, and
/// uploads only a file that has settled, as on return. Its own wait is
/// checked where a launch's is, and so is the emulator: once it may be
/// open, the run stops, and nothing more is written.
///
/// Logs nothing: the result's outcomes, notes and counts say what happened.
final class GamePassRunner {
  GamePassRunner({
    required this.transport,
    required this.store,
    required this.files,
    required this.connection,
    required this.copies,
    required this.disk,
    this.maxDownloadBytes = defaultMaxDownloadBytes,
    this.maxServerCopies = defaultMaxServerCopies,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final SaveTransport transport;
  final SyncRecordStore store;
  final LocalFileFacts files;
  final SyncConnection connection;
  final KeptCopyWriter copies;
  final SaveDisk disk;

  /// The most bytes one save may hold to be downloaded.
  final int maxDownloadBytes;

  /// The most server copies one run takes: each download, and each server
  /// copy fetched or kept before an upload, counts one.
  final int maxServerCopies;

  final DateTime Function() _clock;

  /// Runs [plan] at [moment] for [target], the game the plan was made for.
  ///
  /// [choice] is the player's answer in the launch dialog, when the plan
  /// asks ([GamePassPlan.asks]). [launchSynced] is what the plan was given:
  /// the saves the launch before this return synced.
  ///
  /// [deadline] is the launch's wait, read at [SyncMoment.launch] only.
  /// After the launch dialog, it must be a fresh one made from what was
  /// left of the wait when the dialog opened: the time the dialog is open
  /// doesn't count against the wait, and the plan's own deadline, still
  /// running meanwhile, would make every write of the player's choice
  /// "didn't sync".
  Future<GamePassResult> run(
    GamePassPlan plan,
    SyncMoment moment, {
    required GamePassTarget target,
    PlayerChoice choice = PlayerChoice.none,
    Set<SaveIdentity> launchSynced = const {},
    SyncDeadline? deadline,
  }) => _GameRun(
    this,
    plan,
    moment,
    places: target.places,
    layout: target.layout,
    choice: choice,
    launchSynced: launchSynced,
    deadline: deadline,
  ).run();

  /// Runs [plan], the folder pass planned for [target]
  /// ([GamePassPlanner.planFolder]).
  ///
  /// [emulatorMayBeOpen] is asked first, before each save, and wherever the
  /// run checks [deadline], the pass's wait: before moving a record, before
  /// and after each fetch, just before each rename and before each upload.
  /// Once it answers true, the run stops there: nothing more is written
  /// (the record of a download already renamed into place excepted), and
  /// the rest didn't sync ([SaveRunNote.emulatorMayBeOpen]).
  ///
  /// The caps are a game's: no row over [maxDownloadBytes], and at most
  /// [maxServerCopies] downloads in the whole folder's run. A file here over
  /// [maxDownloadBytes] isn't uploaded either ([SaveRunNote.uploadTooLarge]).
  /// No launch download's facts are given: they belong to a launch.
  ///
  /// A plan with a save whose file, or whose download's place, is not
  /// inside [target]'s folder is refused whole
  /// ([GamePassRefusal.outsideFolder]): nothing is written.
  ///
  /// Throws a [StateError] when [files] or [disk] follows links to folders
  /// ([FollowsFolderLinks]).
  Future<GamePassResult> runFolder(
    GamePassPlan plan, {
    required FolderPassTarget target,
    required EmulatorMayBeOpen emulatorMayBeOpen,
    SyncDeadline? deadline,
  }) async {
    refuseFolderLinks([files, disk]);
    return _GameRun(
      this,
      plan,
      SyncMoment.folderPass,
      places: target.places,
      layout: target.layout,
      choice: PlayerChoice.none,
      launchSynced: const {},
      deadline: deadline,
      emulatorMayBeOpen: emulatorMayBeOpen,
    ).run();
  }
}

/// One call of [GamePassRunner.run].
final class _GameRun {
  _GameRun(
    this.runner,
    this.plan,
    this.moment, {
    required this.places,
    required this.layout,
    required this.choice,
    required this.launchSynced,
    required this.deadline,
    this.emulatorMayBeOpen,
  });

  final GamePassRunner runner;
  final GamePassPlan plan;
  final SyncMoment moment;
  final ServerPlaces places;
  final LocalLayout layout;
  final PlayerChoice choice;
  final Set<SaveIdentity> launchSynced;
  final SyncDeadline? deadline;

  /// Set for a folder's pass only ([GamePassRunner.runFolder]).
  final EmulatorMayBeOpen? emulatorMayBeOpen;

  SaveTransport get transport => runner.transport;
  SyncRecordStore get store => runner.store;
  LocalFileFacts get files => runner.files;
  SyncConnection get connection => runner.connection;
  KeptCopyWriter get copies => runner.copies;
  SaveDisk get disk => runner.disk;

  bool get atLaunch => moment == SyncMoment.launch;

  /// Whether this is a folder's pass ([GamePassRunner.runFolder]).
  bool get inFolder => emulatorMayBeOpen != null;

  /// Whether a save may be downloaded: at a launch, and in a folder's pass,
  /// which stands in for one.
  bool get downloads => atLaunch || inFolder;

  /// Whether the wait has run out. Only a launch and a folder's pass wait.
  bool get expired => downloads && (deadline?.isExpired ?? false);

  /// Why the run must write nothing more now, or null: in a folder's pass,
  /// the emulator may be open (which stops the whole run); else the wait
  /// has run out.
  SaveRunNote? get _halt {
    if (_emulatorOpen()) return SaveRunNote.emulatorMayBeOpen;
    return expired ? SaveRunNote.deadline : null;
  }

  /// Whether the emulator may be open, in a folder's pass. Once it may, the
  /// run stops: no later save is touched.
  bool _emulatorOpen() {
    if (_openStop) return true;
    final mayBeOpen = emulatorMayBeOpen;
    if (mayBeOpen == null || !mayBeOpen()) return false;
    _openStop = true;
    _stopped = true;
    return true;
  }

  /// Whether the run stopped because the emulator may be open.
  var _openStop = false;

  /// The server copies taken so far ([GamePassRunner.maxServerCopies]).
  var _serverCopies = 0;

  /// Counts one more server copy taken: false, counting nothing, once the
  /// run took as many as it may.
  bool _takeServerCopy() {
    if (_serverCopies >= runner.maxServerCopies) return false;
    _serverCopies++;
    return true;
  }

  var _wrote = false;
  var _stopped = false;

  Future<GamePassResult> run() async {
    final refusal = _refusal();
    if (refusal != null) {
      final records =
          (refusal == GamePassRefusal.planFailed ||
              refusal == GamePassRefusal.held) &&
          _mayRecordOnly();
      final results = <SaveRunResult>[];
      for (final save in plan.saves) {
        results.add(
          records
              ? await _recordOnly(save, SaveRunNote.refused)
              : _unrun(save, SaveRunNote.refused, decision: null),
        );
      }
      return GamePassResult(
        moment: moment,
        refusal: refusal,
        saves: results,
        wroteAnything: _wrote,
        // Only a record write that failed stops a refused run early: asking
        // whether the emulator may be open, for the refusal, doesn't count.
        stoppedEarly: records && _stopped,
      );
    }
    final results = <SaveRunResult>[];
    for (final save in plan.saves) {
      // In a folder's pass the emulator is asked before each save too; not
      // once the run stopped for a record write that failed.
      if (!_stopped) _emulatorOpen();
      results.add(
        _stopped
            ? _unrun(
                save,
                _openStop ? SaveRunNote.emulatorMayBeOpen : SaveRunNote.stopped,
              )
            : await _runSave(save),
      );
    }
    return GamePassResult(
      moment: moment,
      saves: results,
      wroteAnything: _wrote,
      stoppedEarly: _stopped,
    );
  }

  GamePassRefusal? _refusal() {
    if (inFolder && _emulatorOpen()) return GamePassRefusal.emulatorMayBeOpen;
    if (plan.failure != null) return GamePassRefusal.planFailed;
    final folderLayout = layout;
    if (inFolder && folderLayout is FolderLayout) {
      for (final save in plan.saves) {
        for (final path in [save.localPath, save.downloadPath]) {
          if (path != null && !folderLayout.holds(path)) {
            return GamePassRefusal.outsideFolder;
          }
        }
      }
    }
    final connectionRefusal = _connectionRefusal();
    if (connectionRefusal != null) return connectionRefusal;
    if (plan.hold != null) return GamePassRefusal.held;
    if (plan.asks && choice == PlayerChoice.none) {
      return GamePassRefusal.cancelled;
    }
    if (!plan.asks && choice != PlayerChoice.none) {
      return GamePassRefusal.choiceWithoutDialog;
    }
    if (moment != plan.moment ||
        moment == SyncMoment.statusOnly ||
        (moment == SyncMoment.folderPass) != inFolder) {
      return GamePassRefusal.otherMoment;
    }
    return null;
  }

  /// Why the connection may not write the plan's records: it has no
  /// account, or the plan read another's.
  GamePassRefusal? _connectionRefusal() {
    if (connection.scopeKey.isEmpty) return GamePassRefusal.noAccount;
    for (final save in plan.saves) {
      for (final remote in [
        ?save.remote,
        for (final gone in save.goneRecords) gone.remote,
        for (final unseen in save.unseenRecords) unseen.remote,
      ]) {
        // The plan's remote is the connection's own, or the unscoped one.
        if (remote.provider != connection.provider ||
            (remote.scope.isNotEmpty && remote.scope != connection.scopeKey)) {
          return GamePassRefusal.otherConnection;
        }
      }
    }
    return null;
  }

  /// Whether a refused plan may still record its saves gone here: the
  /// connection's own, at the plan's moment (one that writes), no choice.
  bool _mayRecordOnly() =>
      _connectionRefusal() == null &&
      choice == PlayerChoice.none &&
      moment == plan.moment &&
      moment != SyncMoment.statusOnly &&
      moment != SyncMoment.folderPass;

  /// [save] where nothing can be synced, for [why]: only its records whose
  /// file is gone here are marked so ([_markGone]), and the record of a file
  /// found moved is moved with it, which needs no server. A write that fails
  /// stops the writes: every later save is noted [SaveRunNote.stopped].
  Future<SaveRunResult> _recordOnly(SavePlan save, SaveRunNote why) async {
    SaveRunNote? also;
    if (_stopped) {
      also = SaveRunNote.stopped;
    } else {
      try {
        await _markUnseen(save);
        if ((await _markGone(save)).isNotEmpty) also = SaveRunNote.goneHere;
        // With no file here, only a download moves it.
        if (save.moveItem && save.localPath != null) await _moveItem(save);
      } on SyncRecordException {
        also = SaveRunNote.recordWriteFailed;
        _stopped = true;
      }
    }
    return _unrun(save, why, also: also);
  }

  SaveRunResult _unrun(
    SavePlan save,
    SaveRunNote note, {
    SaveRunNote? also,
    SyncDecision? decision,
  }) => SaveRunResult(
    identity: save.identity,
    kind: save.kind,
    outcome: SaveRunOutcome.didNotSync,
    notes: [note, ?also],
    decision: decision,
  );

  Future<SaveRunResult> _runSave(SavePlan save) async {
    final decision = save.decisionFor(choice);
    if (decision == null) return _recordOnly(save, SaveRunNote.notPlanned);
    final step = _Step(save, decision);
    SaveRunOutcome outcome;
    try {
      for (final marked in await _markUnseen(save)) {
        step.markedUnseen = true;
        if (marked.itemId == step.item?.id) {
          step
            ..remote = marked
            ..unread = true;
        }
      }
      for (final marked in await _markGone(save)) {
        step.markedGone = true;
        if (marked.itemId == step.item?.id) step.remote = marked;
      }
      final item = step.item;
      if (item != null && save.localPath != null) await _identify(step, item);
      outcome = await _first(step);
    } on SyncRecordException {
      step.notes.add(SaveRunNote.recordWriteFailed);
      _stopped = true;
      outcome = step.transferred ?? SaveRunOutcome.didNotSync;
    }
    if (step.markedGone && outcome.unfinished) {
      step.notes.add(SaveRunNote.goneHere);
    }
    final finished =
        !outcome.unfinished && step.notes.every((n) => n.isInformational);
    return SaveRunResult(
      identity: save.identity,
      kind: save.kind,
      outcome: outcome,
      notes: List.unmodifiable(step.notes),
      decision: step.decision,
      keptCopy: step.keptCopy,
      // A reset written rings the bell, as [SyncAction.resetRecord] does,
      // whether or not the download after it finished.
      bell: (finished || step.resetWritten) && step.decision.bell,
      notOnServer: step.facts?.server is ServerAbsent,
      // Never from "didn't sync" being false: the plan says whether a
      // launch can count the save at all.
      launchSynced: atLaunch && save.syncsAtLaunch && finished,
      launchDownload: step.launchDownload,
    );
  }

  /// Marks each of [save]'s records whose file is gone here
  /// ([SavePlan.goneRecords]) as such, unless it says so already: the state
  /// alone, and nowhere else is it written. The remotes written, as they are
  /// now.
  ///
  /// The disk isn't asked again: the plan proved the file gone, so one that
  /// appeared since was made while the save was gone here, which is case 10b.
  /// It waits for a launch, the server's copy wins and the file is kept. Left
  /// unmarked, it would count as changed here, and could go up over the
  /// server's copy with nothing kept.
  Future<List<SyncRemote>> _markGone(SavePlan save) async {
    final marked = <SyncRemote>[];
    for (final (:item, :remote) in save.goneRecords) {
      final recorded = SyncRecordState.fromStored(remote.state);
      final gone = SyncRecordState.goneHereAfter(recorded);
      if (gone == recorded) continue;
      marked.add(await _write(item, _remote(item, remote, state: gone.stored)));
    }
    return marked;
  }

  /// Marks each of [save]'s records whose file the launch couldn't see
  /// ([SavePlan.unseenRecords]) as waiting for a launch: the state alone, and
  /// no bell, as no file has appeared.
  Future<List<SyncRemote>> _markUnseen(SavePlan save) async => [
    for (final (:item, :remote) in save.unseenRecords)
      await _write(
        item,
        _remote(item, remote, state: SyncRecordState.conflictWaiting.stored),
      ),
  ];

  /// The record's item moved first where the plan says so, then the step.
  Future<SaveRunOutcome> _first(_Step step) async {
    final save = step.save;
    if (save.moveItem) {
      if (_halt case final halt?) return step.fail(halt);
      final moved = await _moveItem(save);
      if (moved == null) return step.leave(SaveRunNote.moveRefused);
      step.item = moved;
    }
    return _act(step);
  }

  /// [save]'s item moved to the save's path ([SavePlan.moveItem]), or null
  /// when it can't be.
  Future<SyncItem?> _moveItem(SavePlan save) async {
    final item = save.item;
    final to = save.localPath ?? save.downloadPath;
    if (item == null || to == null) return null;
    final move = await store.moveItem(item.id, to);
    if (move is! SyncItemMoved) return null;
    _wrote = true;
    return move.item;
  }

  Future<SaveRunOutcome> _act(_Step step) async {
    final decision = step.decision;
    switch (decision.action) {
      case SyncAction.none:
        return _none(step);
      case SyncAction.upload:
        return _upload(step);
      case SyncAction.uploadAsNew:
        return _create(step);
      case SyncAction.download:
        return _download(step);
      case SyncAction.resetRecord:
        return await _reset(step) ?? SaveRunOutcome.reset;
      case SyncAction.resetThenDownload:
        if (!downloads) return step.fail(SaveRunNote.notAtLaunch);
        // A folder's emulator may have opened: not even the reset is written.
        if (_emulatorOpen()) return step.fail(SaveRunNote.emulatorMayBeOpen);
        final unreset = await _reset(step);
        if (unreset != null) return unreset;
        step.resetWritten = true;
        final got = await _download(step);
        return got == SaveRunOutcome.downloaded ? got : SaveRunOutcome.reset;
      case SyncAction.dropRecord:
        return _drop(step);
      case SyncAction.adopt:
        return _adopt(step);
      case SyncAction.adoptRow:
        return _adoptRow(step);
      case SyncAction.recordSeen:
        return _recordSeen(step);
      case SyncAction.waitForLaunch:
        await _writeState(step, SyncRecordState.conflictWaiting);
        return SaveRunOutcome.waiting;
      case SyncAction.ask:
      case SyncAction.fetch:
        // Only after a refusal: the player isn't asked twice, and nothing
        // is fetched twice.
        return step.leave(SaveRunNote.unresolved);
    }
  }

  // ---------------------------------------------------------------- none

  Future<SaveRunOutcome> _none(_Step step) async {
    final state = step.decision.state;
    final remote = step.remote;
    final recorded = remote == null
        ? null
        : SyncRecordState.fromStored(remote.state) ?? SyncRecordState.synced;
    var wrote = step.markedGone || step.markedUnseen;
    // With no file here, the state is [_markGone]'s alone to write: this
    // decision may not know of the mark, or of a record whose file is there.
    // Nor does it know of the mark of a file that couldn't be read.
    if (step.save.localPath != null &&
        !step.unread &&
        state != null &&
        state != recorded) {
      await _writeState(step, state);
      wrote = true;
    }
    await _fileCheck(step, _Read.ofPlan(step.save.localRead));
    return wrote ? SaveRunOutcome.recorded : SaveRunOutcome.nothing;
  }

  // ------------------------------------------------------------ download

  Future<SaveRunOutcome> _download(_Step step) async {
    final save = step.save;
    final decision = step.decision;
    if (!downloads) return step.fail(SaveRunNote.notAtLaunch);
    final target = save.downloadPath;
    if (target == null) return step.fail(SaveRunNote.noPlace);
    final here = step.facts?.here;
    final local = save.localRead;
    final present = here is LocalPresent;
    if ((present && local == null) || (!present && here is! LocalAbsent)) {
      return step.leave(SaveRunNote.changedSincePlan);
    }
    if (!_takeServerCopy()) return step.fail(SaveRunNote.capped);

    // The wait, then the copy to write.
    final fetched = await _fetchFor(step);
    if (fetched == null) return SaveRunOutcome.didNotSync;
    final localCore = here is LocalPresent ? here.core : null;
    if (save.kind == SyncFileKind.state &&
        !identical(fetched, save.fetched) &&
        localCore != null) {
      // Fetched now, not by the plan: another core's state is never
      // written over this device's.
      final token = RetroArchStateSignature.token(fetched.bytes);
      if (token != null && token != localCore) {
        return step.leave(SaveRunNote.otherCore);
      }
    }
    if (_halt case final halt?) return step.fail(halt);

    // The target, read again: the bytes the plan hashed, or still nothing.
    DiskFileRead? before;
    if (present) {
      before = await disk.readRegular(target);
      if (before == null || !_sameHash(_md5(before.bytes), local!.md5)) {
        return step.leave(SaveRunNote.changedSincePlan);
      }
    } else if (!await _nothingAt(target, save)) {
      return step.leave(SaveRunNote.changedSincePlan);
    }

    // One copy per download, kept before anything is written.
    String? staged;
    String? fresh;
    if (before != null) {
      final KeepCopyResult kept;
      try {
        kept = await switch (decision.kept) {
          KeptCopy.local => copies.keepDeviceCopy(target, bytes: before.bytes),
          KeptCopy.localNeverTidied => copies.keepFirstSyncCopy(
            target,
            bytes: before.bytes,
          ),
          KeptCopy.none || KeptCopy.server => copies.stageBeforeDownloadCopy(
            target,
            bytes: before.bytes,
          ),
        };
      } catch (_) {
        return step.fail(SaveRunNote.copyRefused);
      }
      final slot =
          decision.kept != KeptCopy.local &&
          decision.kept != KeptCopy.localNeverTidied;
      switch (kept) {
        case CopyWritten(:final path):
          _wrote = true;
          step.keptCopy = path;
          if (slot) {
            staged = path;
          } else {
            fresh = path;
          }
        case CopyReused(:final path):
          // Not this run's copy: never removed, never committed.
          step.keptCopy = path;
        case CopyNotWritten():
          return step.fail(SaveRunNote.copyRefused);
      }
    } else if (!await disk.ensureFolder(p.dirname(target))) {
      return step.fail(SaveRunNote.noPlace);
    }

    Future<SaveRunOutcome> undo(SaveRunNote note, {String? side}) async {
      if (side != null) await _quietly(() => disk.discardSide(side));
      if (staged != null) {
        await _quietly(() => copies.discardBeforeDownloadCopy(target, staged!));
      }
      if (fresh != null) await _quietly(() => disk.discardFreshCopy(fresh!));
      step.keptCopy = null;
      return note == SaveRunNote.changedSincePlan
          ? step.leave(note)
          : step.fail(note);
    }

    // The bytes beside the save.
    final String? side;
    try {
      side = await disk.writeSide(target, fetched.bytes);
    } on FileSystemException {
      return undo(SaveRunNote.writeFailed);
    }
    if (side == null) return undo(SaveRunNote.writeFailed);

    // The wait, and the target as it was, just before the rename.
    if (_halt case final halt?) return undo(halt, side: side);
    if (!await _targetUnchanged(target, before, save)) {
      return undo(SaveRunNote.changedSincePlan, side: side);
    }

    // Once a rename was tried, no kept copy is removed.
    bool renamed;
    try {
      renamed = await disk.replace(side, target);
    } on FileSystemException {
      renamed = false;
    }
    if (!renamed) {
      await _quietly(() => disk.discardSide(side!));
      if (staged != null) {
        await _quietly(() => copies.discardBeforeDownloadCopy(target, staged!));
        step.keptCopy = fresh;
      }
      return step.fail(SaveRunNote.writeFailed);
    }
    _wrote = true;
    step.transferred = SaveRunOutcome.downloaded;
    if (staged != null) {
      try {
        step.keptCopy = await copies.commitBeforeDownloadCopy(target, staged);
      } catch (_) {
        // The download is in place; only the slot's copy isn't.
        step.keptCopy = null;
        step.notes.add(SaveRunNote.copyNotCommitted);
      }
    }
    if (atLaunch && local != null) {
      step.launchDownload = _launchDownloadFacts(step, local, fetched);
    }

    // The record, whatever the wait says now.
    final after = await files.check(target);
    final prior = save.remote;
    final item = await _itemFor(step, target);
    await _identify(step, item, takenOver: true);
    await _saveRemote(
      step,
      _remote(
        item,
        step.remote,
        serverId: fetched.save.id,
        baseRevision: fetched.save.revision,
        baseHash: _md5(fetched.bytes),
        serverTime: fetched.save.serverTime?.millisecondsSinceEpoch,
        state: decision.state?.stored,
        seenHash: null,
        seenLocalToken: null,
        seenServerId: null,
        seenServerTime: null,
        seenServerSize: null,
        syncedFileTime: after is FileChecked ? after.fileTime : 0,
        syncedFileSize: fetched.bytes.length,
        syncedCloudTime: _cloudTime(fetched.save.serverTime, prior),
      ),
    );
    // Its time is the rename's: too new to be trusted.
    await store.setFileCheck(
      item.id,
      fileTime: null,
      fileSize: null,
      fileHash: null,
    );
    final keptCopy = step.keptCopy;
    if (keptCopy != null) await _tidy(target, keptCopy);
    return SaveRunOutcome.downloaded;
  }

  /// The server's copy for [step]: the plan's fetch, else one now. Null,
  /// with a note, when the wait ran out, the row is too big, or the fetch
  /// failed (never tried again).
  Future<RemoteFetch?> _fetchFor(_Step step) async {
    if (_halt case final halt?) {
      step.notes.add(halt);
      return null;
    }
    final planned = step.fetched;
    final RemoteFetch fetched;
    if (planned != null) {
      fetched = planned;
    } else {
      final row = step.row;
      if (row == null) {
        step.notes.add(SaveRunNote.noRow);
        return null;
      }
      if (row.size > runner.maxDownloadBytes) {
        step.notes.add(SaveRunNote.capped);
        return null;
      }
      try {
        fetched = await transport.fetch(row);
      } on SaveTransportFailure {
        step.notes.add(SaveRunNote.fetchFailed);
        return null;
      }
    }
    if (fetched.bytes.length > runner.maxDownloadBytes ||
        fetched.save.size > runner.maxDownloadBytes) {
      step.notes.add(SaveRunNote.capped);
      return null;
    }
    return fetched;
  }

  /// Whether [target] is still what the download was checked against: the
  /// regular file of [before]'s size and time, or nothing.
  Future<bool> _targetUnchanged(
    String target,
    DiskFileRead? before,
    SavePlan save,
  ) async {
    if (before == null) return _nothingAt(target, save);
    final check = await files.check(target);
    return check is FileChecked &&
        check.size == before.size &&
        check.fileTime == before.fileTime;
  }

  /// Whether surely nothing is at [target], where [save] has no file: a
  /// linked folder emptied since the plan is no proof for the file a record
  /// named in it (its card went).
  Future<bool> _nothingAt(String target, SavePlan save) async {
    final there = await files.presence(target);
    return there is FileAbsent &&
        !(there.underEmptyLink && save.item?.path == target);
  }

  LaunchDownloadFacts? _launchDownloadFacts(
    _Step step,
    LocalRead local,
    RemoteFetch fetched,
  ) {
    final downloaded = _md5(fetched.bytes);
    if (_sameHash(downloaded, local.md5)) return null;
    final base = step.remote?.baseHash;
    return LaunchDownloadFacts(
      beforeHash: local.md5,
      downloadedHash: downloaded,
      unsyncedHere: base == null || !_sameHash(base, local.md5),
      chosenServerCopy:
          choice == PlayerChoice.server ||
          step.decision.syncCase == SyncCase.firstMeetingDiffers ||
          step.decision.syncCase == SyncCase.goneHereThenFile,
    );
  }

  // -------------------------------------------------------------- upload

  Future<SaveRunOutcome> _upload(_Step step) async {
    final save = step.save;
    final path = save.localPath;
    final row = step.row;
    if (row == null) return step.leave(SaveRunNote.noRow);
    if (path == null || save.localRead == null) {
      return step.leave(SaveRunNote.changedSincePlan);
    }
    final (read, early) = await _uploadRead(step);
    if (read == null) return early!;
    if (_tooLargeToUpload(read)) return step.fail(SaveRunNote.uploadTooLarge);

    var base = row;
    String? kept;
    if (step.decision.kept == KeptCopy.server) {
      if (!_takeServerCopy()) return step.fail(SaveRunNote.capped);
      final fetched = await _fetchFor(step);
      if (fetched == null) return SaveRunOutcome.didNotSync;
      if (_halt case final halt?) return step.fail(halt);
      final KeepCopyResult result;
      try {
        result = await copies.keepServerCopy(path, fetched.bytes);
      } catch (_) {
        return step.fail(SaveRunNote.copyRefused);
      }
      switch (result) {
        case CopyWritten(path: final copy) || CopyReused(path: final copy):
          _wrote = true;
          kept = copy;
          step.keptCopy = copy;
        case CopyNotWritten():
          return step.fail(SaveRunNote.copyRefused);
      }
      // The copy kept is the version written over.
      base = fetched.save;
    }
    try {
      if (_halt case final halt?) return step.fail(halt);
      final file = await disk.uploadSource(path);
      if (file == null) return step.leave(SaveRunNote.changedSincePlan);
      return await _written(step, await transport.update(base, file), read);
    } finally {
      if (kept != null) await _tidy(path, kept);
    }
  }

  Future<SaveRunOutcome> _create(_Step step) async {
    final save = step.save;
    final path = save.localPath;
    if (path == null || save.localRead == null) {
      return step.leave(SaveRunNote.changedSincePlan);
    }
    final (read, early) = await _uploadRead(step);
    if (read == null) return early!;
    if (_tooLargeToUpload(read)) return step.fail(SaveRunNote.uploadTooLarge);
    if (_halt case final halt?) return step.fail(halt);
    final file = await disk.uploadSource(path);
    if (file == null) return step.leave(SaveRunNote.changedSincePlan);
    final place = places.createPlaceFor(save.identity, path);
    final result = await transport.create(
      place.place,
      save.kind == SyncFileKind.state
          ? RemoteSaveKind.state
          : RemoteSaveKind.save,
      file,
      pathHint: place.pathHint,
      metadata: place.metadata,
    );
    return _written(step, result, read, created: true);
  }

  /// Whether [read] is too big to upload in a folder's pass: bigger than one
  /// download may be. A game's pass has no such cap.
  bool _tooLargeToUpload(_Read read) =>
      inFolder && read.size > runner.maxDownloadBytes;

  /// The file read to upload: the plan's at a launch; else read until it
  /// settles, and only when it still holds the plan's bytes. Otherwise the
  /// outcome to report.
  Future<(_Read?, SaveRunOutcome?)> _uploadRead(_Step step) async {
    final known = step.read;
    if (known != null) return (known, null);
    final save = step.save;
    final planned = save.localRead!;
    if (atLaunch) return (step.read = _Read.ofPlan(planned), null);
    final hashedAt = runner._clock().millisecondsSinceEpoch;
    switch (await files.settled(save.localPath!)) {
      case FileSettled(:final md5, :final size, :final fileTime):
        if (!_sameHash(md5, planned.md5)) {
          return (null, step.leave(SaveRunNote.changedSincePlan));
        }
        return (step.read = _Read(md5, size, fileTime, hashedAt), null);
      case FileStillWriting():
        // A folder's emulator opened meanwhile: nothing more is written.
        if (_emulatorOpen()) {
          return (null, step.fail(SaveRunNote.emulatorMayBeOpen));
        }
        await _writeState(step, SyncRecordState.uploadWaiting);
        step.notes.add(SaveRunNote.stillWriting);
        return (null, SaveRunOutcome.waiting);
      case FileSettleAbsent():
      case FileSettleUnreadable():
        return (null, step.leave(SaveRunNote.changedSincePlan));
    }
  }

  /// What a write [result] means for [step].
  Future<SaveRunOutcome> _written(
    _Step step,
    SaveWriteResult result,
    _Read read, {
    bool created = false,
  }) async {
    switch (result) {
      case SaveWritten(:final save):
        _wrote = true;
        final outcome = created
            ? SaveRunOutcome.uploadedAsNew
            : SaveRunOutcome.uploaded;
        step.transferred = outcome;
        await _recordUpload(step, save, read);
        return outcome;
      case SaveWriteStale(:final current):
        // wroteOver needs nothing more: deciding again finds this
        // device's bytes on the row, and adopts it.
        return _decideAgain(step, current, firstMeeting: created);
      case SaveWriteMissing():
        if (created) return _uploadFailed(step);
        return _create(step);
      case SaveWriteFailed():
        return _uploadFailed(step);
    }
  }

  Future<SaveRunOutcome> _uploadFailed(_Step step) async {
    await _writeState(step, SyncRecordState.uploadWaiting);
    step.notes.add(SaveRunNote.uploadFailed);
    return SaveRunOutcome.waiting;
  }

  /// Decides [step]'s save again from the server's [current] row, once,
  /// and acts on that. [firstMeeting]: a create found the name taken, so
  /// this device has no record of the row (cases 7, 8a, 8b); a save this
  /// connection synced before (case 9) counts as in sync elsewhere.
  Future<SaveRunOutcome> _decideAgain(
    _Step step,
    RemoteSave current, {
    required bool firstMeeting,
  }) async {
    final facts = step.facts;
    if (facts == null) return step.leave(SaveRunNote.unresolved);
    if (step.decidedAgain) return step.fail(SaveRunNote.refusedTwice);
    final save = step.save;
    final path = save.localPath;
    final file = path == null ? null : layout.saveFileOf(path);
    final candidate = file != null && facts.here is LocalPresent
        ? LocalSaveCandidate<String>(file, path!, reads: layout.readsOf(path))
        : null;
    final comparable =
        current.hash != null && await places.hashIsMd5(current, candidate);
    final again = SaveFacts(
      kind: facts.kind,
      here: facts.here,
      server: ServerRow(
        id: current.id,
        hash: current.hash,
        hashComparable: comparable,
        revision: current.revision,
        serverTime: current.serverTime?.millisecondsSinceEpoch,
        size: current.size,
      ),
      record: firstMeeting ? null : facts.record,
      inSyncElsewhere:
          facts.inSyncElsewhere ||
          (firstMeeting && step.remote?.baseHash != null),
      launchDownload: facts.launchDownload,
    );
    step
      ..decidedAgain = true
      ..facts = again
      ..row = current
      ..fetched = null
      ..decision = decideSync(
        again,
        moment,
        launchSynced: launchSynced.contains(save.identity),
        choice: choice,
      );
    return _act(step);
  }

  // ------------------------------------------------------ record writes

  Future<void> _recordUpload(_Step step, RemoteSave written, _Read read) async {
    final save = step.save;
    final item = await _itemFor(step, save.localPath);
    if (written.id != step.remote?.serverId) {
      await _identify(step, item, takenOver: true);
    }
    // The server's own MD5 of what it received, where it gives one.
    final proven = written.hash != null && await _hashIsMd5(step, written)
        ? written.hash
        : null;
    await _saveRemote(
      step,
      _remote(
        item,
        step.remote,
        serverId: written.id,
        baseRevision: written.revision,
        baseHash: proven ?? read.md5,
        serverTime: written.serverTime?.millisecondsSinceEpoch,
        state: step.decision.state?.stored,
        seenHash: null,
        seenLocalToken: null,
        seenServerId: null,
        seenServerTime: null,
        seenServerSize: null,
        syncedFileTime: read.fileTime,
        syncedFileSize: read.size,
        syncedCloudTime: _cloudTime(written.serverTime, save.remote),
      ),
    );
    await _fileCheck(step, read);
  }

  Future<bool> _hashIsMd5(_Step step, RemoteSave row) {
    final path = step.save.localPath;
    final file = path == null ? null : layout.saveFileOf(path);
    return places.hashIsMd5(
      row,
      file == null
          ? null
          : LocalSaveCandidate<String>(
              file,
              path!,
              reads: layout.readsOf(path),
            ),
    );
  }

  Future<SaveRunOutcome> _adopt(_Step step) async {
    final save = step.save;
    final row = step.row;
    final local = save.localRead;
    if (row == null) return step.leave(SaveRunNote.noRow);
    if (local == null) return step.leave(SaveRunNote.changedSincePlan);
    final item = await _itemFor(step, save.localPath);
    if (row.id != step.remote?.serverId) {
      await _identify(step, item, takenOver: true);
    }
    await _saveRemote(
      step,
      _remote(
        item,
        step.remote,
        serverId: row.id,
        baseRevision: row.revision,
        // This device's MD5, never a listing's.
        baseHash: local.md5,
        serverTime: row.serverTime?.millisecondsSinceEpoch,
        state: step.decision.state?.stored,
        seenHash: null,
        seenLocalToken: null,
        seenServerId: null,
        seenServerTime: null,
        seenServerSize: null,
        syncedFileTime: local.fileTime,
        syncedFileSize: local.size,
        syncedCloudTime: _cloudTime(row.serverTime, save.remote),
      ),
    );
    await _fileCheck(step, _Read.ofPlan(local));
    return SaveRunOutcome.adopted;
  }

  /// The row is learnt; the base hash, the synced file time and the seen
  /// version stay.
  Future<SaveRunOutcome> _adoptRow(_Step step) async {
    final row = step.row;
    final prior = step.remote;
    final item = step.item;
    if (row == null) return step.leave(SaveRunNote.noRow);
    if (prior == null || item == null) {
      return step.leave(SaveRunNote.noRecord);
    }
    await _saveRemote(
      step,
      _remote(
        item,
        prior,
        serverId: row.id,
        baseRevision: row.revision,
        serverTime: row.serverTime?.millisecondsSinceEpoch,
        state: step.decision.state?.stored,
        syncedFileSize: row.size,
        syncedCloudTime: _cloudTime(row.serverTime, prior),
      ),
    );
    await _fileCheck(step, _Read.ofPlan(step.save.localRead));
    return SaveRunOutcome.recorded;
  }

  /// The server's version is recorded as seen. At a first meeting this
  /// device's file becomes the base; otherwise the base stays.
  ///
  /// Nothing is written over another save's record, which names a row the
  /// facts left out: its base is what tells that save's own progress. The
  /// server's version is then fetched again at each launch.
  Future<SaveRunOutcome> _recordSeen(_Step step) async {
    final save = step.save;
    final local = save.localRead;
    if (local == null) return step.leave(SaveRunNote.changedSincePlan);
    final prior = step.remote;
    final known = step.facts?.record;
    if (prior?.serverId != null && known?.serverId == null) {
      return SaveRunOutcome.nothing;
    }
    final firstMeeting = !(known?.everSynced ?? false);
    final seen = save.seen;
    final item = await _itemFor(step, save.localPath);
    await _saveRemote(
      step,
      firstMeeting
          ? _remote(
              item,
              prior,
              baseHash: local.md5,
              state: step.decision.state?.stored,
              seenHash: seen?.hash,
              seenLocalToken: seen?.localCore,
              seenServerId: seen?.serverId,
              seenServerTime: seen?.serverTime,
              seenServerSize: seen?.serverSize,
              syncedFileTime: local.fileTime,
              syncedFileSize: local.size,
              syncedCloudTime: _cloudTime(step.row?.serverTime, prior),
            )
          : _remote(
              item,
              prior,
              state: step.decision.state?.stored,
              seenHash: seen?.hash,
              seenLocalToken: seen?.localCore,
              seenServerId: seen?.serverId,
              seenServerTime: seen?.serverTime,
              seenServerSize: seen?.serverSize,
            ),
    );
    await _fileCheck(step, _Read.ofPlan(local));
    return SaveRunOutcome.recorded;
  }

  /// Case 12: this device's file becomes the base, and the next launch
  /// downloads again (a cloud time of 0 says so to the old code). Null once
  /// done; else the outcome to report.
  Future<SaveRunOutcome?> _reset(_Step step) async {
    final save = step.save;
    final local = save.localRead;
    if (local == null) return step.leave(SaveRunNote.changedSincePlan);
    final item = await _itemFor(step, save.localPath);
    await _saveRemote(
      step,
      _remote(
        item,
        step.remote,
        baseHash: local.md5,
        state: SyncRecordState.downloadAgain.stored,
        syncedFileTime: local.fileTime,
        syncedFileSize: local.size,
        syncedCloudTime: 0,
      ),
    );
    await _fileCheck(step, _Read.ofPlan(local));
    return null;
  }

  Future<SaveRunOutcome> _drop(_Step step) async {
    final item = step.item;
    if (item == null) return SaveRunOutcome.nothing;
    await store.dropRemote(item.id, connection);
    _wrote = true;
    return SaveRunOutcome.dropped;
  }

  /// [state] alone: every other field as it was, none with no record. A
  /// synced time or size here would read as "ever synced", and turn a
  /// first meeting into another case.
  Future<void> _writeState(_Step step, SyncRecordState state) async {
    final save = step.save;
    final item = await _itemFor(step, save.localPath ?? save.downloadPath);
    await _saveRemote(step, _remote(item, step.remote, state: state.stored));
  }

  /// The item's file check after [read]: recorded only when the file's time
  /// was at least [fileTimeStep] older than its hash, else cleared. Nothing
  /// when the hash was the recorded check's, or there is no item.
  Future<void> _fileCheck(_Step step, _Read? read) async {
    final item = step.item;
    final hashedAt = read?.hashedAt;
    if (item == null || read == null || hashedAt == null) return;
    final trusted = hashedAt - read.fileTime >= fileTimeStep.inMilliseconds;
    await store.setFileCheck(
      item.id,
      fileTime: trusted ? read.fileTime : null,
      fileSize: trusted ? read.size : null,
      fileHash: trusted ? read.md5 : null,
    );
    _wrote = true;
  }

  /// [step]'s record item, made (with the save's identity) when it has
  /// none, at [path].
  Future<SyncItem> _itemFor(_Step step, String? path) async {
    final known = step.item;
    if (known != null) return known;
    if (path == null) {
      throw const SyncRecordException('No path for the save\'s item');
    }
    switch (await store.createItem(path)) {
      case SyncItemOne(:final item):
        _wrote = true;
        await _identify(step, item);
        return step.item = item;
      case SyncItemNone():
      case SyncItemAmbiguous():
        throw const SyncRecordException('Which item is the save\'s is unclear');
    }
  }

  /// Gives [item], the item of [step]'s save, the save's identity when it
  /// has none: one just made, or one the old provider code or the copy of its
  /// records made, which knew only the path. Without it the record is found
  /// by its path alone, so it would be lost once the file is moved or gone. An
  /// identity already set stays, even where this device's library would give
  /// another now: a file of an emulator's folder named before its game joined
  /// the library keeps the folder's identity.
  ///
  /// An identity is replaced only when the save has [takenOver] the record of
  /// another: a download of it landed at the item's path, or its file here was
  /// uploaded to, or found the same as, another row than the record named. The
  /// file and the row are this save's then, and so is the record. Left with
  /// the other's identity, that save's own pass would take it for its own, and
  /// could wait for this save's row for good.
  Future<void> _identify(
    _Step step,
    SyncItem item, {
    bool takenOver = false,
  }) async {
    final known = await store.identityOf(item.id);
    if (takenOver ? known == step.save.identity : known != null) return;
    await store.setIdentity(item.id, step.save.identity);
    _wrote = true;
  }

  Future<void> _saveRemote(_Step step, SyncRemote remote) async =>
      step.remote = await _write(step.item!, remote);

  /// Writes [remote], [item]'s, and returns it with the id it is stored
  /// under: a later write built on it is refused once that remote was given
  /// to another account ([SyncRecordStore.saveRemote]).
  Future<SyncRemote> _write(SyncItem item, SyncRemote remote) async {
    final id = await store.saveRemote(connection, remote);
    _wrote = true;
    return _remote(item, remote, id: id);
  }

  /// A whole remote of [item] under the connection's scope: [prior]'s
  /// fields, except those given.
  SyncRemote _remote(
    SyncItem item,
    SyncRemote? prior, {
    int? id,
    Object? serverId = _keep,
    Object? baseRevision = _keep,
    Object? baseHash = _keep,
    Object? serverTime = _keep,
    Object? state = _keep,
    Object? seenHash = _keep,
    Object? seenLocalToken = _keep,
    Object? seenServerId = _keep,
    Object? seenServerTime = _keep,
    Object? seenServerSize = _keep,
    int? syncedFileTime,
    int? syncedFileSize,
    int? syncedCloudTime,
  }) {
    T? pick<T>(Object? given, T? kept) =>
        identical(given, _keep) ? kept : given as T?;
    return SyncRemote(
      id: id ?? prior?.id,
      itemId: item.id,
      provider: connection.provider,
      scope: connection.scopeKey,
      serverId: pick(serverId, prior?.serverId),
      baseRevision: pick(baseRevision, prior?.baseRevision),
      baseHash: pick(baseHash, prior?.baseHash),
      serverTime: pick(serverTime, prior?.serverTime),
      state: pick(state, prior?.state),
      seenHash: pick(seenHash, prior?.seenHash),
      seenLocalToken: pick(seenLocalToken, prior?.seenLocalToken),
      seenServerId: pick(seenServerId, prior?.seenServerId),
      seenServerTime: pick(seenServerTime, prior?.seenServerTime),
      seenServerSize: pick(seenServerSize, prior?.seenServerSize),
      syncedFileTime: syncedFileTime ?? prior?.syncedFileTime ?? 0,
      syncedFileSize: syncedFileSize ?? prior?.syncedFileSize ?? 0,
      syncedCloudTime: syncedCloudTime ?? prior?.syncedCloudTime ?? 0,
    );
  }

  /// The cloud time the old provider code reads, written as the row's
  /// server time; with none, [prior]'s earlier one, else 1. Never 0, which
  /// means "download again" (only a reset writes that).
  ///
  /// A time before 2000 or more than a day ahead of this device's clock is
  /// no time, the server's or the earlier one: the old code compares it
  /// with its own times, and a server can send any.
  int _cloudTime(DateTime? serverTime, SyncRemote? prior) {
    final ms = serverTime?.millisecondsSinceEpoch;
    final latest = runner._clock().add(const Duration(days: 1));
    bool usable(int? time) =>
        time != null &&
        time >= _earliestCloudTime &&
        time <= latest.millisecondsSinceEpoch;
    if (usable(ms)) return ms!;
    // The earlier one is bounded the same way: an older build, or the old
    // code, may have written one a server sent.
    final earlier = prior?.syncedCloudTime;
    return usable(earlier) ? earlier! : 1;
  }

  Future<void> _tidy(String savePath, String keptCopy) => _quietly(
    () => disk.tidy(savePath, sources: copies.sources, justKept: {keptCopy}),
  );

  static Future<void> _quietly(Future<Object?> Function() action) async {
    try {
      await action();
    } catch (_) {
      // Left as it is: only ever a file of the run's own, or a tidy.
    }
  }
}

const Object _keep = Object();

/// 2000-01-01 UTC, in milliseconds: no server time is earlier.
final int _earliestCloudTime = DateTime.utc(2000).millisecondsSinceEpoch;

String _md5(List<int> bytes) => crypto.md5.convert(bytes).toString();

bool _sameHash(String a, String b) => a.toLowerCase() == b.toLowerCase();

/// A read of this device's file: what was uploaded, or adopted.
final class _Read {
  const _Read(this.md5, this.size, this.fileTime, this.hashedAt);

  final String md5;
  final int size;
  final int fileTime;

  /// When it was hashed, in milliseconds since the epoch; null when the
  /// hash was the item's recorded check.
  final int? hashedAt;

  static _Read? ofPlan(LocalRead? read) => read == null
      ? null
      : _Read(read.md5, read.size, read.fileTime, read.hashedAt);
}

/// One save while it runs.
final class _Step {
  _Step(this.save, this.decision)
    : row = save.row,
      fetched = save.fetched,
      facts = save.facts,
      item = save.item,
      remote = save.remote;

  final SavePlan save;

  /// The decision acted on.
  SyncDecision decision;

  /// The row acted on, and its fetched copy when there is one.
  RemoteSave? row;
  RemoteFetch? fetched;
  SaveFacts? facts;

  /// The record's item and this connection's remote, as last written.
  SyncItem? item;
  SyncRemote? remote;

  /// The file read for an upload, once read.
  _Read? read;

  /// Whether a refusal was decided again already.
  bool decidedAgain = false;

  /// Whether any record of the save was marked as gone here in this step.
  bool markedGone = false;

  /// Whether a record of the save was marked as not seen in this step.
  bool markedUnseen = false;

  /// Whether that record is the one the step acts on.
  bool unread = false;

  /// Whether a reset was written ([SyncAction.resetThenDownload]).
  bool resetWritten = false;

  /// What was transferred before the record was written.
  SaveRunOutcome? transferred;

  String? keptCopy;
  LaunchDownloadFacts? launchDownload;
  final List<SaveRunNote> notes = [];

  SaveRunOutcome fail(SaveRunNote note) {
    notes.add(note);
    return SaveRunOutcome.didNotSync;
  }

  SaveRunOutcome leave(SaveRunNote note) {
    notes.add(note);
    return SaveRunOutcome.left;
  }
}

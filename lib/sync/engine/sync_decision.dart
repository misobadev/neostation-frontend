/// What the save sync engine does with one save: the conflict table as pure
/// rules, for both providers. No files, database, transport or Flutter: the
/// caller gathers the facts, and acts on the answer.
///
/// Two layers:
///
/// * [classifySave] says which case of the table a save is in
///   ([SyncCase]), from plain facts ([SaveFacts]).
/// * [decideSync] says what to do in that case at a moment ([SyncMoment]):
///   the action, the state to record, a status and whether the bell rings
///   ([SyncDecision]).
///
/// Rules that hold throughout:
///
/// * **No clock decides.** "Changed here" is this device's hash against the
///   base hash. "Changed on the server" goes by the revision where both
///   sides have one, else by a hash that can be compared, else by the
///   server's own time against the one recorded. A device's clock is never
///   read. When none of these can tell, the server's copy is fetched at a
///   launch or in the folder pass, and nothing happens at the other moments
///   ([SyncCase.uncompared]).
///
///   **One exception:** a file that changed here, though its own time is
///   older than the file's at the last sync, is no progress made since: a
///   swapped card, say, or what lay under an emptied mount point. It counts as
///   changed on both sides, so it waits and a launch asks. Two times of this
///   one device are compared, and they never pick a winner: they only make the
///   engine ask. A
///   difference of up to [fileTimeStep] doesn't count. Asked about needlessly:
///   play on a device whose clock went back, and progress not yet synced on a
///   card that keeps local times, after a change of time zone or to or from
///   summer time. Not caught: a card that comes back with a newer file, played
///   on elsewhere, is a change made here, as times can't tell. A save restored
///   from Save history is written afresh, so its time is new.
///   Not in a folder's pass, which has no launch to ask at: its files are
///   given no time ([LocalPresent.fileTime]).
/// * **Absence needs proof.** A file whose presence can't be told
///   ([LocalUnknown]), and a row missing from a listing that isn't complete
///   ([ServerUnknown]), decide nothing: the save is left as it is.
/// * **An ignored launch download comes first**, at every moment
///   ([SyncCase.launchDownloadIgnored]).
/// * **A save gone here stays gone here until a download lands.** A synced
///   save whose file is absent here records it ([SyncRecordState.goneHere])
///   whenever no download puts it back: case 10, and the same while the
///   server's side is unknown. A file that appears later (an emulator's
///   blank save) is then a difference to settle as case 8a
///   ([SyncCase.goneHereThenFile]), not a change to upload over the
///   server's copy.
library;

import 'local_file_facts.dart' show fileTimeStep;

/// The engine's state for a save's record with one provider and account.
///
/// [stored] is the value a record keeps. **Stored values must never change**:
/// records written by one build are read by every later one.
enum SyncRecordState {
  /// Nothing is waiting.
  synced('synced'),

  /// An upload failed, and the retry sweep tries it again.
  uploadWaiting('upload_waiting'),

  /// The save changed on both sides, or met the server's copy for the first
  /// time with other content, and waits for a launch to settle it. Or a
  /// launch couldn't tell the synced save's file here (`SavePlan`). Both
  /// sides count as changed while it waits, unless they hold the same bytes,
  /// or the file here is the last synced one: it is then unchanged, and the
  /// server's side is judged as for any save.
  conflictWaiting('conflict_waiting'),

  /// This device saw the save gone from the server. It is uploaded again,
  /// as a new save, only once it changes here.
  deletedOnServer('deleted_on_server'),

  /// The emulator ignored a launch download. The record was reset to this
  /// device's file, and the server's copy counts as changed until a launch
  /// downloads it again.
  downloadAgain('download_again'),

  /// The file of a synced save was gone here, and no download put it back:
  /// case 10 at return or close and in the sweep, which never download, or
  /// at a launch whose download didn't land; or while the server's side
  /// can't be told (offline, a listing that failed or wasn't complete). A
  /// file that appears while the record says so is case 10b, settled as
  /// case 8a; with no server copy left either, it is new here (case 5). A
  /// download that lands clears it, and case 11 drops the record.
  goneHere('gone_here'),

  /// [goneHere], once a file appeared and the bell said it waits for a
  /// launch (case 10b): the same in every way but that the bell stays
  /// quiet until a launch settles it.
  goneHereTold('gone_here_told');

  const SyncRecordState(this.stored);

  /// The value a record stores for this state. Never changes.
  final String stored;

  /// Whether the record says the save is gone here, told or not.
  bool get isGoneHere => this == goneHere || this == goneHereTold;

  /// The state to record for a synced save whose file is gone here and
  /// that no download put back: [current] when it says so already (told
  /// or not), else [goneHere].
  static SyncRecordState goneHereAfter(SyncRecordState? current) =>
      current != null && current.isGoneHere ? current : goneHere;

  /// The state [value] stores, or null when it stores none of them.
  static SyncRecordState? fromStored(String? value) {
    for (final state in values) {
      if (state.stored == value) return state;
    }
    return null;
  }
}

/// Whether a file is a save or a save state.
enum SyncFileKind { save, state }

/// This device's file, as it is now.
sealed class LocalSide {
  const LocalSide();
}

/// The file is on disk.
final class LocalPresent extends LocalSide {
  const LocalPresent(this.hash, {this.core, this.fileTime});

  /// The MD5 of the file's bytes, as hex.
  final String hash;

  /// For a state, the token of the core that wrote it
  /// (`RetroArchStateSignature.token`). Null for a save, and for a state
  /// whose core can't be read.
  final String? core;

  /// The file's own time, in milliseconds since the epoch; null when it isn't
  /// known, and in a folder's pass. Compared only with
  /// [SyncRecordFacts.fileTime].
  final int? fileTime;
}

/// The file is not on disk.
final class LocalAbsent extends LocalSide {
  const LocalAbsent();
}

/// Whether the file is on disk can't be told: its folder can't be reached.
final class LocalUnknown extends LocalSide {
  const LocalUnknown();
}

/// The server's side of a save, from a listing.
sealed class ServerSide {
  const ServerSide();
}

/// The server lists a row for the save.
final class ServerRow extends ServerSide {
  const ServerRow({
    required this.id,
    this.hash,
    this.hashComparable = false,
    this.revision,
    this.serverTime,
    this.size,
    this.core = const RowCoreNotRead(),
  });

  /// The server's id for the row. Unique within one kind only (RomM numbers
  /// saves and states apart), so the caller pairs a record only with rows
  /// from the listing of its own kind, and an id is never compared across
  /// kinds.
  final String id;

  /// The server's hash of the row's bytes, or null when it gives none.
  final String? hash;

  /// Whether [hash] is the MD5 of the file's bytes, so it can be compared
  /// with a hash taken here. Not so for RomM's hash of a zipped save, nor
  /// for RomM's states before 5.5. A row fetched to compare is given again
  /// with the MD5 of the fetched bytes, which can be compared.
  final bool hashComparable;

  /// The row's revision, on a server that keeps them. Compared for equality
  /// only: a revision is not always a counter.
  final int? revision;

  /// The server's own time for the row, in milliseconds since the epoch.
  /// The caller truncates anything finer. Compared for equality only, never
  /// as earlier or later.
  final int? serverTime;

  /// The size of the row's bytes, when the server gives it. Where the
  /// server's time decides, a size that differs from the base's also says
  /// the row moved on: RomM keeps times to the second.
  final int? size;

  /// For a state, the core that wrote the row's bytes, once fetched.
  final RowCore core;

  /// Whether [hash] can tell whether this row holds the same bytes as a
  /// file here.
  bool get hasComparableHash => hashComparable && hash != null;
}

/// The listing was complete, and has no row for the save.
///
/// For a memory card every game of a system shares, only the complete
/// listing of all saves counts: a card can sit under any game. Giving this
/// for a card from one game's listing is the caller's mistake.
final class ServerAbsent extends ServerSide {
  const ServerAbsent();
}

/// The listing was not complete (it failed, stopped early or left rows out),
/// and has no row for the save. It says nothing about whether one exists.
final class ServerUnknown extends ServerSide {
  const ServerUnknown();
}

/// Which core wrote a state the server holds.
sealed class RowCore {
  const RowCore();
}

/// The row has not been fetched, so its core isn't known yet.
final class RowCoreNotRead extends RowCore {
  const RowCoreNotRead();
}

/// The row was fetched, and its core can't be read from its bytes.
final class RowCoreUnreadable extends RowCore {
  const RowCoreUnreadable();
}

/// The row was fetched, and [token] is the core that wrote it.
final class RowCoreKnown extends RowCore {
  const RowCoreKnown(this.token);

  final String token;
}

/// What this device's record with this provider and account holds.
final class SyncRecordFacts {
  const SyncRecordFacts({
    this.baseHash,
    this.baseRevision,
    this.serverTime,
    this.baseSize,
    this.fileTime,
    this.serverId,
    required this.scoped,
    this.everSynced = true,
    this.state = SyncRecordState.synced,
    this.seen,
  });

  /// The MD5 of the file right after its last sync. Null in a record that
  /// synced but lost its base: today's "changed on both sides".
  final String? baseHash;

  /// The revision last synced, on a server that keeps them.
  final int? baseRevision;

  /// The server's own time at the last sync, in milliseconds since the
  /// epoch.
  final int? serverTime;

  /// The file's size at the last sync (the remote's synced size).
  final int? baseSize;

  /// The file's own time at the last sync, in milliseconds since the epoch;
  /// null when none was recorded.
  final int? fileTime;

  /// The server's id for the save, once a sync learnt it. A record carried
  /// over from before the engine has none.
  final String? serverId;

  /// Whether the record belongs to an account. A record carried over by the
  /// update has none until the first sync with an account. Without one, and
  /// without a [serverId], a save missing from the server is not known to
  /// have been there: it is new here, not deleted on the server.
  final bool scoped;

  /// Whether the record comes from a sync: the remote holds a base hash, a
  /// revision, a server id, a server time, or the file time and size the
  /// old provider code records. The record's adapter sets it from those
  /// fields.
  ///
  /// A record that holds nothing from a sync was made only to wait for a
  /// launch at a first meeting, so the save is still a first meeting (case
  /// 8a or 8b). A record that synced but has no [baseHash] is case 4, or
  /// case 7 when both sides hold the same bytes.
  final bool everSynced;

  final SyncRecordState state;

  /// A server version of a state this device looked at and left alone.
  final SeenVersion? seen;
}

/// A server version of a state that came from another core, looked at and
/// left alone.
///
/// A row with a hash matches it by [hash], and a row without one by
/// [serverTime] and [serverSize]; a row other than the one recorded
/// ([serverId]) never does.
/// On [SyncAction.recordSeen] the caller stores:
///
/// * the row's id;
/// * the row's hash exactly as the listing gave it, or nothing when the
///   listing gave none. The MD5 of the fetched bytes is never stored here:
///   a later listing of that row gives no hash to compare it with;
/// * the row's server time and size, as the listing gave them;
/// * the core that wrote this device's state.
///
/// The hash and the core alone are what NeoSync's old code records: such a
/// version has no [serverId], and is matched by its hash whatever row holds
/// it. One recorded with neither a hash nor a time matches no row, and is
/// fetched again at the next launch.
///
/// A known limit: a server that gives states no hash (RomM before 5.5) keeps
/// times to the second, so a row written again in the same second, at the
/// same size, can't be told from the version seen.
final class SeenVersion {
  const SeenVersion({
    this.serverId,
    this.hash,
    this.serverTime,
    this.serverSize,
    required this.localCore,
  });

  /// The server's id for the row that held that version; null when it wasn't
  /// recorded, and then any row can match.
  final String? serverId;

  /// The server's hash of that version, as its listing gave it; null when
  /// the listing gave none.
  final String? hash;

  /// The server's own time for that version, in milliseconds since the
  /// epoch. Used only for a row with no hash.
  final int? serverTime;

  /// The size the server gave for that version; null when it wasn't recorded
  /// (0 is a size). Used only for a row with no hash: one of another size is
  /// another version, even at the same time.
  final int? serverSize;

  /// The core that wrote this device's state when it was seen. Once this
  /// device's state comes from another core, the server's version is
  /// looked at afresh.
  final String localCore;
}

/// What the last launch download wrote over the file, while its game may
/// have been open in an emulator.
final class LaunchDownloadFacts {
  const LaunchDownloadFacts({
    required this.beforeHash,
    required this.downloadedHash,
    this.unsyncedHere = false,
    this.chosenServerCopy = false,
  });

  /// The MD5 of the file before the download.
  final String beforeHash;

  /// The MD5 of what was downloaded.
  final String downloadedHash;

  /// The file held changes made here, not yet synced, when the download
  /// wrote over it.
  final bool unsyncedHere;

  /// The download came from a choice already made: the player chose the
  /// server's copy, or a first meeting let the server's copy win (case 8a).
  /// This device's copy was kept then, so the choice stands and the record
  /// is reset, even with changes not yet synced. The record's adapter keeps
  /// it with the launch download.
  final bool chosenServerCopy;
}

/// Everything the engine knows about one save with one provider and account.
final class SaveFacts {
  const SaveFacts({
    required this.kind,
    required this.here,
    required this.server,
    this.record,
    this.inSyncElsewhere = false,
    this.launchDownload,
  });

  final SyncFileKind kind;

  /// This device's file.
  final LocalSide here;

  /// This device's record with this provider and account; null when there
  /// is none.
  final SyncRecordFacts? record;

  /// The server's side.
  final ServerSide server;

  /// Whether this device has a record of the save in sync with another
  /// provider, account or server: the caller sets it when the save's item
  /// has any other remote with a base hash. At a first meeting with other
  /// content, this device's copy is then known progress, and the player is
  /// asked (case 8b).
  final bool inSyncElsewhere;

  /// The launch download still waiting to be checked, if any.
  final LaunchDownloadFacts? launchDownload;
}

/// Which case of the table a save is in.
enum SyncCase {
  inSync('1'),
  changedHere('2'),
  changedOnServer('3'),
  changedOnBoth('4'),
  newHere('5'),
  newOnServer('6'),
  firstMeetingSame('7'),

  /// First meeting with other content, on a device with no record of the
  /// save anywhere.
  firstMeetingDiffers('8a'),

  /// First meeting with other content, on a device with a record of the
  /// save in sync with another provider, account or server.
  firstMeetingAfterSwitch('8b'),
  deletedOnServer('9'),
  deletedHere('10'),

  /// A file here while the record says the save is gone here
  /// ([SyncRecordState.goneHere]), and the server's copy, with other
  /// content, still there. Settled as case 8a: the file may be a blank save
  /// an emulator made, so the server's copy wins at a launch and this
  /// device's is kept, never tidied away.
  goneHereThenFile('10b'),
  goneOnBoth('11'),

  /// The emulator ignored the last launch download: the file holds again
  /// what it held before.
  launchDownloadIgnored('12'),

  /// The server's copy has to be fetched before the case can be told: a
  /// first meeting whose hashes can't be compared (case 7 or 8), or a row
  /// that gives no revision, comparable hash or time to tell whether it
  /// moved on since the last sync.
  uncompared(null),

  /// Can't be told now: whether the file is here is unknown, or the case
  /// rests on a row missing from a listing that isn't complete.
  undetermined(null),

  /// No file here, no record and no row in a complete listing.
  noSave(null);

  const SyncCase(this.number);

  /// The case's number in the table; null for a value outside it.
  final String? number;
}

/// When the engine looks at a save.
enum SyncMoment {
  /// Before a game starts. The only moment that downloads a game's saves.
  launch,

  /// When a game closes, or NeoStation comes back to the front.
  returnOrClose,

  /// The retry sweep, at startup and on reconnect.
  sweep,

  /// The pass for a standalone emulator's folder files, which have no
  /// launch. It stands in for the launch, and uploads as a return does.
  folderPass,

  /// Highlighting a game: works out the status, and never writes.
  statusOnly,
}

/// The player's answer in the launch dialog, for this save.
enum PlayerChoice {
  /// Not asked yet.
  none,

  /// This device's copy: it is uploaded, and the server's copy is kept.
  thisDevice,

  /// The server's copy: it is downloaded, and this device's copy is kept.
  server,
}

/// What to do with a save.
enum SyncAction {
  /// Nothing moves.
  none,

  /// Replace the server's row with this device's file.
  upload,

  /// Create a new row on the server from this device's file.
  uploadAsNew,

  /// Write the server's copy over this device's file.
  download,

  /// Ask the player at the launch which side to keep.
  ask,

  /// Keep both sides as they are until a launch settles the save: the state
  /// is `conflict_waiting`. The bell rings when the save starts waiting.
  waitForLaunch,

  /// Reset the record after an ignored launch download: this device's file
  /// becomes the base, the state is `download_again`, the pending launch
  /// download is forgotten, and the next launch downloads again.
  resetRecord,

  /// [resetRecord], then [download] at this launch (or folder pass). The
  /// state given is the one after the download. A download that doesn't
  /// finish leaves the record as the reset left it: `download_again`. Only
  /// given when the server lists a row to download; otherwise the answer
  /// is [resetRecord].
  resetThenDownload,

  /// Drop this provider's record of the save. Other providers' records stay.
  dropRecord,

  /// Both sides hold the same bytes: record the server's row (its id,
  /// revision, time and size) as the base, with no transfer. The base hash
  /// is this device's MD5, never a hash from a listing.
  adopt,

  /// The server's row holds the base's bytes, and the record doesn't know
  /// the row yet (a fetch showed it): record the row's id, revision, time
  /// and size, and keep the base hash. The change here still goes up, as
  /// case 2 does.
  adoptRow,

  /// Record the server's version of a state as seen, with no transfer: it
  /// came from another core. What to store is on [SeenVersion]. The record
  /// keeps its base and its state (a failed upload stays waiting); at a
  /// first meeting there is no base, and this device's file becomes it.
  recordSeen,

  /// Fetch the server's copy to read its core or its hash, then decide
  /// again with what it held.
  fetch,
}

/// Which copy is kept in Save history before a side is replaced.
enum KeptCopy {
  none,

  /// This device's copy, tidied away in time as kept copies are.
  local,

  /// This device's copy, never tidied away: a first meeting let the
  /// server's copy win.
  localNeverTidied,

  /// The server's copy.
  server,
}

/// How a save stands, for the game list. The wording and icons are not the
/// engine's.
enum SyncStatus {
  /// Both sides hold the same save.
  inSync,

  /// Changed here, or new here: it goes up at the next return or sweep.
  uploadDue,

  /// The server has a copy this device doesn't: it comes down at the next
  /// launch.
  newerOnServer,

  /// The two sides differ, and a launch settles it.
  conflict,

  /// Gone from the server, unchanged here.
  deletedOnServer,

  /// The emulator ignored a launch download: the next launch downloads
  /// again.
  downloadAgain,

  /// The server holds another core's state, and this device keeps its own.
  otherCore,

  /// Can't be told now.
  unknown,

  /// Nothing to sync: no file here, and none on the server.
  noSave,
}

/// The engine's answer for one save at one moment.
final class SyncDecision {
  const SyncDecision({
    required this.syncCase,
    required this.action,
    required this.state,
    required this.status,
    this.kept = KeptCopy.none,
    this.bell = false,
  });

  /// The case the save is in.
  final SyncCase syncCase;

  final SyncAction action;

  /// The record's state once [action] is done; null when no record is kept.
  /// At [SyncMoment.statusOnly] nothing is written, and this is the
  /// record's state as it is, except that `deleted_on_server` reads as
  /// `synced` once the server lists the save again.
  final SyncRecordState? state;

  final SyncStatus status;

  /// Which copy [action] keeps in Save history first.
  final KeptCopy kept;

  /// Whether the bell tells the player.
  final bool bell;

  @override
  bool operator ==(Object other) =>
      other is SyncDecision &&
      other.syncCase == syncCase &&
      other.action == action &&
      other.state == state &&
      other.status == status &&
      other.kept == kept &&
      other.bell == bell;

  @override
  int get hashCode => Object.hash(syncCase, action, state, status, kept, bell);

  @override
  String toString() =>
      'SyncDecision(case ${syncCase.number ?? syncCase.name}, '
      '${action.name}, state ${state?.stored}, ${status.name}, '
      'kept ${kept.name}, bell $bell)';
}

/// Which case of the table [facts] are in.
SyncCase classifySave(SaveFacts facts) {
  final here = facts.here;
  final server = facts.server;
  final record = facts.record;

  final download = facts.launchDownload;
  if (download != null &&
      here is LocalPresent &&
      _sameHash(here.hash, download.beforeHash) &&
      !_sameHash(download.beforeHash, download.downloadedHash)) {
    return SyncCase.launchDownloadIgnored;
  }

  if (here is LocalUnknown) return SyncCase.undetermined;

  if (record == null || !record.everSynced) {
    return _firstMeeting(facts);
  }

  if (here is LocalAbsent) {
    return switch (server) {
      ServerRow() => SyncCase.deletedHere,
      ServerAbsent() => SyncCase.goneOnBoth,
      ServerUnknown() => SyncCase.undetermined,
    };
  }

  final present = here as LocalPresent;
  // Case 10b comes after case 12, a file that can't be told and a first
  // meeting, and before case 9 and cases 1 to 4: a file that appeared while
  // the save was gone here is not a change made here. A state version this
  // device already looked at and left alone as another core's keeps that
  // rule, and is compared as below.
  if (record.state.isGoneHere) {
    switch (server) {
      case ServerAbsent():
        // The server's copy is gone too: nothing to lose, it is new here.
        return SyncCase.newHere;
      case ServerUnknown():
        return SyncCase.undetermined;
      case ServerRow() when _seenApplies(facts):
        break;
      case ServerRow() when !server.hasComparableHash:
        return SyncCase.uncompared;
      case ServerRow() when _sameContent(present, server):
        return SyncCase.firstMeetingSame;
      case ServerRow():
        return SyncCase.goneHereThenFile;
    }
  }
  switch (server) {
    case ServerAbsent():
      // Only a record that belongs to an account, or knows the save's id,
      // shows the save was on this server. Without either it is new here.
      // A save waiting for a launch is case 9 too: nothing is lost, and
      // there is no server copy left to conflict with.
      return record.scoped || record.serverId != null
          ? SyncCase.deletedOnServer
          : SyncCase.newHere;
    case ServerUnknown():
      return SyncCase.undetermined;
    case ServerRow():
      // A record that synced but lost its base: changed on both sides,
      // unless both sides hold the same bytes.
      if (record.baseHash == null) {
        if (!server.hasComparableHash) return SyncCase.uncompared;
        return _sameContent(present, server)
            ? SyncCase.firstMeetingSame
            : SyncCase.changedOnBoth;
      }
      if (_sameContent(present, server)) return SyncCase.inSync;
      final changedHere = !_sameHash(present.hash, record.baseHash);
      final waiting =
          changedHere && record.state == SyncRecordState.conflictWaiting;
      final bool? changedOnServer;
      if (_olderThanSynced(facts)) {
        changedOnServer = true;
      } else if (_seenApplies(facts)) {
        changedOnServer = false;
      } else if (waiting || record.state == SyncRecordState.downloadAgain) {
        changedOnServer = true;
      } else {
        changedOnServer = _movedOn(record, server);
      }
      return switch ((changedHere, changedOnServer)) {
        (_, null) => SyncCase.uncompared,
        (false, false) => SyncCase.inSync,
        (true, false) => SyncCase.changedHere,
        (false, true) => SyncCase.changedOnServer,
        (true, true) => SyncCase.changedOnBoth,
      };
  }
}

/// A save this device has no synced record of, with this provider and
/// account.
SyncCase _firstMeeting(SaveFacts facts) {
  final server = facts.server;
  final here = facts.here;
  if (here is LocalAbsent) {
    return switch (server) {
      ServerRow() => SyncCase.newOnServer,
      // A record kept only to wait for a launch goes when the save does.
      ServerAbsent() =>
        facts.record == null ? SyncCase.noSave : SyncCase.goneOnBoth,
      ServerUnknown() => SyncCase.undetermined,
    };
  }
  final present = here as LocalPresent;
  return switch (server) {
    ServerAbsent() => SyncCase.newHere,
    ServerUnknown() => SyncCase.undetermined,
    ServerRow() when !server.hasComparableHash => SyncCase.uncompared,
    ServerRow() when _sameContent(present, server) => SyncCase.firstMeetingSame,
    ServerRow() =>
      facts.inSyncElsewhere
          ? SyncCase.firstMeetingAfterSwitch
          : SyncCase.firstMeetingDiffers,
  };
}

/// Whether the server's row has moved on from the version [record] last
/// synced: by the revision where both have one, else by a hash that can be
/// compared, else by the server's own time, with a size that differs from
/// the base's counting too. Null when none of these can tell.
///
/// A revision, time or size belongs to one row, so none is used once the
/// record names another row. A record that names no row (one carried over
/// by the update) can't tell which row its revision was for: a row created
/// again can start its revisions afresh. It trusts a hash that can be
/// compared first.
bool? _movedOn(SyncRecordFacts record, ServerRow row) {
  final namesRow = record.serverId == row.id;
  final namesNone = record.serverId == null;
  final sameRow = namesRow || namesNone;
  final baseRevision = record.baseRevision;
  final revision = row.revision;
  final revisionTrusted = namesRow || (namesNone && !row.hasComparableHash);
  if (revisionTrusted && baseRevision != null && revision != null) {
    return baseRevision != revision;
  }
  if (row.hasComparableHash) return !_sameHash(row.hash!, record.baseHash);
  final recordedTime = record.serverTime;
  final time = row.serverTime;
  if (sameRow && recordedTime != null && time != null) {
    final baseSize = record.baseSize;
    final size = row.size;
    final sizeMoved = baseSize != null && size != null && baseSize != size;
    return recordedTime != time || sizeMoved;
  }
  return null;
}

/// Whether the server's row is a state version this device already looked
/// at and left alone, while this device's state still comes from the core
/// it came from then.
///
/// A row other than the one recorded never matches: another row is another
/// version, whatever its hash or time. Else a row with a hash matches by
/// hash: the listed hash against the listed hash recorded, so it serves even
/// when it can't be compared with a file here. A row with none matches by the
/// server's time, which both sides must know, unless its size differs where
/// both know that too (as [_movedOn]: RomM keeps times to the second).
bool _seenApplies(SaveFacts facts) {
  if (facts.kind != SyncFileKind.state) return false;
  final seen = facts.record?.seen;
  final here = facts.here;
  final server = facts.server;
  if (seen == null || here is! LocalPresent || server is! ServerRow) {
    return false;
  }
  final core = here.core;
  if (core == null || core != seen.localCore) return false;
  final seenId = seen.serverId;
  if (seenId != null && seenId != server.id) return false;
  final hash = server.hash;
  if (hash != null) return _sameHash(hash, seen.hash);
  final seenSize = seen.serverSize;
  final size = server.size;
  if (seenSize != null && size != null && size != seenSize) return false;
  final time = server.serverTime;
  return time != null && time == seen.serverTime;
}

/// Whether the file here changed, though its own time is older than the
/// file's at the last sync: the one use of a device's times (see the library's
/// doc).
bool _olderThanSynced(SaveFacts facts) {
  final here = facts.here;
  final record = facts.record;
  if (here is! LocalPresent || record?.baseHash == null) return false;
  if (_sameHash(here.hash, record!.baseHash)) return false;
  final time = here.fileTime;
  final synced = record.fileTime;
  if (time == null || synced == null) return false;
  return synced - time > fileTimeStep.inMilliseconds;
}

/// Whether the file here and the server's row hold the same bytes, as far as
/// a hash that can be compared says.
bool _sameContent(LocalPresent here, ServerRow row) =>
    row.hasComparableHash && _sameHash(row.hash!, here.hash);

/// Two MD5 hex digests are the same whatever their letter case: RomM gives
/// lower case, and NeoSync's may not be.
bool _sameHash(String a, String? b) =>
    b != null && a.toLowerCase() == b.toLowerCase();

/// Whether the record already names [row] as it is listed: its id, and its
/// revision, time and size where the row gives them.
bool _recordHoldsRow(SyncRecordFacts record, ServerRow row) =>
    record.serverId == row.id &&
    (row.revision == null || record.baseRevision == row.revision) &&
    (row.serverTime == null || record.serverTime == row.serverTime) &&
    (row.size == null || record.baseSize == row.size);

/// Whether the record already holds [row] as its base with [hash].
bool _recordHolds(SyncRecordFacts record, ServerRow row, String hash) =>
    _recordHoldsRow(record, row) && _sameHash(hash, record.baseHash);

/// The cases in which the server's copy would be downloaded, or the player
/// asked about it, over a state this device has.
const _casesTakingServerCopy = {
  SyncCase.changedOnServer,
  SyncCase.changedOnBoth,
  SyncCase.firstMeetingDiffers,
  SyncCase.firstMeetingAfterSwitch,
  SyncCase.goneHereThenFile,
};

/// The cases a launch's choice settles: the two sides differ, and the table
/// doesn't already settle them another way. Cases 4 and 8b, and an ignored
/// launch download that waits, are asked about; these follow the answer
/// given for the rest of the game.
const _casesFollowingChoice = {
  SyncCase.changedHere,
  SyncCase.changedOnServer,
  SyncCase.newHere,
  SyncCase.newOnServer,
  SyncCase.deletedHere,
  SyncCase.firstMeetingDiffers,
  SyncCase.goneHereThenFile,
};

/// Whether the server's row is a state another core wrote, as far as its
/// fetched bytes and this device's state tell, or a version this device
/// already looked at and left alone as another core's.
bool _rowFromOtherCore(SaveFacts facts) {
  if (facts.kind != SyncFileKind.state) return false;
  if (_seenApplies(facts)) return true;
  final here = facts.here;
  final server = facts.server;
  if (here is! LocalPresent || server is! ServerRow) return false;
  final core = here.core;
  final rowCore = server.core;
  return core != null && rowCore is RowCoreKnown && rowCore.token != core;
}

/// For a state whose server copy would be taken ([takesServerCopy]): the
/// core the server's row came from, compared with this device's. Null when
/// the table applies as written: a save, no state here (cases 6 and 10), a
/// core that can't be read on either side, or the same core.
_CoreCheck? _coreCheck(SaveFacts facts, {required bool takesServerCopy}) {
  if (facts.kind != SyncFileKind.state || !takesServerCopy) return null;
  final here = facts.here;
  final server = facts.server;
  if (here is! LocalPresent || server is! ServerRow) return null;
  final core = here.core;
  if (core == null) return null;
  return switch (server.core) {
    RowCoreNotRead() => _CoreCheck.notRead,
    RowCoreUnreadable() => null,
    RowCoreKnown(:final token) => token == core ? null : _CoreCheck.other,
  };
}

enum _CoreCheck { notRead, other }

/// Whether an ignored launch download makes the save wait for a launch:
/// the file held changes not yet synced, and no choice made earlier stands.
bool _ignoredDownloadWaits(LaunchDownloadFacts download) =>
    download.unsyncedHere && !download.chosenServerCopy;

/// How [facts], in [syncCase], stand for the game list.
SyncStatus _statusFor(SyncCase syncCase, SaveFacts facts) {
  if (_casesTakingServerCopy.contains(syncCase) && _rowFromOtherCore(facts)) {
    return SyncStatus.otherCore;
  }
  if (syncCase == SyncCase.inSync && _seenApplies(facts)) {
    return SyncStatus.otherCore;
  }
  final downloadAgain = facts.record?.state == SyncRecordState.downloadAgain;
  return switch (syncCase) {
    SyncCase.inSync || SyncCase.firstMeetingSame => SyncStatus.inSync,
    SyncCase.changedHere || SyncCase.newHere => SyncStatus.uploadDue,
    SyncCase.changedOnServer || SyncCase.newOnServer || SyncCase.deletedHere =>
      downloadAgain ? SyncStatus.downloadAgain : SyncStatus.newerOnServer,
    SyncCase.changedOnBoth ||
    SyncCase.firstMeetingDiffers ||
    SyncCase.firstMeetingAfterSwitch ||
    SyncCase.goneHereThenFile => SyncStatus.conflict,
    SyncCase.deletedOnServer =>
      _changedSinceBase(facts)
          ? SyncStatus.uploadDue
          : SyncStatus.deletedOnServer,
    SyncCase.goneOnBoth || SyncCase.noSave => SyncStatus.noSave,
    SyncCase.launchDownloadIgnored =>
      _ignoredDownloadWaits(facts.launchDownload!)
          ? SyncStatus.conflict
          : SyncStatus.downloadAgain,
    SyncCase.uncompared || SyncCase.undetermined => SyncStatus.unknown,
  };
}

/// Whether the file here differs from the record's base.
bool _changedSinceBase(SaveFacts facts) {
  final here = facts.here;
  return here is LocalPresent && !_sameHash(here.hash, facts.record?.baseHash);
}

/// What to do with the save [facts] describe at [moment].
///
/// [launchSynced] is whether the launch before this return synced this save:
/// its kind was listed in full and its step finished. Unknown counts as no.
/// It matters only at [SyncMoment.returnOrClose].
///
/// [choice] is the player's answer in the launch dialog, for the game this
/// save belongs to. It matters only at [SyncMoment.launch]. One answer
/// covers every file of the game whose two sides differ:
///
/// * **This device's:** a file here goes up (and the server's copy is kept
///   where there is one), and nothing downloads.
/// * **The server's:** the server's copy comes down (and this device's copy
///   is kept where there is one); with no server copy, nothing happens.
///
/// A save deleted on the server and changed here goes up as new under
/// this device's choice, as a new save would. An ignored launch download
/// being put right (case 12 that doesn't wait) is reset, and downloads at
/// this launch only under the server's choice or with no choice. It leaves
/// alone what is not a difference to settle: cases 1, 7 and 11, a save
/// that can't be told yet, and another core's states (seen versions
/// included), which are never downloaded and never follow a choice.
SyncDecision decideSync(
  SaveFacts facts,
  SyncMoment moment, {
  bool launchSynced = false,
  PlayerChoice choice = PlayerChoice.none,
}) {
  final syncCase = classifySave(facts);
  final recorded = facts.record?.state;
  // A save listed again is no longer deleted on the server.
  final current =
      recorded == SyncRecordState.deletedOnServer && facts.server is ServerRow
      ? SyncRecordState.synced
      : recorded;
  final status = _statusFor(syncCase, facts);

  SyncDecision answer(
    SyncAction action,
    SyncRecordState? state, {
    KeptCopy kept = KeptCopy.none,
    bool bell = false,
  }) => SyncDecision(
    syncCase: syncCase,
    action: action,
    state: state,
    status: status,
    kept: kept,
    bell: bell,
  );

  if (moment == SyncMoment.statusOnly) return answer(SyncAction.none, current);

  final launchLike =
      moment == SyncMoment.launch || moment == SyncMoment.folderPass;
  final uploads = moment != SyncMoment.launch;
  // Another core's state never follows a choice.
  final chosen = moment == SyncMoment.launch && !_rowFromOtherCore(facts)
      ? choice
      : PlayerChoice.none;

  // Waiting for a launch: the bell rings once, when the save starts
  // waiting. Never at a launch, which settles the save instead.
  SyncDecision wait() => answer(
    SyncAction.waitForLaunch,
    SyncRecordState.conflictWaiting,
    bell: recorded != SyncRecordState.conflictWaiting,
  );

  // The launch dialog's answer for a save asked about. Unanswered, the
  // save keeps [unanswered] as its state.
  SyncDecision askOrChoose(SyncRecordState? unanswered) => switch (chosen) {
    PlayerChoice.none => answer(SyncAction.ask, unanswered),
    PlayerChoice.thisDevice => answer(
      SyncAction.upload,
      SyncRecordState.synced,
      kept: KeptCopy.server,
      bell: true,
    ),
    PlayerChoice.server => answer(
      SyncAction.download,
      SyncRecordState.synced,
      kept: KeptCopy.local,
      bell: true,
    ),
  };

  final older = _olderThanSynced(facts);
  // An older state here, the server's being another core's: nothing to ask
  // about, and it isn't sent over that core's.
  if (older && _seenApplies(facts)) return answer(SyncAction.none, current);

  // A state from another core is never downloaded and never asked about.
  // A state whose server copy the player chose is checked the same way.
  final takesServerCopy =
      _casesTakingServerCopy.contains(syncCase) ||
      (syncCase == SyncCase.changedHere && chosen != PlayerChoice.none);
  switch (_coreCheck(facts, takesServerCopy: takesServerCopy)) {
    case _CoreCheck.notRead when launchLike:
      return answer(SyncAction.fetch, current);
    case _CoreCheck.other:
      // This device's state goes up when it changes. The server's state is
      // the other device's, which keeps its own copy, so none is kept here:
      // the one exception to keeping the losing copy.
      if (syncCase == SyncCase.changedOnBoth && uploads && !older) {
        return answer(SyncAction.upload, SyncRecordState.synced);
      }
      // A failed upload stays waiting: the change here still has to go up.
      final seenState = current == SyncRecordState.uploadWaiting
          ? SyncRecordState.uploadWaiting
          : SyncRecordState.synced;
      return answer(SyncAction.recordSeen, seenState);
    case _CoreCheck.notRead:
    case null:
      break;
  }

  // The launch's choice, for a difference the table doesn't ask about.
  final followsChoice =
      _casesFollowingChoice.contains(syncCase) ||
      (syncCase == SyncCase.deletedOnServer && _changedSinceBase(facts));
  if (chosen != PlayerChoice.none && followsChoice) {
    final hereFile = facts.here is LocalPresent;
    final row = facts.server is ServerRow;
    if (chosen == PlayerChoice.thisDevice) {
      // Case 10 under this device's choice: nothing downloads, so the
      // record says the save is gone here.
      if (!hereFile) {
        return answer(
          SyncAction.none,
          syncCase == SyncCase.deletedHere
              ? SyncRecordState.goneHereAfter(current)
              : current,
        );
      }
      if (!row) return answer(SyncAction.uploadAsNew, SyncRecordState.synced);
      return answer(
        SyncAction.upload,
        SyncRecordState.synced,
        kept: KeptCopy.server,
        bell: true,
      );
    }
    if (!row) return answer(SyncAction.none, current);
    if (!hereFile) return answer(SyncAction.download, SyncRecordState.synced);
    // Cases 8a and 10b keep this device's copy for good, chosen or not.
    final kept =
        syncCase == SyncCase.firstMeetingDiffers ||
            syncCase == SyncCase.goneHereThenFile
        ? KeptCopy.localNeverTidied
        : KeptCopy.local;
    return answer(
      SyncAction.download,
      SyncRecordState.synced,
      kept: kept,
      bell: true,
    );
  }

  switch (syncCase) {
    case SyncCase.undetermined:
      // A synced save whose file is gone here, while the server's side
      // can't be told: no download puts it back, so it is gone here too.
      final record = facts.record;
      if (facts.here is LocalAbsent && record != null && record.everSynced) {
        return answer(SyncAction.none, SyncRecordState.goneHereAfter(current));
      }
      return answer(SyncAction.none, current);

    case SyncCase.noSave:
      return answer(SyncAction.none, current);

    case SyncCase.launchDownloadIgnored:
      // The same outcome at every moment; the moment only decides whether
      // the server's copy comes down now.
      if (_ignoredDownloadWaits(facts.launchDownload!)) {
        if (moment == SyncMoment.launch) {
          // The dialog needs the server's copy to show and to take.
          return switch (facts.server) {
            ServerRow() => askOrChoose(SyncRecordState.conflictWaiting),
            ServerAbsent() when chosen == PlayerChoice.thisDevice => answer(
              SyncAction.uploadAsNew,
              SyncRecordState.synced,
            ),
            ServerAbsent() => answer(
              SyncAction.none,
              SyncRecordState.conflictWaiting,
            ),
            ServerUnknown() => answer(SyncAction.none, current),
          };
        }
        return wait();
      }
      // When the player chose this device's copies, nothing downloads at
      // this launch: the record is reset, and the next launch downloads.
      final downloadNow =
          launchLike &&
          facts.server is ServerRow &&
          !(moment == SyncMoment.launch && chosen == PlayerChoice.thisDevice);
      if (downloadNow) {
        return answer(
          SyncAction.resetThenDownload,
          SyncRecordState.synced,
          bell: true,
        );
      }
      return answer(
        SyncAction.resetRecord,
        SyncRecordState.downloadAgain,
        bell: true,
      );

    case SyncCase.inSync:
      final here = facts.here as LocalPresent;
      final row = facts.server as ServerRow;
      // A seen version is another core's: the record keeps its base, so a
      // change of this device's core still looks at it afresh.
      final keep =
          _seenApplies(facts) || _recordHolds(facts.record!, row, here.hash);
      return answer(
        keep ? SyncAction.none : SyncAction.adopt,
        SyncRecordState.synced,
      );

    case SyncCase.firstMeetingSame:
      return answer(SyncAction.adopt, SyncRecordState.synced);

    case SyncCase.changedHere:
      if (uploads) return answer(SyncAction.upload, SyncRecordState.synced);
      // At a launch nothing goes up, but a row a fetch showed to hold the
      // base's bytes is learnt, so the next listing can tell the case.
      final row = facts.server as ServerRow;
      final learn =
          !_seenApplies(facts) && !_recordHoldsRow(facts.record!, row);
      return answer(learn ? SyncAction.adoptRow : SyncAction.none, current);

    case SyncCase.newHere:
      return uploads
          ? answer(SyncAction.uploadAsNew, SyncRecordState.synced)
          : answer(SyncAction.none, current);

    case SyncCase.changedOnServer:
    case SyncCase.newOnServer:
      return launchLike
          ? answer(SyncAction.download, SyncRecordState.synced)
          : answer(SyncAction.none, current);

    case SyncCase.deletedHere:
      // Only a launch downloads. Until a download lands, the record says
      // the save is gone here; the run records it too when a launch's
      // download doesn't land.
      return launchLike
          ? answer(SyncAction.download, SyncRecordState.synced)
          : answer(SyncAction.none, SyncRecordState.goneHereAfter(current));

    case SyncCase.goneHereThenFile:
      // As case 8a: the server's copy wins at a launch, this device's is
      // kept and never tidied away. Elsewhere it waits for a launch, still
      // gone here (so the next launch settles it as 10b, not as case 4).
      // The bell rings once, when it starts waiting, as [wait] does.
      if (launchLike) {
        return answer(
          SyncAction.download,
          SyncRecordState.synced,
          kept: KeptCopy.localNeverTidied,
          bell: true,
        );
      }
      return answer(
        SyncAction.none,
        SyncRecordState.goneHereTold,
        bell: recorded != SyncRecordState.goneHereTold,
      );

    case SyncCase.changedOnBoth:
      if (moment == SyncMoment.launch) {
        // Without a hash to compare, the two sides may still hold the same
        // bytes: fetch first, so nobody is asked about no difference.
        final row = facts.server as ServerRow;
        if (!row.hasComparableHash) {
          return answer(SyncAction.fetch, current);
        }
        return askOrChoose(current);
      }
      // On return, this device's line is the newest only when the launch
      // synced this save. Otherwise it may be an older line: it waits. So
      // does a file older than the last synced one, whatever the launch did.
      if (moment == SyncMoment.returnOrClose && launchSynced && !older) {
        return answer(
          SyncAction.upload,
          SyncRecordState.synced,
          kept: KeptCopy.server,
          bell: true,
        );
      }
      return wait();

    case SyncCase.firstMeetingDiffers:
      if (launchLike) {
        return answer(
          SyncAction.download,
          SyncRecordState.synced,
          kept: KeptCopy.localNeverTidied,
          bell: true,
        );
      }
      return wait();

    case SyncCase.firstMeetingAfterSwitch:
      if (moment == SyncMoment.launch) return askOrChoose(current);
      return wait();

    case SyncCase.uncompared:
      return launchLike
          ? answer(SyncAction.fetch, current)
          : answer(SyncAction.none, current);

    case SyncCase.deletedOnServer:
      if (uploads && _changedSinceBase(facts)) {
        return answer(SyncAction.uploadAsNew, SyncRecordState.synced);
      }
      return answer(SyncAction.none, SyncRecordState.deletedOnServer);

    case SyncCase.goneOnBoth:
      return answer(SyncAction.dropRecord, null);
  }
}

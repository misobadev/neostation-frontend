/// The plan of one game's pass through the save sync engine, at one moment:
/// what each of the game's saves would do, read-only. Nothing calls it yet;
/// the run (NEO-344) acts on it. A standalone emulator's save folder has a
/// pass of its own, planned the same way ([GamePassPlanner.planFolder]).
library;

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import '../../models/sync_models.dart';
import '../../models/sync_record.dart';
import '../../utils/safe_path.dart';
import '../retroarch_state_signature.dart';
import 'game_pass_seams.dart';
import 'local_file_facts.dart';
import 'save_identity.dart';
import 'save_pairing.dart';
import 'save_path_key.dart';
import 'save_transport.dart';
import 'sync_decision.dart';
import 'sync_record_facts.dart';
import 'sync_record_store.dart';

/// Why a game's pass planned nothing.
enum GamePassFailure {
  /// The connection has no account.
  noAccount,

  /// The game has no place on the server.
  noPlace,

  /// A listing of the game failed.
  listingFailed,

  /// The sync record couldn't be read.
  recordUnreadable,

  /// The launch's wait ran out before the game was listed (for a folder
  /// pass, its wait).
  deadlinePassed,

  /// A folder pass: the emulator may be open, so the folder was skipped.
  emulatorMayBeOpen,

  /// A folder pass: the folder is surely not there (or something other than
  /// a folder is), so it was skipped. Its records are left as they are.
  folderMissing,

  /// A folder pass: a link is where the folder should be. It is never gone
  /// through, so the folder was skipped.
  folderIsLink,

  /// A folder pass: whether the folder is there can't be told (a volume
  /// that isn't mounted, a folder it may not list, or one seen empty though
  /// the record knows files in it), so it was skipped.
  folderUnknown,
}

/// Why a save was left alone, or didn't sync.
enum SaveNote {
  /// This device's file couldn't be read or hashed, or went between the
  /// scan and the hash: whether it is there can't be told.
  unreadable,

  /// A link is at the save's path. It is never read or written through.
  link,

  /// No file of the save was found, and the scan wasn't complete.
  localScanIncomplete,

  /// The save has several files here, and none is the one the emulator
  /// reads.
  severalLocalFiles,

  /// Which record item the file is can't be told (two items under its key,
  /// or one that may be another file). Or the save has no file here, and
  /// either two or more items are where a download would go, or none is and
  /// several others could be its record.
  ambiguousItem,

  /// Two or more remotes match the connection's account, none exactly.
  ambiguousRemote,

  /// The listing of the save's kind wasn't complete, and has no row of it.
  serverListingIncomplete,

  /// Which row is the save's can't be told: the row this device recorded
  /// is still listed, but no longer as this save's.
  serverRowElsewhere,

  /// Which row is the save's can't be told: the row this device recorded
  /// isn't listed, and the listing of its kind isn't complete.
  serverRowNotListed,

  /// The listing of the system's shared memory cards failed.
  cardListingFailed,

  /// Didn't sync: fetching the server's copy failed.
  fetchFailed,

  /// Didn't sync: the server lists the row, or sent a body, larger than the
  /// plan fetches ([GamePassPlanner.maxFetchBytes]).
  fetchTooLarge,

  /// Didn't sync: the server refused the fetch as stale, and again after
  /// the game was listed again (or listing it again failed).
  fetchRefused,

  /// Didn't sync: the fetched copy still didn't tell the case.
  fetchUnresolved,

  /// Didn't sync: a folder pass already fetched as many rows, or as many
  /// bytes, as it may ([GamePassPlanner.maxFolderFetches],
  /// [GamePassPlanner.maxFolderFetchBytes]).
  fetchCapped,

  /// Didn't sync: the launch's wait ran out first.
  deadlinePassed,

  /// There is no file here, and the place a download of it would go
  /// ([LocalLayout.newSavePath]) isn't known, or isn't provably empty
  /// (something the scan didn't list is there: a folder, a pipe, a link, a
  /// file outside the folders scanned, or it can't be told). The save is
  /// then unknown here, so nothing is downloaded there.
  noDownloadPlace,

  /// Held back with the rest of the game: a save asks, and another save of
  /// the game couldn't be fetched, or the wait ran out ([GamePassPlan.hold]).
  heldBack;

  /// Whether the note is a failure of this pass: a read, a listing or a
  /// fetch that failed, or the wait running out. The save may differ, and
  /// another pass may well tell. The other notes are what the files, rows
  /// or record are (a link, several files, an ambiguous item), which
  /// another pass would tell no better.
  bool get isFailure => _failures.contains(this);

  static const _failures = {
    unreadable,
    localScanIncomplete,
    serverListingIncomplete,
    serverRowNotListed,
    cardListingFailed,
    fetchFailed,
    fetchTooLarge,
    fetchRefused,
    fetchUnresolved,
    fetchCapped,
    deadlinePassed,
  };
}

/// Why nothing of a game moves at a launch, though it was planned: a save
/// asks, and another save of the game couldn't be fetched, or the wait ran
/// out first. The dialog's one choice would not cover that save, so the
/// game waits for the next launch, as a launch that didn't sync; the next
/// launch can well do better. Of two causes, the first listed here.
///
/// A save that can't be told for a lasting reason (a file it may not read,
/// a folder it can't list, a server row it won't pair) doesn't hold the
/// game back: no later launch would tell it better, and holding would keep
/// the game's other conflicts from ever being settled. Such a save is left
/// as it is and is no part of the choice (decided by the project lead).
enum GamePassHold {
  /// The launch's wait ran out before a save was fetched.
  deadlinePassed,

  /// A save's copy on the server couldn't be fetched, or didn't tell.
  fetchFailed,
}

/// This device's file as the pass read it.
final class LocalRead {
  const LocalRead({
    required this.md5,
    required this.size,
    required this.fileTime,
    this.hashedAt,
  });

  /// The MD5 of the file's bytes, as hex.
  final String md5;
  final int size;

  /// The file's time, in milliseconds since the epoch.
  final int fileTime;

  /// When this pass hashed the file, in milliseconds since the epoch; null
  /// when the item's recorded file check matched and nothing was read. The
  /// run records a file check only when the file's time is at least
  /// [fileTimeStep] older than this ([FileChecked]).
  final int? hashedAt;

  /// Whether the hash is the item's recorded one, the file unread.
  bool get fromCheck => hashedAt == null;
}

/// A record item and this connection's remote of it.
typedef ItemRemote = ({SyncItem item, SyncRemote remote});

/// One save of the game, as the pass planned it.
final class SavePlan {
  const SavePlan({
    required this.identity,
    required this.kind,
    this.localPath,
    this.localRead,
    this.item,
    this.remote,
    this.listedRow,
    this.fetched,
    this.facts,
    this.decision,
    this.byChoice = const {},
    this.seen,
    this.listedInFull = false,
    this.notes = const [],
    this.downloadPath,
    this.moveItem = false,
    this.goneRecords = const [],
    this.unseenRecords = const [],
    this.placeUnseen = false,
  });

  final SaveIdentity identity;
  final SyncFileKind kind;

  /// The file here the save is (the one the launch emulator reads), or null
  /// when there is none. For the run only: never logged.
  final String? localPath;

  /// What the pass read of [localPath]; null when it read nothing.
  final LocalRead? localRead;

  /// The record's item and this connection's remote of it, as read: the
  /// run builds whole remote writes from them.
  final SyncItem? item;
  final SyncRemote? remote;

  /// The server's row as the listing gave it, or null when it listed none.
  final RemoteSave? listedRow;

  /// The server's copy, when it was fetched to decide. Held for the run.
  final RemoteFetch? fetched;

  /// The facts [decision] rests on; null when none could be gathered.
  final SaveFacts? facts;

  /// What to do with no choice made; null when the save didn't sync.
  final SyncDecision? decision;

  /// At a launch whose dialog is shown ([GamePassPlan.asks]): what to do
  /// under each answer ([PlayerChoice.thisDevice], [PlayerChoice.server]).
  /// Empty otherwise, and for a save that didn't sync.
  final Map<PlayerChoice, SyncDecision> byChoice;

  /// What to store as seen on [SyncAction.recordSeen]: the row's id,
  /// hash, time and size as the server gives them (never the fetched MD5),
  /// and the core of this device's state.
  final SeenVersion? seen;

  /// Whether the save's kind was listed in full ([decideSync]'s
  /// `launchSynced` needs that, with the run's step finished).
  final bool listedInFull;

  /// Why the save was left alone or didn't sync.
  final List<SaveNote> notes;

  /// Where a download of the save goes: [localPath], or, with no file here
  /// the emulator reads, where the layout puts a new save of it
  /// ([LocalLayout.newSavePath]). Never the record item's own path, which
  /// may be a file the emulator doesn't read or one outside the folders
  /// scanned. Null when there is nowhere.
  final String? downloadPath;

  /// Whether the run first moves [item] to the save's path
  /// ([SyncRecordStore.moveItem] to [localPath], or to [downloadPath] when
  /// there is no file here), before it writes anything else of the save: its
  /// path is not that one, and nothing is there any more. Its record is
  /// carried over, its file check is not. A record whose file is still there,
  /// or can't be told, is never moved: it is not [item], and a download gets
  /// a record of its own.
  final bool moveItem;

  /// Each record of the save with this connection that synced and whose own
  /// file is surely gone. With no file here, [item]'s may be among them; the
  /// record of a file here, or the one carried to it ([moveItem]), never is.
  /// One save can be recorded at several places (RetroArch's folder per core,
  /// switched on or off). The run records each as gone here
  /// ([SyncRecordState.goneHere]) before it acts on the save, whatever comes of
  /// that and whatever [decision] says of the state: a blank file the emulator
  /// makes later at any of them then waits for a launch (case 10b), and never
  /// goes up over the server's copy. A record whose file is there, though the
  /// emulator doesn't read it, or can't be told, is left out: progress made in
  /// it later is a change made here.
  final List<ItemRemote> goneRecords;

  /// At a launch: the save's record where the emulator keeps it, when it
  /// synced, nothing but an upload waits in it and its file can't be told:
  /// whether it is there (a card that isn't mounted, a folder it may not read),
  /// whatever other files of the save were found, or what it holds (a file it
  /// may not read). The run records it as waiting for a launch
  /// ([SyncRecordState.conflictWaiting]), whatever comes of the rest: a file
  /// the launch never saw, a blank one maybe, then never goes up as a change
  /// made here. Seen again as it was last synced, or with the server's own
  /// content, nothing is asked. Seen again with progress not yet synced, the
  /// next launch asks, though the server's copy didn't move: nothing tells
  /// that file from a blank one. With no record at that place
  /// ([LocalLayout.newSavePath]), and the place not known or not to be told
  /// either: every record of the save whose file can't be told.
  ///
  /// Not among them: a file it may not read whose recorded check still matches
  /// (the recorded hash is trusted), nor a save deleted on the server
  /// ([SyncRecordState.deletedOnServer]): a blank file goes up as a new save,
  /// with no copy there to lose.
  ///
  /// **Only a launch marks it.** A return or a sweep, at start-up before the
  /// card is mounted, say, would make progress made offline wait and be asked
  /// about. So a game started outside NeoStation while its save can't be seen
  /// isn't covered: a blank file it makes goes up.
  final List<ItemRemote> unseenRecords;

  /// Whether a record of the save is where the emulator keeps it, as for
  /// [unseenRecords] but whatever waits in it, and its file can't be told. No
  /// launch then counts as having synced the save, even one that synced another
  /// file of it: a file that appears there would go up on return.
  final bool placeUnseen;

  /// The row [decision] rests on: the fetched version, else the listed row.
  RemoteSave? get row => fetched?.save ?? listedRow;

  /// The save couldn't be planned: the launch synced none of it.
  bool get didNotSync => decision == null;

  /// Whether this launch counts as having synced the save once the run's
  /// step for it finishes (`launchSynced` of [decideSync] on return): it
  /// was decided, its case could be told, its kind was listed in full, and
  /// the game wasn't held back. A save left undetermined or uncompared is
  /// not synced, whatever its decision.
  bool get syncsAtLaunch {
    final decided = decision;
    return decided != null &&
        decided.syncCase != SyncCase.undetermined &&
        decided.syncCase != SyncCase.uncompared &&
        listedInFull &&
        !placeUnseen &&
        !notes.contains(SaveNote.heldBack);
  }

  /// What to do under [choice].
  SyncDecision? decisionFor(PlayerChoice choice) =>
      choice == PlayerChoice.none ? decision : byChoice[choice];

  /// The kind, the decision and the notes only: the identity names the
  /// game, and the path the user's folders.
  @override
  String toString() =>
      'SavePlan(${kind.name}, ${decision ?? 'didn\'t sync'}, '
      'notes ${notes.map((n) => n.name).join('+')})';
}

/// One game's pass, planned.
final class GamePassPlan {
  const GamePassPlan({
    required this.moment,
    this.failure,
    this.saves = const [],
    this.dialog = const {},
    this.leftAlone = const [],
    this.hold,
  });

  final SyncMoment moment;

  /// Why nothing was planned; null when the game was planned. With the
  /// game's listing failed ([GamePassFailure.listingFailed], or the wait
  /// ran out while listing), [saves] still holds each save with records
  /// whose file is gone here ([SavePlan.goneRecords]) or can't be told
  /// ([SavePlan.unseenRecords]), or whose file was found
  /// moved, for the run to record that and nothing else; at
  /// [SyncMoment.statusOnly], which writes nothing, it holds none.
  final GamePassFailure? failure;

  /// One per save of the game, in the pairing's order.
  final List<SavePlan> saves;

  /// At a launch where a save asks: the saves the dialog's one choice
  /// covers, each one whose answer under either choice differs from its
  /// answer with none. Empty when nothing asks, and when the game is held
  /// back ([hold]).
  final Set<SaveIdentity> dialog;

  /// Why the pairing left rows and files alone, one per row or file.
  final List<LeftAloneReason> leftAlone;

  /// At a launch: why the whole game was held back, though planned; null
  /// when it wasn't. Each save's decision is then to do nothing, its state
  /// unchanged, noted [SaveNote.heldBack]; [dialog] is empty. A synced
  /// save whose file is gone here is the one exception: nothing downloads
  /// it, so its state says so ([SyncRecordState.goneHere]). The run records
  /// that ([SavePlan.goneRecords]), and nothing else.
  final GamePassHold? hold;

  /// Whether every save of the game was planned, and the game wasn't held
  /// back. Not "the launch synced": that is [SavePlan.syncsAtLaunch], per
  /// save.
  bool get complete =>
      failure == null && hold == null && saves.every((s) => !s.didNotSync);

  /// Whether the launch dialog has to be shown.
  bool get asks => dialog.isNotEmpty;

  /// The saves in [dialog].
  Iterable<SavePlan> get dialogSaves =>
      saves.where((s) => dialog.contains(s.identity));

  /// The saves whose decision with no choice rings the bell.
  Iterable<SavePlan> get notices =>
      saves.where((s) => s.decision?.bell ?? false);

  /// The plan of [identity], or null.
  SavePlan? operator [](SaveIdentity identity) {
    for (final save in saves) {
      if (save.identity == identity) return save;
    }
    return null;
  }

  /// Counts and reasons only.
  @override
  String toString() =>
      'GamePassPlan(${moment.name}, ${failure?.name ?? 'planned'}, '
      '${saves.length} saves, ${dialog.length} in the dialog)';
}

/// The game whose pass is planned, and where its saves are.
final class GamePassTarget {
  const GamePassTarget({
    required this.system,
    required this.game,
    required this.library,
    required this.places,
    required this.layout,
  });

  /// The game's system, as [pairGameSaves] takes it.
  final String system;
  final GameKey game;

  /// Every library game of the system and of those that count as it.
  final Iterable<SaveGame> library;
  final ServerPlaces places;
  final LocalLayout layout;
}

/// The standalone emulator's save folder whose pass is planned
/// ([GamePassPlanner.planFolder]), and where its files are filed.
final class FolderPassTarget {
  /// The folder [root] of [emulator] (as the server names it: NeoSync's
  /// `emulator_id`) on [system], whose files are filed at [place] and, for
  /// those filed before rows named their emulator, at [legacyPlace].
  /// [library] is every library game of the system and of those that count
  /// as it, so that a game's file in the folder is told apart and left to
  /// its game's pass ([pairFolderFiles]). [context] is for tests.
  FolderPassTarget({
    required this.system,
    required String emulator,
    required String root,
    required RemoteGameRef place,
    RemoteGameRef? legacyPlace,
    required this.library,
    p.Context? context,
  }) : layout = FolderLayout(root, emulator, context: context) {
    places = FolderPlaces(place, layout: layout, legacyPlace: legacyPlace);
  }

  final String system;
  final Iterable<SaveGame> library;
  final FolderLayout layout;
  late final FolderPlaces places;

  String get emulator => layout.emulator;
  String get root => layout.root;
}

/// The most rows one folder's plan fetches: 32, as many as its run may
/// download. Fetched bytes are held until the run.
const int defaultMaxFolderFetches = 32;

/// The most bytes one folder's plan holds fetched, all rows together:
/// 64 MiB. Fetched bytes are held until the run.
const int defaultMaxFolderFetchBytes = 64 * 1024 * 1024;

/// The most files one folder's plan pairs: 2,000.
const int defaultMaxFolderPairs = 2000;

/// Plans one game's pass at one moment, over one connection: reads, then
/// decides each save, and writes nothing.
///
/// 1. **Read.** This device's files ([LocalLayout.folders]), the game's
///    listings ([ServerPlaces.gamePlaces], and the shared cards'
///    [ServerPlaces.cardPlace]), the record (the item of each file the
///    emulator reads, its remote for [connection] and its other remotes;
///    for a save with no file here, the item at the path a download of it
///    would go to, whatever save it was, else, with none there, the one item
///    of its identity with a remote for [connection] whose own file is surely
///    gone; for a file with no item, the record of the file it moved from,
///    when that is surely the one: [SavePlan.moveItem]). At every moment that
///    writes, whatever was listed, the records under the game's folders
///    ([SyncRecordStore.itemsUnder]) whose file is gone and whose path means a
///    save of this pass are read too: nothing else may name such a save.
///    The game is paired twice
///    ([pairGameSaves]): once to learn which file each save is, then with
///    the records that break ties between rows.
/// 2. **Hash.** Each save's file, unless the item's recorded file check
///    still matches ([LocalFileFacts.check]): its hash then stands. The
///    plan trusts any recorded check that matches, because the run
///    (NEO-344) records one only when the file's time was at least
///    [fileTimeStep] older than the moment it was hashed
///    ([LocalRead.hashedAt]); a check recorded any other way would let a
///    change within one step of the file's time go unseen.
/// 3. **Decide** each save with no choice ([decideSync]).
/// 4. **Fetch** where the decision says so, at a launch (and in a folder's
///    pass, which stands in for one) only, at most once per save, and
///    decide again on the fetched bytes: their MD5, which can be compared,
///    and for a state the core they name. A fetch the server
///    refuses as stale lists the game again, once, and the save is decided
///    on that listing; a second refusal, or any other failure, leaves it
///    "didn't sync".
/// 5. **The dialog's set**, at a launch where a save asks. First every save
///    whose decision under either choice says to fetch (a state the player
///    may take from the server, whose core isn't read yet) is fetched, in
///    the same way and under the same wait, and decided again. The set is
///    then every save whose decision under either choice differs from its
///    decision with none, and the decisions under both choices are kept, so
///    the run needs no second plan.
/// 6. **A partial set means no dialog.** Where a save asks and another save
///    of the game couldn't be fetched, or the wait ran out first, the one
///    choice wouldn't cover that save: the whole game is held back
///    ([GamePassPlan.hold]), nothing is asked or moved at this launch, and
///    each save waits for the next launch as a launch that didn't sync. A
///    save unknown for a lasting reason doesn't hold the game back
///    ([GamePassHold]).
///
/// **Nothing is written:** no file, no row, no record, not even a file
/// check. At [SyncMoment.statusOnly] nothing is fetched either.
///
/// **"Can't be told" is never "absent".** A file that can't be read or
/// hashed, a link, several files of one save, an item or remote that is
/// ambiguous: the save stays with its file here unknown ([LocalUnknown]),
/// so nothing is ever downloaded over it. Such a file is never dropped
/// before the pairing: a save's lone file left out would pair as absent.
///
/// **Each save is judged by its own places,** not by whether the whole scan
/// was complete: one folder that can't be read must not leave every other
/// save undecided, or the blank file the emulator then makes would go up as a
/// change made here. With no file found, a save isn't here when surely nothing
/// is where the emulator keeps it ([LocalLayout.newSavePath]). A copy may
/// still be in the part that couldn't be seen. The server's is then
/// downloaded beside it, and nothing is lost: the unseen file is neither
/// written nor removed, and once it is seen, the file the emulator reads is
/// the save, or, when that can't be told, both are left alone. Only a record
/// with no identity, found by its path alone ([_findByPath]), still needs a
/// complete scan.
///
/// **A linked folder that is empty** is no proof either, for a save a record
/// names in it: an unmounted card can leave its empty mount point behind. Only
/// until something else is written into it: from then on it reads as a folder
/// that is there, and the save as gone from it.
///
/// **One file by several paths** (links to one folder) is one save: the path
/// the emulator reads, else one with a record, else the scan's own. A record
/// at another of its paths is carried to it ([SavePlan.moveItem]).
///
/// **A record of another save** (its path meant that save until a game joined
/// the library, or two games of one name on two systems share the file) is the
/// path's record: it is marked as gone here as any other, and takes this
/// save's identity once a download lands, or once it names this save's row.
/// But until then what it says of the server is the other save's. So, unless
/// it names this save's row already, or none:
///
/// * with no file here, the save has no record: case 6 where the server lists
///   it, nothing where it doesn't. The other's record is never dropped;
/// * with a file here and another row listed, the record only tells whether
///   the file holds anything unsynced. It doesn't when its hash is the
///   record's base and nothing waits: the server's copy comes down as in case
///   3. Else, or when that can't be told, it is a first meeting with a save
///   known elsewhere (case 8b), which asks the player;
/// * a file here the server lists no row of is kept, and goes up as new once
///   it changes (case 9);
/// * a file made after the record was marked is case 10b, which compares no
///   base.
///
/// **A record is gone with its own file.** Every record of a save whose own
/// path is surely empty is marked as gone here ([SavePlan.goneRecords]), also
/// while the save has a file at another place. Only the record of that file,
/// or the one that moved to it, isn't.
///
/// **A record stays with its file.** While the file at a record's own path is
/// still there, or whether it is can't be told, the record is that file's,
/// though the emulator doesn't read it there now (RetroArch's folder per core,
/// switched). It is then never marked as gone here, never decides for the save
/// at another path, and is never moved to one. With no other record the save
/// is new on the server (case 6), and a download gets a record of its own; so
/// progress made in the old file, once the emulator reads it again, is a
/// change made here (case 2).
///
/// **The launch's wait** ([SyncDeadline]) is checked before each listing
/// and each fetch at a launch. Run out before the game is listed, nothing
/// is planned; before a fetch, that save and every later one still to
/// fetch didn't sync.
///
/// **The plan is a snapshot.** What changes after it read can't be seen
/// here: a folder or a pipe put at a save's path after the scan, a file the
/// app may not read whose recorded check still matches (it is trusted, not
/// read), a volume so slow its reads stall. The run (NEO-344) guards those:
/// it checks the target again just before it writes, and keeps the file it
/// would replace before any download; neither is the plan's job.
///
/// Logs nothing: the plan's notes and counts say what happened, and a
/// caller logs those, never a path, game, account or server message.
///
/// **A folder's pass** ([planFolder]) is planned the same way, at
/// [SyncMoment.folderPass], which stands in for a launch: it fetches where
/// a decision says so, under its own wait. **A known limit:** with its listing
/// failed it plans nothing, so its records whose file is gone aren't marked
/// ([SavePlan.goneRecords]), and none is looked for by its path. A blank file
/// the emulator makes before the next pass that lists then goes up.
///
/// Nor does it make a file wait for having been out of sight
/// ([SavePlan.unseenRecords]) or for being older than the last synced one
/// ([LocalPresent.fileTime]): with no launch to ask at, it would wait for
/// ever. An old backup put back into the folder goes up as a change made here.
final class GamePassPlanner {
  GamePassPlanner({
    required this.transport,
    required this.store,
    required this.files,
    required this.connection,
    this.launchDownloads,
    this.maxFetchBytes = defaultMaxFetchBytes,
    this.maxFolderFetches = defaultMaxFolderFetches,
    this.maxFolderFetchBytes = defaultMaxFolderFetchBytes,
    this.maxFolderPairs = defaultMaxFolderPairs,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// The most bytes one folder's plan holds fetched, all rows together
  /// ([planFolder]). A fetch whose row is listed past what is left isn't
  /// made, and one whose bytes go past it is let go
  /// ([SaveNote.fetchCapped]).
  final int maxFolderFetchBytes;

  /// The most files one folder's plan pairs ([planFolder]): past it, the
  /// rest are left alone ([LeftAloneReason.tooMany]); the files paired are
  /// synced as usual.
  final int maxFolderPairs;

  /// The most rows one folder's plan fetches ([planFolder]): the rest of
  /// the folder's files that would need a fetch don't sync
  /// ([SaveNote.fetchCapped]). A game's plan has no such count.
  final int maxFolderFetches;

  /// The largest row the plan fetches. A row listed larger isn't fetched
  /// (the listed size is the server's word, so a fetched body larger than
  /// this is refused too), and that save doesn't sync: a server can't make
  /// the plan hold more than this in memory per save before it checks.
  final int maxFetchBytes;

  final SaveTransport transport;
  final SyncRecordStore store;
  final LocalFileFacts files;

  /// The provider and account the plan reads records of. With no account,
  /// nothing is planned.
  final SyncConnection connection;

  /// The launch downloads waiting to be checked (case 12); none when null.
  final LaunchDownloadLookup? launchDownloads;

  final DateTime Function() _clock;

  /// Plans [target]'s pass at [moment].
  ///
  /// [launchSynced] holds the saves the launch before this return synced
  /// ([decideSync]); any other counts as not synced. [deadline] is the
  /// launch's wait, read at [SyncMoment.launch] only.
  ///
  /// Throws an [ArgumentError] for [SyncMoment.folderPass], which has a
  /// pass of its own ([planFolder]).
  Future<GamePassPlan> plan(
    GamePassTarget target,
    SyncMoment moment, {
    Set<SaveIdentity> launchSynced = const {},
    SyncDeadline? deadline,
  }) => _GamePass(
    this,
    moment,
    game: target,
    places: target.places,
    layout: target.layout,
    launchSynced: launchSynced,
    deadline: deadline,
  ).plan();

  /// Plans the pass of [target], a standalone emulator's save folder, at
  /// [SyncMoment.folderPass]: its own run stands in for a launch.
  ///
  /// 1. **The emulator first.** [emulatorMayBeOpen] is asked before anything
  ///    else: while it answers true, the whole folder is skipped
  ///    ([GamePassFailure.emulatorMayBeOpen]), nothing listed or fetched.
  /// 2. **The folder must be there.** A folder that is surely missing, or
  ///    something other than a folder at its path, skips it
  ///    ([GamePassFailure.folderMissing]); one that can't be told
  ///    ([GamePassFailure.folderUnknown]) too. A missing folder must never
  ///    read as one that is there and empty, which would make every file
  ///    of it "deleted here" and download them all.
  /// 3. **Scan, list, pair and decide** as a game's pass does: the folder
  ///    scanned at every depth (a link to a folder makes the scan
  ///    incomplete); its places listed ([FolderPlaces]); its files paired
  ///    ([pairFolderFiles]), with the folder's records
  ///    ([SyncRecordStore.itemsOfFolder], those under [FolderPassTarget.root]
  ///    only); each decided at [SyncMoment.folderPass].
  /// 4. **Fetch** where a decision says so (a first meeting whose hashes
  ///    can't be compared), as at a launch, with the same size cap, and at
  ///    most [maxFolderFetches] rows: the bytes are held until the run.
  ///
  /// [deadline] is the pass's wait, checked before each listing and fetch,
  /// as a launch's, and before each file is read and decided.
  /// [emulatorMayBeOpen] is asked first, and again before each file is read
  /// and decided (open then, the whole folder is skipped); the fetches after
  /// that write nothing, and the run asks again before anything is written.
  /// At most [maxFolderPairs] files are paired (the same ones each pass:
  /// [pairFolderFiles]), and the fetched bytes held together stay within
  /// [maxFolderFetchBytes].
  ///
  /// A folder seen complete and empty while the record knows files in it
  /// is skipped as [GamePassFailure.folderUnknown]: a volume that isn't
  /// mounted can leave an empty folder behind, and reading it as "every
  /// file deleted here" would download them all. A link where the folder
  /// should be is skipped too ([GamePassFailure.folderIsLink]).
  ///
  /// No dialog is ever shown: a folder file changed on both sides, or met
  /// first after a switch, waits ([SyncAction.waitForLaunch]).
  ///
  /// Throws a [StateError] when [files] follows links to folders
  /// ([FollowsFolderLinks]).
  Future<GamePassPlan> planFolder(
    FolderPassTarget target, {
    required EmulatorMayBeOpen emulatorMayBeOpen,
    SyncDeadline? deadline,
  }) async {
    refuseFolderLinks([files]);
    return _GamePass(
      this,
      SyncMoment.folderPass,
      folder: target,
      places: target.places,
      layout: target.layout,
      launchSynced: const {},
      deadline: deadline,
    ).planFolder(emulatorMayBeOpen);
  }
}

/// One run of [GamePassPlanner.plan].
final class _GamePass {
  _GamePass(
    this.planner,
    this.moment, {
    this.game,
    this.folder,
    required this.places,
    required this.layout,
    required this.launchSynced,
    required this.deadline,
  });

  final GamePassPlanner planner;

  /// The game planned, or null for a folder's pass.
  final GamePassTarget? game;

  /// The folder planned, or null for a game's pass.
  final FolderPassTarget? folder;
  final ServerPlaces places;
  final LocalLayout layout;
  final SyncMoment moment;
  final Set<SaveIdentity> launchSynced;
  final SyncDeadline? deadline;

  SaveTransport get transport => planner.transport;
  SyncRecordStore get store => planner.store;
  LocalFileFacts get files => planner.files;
  SyncConnection get connection => planner.connection;

  bool get atLaunch => moment == SyncMoment.launch;

  /// Whether the wait has run out. Only a launch and a folder's pass wait.
  bool get expired =>
      (atLaunch || folder != null) && (deadline?.isExpired ?? false);

  /// The rows a folder's plan fetched so far, and their bytes.
  var _folderFetches = 0;
  var _folderFetchedBytes = 0;

  /// A folder's pass's emulator check, set by [planFolder].
  EmulatorMayBeOpen? _emulatorMayBeOpen;

  late _Scanned _scanned;
  Map<SaveIdentity, List<SyncItem>> _gameItems = const {};

  /// The records found by their path ([_findByPath]), by the save it means.
  Map<SaveIdentity, List<_AtPath>> _byPath = const {};
  final Map<SaveIdentity, _Record> _records = {};

  Future<GamePassPlan> plan() async {
    if (moment == SyncMoment.folderPass) {
      throw ArgumentError.value(
        moment,
        'moment',
        'The folder pass has a pass of its own',
      );
    }
    GamePassPlan failed(GamePassFailure failure) =>
        GamePassPlan(moment: moment, failure: failure);
    if (connection.account == null) return failed(GamePassFailure.noAccount);
    if (places.gamePlaces.isEmpty) return failed(GamePassFailure.noPlace);

    try {
      _scanned = await _scan();
    } on SyncRecordException {
      return failed(GamePassFailure.recordUnreadable);
    }
    final (listed, listingFailure) = await _list();
    if (listed == null) {
      return GamePassPlan(
        moment: moment,
        failure: listingFailure,
        // Status only writes nothing: no record to read for it.
        saves: moment == SyncMoment.statusOnly
            ? const []
            : await _goneWhileUnlisted(),
      );
    }

    final GamePairing<String> pairing;
    try {
      await _readGameItems();
      pairing = await _pairWithRecords(listed);
    } on SyncRecordException {
      return failed(GamePassFailure.recordUnreadable);
    }

    final works = (await _decideEach(pairing, listed))!;

    final dialog = <SaveIdentity>{};
    GamePassHold? hold;
    if (atLaunch) {
      await _fetchWhereAsked(works, choices: false);
      if (works.any((w) => w.decision?.action == SyncAction.ask)) {
        // Held already: nothing more is fetched under the wait for nothing.
        hold = _holdOf(works);
        if (hold == null) {
          // A choice can need what no choice doesn't: the core of a state
          // the player may take from the server. Fetched too, at most once.
          await _fetchWhereAsked(works, choices: true);
          for (final work in works) {
            _fillChoices(work);
          }
          hold = _holdOf(works);
        }
        if (hold != null) {
          for (final work in works) {
            work.holdBack();
          }
        } else {
          for (final work in works) {
            final none = work.decision;
            if (none == null) continue;
            if (work.byChoice.values.any((d) => d != none)) {
              dialog.add(work.pair.identity);
            }
          }
        }
      }
    }

    return GamePassPlan(
      moment: moment,
      saves: [for (final work in works) work.freeze()],
      dialog: dialog,
      leftAlone: [for (final left in pairing.leftAlone) left.reason],
      hold: hold,
    );
  }

  /// With the game's listing failed (offline, or the wait ran out): the
  /// saves with records to mark as gone here ([SavePlan.goneRecords]) or not
  /// seen ([SavePlan.unseenRecords]), or whose file was found moved
  /// ([SavePlan.moveItem]), those with no file here each with its decision
  /// against a server that can't be told. Nothing else is planned, no file is
  /// hashed, and a record that can't be read plans none.
  Future<List<SavePlan>> _goneWhileUnlisted() async {
    final unlisted = _Listed([
      for (final _ in places.gamePlaces)
        PairingListing(
          const RemoteListing([], complete: {}),
          rowFile: places.rowFile,
        ),
    ]);
    final saves = <SavePlan>[];
    try {
      await _readGameItems();
      for (final pair in _pair(unlisted).pairs) {
        final record = await _recordOf(pair);
        // Nothing is hashed here, so a file is only opened, to know whether it
        // could be.
        if (pair.local case LocalActive(:final handle)
            when atLaunch &&
                !_scanned.links.contains(handle) &&
                await _checked(handle, record.moved ? null : record.item) ==
                    null &&
                !await files.canRead(handle)) {
          _markUnread(record);
        }
        if (record.goneRecords.isEmpty &&
            record.unseenRecords.isEmpty &&
            !record.moved) {
          continue;
        }
        final work = _Work(pair, record);
        // A file here is not read: nothing is decided of it.
        if (pair.local case LocalActive(:final handle)) {
          work
            ..localPath = handle
            ..moveItem = record.moved;
        } else if (pair.local is LocalNone) {
          await _readLocal(work);
          _gatherFacts(work);
          work.decision = _decide(work);
        }
        work.notes.add(SaveNote.serverListingIncomplete);
        saves.add(work.freeze());
      }
    } on SyncRecordException {
      return const [];
    }
    return saves;
  }

  /// Reads the game's items and, at a moment that writes, those under its
  /// folders ([_findByPath]).
  Future<void> _readGameItems() async {
    _gameItems = await store.itemsOfGame(game!.game);
    if (moment != SyncMoment.statusOnly) _byPath = await _findByPath();
  }

  /// The items under the game's folders, by the save each is of: this game's;
  /// a card's, which no game's items hold; one with no identity (the old
  /// provider code made it); or one recorded as another save than its path
  /// means now (a game joined the library since). The pairing skips every other
  /// game's, and the disk is asked whether a file is gone only for this pass's
  /// saves, whether or not they have a file here ([_goneRecords]). One known by
  /// its path alone needs a complete scan: a file it missed may be the save's.
  Future<Map<SaveIdentity, List<_AtPath>>> _findByPath() async {
    final found = <SaveIdentity, List<_AtPath>>{};
    for (final entry in await store.itemsUnder([
      for (final folder in layout.folders) folder.path,
    ])) {
      final (:item, :identity) = entry;
      final save = _ofThisPass(identity)
          ? identity
          : _scanned.complete
          ? _identityAt(item.path)
          : null;
      if (save != null) (found[save] ??= []).add(entry);
    }
    return found;
  }

  /// Whether [identity] is one of the game's saves or its system's shared
  /// cards.
  bool _ofThisPass(SaveIdentity? identity) => switch (identity) {
    GameSaveIdentity(game: final key) => key == game!.game,
    SharedCardIdentity(:final system) => system == game!.game.system,
    FolderFileIdentity() || null => false,
  };

  /// The game's own entries of the library.
  late final _ownGames = [
    for (final entry in game!.library)
      if (entry.key == game!.game) entry,
  ];

  /// Which save a file at [path] would be, as the scan's files are
  /// identified, when it may be one of this pass's; null when it is none, or
  /// under none of the folders. The layout is asked about the path as the scan
  /// would spell it.
  ///
  /// Asking every game of the library is dear, so the game alone is asked
  /// first: a path that isn't named as its save is never its save.
  SaveIdentity? _identityAt(String path) {
    for (final folder in layout.folders) {
      final inside = savePathInside(folder.path, path);
      if (inside == null) continue;
      final file = layout.saveFileOf(p.join(folder.path, inside));
      if (file == null) continue;
      SaveIdentity? among(Iterable<SaveGame> games) =>
          identifySave(file, system: game!.system, games: games);
      return _ofThisPass(among(_ownGames)) ? among(game!.library) : null;
    }
    return null;
  }

  /// The folder's pass ([GamePassPlanner.planFolder]).
  Future<GamePassPlan> planFolder(EmulatorMayBeOpen emulatorMayBeOpen) async {
    GamePassPlan failed(GamePassFailure failure) =>
        GamePassPlan(moment: moment, failure: failure);
    _emulatorMayBeOpen = emulatorMayBeOpen;
    if (emulatorMayBeOpen()) return failed(GamePassFailure.emulatorMayBeOpen);
    if (connection.account == null) return failed(GamePassFailure.noAccount);
    if (expired) return failed(GamePassFailure.deadlinePassed);

    final root = folder!.root;
    // A folder reads as neither a file nor a link: anything else there is no
    // folder of saves.
    GamePassFailure? notAFolder(FilePresence presence) => switch (presence) {
      FilePresent(isLink: true) => GamePassFailure.folderIsLink,
      FileAbsent() || FilePresent() => GamePassFailure.folderMissing,
      FileUnknown() => null,
    };
    if (notAFolder(await files.presence(root)) case final failure?) {
      return failed(failure);
    }
    _scanned = await _scan();
    // Nothing seen and not all seen: whether it is there can't be told.
    if (!_scanned.complete && _scanned.candidates.isEmpty) {
      return failed(GamePassFailure.folderUnknown);
    }
    // Asked again: a folder gone during the scan reads as a complete scan
    // with no files, as a folder that is there and empty does.
    if (notAFolder(await files.presence(root)) case final failure?) {
      return failed(failure);
    }
    try {
      _gameItems = await _folderItems();
    } on SyncRecordException {
      return failed(GamePassFailure.recordUnreadable);
    }
    // Empty, though the record knows files in it: a volume that isn't
    // mounted can leave its empty mount point behind.
    if (_scanned.candidates.isEmpty && _gameItems.isNotEmpty) {
      return failed(GamePassFailure.folderUnknown);
    }

    final (listed, listingFailure) = await _list();
    if (listed == null) return failed(listingFailure!);

    final GamePairing<String> pairing;
    try {
      pairing = await _pairWithRecords(listed);
    } on SyncRecordException {
      return failed(GamePassFailure.recordUnreadable);
    }

    final works = await _decideEach(pairing, listed);
    if (works == null) return failed(GamePassFailure.emulatorMayBeOpen);
    await _fetchWhereAsked(works, choices: false);
    return GamePassPlan(
      moment: moment,
      saves: [for (final work in works) work.freeze()],
      leftAlone: [for (final left in pairing.leftAlone) left.reason],
    );
  }

  /// The folder's records: the items of its emulator's folder files whose
  /// path is under its root. Another folder of the same emulator (on
  /// another system, or moved) keeps its own.
  Future<Map<SaveIdentity, List<SyncItem>>> _folderItems() async {
    final target = folder!;
    final found = <SaveIdentity, List<SyncItem>>{};
    final items = await store.itemsOfFolder(target.emulator);
    for (final MapEntry(key: identity, value: list) in items.entries) {
      final under = [
        for (final item in list)
          if (target.layout.holds(item.path)) item,
      ];
      if (under.isNotEmpty) found[identity] = under;
    }
    return found;
  }

  /// The pairing, made twice: once to learn which file each save is and
  /// read its record, then with the records that break ties between rows.
  Future<GamePairing<String>> _pairWithRecords(_Listed listed) async {
    final first = _pair(listed);
    for (final pair in first.pairs) {
      _records[pair.identity] = await _recordOf(pair);
    }
    return _pair(listed, withRecords: true);
  }

  /// Each save of [pairing] read on both sides and decided with no choice.
  ///
  /// In a folder's pass the wait and the emulator are checked before each
  /// save: once the wait runs out, the rest didn't sync; once the emulator
  /// may be open, null (the whole folder is skipped).
  Future<List<_Work>?> _decideEach(
    GamePairing<String> pairing,
    _Listed listed,
  ) async {
    final works = <_Work>[];
    for (final pair in pairing.pairs) {
      final work = _Work(pair, _records[pair.identity] ?? _Record());
      if (folder != null) {
        if (_emulatorMayBeOpen?.call() ?? false) return null;
        if (expired) {
          works.add(work..didNotSync(SaveNote.deadlinePassed));
          continue;
        }
      }
      await _readLocal(work);
      await _readServer(work, pair.server, listed, pairing);
      _gatherFacts(work);
      work.decision = _decide(work);
      works.add(work);
    }
    return works;
  }

  /// The decisions of [work] under each choice of the dialog. One that
  /// would still fetch leaves the save "didn't sync".
  void _fillChoices(_Work work) {
    if (work.decision == null) return;
    final byChoice = {
      for (final choice in const [PlayerChoice.thisDevice, PlayerChoice.server])
        choice: _decide(work, choice: choice),
    };
    if (byChoice.values.any((d) => d.action == SyncAction.fetch)) {
      work.didNotSync(SaveNote.fetchUnresolved);
      return;
    }
    work.byChoice = byChoice;
  }

  /// Why the game is held back at this launch, where a save asks: another
  /// save couldn't be fetched, or the wait ran out before it was
  /// ([GamePassHold]). The dialog's one choice must cover every difference
  /// of the game, and such a save may be one; so nothing moves, and the
  /// next launch asks with the whole game told. A save unknown for a
  /// lasting reason doesn't hold the game back.
  static GamePassHold? _holdOf(List<_Work> works) {
    final notes = {for (final work in works) ...work.notes};
    if (notes.contains(SaveNote.deadlinePassed)) {
      return GamePassHold.deadlinePassed;
    }
    if (notes.any(_fetchFailures.contains) ||
        works.any((w) => w.decision == null)) {
      return GamePassHold.fetchFailed;
    }
    return null;
  }

  static const _fetchFailures = {
    SaveNote.fetchFailed,
    SaveNote.fetchTooLarge,
    SaveNote.fetchRefused,
    SaveNote.fetchUnresolved,
  };

  /// This device's files of the game, as candidates for the pairing. Every
  /// file the layout names a save is kept, links and files that can't be
  /// read included.
  ///
  /// A file with several paths is one candidate, by the path the emulator
  /// reads, else by one with a record, else by the scan's own.
  Future<_Scanned> _scan() async {
    // Each file's paths, by the scan's own of the first scan that found it.
    final paths = <String, Set<String>>{};
    final owner = <String, String>{};
    final links = <String>{};
    var complete = true;
    for (final folder in layout.folders) {
      final scan = await files.scan(folder.path, recursive: folder.recursive);
      complete = complete && scan.complete;
      for (final found in scan.files) {
        final all = [found.path, ...found.otherPaths];
        final first =
            all.map((path) => owner[path]).nonNulls.firstOrNull ?? found.path;
        (paths[first] ??= {}).addAll(all);
        for (final path in all) {
          owner[path] = first;
        }
        if (found.isLink) links.addAll(all);
      }
    }
    final candidates = <LocalSaveCandidate<String>>[];
    final otherItems = <String, List<SyncItem>>{};
    for (final all in paths.values) {
      final named = [
        for (final path in all)
          if (layout.saveFileOf(path) case final file?)
            LocalSaveCandidate(file, path, reads: layout.readsOf(path)),
      ];
      if (named.isEmpty) continue;
      if (all.length == 1) {
        candidates.add(named.single);
        continue;
      }
      final items = <String, SyncItem>{
        for (final path in all)
          if (await store.findItem(path) case SyncItemOne(:final item))
            path: item,
      };
      LocalSaveCandidate<String>? best(EmulatorReads reads) {
        final read = named.where((c) => c.reads == reads);
        return read.where((c) => items.containsKey(c.handle)).firstOrNull ??
            read.firstOrNull;
      }

      final taken =
          best(EmulatorReads.reads) ??
          best(EmulatorReads.unknown) ??
          best(EmulatorReads.doesNotRead)!;
      candidates.add(taken);
      otherItems[taken.handle] = [
        for (final MapEntry(:key, :value) in items.entries)
          if (key != taken.handle) value,
      ];
    }
    return _Scanned(
      candidates,
      links,
      complete: complete,
      otherItems: otherItems,
    );
  }

  /// The game's listings and the shared cards' listing. A game listing that
  /// fails fails the pass; a card listing that fails leaves the cards
  /// alone.
  Future<(_Listed?, GamePassFailure?)> _list() async {
    final game = <PairingListing>[];
    for (final place in places.gamePlaces) {
      if (expired) return (null, GamePassFailure.deadlinePassed);
      try {
        final listing = await transport.listGame(place);
        game.add(PairingListing(listing, rowFile: places.rowFile));
      } on SaveTransportFailure {
        return (null, GamePassFailure.listingFailed);
      }
    }
    final cardPlace = places.cardPlace;
    if (cardPlace == null) return (_Listed(game), null);
    if (expired) return (null, GamePassFailure.deadlinePassed);
    try {
      final listing = switch (cardPlace) {
        CardPlaceAllSaves() => await transport.listAllSaves(),
        CardPlaceListed(:final place) => await transport.listGame(place),
      };
      return (
        _Listed(game, cards: PairingListing(listing, rowFile: places.rowFile)),
        null,
      );
    } on SaveTransportFailure {
      return (_Listed(game, cardsFailed: true), null);
    }
  }

  GamePairing<String> _pair(_Listed listed, {bool withRecords = false}) {
    final target = folder;
    if (target != null) {
      // The folder's own place first, then the legacy one ([FolderPlaces]).
      return pairFolderFiles<String>(
        system: target.system,
        emulator: target.emulator,
        library: target.library,
        localFiles: _scanned.candidates,
        localComplete: _scanned.complete,
        listing: listed.game.first,
        legacyListing: listed.game.length > 1 ? listed.game[1] : null,
        places: target.places.places,
        recordOf: withRecords ? _pairingRecordOf : null,
        recorded: _gameItems.keys,
        maxPairs: planner.maxFolderPairs,
      );
    }
    final pass = game!;
    return pairGameSaves<String>(
      system: pass.system,
      library: pass.library,
      game: pass.game,
      localFiles: _scanned.candidates,
      localComplete: _scanned.complete,
      listings: listed.game,
      cardListing: listed.cards,
      cardHome: places.cardHome,
      recordOf: withRecords ? _pairingRecordOf : null,
      recorded: {..._gameItems.keys, ..._byPath.keys},
    );
  }

  /// None for a record of another save: the row it names is that one's.
  PairingRecord? _pairingRecordOf(SaveIdentity identity) {
    final record = _records[identity];
    final remote = record?.remote;
    if (remote == null || record!.ofAnother) return null;
    return PairingRecord(serverId: remote.serverId, baseHash: remote.baseHash);
  }

  /// The record of [pair]'s save: its file's item where it has a file the
  /// emulator reads, else as [_recordWithNoFile] says.
  Future<_Record> _recordOf(SavePair<String> pair) async {
    final record = await _decidingRecordOf(pair);
    // A file here keeps its own item, or the one carried to it.
    return record
      ..goneRecords = await _goneRecords(
        pair.identity,
        record.item,
        here: pair.local is LocalActive,
      )
      ..untold = await _untoldRecords(pair);
  }

  /// The records of [pair]'s save whose place can't be told
  /// ([SavePlan.placeUnseen]), whatever files of it were found elsewhere:
  /// the one where the emulator keeps it, or, with none there and that place
  /// untold too, wherever it is recorded. A file found, but not read, is not
  /// known of yet ([_markUnread]).
  Future<List<ItemRemote>> _untoldRecords(SavePair<String> pair) async {
    if (!atLaunch) return const [];
    final local = pair.local;
    final path = layout.newSavePath(pair.identity);
    // Found where the emulator keeps it.
    if (local is LocalActive<String> && local.handle == path) return const [];
    final there = path == null
        ? const SyncItemNone()
        : await store.findItem(path);
    final items = there is SyncItemOne
        ? [there.item]
        : path == null || _untold(await files.presence(path))
        ? {
            for (final item in await _itemsOf(pair.identity)) item.id: item,
            for (final (:item, identity: _)
                in _byPath[pair.identity] ?? const <_AtPath>[])
              item.id: item,
          }.values
        : const <SyncItem>[];
    final untold = <ItemRemote>[];
    for (final item in items) {
      if (!_untold(await files.presence(item.path))) continue;
      final SyncRemote? remote;
      try {
        remote = await store.remoteOf(item.id, connection);
      } on SyncRemoteAmbiguous {
        continue;
      }
      if (remote != null) untold.add((item: item, remote: remote));
    }
    return untold;
  }

  /// [record]'s file is there but couldn't be read: its record is to wait too
  /// ([SavePlan.unseenRecords]).
  void _markUnread(_Record record) {
    final item = record.item;
    final remote = record.remote;
    if (!atLaunch || item == null || remote == null) return;
    record.untold = [...record.untold, (item: item, remote: remote)];
  }

  Future<_Record> _decidingRecordOf(SavePair<String> pair) async {
    switch (pair.local) {
      case LocalActive(:final handle):
        switch (await store.findItem(handle)) {
          case SyncItemNone():
            return _movedRecord(pair.identity, handle);
          case SyncItemAmbiguous():
            return _Record(note: SaveNote.ambiguousItem);
          case SyncItemOne(:final item):
            try {
              return _Record(
                item: item,
                remote: await store.remoteOf(item.id, connection),
                others: await store.otherRemotes(item.id, connection),
                ofAnother: await _isAnothers(item, pair.identity),
              );
            } on SyncRemoteAmbiguous {
              return _Record(item: item, note: SaveNote.ambiguousRemote);
            }
        }
      case LocalNone():
        return _recordWithNoFile(pair.identity);
      case LocalUnsettled():
        return _Record();
    }
  }

  /// The records of [identity]'s save to mark as gone here
  /// ([SavePlan.goneRecords]), wherever the save has a file: of [own], the item
  /// that is its record now, and of every other item that is the save's, each
  /// with a remote of this connection that synced and a path where surely
  /// nothing is. With a file [here], [own] is that file's, and is left out.
  Future<List<ItemRemote>> _goneRecords(
    SaveIdentity identity,
    SyncItem? own, {
    required bool here,
  }) async {
    if (moment == SyncMoment.statusOnly) return const [];
    final gone = <ItemRemote>[];
    for (final item in {
      own?.id: ?own,
      for (final item in await _itemsOf(identity)) item.id: item,
      for (final (:item, identity: _) in _byPath[identity] ?? const <_AtPath>[])
        item.id: item,
    }.values) {
      if (here && item.id == own?.id) continue;
      final SyncRemote? remote;
      try {
        remote = await store.remoteOf(item.id, connection);
      } on SyncRemoteAmbiguous {
        continue;
      }
      // The disk last: a save has few records but its file's.
      if (remote != null &&
          recordFactsOf(remote).everSynced &&
          _surelyGone(await files.presence(item.path))) {
        gone.add((item: item, remote: remote));
      }
    }
    return gone;
  }

  /// Whether a file a record names is surely gone, from what is at its path.
  static bool _surelyGone(FilePresence presence) =>
      presence is FileAbsent && !presence.underEmptyLink;

  /// Whether a file a record names can't be told, there or not.
  static bool _untold(FilePresence presence) =>
      presence is FileUnknown ||
      (presence is FileAbsent && presence.underEmptyLink);

  /// Whether [remote], whose file wasn't seen, is to wait for a launch
  /// ([SavePlan.unseenRecords]): it synced, and nothing waits in it but an
  /// upload, which could otherwise be a blank file's. Not a state another
  /// core's version was looked at for: waiting, it would count as changed here
  /// and go up over that core's.
  static bool _marksUnseen(SyncRemote remote) {
    final facts = recordFactsOf(remote);
    return facts.everSynced &&
        (facts.state == SyncRecordState.synced ||
            facts.state == SyncRecordState.uploadWaiting) &&
        facts.seen == null;
  }

  /// Whether [item] is recorded as another save than [identity].
  Future<bool> _isAnothers(SyncItem item, SaveIdentity identity) async {
    final known = await store.identityOf(item.id);
    return known != null && known != identity;
  }

  /// The record of [identity]'s save, with no file here the emulator reads:
  /// the first of these there is.
  ///
  /// 1. The one item where a download would go ([LocalLayout.newSavePath]),
  ///    whatever save it was: it is that path's record, and another's can't be
  ///    moved onto it. With no remote of this connection (another provider's
  ///    or account's only), the save has no record: it is new on the server,
  ///    and the run gives this item the remote once the download lands. With
  ///    two or more items there, which is the path's can't be told, so the
  ///    save is left alone.
  /// 2. The one item of the identity with a remote of this connection, among
  ///    those whose own file is surely gone: a record stays with its file
  ///    ([GamePassPlanner]). With several, the save is left alone.
  /// 3. The one item with no identity, found by its path ([_findByPath]). With
  ///    several, none is, and the save is new on the server. One recorded as
  ///    another save, elsewhere, is only ever marked. A path names no system,
  ///    so this can be an old record of a game of the same name on another
  ///    system. Gone here and on the server too, it is dropped all the same
  ///    (case 11): that game's save, back at that path, is then a first
  ///    meeting.
  ///
  /// No item's other remotes are read: they only tell a first meeting of a
  /// file here.
  Future<_Record> _recordWithNoFile(SaveIdentity identity) async {
    final path = layout.newSavePath(identity);
    final there = path == null
        ? const SyncItemNone()
        : await store.findItem(path);
    final atNewPath = there is SyncItemOne ? there.item : null;
    SaveNote? note = there is SyncItemAmbiguous && there.items.length > 1
        ? SaveNote.ambiguousItem
        : null;
    final own = await _itemsOf(identity);
    final byPath = _byPath[identity] ?? const <_AtPath>[];
    var deciding = <ItemRemote>[];
    final unnamed = <ItemRemote>[];
    for (final item in {
      atNewPath?.id: ?atNewPath,
      for (final item in own) item.id: item,
      for (final (:item, identity: _) in byPath) item.id: item,
    }.values) {
      final absent = _surelyGone(await files.presence(item.path));
      final decides = atNewPath == null
          ? absent && own.any((o) => o.id == item.id)
          : item.id == atNewPath.id;
      final SyncRemote? remote;
      try {
        remote = await store.remoteOf(item.id, connection);
      } on SyncRemoteAmbiguous {
        if (decides) note ??= SaveNote.ambiguousRemote;
        continue;
      }
      if (remote == null) continue;
      final record = (item: item, remote: remote);
      if (decides) deciding.add(record);
      if (absent &&
          byPath.any((e) => e.item.id == item.id && e.identity == null)) {
        unnamed.add(record);
      }
    }
    if (atNewPath == null && deciding.isEmpty && unnamed.length == 1) {
      deciding = unnamed;
    }
    if (deciding.length > 1) note ??= SaveNote.ambiguousItem;
    final record = note == null ? deciding.firstOrNull : null;
    return _Record(
      item: record?.item,
      remote: record?.remote,
      ofAnother: record != null && await _isAnothers(record.item, identity),
      note: note,
      atNewPath: atNewPath != null,
    );
  }

  /// The record items of [identity]: a shared card's are no game's, so they
  /// are read on their own.
  Future<List<SyncItem>> _itemsOf(SaveIdentity identity) async =>
      identity is SharedCardIdentity
      ? await store.itemsOf(identity)
      : _gameItems[identity] ?? const [];

  /// The record of a save whose file at [path] has no item: that of the same
  /// file by another path, when there is exactly one with a remote of this
  /// connection (a link was added, or its name changed which path is taken);
  /// else carried from the identity's item when the file moved. Only when all
  /// hold: exactly one item of the identity has a remote of this connection,
  /// nothing is at that item's path any more (absent, not unknown), and the
  /// file here is no link. Else none: the save is a first meeting. The item's
  /// file check is not carried ([_Record.moved]).
  Future<_Record> _movedRecord(SaveIdentity identity, String path) async {
    if (_scanned.links.contains(path)) return _Record();
    final own = await _itemsOf(identity);
    final found = <ItemRemote>[];
    final sameFile = <ItemRemote>[];
    for (final item in {
      for (final item in own) item.id: item,
      for (final item in _scanned.otherItems[path] ?? const <SyncItem>[])
        item.id: item,
    }.values) {
      final SyncRemote? remote;
      try {
        remote = await store.remoteOf(item.id, connection);
      } on SyncRemoteAmbiguous {
        return _Record();
      }
      if (remote == null) continue;
      final record = (item: item, remote: remote);
      if (own.any((o) => o.id == item.id)) found.add(record);
      if (await files.sameFile(item.path, path)) sameFile.add(record);
    }
    final record = sameFile.length == 1
        ? sameFile.single
        : sameFile.isEmpty &&
              found.length == 1 &&
              _surelyGone(await files.presence(found.single.item.path))
        ? found.single
        : null;
    if (record == null) return _Record();
    return _Record(
      item: record.item,
      remote: record.remote,
      others: await store.otherRemotes(record.item.id, connection),
      moved: true,
      ofAnother: await _isAnothers(record.item, identity),
    );
  }

  /// This device's side of [work]'s save.
  Future<void> _readLocal(_Work work) async {
    final note = work.record.note;
    switch (work.pair.local) {
      case LocalActive(:final handle):
        work
          ..localPath = handle
          ..downloadPath = handle
          ..moveItem = work.record.moved;
        if (note != null) return work.unknownHere(note);
        if (_scanned.links.contains(handle)) {
          return work.unknownHere(SaveNote.link);
        }
        // A moved file's item kept the old file's check: never trusted.
        final read = await _hash(
          handle,
          work.record.moved ? null : work.record.item,
        );
        if (read == null) {
          _markUnread(work.record);
          return work.unknownHere(SaveNote.unreadable);
        }
        work.read = read;
        final core = work.kind == SyncFileKind.state
            ? await files.stateCore(handle)
            : null;
        work
          ..here = LocalPresent(
            read.md5,
            core: core,
            // None in a folder's pass: no launch would settle an older file.
            fileTime: folder == null ? read.fileTime : null,
          )
          ..launchDownload = planner.launchDownloads?.call(handle);
      case LocalNone(:final complete):
        // Never the item's own path: it may be a file the emulator doesn't
        // read, or one outside the folders scanned.
        final newPath = folder == null
            ? layout.newSavePath(work.pair.identity)
            : _folderFilePath(work);
        work.downloadPath = newPath;
        if (note != null) return work.unknownHere(note);
        if (!complete && folder != null) {
          return work.unknownHere(SaveNote.localScanIncomplete);
        }
        // "Not here" needs proof at the very place a download would go, and
        // no more: the scan leaves out folders and pipes, may miss some, and
        // the layout may put a new save outside the folders scanned.
        final there = newPath == null ? null : await files.presence(newPath);
        if (there is! FileAbsent ||
            (there.underEmptyLink && work.record.atNewPath)) {
          return work.unknownHere(
            complete ? SaveNote.noDownloadPlace : SaveNote.localScanIncomplete,
          );
        }
        // An item elsewhere is one whose own file is surely gone.
        final itemPath = work.record.item?.path;
        work
          ..here = const LocalAbsent()
          ..moveItem = itemPath != null && itemPath != newPath;
      case LocalUnsettled():
        work.unknownHere(SaveNote.severalLocalFiles);
    }
  }

  /// Where a folder file with no file here is: where its record's item
  /// says, when that is in the folder (this device's own spelling, by the
  /// paths' keys); else where its row says ([FolderLayout.downloadPathOf]).
  /// With no row, nothing is written there (no row, no download): it only
  /// shows the file isn't there. Null when there is neither, or the row's
  /// path isn't surely inside the folder.
  String? _folderFilePath(_Work work) {
    final layout = folder!.layout;
    final itemPath = work.record.item?.path;
    if (itemPath != null && layout.holds(itemPath)) return itemPath;
    return switch (work.pair.server) {
      ServerListed(:final row) => layout.downloadPathOf(row),
      ServerNoRow() || ServerUnsettled() => null,
    };
  }

  /// The recorded hash of [item], the file at [path], while its file check
  /// still matches; null when it doesn't, or there is none.
  Future<LocalRead?> _checked(String path, SyncItem? item) async {
    final checkedTime = item?.fileTime;
    final checkedSize = item?.fileSize;
    final checkedHash = item?.fileHash;
    if (checkedTime != null && checkedSize != null && checkedHash != null) {
      final check = await files.check(path);
      if (check is FileChecked &&
          check.size == checkedSize &&
          check.fileTime == checkedTime) {
        return LocalRead(
          md5: checkedHash,
          size: checkedSize,
          fileTime: checkedTime,
        );
      }
    }
    return null;
  }

  /// The file at [path] as read now: the item's recorded hash while its
  /// file check still matches, else a fresh hash. Null when the file can't
  /// be hashed (or went since the scan).
  Future<LocalRead?> _hash(String path, SyncItem? item) async {
    final checked = await _checked(path, item);
    if (checked != null) return checked;
    // Taken before the read: a write made during it lands after this.
    final hashedAt = planner._clock().millisecondsSinceEpoch;
    return switch (await files.md5(path)) {
      FileHashed(:final md5, :final size, :final fileTime) => LocalRead(
        md5: md5,
        size: size,
        fileTime: fileTime,
        hashedAt: hashedAt,
      ),
      FileHashAbsent() || FileHashUnreadable() => null,
    };
  }

  /// The server's side of [work]'s save, from [pick] in [pairing] of
  /// [listed].
  Future<void> _readServer(
    _Work work,
    ServerPick pick,
    _Listed listed,
    GamePairing<String> pairing,
  ) async {
    final identity = work.pair.identity;
    work
      ..listedRow = null
      ..fetched = null;
    if (identity is SharedCardIdentity && listed.cardsFailed) {
      work
        ..listedInFull = false
        ..server = const ServerUnknown()
        ..notes.add(SaveNote.cardListingFailed);
      return;
    }
    work.listedInFull = _listedInFull(work.pair, listed, pairing);
    switch (pick) {
      case ServerListed(:final row):
        work.listedRow = row;
        final local = work.pair.local;
        final comparable =
            row.hash != null &&
            await places.hashIsMd5(
              row,
              // Only a file that was read: one that can't be told is no
              // file to compare.
              local is LocalActive<String> && work.here is LocalPresent
                  ? local.file
                  : null,
            );
        work.server = ServerRow(
          id: row.id,
          hash: row.hash,
          hashComparable: comparable,
          revision: row.revision,
          serverTime: pick.serverTimeMs,
          size: row.size,
        );
      case ServerNoRow(:final complete):
        if (complete) {
          work.server = const ServerAbsent();
        } else {
          work
            ..server = const ServerUnknown()
            ..notes.add(SaveNote.serverListingIncomplete);
        }
      case ServerUnsettled(:final reason):
        work
          ..server = const ServerUnknown()
          ..notes.add(switch (reason) {
            ServerUnsettledReason.recordedRowElsewhere =>
              SaveNote.serverRowElsewhere,
            ServerUnsettledReason.recordedRowNotListed =>
              SaveNote.serverRowNotListed,
          });
    }
  }

  /// Whether every listing [pair]'s rows come from holds its kind in full,
  /// and the pairing left no row of that kind out.
  bool _listedInFull(
    SavePair<String> pair,
    _Listed listed,
    GamePairing<String> pairing,
  ) {
    final kind = pair.kind;
    final card = pair.identity is SharedCardIdentity;
    final whole = card
        ? listed.cards?.listing.isComplete(kind) ?? false
        : listed.game.every((l) => l.listing.isComplete(kind));
    if (!whole) return false;
    // The pairing drops an unsafe row of the cards' listing unreported.
    if (card &&
        listed.cards!.listing.saves.any(
          (row) => row.kind == kind && !_safeRow(row),
        )) {
      return false;
    }
    for (final left in pairing.leftAlone) {
      final row = left.row;
      if (row == null) continue;
      final identity = left.identity;
      final dropped = switch (left.reason) {
        LeftAloneReason.unsafeName => {row.kind},
        LeftAloneReason.kindMismatch => {
          row.kind,
          if (identity != null) remoteKindOf(identity),
        },
        _ => const <RemoteSaveKind>{},
      };
      if (dropped.contains(kind)) return false;
    }
    return true;
  }

  /// Whether [row]'s name and paths are safe file names, as the pairing
  /// requires of a row it pairs.
  bool _safeRow(RemoteSave row) {
    bool safePath(String path) =>
        path.split(RegExp(r'[/\\]')).every(isSafeFileName);
    final hint = row.pathHint;
    return isSafeFileName(row.name) &&
        safePath(places.rowFile(row).relativePath) &&
        (hint == null || safePath(hint));
  }

  /// The states in which a file here holds, or may hold, what no server does.
  static const _waiting = {
    SyncRecordState.conflictWaiting,
    SyncRecordState.uploadWaiting,
    SyncRecordState.downloadAgain,
    SyncRecordState.deletedOnServer,
  };

  void _gatherFacts(_Work work) {
    final remote = work.record.remote;
    var record = remote == null ? null : recordFactsOf(remote);
    var elsewhere = inSyncElsewhereOf(work.record.others);
    final server = work.server;
    final namesRow =
        server is ServerRow &&
        (remote?.serverId == null || server.id == remote!.serverId);
    if (record != null && work.record.ofAnother && !namesRow) {
      // Another save's record, which knows nothing of this one's server side
      // ([GamePassPlanner]).
      final here = work.here;
      if (here is! LocalPresent) {
        record = null;
      } else if (server is ServerRow && !record.state.isGoneHere) {
        final unsynced =
            record.baseHash?.toLowerCase() != here.hash.toLowerCase() ||
            _waiting.contains(record.state);
        // It names a row, so it synced, whether or not it kept its base.
        elsewhere = elsewhere || unsynced;
        record = SyncRecordFacts(
          baseHash: unsynced ? null : record.baseHash,
          scoped: record.scoped,
          everSynced: !unsynced,
          state: record.state,
        );
      }
    }
    work.facts = SaveFacts(
      kind: work.kind,
      here: work.here,
      server: server,
      record: record,
      inSyncElsewhere: elsewhere,
      launchDownload: work.launchDownload,
    );
  }

  SyncDecision _decide(_Work work, {PlayerChoice choice = PlayerChoice.none}) =>
      decideSync(
        work.facts!,
        moment,
        launchSynced: launchSynced.contains(work.pair.identity),
        choice: choice,
      );

  /// Whether [work]'s decision says to fetch, with no choice or, with
  /// [choices], under either choice of the dialog.
  bool _asksFetch(_Work work, {required bool choices}) {
    final decided = work.decision;
    if (decided == null) return false;
    if (decided.action == SyncAction.fetch) return true;
    return choices &&
        [PlayerChoice.thisDevice, PlayerChoice.server].any(
          (choice) => _decide(work, choice: choice).action == SyncAction.fetch,
        );
  }

  /// Fetches each save whose decision says so ([_asksFetch]) and was not
  /// fetched yet, and decides it again.
  Future<void> _fetchWhereAsked(
    List<_Work> works, {
    required bool choices,
  }) async {
    final refused = <_Work>[];
    var outOfTime = false;
    for (final work in works) {
      if (work.fetchTried || !_asksFetch(work, choices: choices)) continue;
      if (outOfTime || expired) {
        outOfTime = true;
        work.didNotSync(SaveNote.deadlinePassed);
        continue;
      }
      if (await _fetch(work, choices: choices) == _Fetched.stale) {
        refused.add(work);
      }
    }
    if (refused.isEmpty) return;

    // Listed again, once for the game, and each refused save decided on
    // that listing.
    final (listed, failure) = outOfTime
        ? (null, GamePassFailure.deadlinePassed)
        : await _list();
    if (listed == null) {
      for (final work in refused) {
        work.didNotSync(
          failure == GamePassFailure.deadlinePassed
              ? SaveNote.deadlinePassed
              : SaveNote.fetchRefused,
        );
      }
      return;
    }
    final again = _pair(listed, withRecords: true);
    for (final work in refused) {
      final pick =
          again[work.pair.identity]?.server ??
          const ServerNoRow(complete: false);
      await _readServer(work, pick, listed, again);
      _gatherFacts(work);
      work.decision = _decide(work);
      if (!_asksFetch(work, choices: choices)) continue;
      if (expired) {
        work.didNotSync(SaveNote.deadlinePassed);
        continue;
      }
      if (await _fetch(work, choices: choices) == _Fetched.stale) {
        work.didNotSync(SaveNote.fetchRefused);
      }
    }
  }

  /// Fetches [work]'s listed row, and decides the save again on the bytes.
  Future<_Fetched> _fetch(_Work work, {required bool choices}) async {
    work.fetchTried = true;
    final row = work.listedRow;
    if (row == null) {
      work.didNotSync(SaveNote.fetchUnresolved);
      return _Fetched.failed;
    }
    if (row.size > planner.maxFetchBytes) {
      work.didNotSync(SaveNote.fetchTooLarge);
      return _Fetched.failed;
    }
    if (folder != null) {
      if (_folderFetches >= planner.maxFolderFetches ||
          _folderFetchedBytes + row.size > planner.maxFolderFetchBytes) {
        work.didNotSync(SaveNote.fetchCapped);
        return _Fetched.failed;
      }
      _folderFetches++;
    }
    final RemoteFetch fetched;
    try {
      fetched = await transport.fetch(row);
    } on SaveTransportFailure catch (failure) {
      if (failure.reason == SaveTransportFailureReason.stale) {
        return _Fetched.stale;
      }
      work.didNotSync(SaveNote.fetchFailed);
      return _Fetched.failed;
    }
    if (fetched.bytes.length > planner.maxFetchBytes) {
      work.didNotSync(SaveNote.fetchTooLarge);
      return _Fetched.failed;
    }
    if (folder != null) {
      // Let go at once when it would go past what one folder's plan holds.
      if (_folderFetchedBytes + fetched.bytes.length >
          planner.maxFolderFetchBytes) {
        work.didNotSync(SaveNote.fetchCapped);
        return _Fetched.failed;
      }
      _folderFetchedBytes += fetched.bytes.length;
    }
    final save = fetched.save;
    final RowCore core;
    if (work.kind == SyncFileKind.state) {
      final token = RetroArchStateSignature.token(fetched.bytes);
      core = token == null ? const RowCoreUnreadable() : RowCoreKnown(token);
    } else {
      core = const RowCoreNotRead();
    }
    work
      ..fetched = fetched
      ..server = ServerRow(
        id: save.id,
        hash: crypto.md5.convert(fetched.bytes).toString(),
        hashComparable: true,
        revision: save.revision,
        serverTime: save.serverTime?.millisecondsSinceEpoch,
        size: save.size,
        core: core,
      );
    _gatherFacts(work);
    work.decision = _decide(work);
    if (_asksFetch(work, choices: choices)) {
      // The bytes didn't tell the case either: never fetched twice.
      work.didNotSync(SaveNote.fetchUnresolved);
      return _Fetched.failed;
    }
    return _Fetched.done;
  }
}

enum _Fetched { done, stale, failed }

final class _Scanned {
  const _Scanned(
    this.candidates,
    this.links, {
    required this.complete,
    this.otherItems = const {},
  });

  final List<LocalSaveCandidate<String>> candidates;

  /// The candidates that are links.
  final Set<String> links;

  /// By a candidate's path: the items at the file's other paths.
  final Map<String, List<SyncItem>> otherItems;
  final bool complete;
}

final class _Listed {
  const _Listed(this.game, {this.cards, this.cardsFailed = false});

  final List<PairingListing> game;
  final PairingListing? cards;
  final bool cardsFailed;
}

/// An item under the game's folders, and what its save is recorded to be.
typedef _AtPath = ({SyncItem item, SaveIdentity? identity});

/// What the record holds of a save, or why it can't be told.
final class _Record {
  _Record({
    this.item,
    this.remote,
    this.others = const [],
    this.note,
    this.moved = false,
    this.ofAnother = false,
    this.atNewPath = false,
  });

  final SyncItem? item;
  final SyncRemote? remote;
  final List<SyncRemote> others;

  /// The record of [item], whose file moved to the save's file here.
  final bool moved;

  /// Whether [item] is recorded as another save, so what [remote] says of the
  /// server is that one's.
  final bool ofAnother;

  /// Whether an item is where a download would go, whoever's its remotes.
  final bool atNewPath;

  /// [SavePlan.goneRecords].
  List<ItemRemote> goneRecords = const [];

  /// The records whose file can't be told ([SavePlan.placeUnseen]).
  List<ItemRemote> untold = const [];

  /// [SavePlan.unseenRecords].
  List<ItemRemote> get unseenRecords => [
    for (final record in untold)
      if (_GamePass._marksUnseen(record.remote)) record,
  ];

  /// Set when which record is the save's can't be told.
  final SaveNote? note;
}

/// A save while it is planned.
final class _Work {
  _Work(this.pair, this.record)
    : kind = pair.kind == RemoteSaveKind.state
          ? SyncFileKind.state
          : SyncFileKind.save;

  final SavePair<String> pair;
  final _Record record;
  final SyncFileKind kind;

  String? localPath;
  LocalRead? read;
  LocalSide here = const LocalUnknown();
  ServerSide server = const ServerUnknown();
  RemoteSave? listedRow;
  RemoteFetch? fetched;
  LaunchDownloadFacts? launchDownload;
  bool listedInFull = false;
  SaveFacts? facts;
  SyncDecision? decision;
  Map<PlayerChoice, SyncDecision> byChoice = const {};
  String? downloadPath;
  bool moveItem = false;
  bool fetchTried = false;
  final List<SaveNote> notes = [];

  /// Nothing moves at this launch: the decision becomes to do nothing,
  /// the record's state kept as it is, no bell. A synced save whose file
  /// is gone here isn't downloaded either, so its record says so: case 10,
  /// or one whose decision already said so.
  void holdBack() {
    final decided = decision;
    byChoice = const {};
    if (decided == null) return;
    final recorded = facts?.record?.state;
    // A file here is gone here only where the record says so already, and
    // that state is kept.
    final gone =
        decided.syncCase == SyncCase.deletedHere ||
        (decided.action == SyncAction.none &&
            (decided.state?.isGoneHere ?? false));
    decision = SyncDecision(
      syncCase: decided.syncCase,
      action: SyncAction.none,
      state: gone ? SyncRecordState.goneHereAfter(recorded) : recorded,
      status: decided.status,
    );
    notes.add(SaveNote.heldBack);
  }

  void unknownHere(SaveNote note) {
    here = const LocalUnknown();
    notes.add(note);
  }

  void didNotSync(SaveNote note) {
    decision = null;
    byChoice = const {};
    notes.add(note);
  }

  SavePlan freeze() {
    final decided = decision;
    final local = here;
    final row = fetched?.save ?? listedRow;
    final seen =
        decided?.action == SyncAction.recordSeen &&
            local is LocalPresent &&
            local.core != null &&
            row != null
        // The hash as the server gives it, never the fetched bytes' MD5.
        ? SeenVersion(
            serverId: row.id,
            hash: row.hash,
            serverTime: row.serverTime?.millisecondsSinceEpoch,
            serverSize: row.size,
            localCore: local.core!,
          )
        : null;
    return SavePlan(
      identity: pair.identity,
      kind: kind,
      localPath: localPath,
      localRead: read,
      item: record.item,
      remote: record.remote,
      listedRow: listedRow,
      fetched: fetched,
      facts: facts,
      decision: decided,
      byChoice: Map.unmodifiable(byChoice),
      seen: seen,
      listedInFull: listedInFull,
      notes: List.unmodifiable(notes),
      downloadPath: downloadPath,
      moveItem: moveItem,
      goneRecords: record.goneRecords,
      unseenRecords: record.unseenRecords,
      placeUnseen: record.untold.isNotEmpty,
    );
  }
}

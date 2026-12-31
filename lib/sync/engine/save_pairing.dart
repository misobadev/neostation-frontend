/// Pairs one game's save files on this device with the rows servers list,
/// by the save identity rule (`save_identity.dart`). Pure rules: no files,
/// database or network. Nothing calls them yet.
///
/// [pairGameSaves] answers, for each identity of the game and each memory
/// card of its system, which local file is the save ([LocalPick]) and which
/// row is the server's copy ([ServerPick]). Everything it can't pair is
/// listed in [GamePairing.leftAlone], with a reason. [pairFolderFiles] does
/// the same for one standalone emulator's save folder, whose files are no
/// game's.
///
/// **Turning a pair into the conflict table's facts:**
///
/// * [LocalActive]: the file is present; the caller hashes it.
/// * [LocalNone] is absent when [LocalNone.complete] (the local scan was
///   complete), else unknown; a game's pass asks the save's own places
///   instead (`GamePassPlanner`).
/// * [LocalUnsettled]: unknown.
/// * [ServerListed]: a server row, with [ServerListed.row]'s facts and its
///   time in whole milliseconds ([ServerListed.serverTimeMs]). Whether its
///   hash can be compared is the caller's to say.
/// * [ServerNoRow] is absent when [ServerNoRow.complete], else unknown.
/// * [ServerUnsettled]: unknown.
///
/// **Names pair whatever their letter case,** as the identity rule folds it:
/// `GAME.SRM` on a server is the save of `game.srm` here. So a row's
/// spelling must never become a path: a download goes to the active local
/// file, or to the path this device would give the save.
///
/// A game reference ([RemoteSave.game]) is passed through untouched: a
/// paired row is the very [RemoteSave] the listing gave.
///
/// Known limits:
///
/// * A Switch save on RomM has only a file name, with no title-id folder, so
///   it has no identity and never pairs.
/// * RomM 5.5's millisecond time tag isn't stripped from a row's name, so
///   such a row has no identity either. When it is the row this device
///   recorded, its save is unknown on the server, never absent. With no
///   record (a new device), the save reads as not on the server, so this
///   device would upload its own copy instead of taking the server's.
library;

import '../../utils/kept_save_copy.dart';
import '../../utils/safe_path.dart';
import 'save_identity.dart';
import 'save_transport.dart';
import 'system_aliases.dart';

/// Whether the emulator a game launches with reads a local file.
enum EmulatorReads {
  /// It reads this file.
  reads,

  /// It reads another file, not this one.
  doesNotRead,

  /// It can't be told.
  unknown,
}

/// A local file to pair: the file, a handle the caller gets back, and
/// whether the launch emulator reads it.
final class LocalSaveCandidate<H> {
  const LocalSaveCandidate(
    this.file,
    this.handle, {
    this.reads = EmulatorReads.unknown,
  });

  final SaveFile file;

  /// The caller's own reference to the file, passed back untouched.
  final H handle;

  final EmulatorReads reads;
}

/// One listing a server gave, and how to identify its rows.
final class PairingListing {
  const PairingListing(this.listing, {required this.rowFile});

  final RemoteListing listing;

  /// The file a row would be here, for [identifySave].
  ///
  /// * A RetroArch row: `saves/<path>` or `states/<path>` by the row's kind.
  ///   On RomM, which keeps no path, `<path>` is [RemoteSave.name]. On
  ///   NeoSync it is [RemoteSave.pathHint]: NeoSync stores a file's path
  ///   without its root, so the root comes from the kind.
  /// * A row of a standalone emulator's folder (a NeoSync custom folder):
  ///   the bare [RemoteSave.pathHint], with that emulator as
  ///   [SaveFile.folderEmulator].
  final SaveFile Function(RemoteSave row) rowFile;
}

/// What this device recorded of a save with this server, to break ties.
final class PairingRecord {
  const PairingRecord({this.serverId, this.baseHash});

  /// The server's id for the row last synced.
  final String? serverId;

  /// The MD5 of the file right after the last sync.
  final String? baseHash;
}

/// This device's side of a save.
sealed class LocalPick<H> {
  const LocalPick();
}

/// The file the launch emulator reads.
final class LocalActive<H> extends LocalPick<H> {
  const LocalActive(this.file);

  final LocalSaveCandidate<H> file;

  H get handle => file.handle;
}

/// No file of the save that the launch emulator reads. [complete] is
/// whether the local scan was complete, so that this says the file is not
/// on disk.
final class LocalNone<H> extends LocalPick<H> {
  const LocalNone({required this.complete});

  final bool complete;
}

/// Several files of the save and no single one the emulator reads, though it
/// may read one: which is the save can't be told, and all are left alone.
final class LocalUnsettled<H> extends LocalPick<H> {
  const LocalUnsettled(this.files);

  final List<LocalSaveCandidate<H>> files;
}

/// The server's side of a save.
sealed class ServerPick {
  const ServerPick();
}

/// The server's copy of the save ([row]), and its other rows of the same
/// identity, best first.
///
/// Of several rows, the server's copy is the newest by the server's own
/// time in whole milliseconds (a row with no time is the oldest). Of rows
/// of the same time, the row this device recorded wins, then the row whose
/// hash is the base hash (ignoring case), then the higher id (as numbers
/// when both are), as today's RomM sync picks. A record never outranks a
/// newer row, so devices that recorded different rows converge on the
/// newest.
final class ServerListed extends ServerPick {
  const ServerListed(this.row, this.others);

  final RemoteSave row;
  final List<RemoteSave> others;

  /// [row]'s server time in whole milliseconds since the epoch.
  int? get serverTimeMs => row.serverTime?.millisecondsSinceEpoch;
}

/// The listings have no row of the save. [complete] is whether that says it
/// is not on the server: the kind was listed in full by every listing the
/// save's rows come from, and the pairing left no row of that kind out for
/// its name or its kind (a row left out can't be told whose it is). A
/// memory card every game shares is complete only in a complete listing of
/// all saves, never in a game's own, and never for a card of another home
/// than [pairGameSaves]' `cardHome`.
final class ServerNoRow extends ServerPick {
  const ServerNoRow({required this.complete});

  final bool complete;
}

/// Whether the server holds the save can't be told, though [rows] may hold
/// some of it.
final class ServerUnsettled extends ServerPick {
  const ServerUnsettled(this.rows, this.reason);

  final List<RemoteSave> rows;
  final ServerUnsettledReason reason;
}

enum ServerUnsettledReason {
  /// The row this device recorded is still listed, but isn't one of the
  /// save's rows now (it has no identity, or another one). It must not be
  /// read as deleted on the server.
  recordedRowElsewhere,

  /// The row this device recorded isn't listed, and the kind isn't listed
  /// in full: it may still be there, and newer than the rows listed.
  recordedRowNotListed,
}

/// Why a row or a file was left alone.
enum LeftAloneReason {
  /// It is no save: no game of the library is named so, or two are equally.
  noIdentity,

  /// It is the save of another game of the system.
  anotherGame,

  /// It is a standalone emulator's folder file, no game's.
  folderFile,

  /// The row's kind is not the kind its path gives.
  kindMismatch,

  /// The row's name, or a part of its path, is not one safe file name.
  unsafeName,

  /// It is a kept copy of a save.
  keptCopy,

  /// One of several local files of one save, none of them the single one
  /// the emulator reads.
  severalLocalFiles,

  /// A local file the emulator doesn't read: marked so, or another file of
  /// its save is marked as read.
  notRead,

  /// In a folder's pairing ([pairFolderFiles]): a game's save or a shared
  /// memory card, which a game's pass syncs.
  gameFile,

  /// In a folder's pairing ([pairFolderFiles]): a row filed at another place
  /// than the folder's, a legacy row whose prefix names another emulator, or
  /// a file of another emulator's folder.
  otherPlace,

  /// In a folder's pairing ([pairFolderFiles]): a legacy row (filed before
  /// rows named their emulator) with no file of its identity here. It is
  /// never downloaded, as today's folder sync never downloads one.
  legacyOnly,

  /// In a folder's pairing ([pairFolderFiles]): a file or row past the most
  /// files one pass pairs.
  tooMany,
}

/// A row or a local file [pairGameSaves] left alone, and why.
final class LeftAlone<H> {
  const LeftAlone.row(this.row, this.reason, {this.identity}) : local = null;

  const LeftAlone.local(this.local, this.reason, {this.identity}) : row = null;

  final RemoteSave? row;
  final LocalSaveCandidate<H>? local;
  final LeftAloneReason reason;

  /// The identity it has, when it has one.
  final SaveIdentity? identity;

  @override
  String toString() =>
      'LeftAlone(${reason.name}, ${row ?? local?.file.relativePath})';
}

/// One save of the game, or a memory card of its system, with both sides.
final class SavePair<H> {
  const SavePair(this.identity, this.local, this.server);

  final SaveIdentity identity;
  final LocalPick<H> local;
  final ServerPick server;

  RemoteSaveKind get kind => remoteKindOf(identity);

  @override
  String toString() => 'SavePair($identity, $local, $server)';
}

/// What [pairGameSaves] found.
final class GamePairing<H> {
  const GamePairing(this.pairs, this.leftAlone);

  /// One per identity, in the order first met: local files, then rows, then
  /// recorded identities.
  final List<SavePair<H>> pairs;

  final List<LeftAlone<H>> leftAlone;

  /// The pair of [identity], or null when there is none.
  SavePair<H>? operator [](SaveIdentity identity) {
    for (final pair in pairs) {
      if (pair.identity == identity) return pair;
    }
    return null;
  }
}

/// The kind of row a save of [identity] is: a game's state is a state;
/// everything else, memory cards and folder files included, a save.
RemoteSaveKind remoteKindOf(SaveIdentity identity) =>
    identity is GameSaveIdentity && identity.kind == SaveKind.state
    ? RemoteSaveKind.state
    : RemoteSaveKind.save;

/// Pairs [game]'s local files with the rows of [listings], and the memory
/// cards of its system with those of [cardListing] too.
///
/// * [system] is the game's system; [library] every library game of it and
///   of the systems that count as it ([canonicalSaveSystem]), so that the
///   longest name wins ([identifySave]).
/// * [localFiles] are this device's files; [localComplete] is whether the
///   scan that found them was complete.
/// * [listings] are the game's own listings. A memory card among them
///   pairs too, but only [cardListing], a listing of every save (RomM's
///   listing of all saves, NeoSync's shared scope), can say a card is not on
///   the server. Its rows that are not cards are other games' and other
///   systems', and are dropped without being reported. All listings of one
///   call come from one server and one account: ids are compared across
///   them.
/// * [cardHome], when given, is the home ([SharedCardIdentity.home]) of
///   every memory card the listings hold, whatever their rows' files say.
///   RomM keeps no home with a save, so its caller gives the home of the
///   emulator the game launches with: [retroArchCardHome] for any RetroArch
///   core (LRPS2 included), else that emulator's id or its card format
///   ([memoryCardFormatOf] is applied either way). A
///   local card of another home then has no row that can be its, so it is
///   never read as absent. NeoSync keeps a card's folder, so its caller
///   gives none.
/// * [recordOf] gives what this device recorded of a save, to break ties
///   and to tell a recorded row gone from one that moved. Where a save has
///   several local files, it gives the record of the active one.
/// * [recorded] lists identities this device holds a record of, so each
///   gets a pair even with no file or row. Those of another game are
///   skipped.
///
/// A row's identity comes from [PairingListing.rowFile] through
/// [identifySave]. A row is left alone when its name or a part of its path
/// is not a safe file name (the identity rule alone would name
/// `..\..\Game.srm` by its last part), when it is a kept copy, when it has
/// no identity, when it is another game's or a folder file, and when its
/// kind is not its identity's. A row left out for its name makes its kind
/// incomplete for the game and for cards; a row left out for its kind makes
/// both its own kind and its identity's incomplete (for a card, when it is
/// in [cardListing]). So no save reads as absent because of it: such a save
/// reads as unknown for as long as the row stays listed, and the row is
/// reported in [GamePairing.leftAlone]. Neither a kept
/// copy (no save) nor another game's row does; the transports leave kept
/// copies out at no cost to completeness either. A row listed twice (in two listings) counts once. Ids are
/// compared within their kind only: RomM numbers saves and states apart.
///
/// A local file is left alone when it is a kept copy, has no identity, or
/// is another game's or a folder file. Of a save's local files, the one
/// marked [EmulatorReads.reads] is the save; else a lone file not marked
/// [EmulatorReads.doesNotRead]; else none is ([LocalUnsettled] when there
/// are several and one may be read, else [LocalNone]).
///
/// The server's side of a save: [ServerUnsettled] when its recorded row is
/// listed but is not one of its rows now, or is not listed while its kind
/// is incomplete and other rows are; else [ServerListed] (see there for the
/// order of several rows); else [ServerNoRow].
GamePairing<H> pairGameSaves<H>({
  required String system,
  required Iterable<SaveGame> library,
  required GameKey game,
  required Iterable<LocalSaveCandidate<H>> localFiles,
  required bool localComplete,
  required Iterable<PairingListing> listings,
  PairingListing? cardListing,
  String? cardHome,
  PairingRecord? Function(SaveIdentity identity)? recordOf,
  Iterable<SaveIdentity> recorded = const [],
}) {
  final canonical = canonicalSaveSystem(system);
  if (game.system != canonical) {
    throw ArgumentError.value(game, 'game', 'not a game of $canonical');
  }
  final games = library.toList(growable: false);
  final gameListings = listings.toList(growable: false);
  final leftAlone = <LeftAlone<H>>[];
  final order = <SaveIdentity>{};
  final localsOf = <SaveIdentity, List<LocalSaveCandidate<H>>>{};
  final rowsOf = <SaveIdentity, List<RemoteSave>>{};
  final listed = <(RemoteSaveKind, String)>{};
  // Kinds of which the pairing left a row out, for the game and for cards.
  final droppedForGame = <RemoteSaveKind>{};
  final droppedForCards = <RemoteSaveKind>{};
  // A standalone emulator's id or its card format alike.
  final home = cardHome == null ? null : memoryCardFormatOf(cardHome);

  LeftAloneReason? notThisGames(SaveIdentity? identity) => switch (identity) {
    null => LeftAloneReason.noIdentity,
    FolderFileIdentity() => LeftAloneReason.folderFile,
    GameSaveIdentity(game: final key) =>
      key == game ? null : LeftAloneReason.anotherGame,
    SharedCardIdentity(system: final cardSystem) =>
      cardSystem == canonical ? null : LeftAloneReason.noIdentity,
  };

  for (final local in localFiles) {
    if (isKeptCopyPath(_slashes(local.file.relativePath))) {
      leftAlone.add(LeftAlone.local(local, LeftAloneReason.keptCopy));
      continue;
    }
    final identity = identifySave(local.file, system: canonical, games: games);
    final reason = notThisGames(identity);
    if (reason != null) {
      leftAlone.add(LeftAlone.local(local, reason, identity: identity));
      continue;
    }
    order.add(identity!);
    (localsOf[identity] ??= []).add(local);
  }

  void take(PairingListing source, {required bool cardsOnly}) {
    for (final row in source.listing.saves) {
      if (!listed.add((row.kind, row.id))) continue;
      final dropped = cardsOnly ? droppedForCards : droppedForGame;
      final file = source.rowFile(row);
      if (!_safeRow(row, file)) {
        dropped.add(row.kind);
        if (!cardsOnly) {
          // Whose it is can't be told: it may be a card filed under the
          // game, so it costs the cards too.
          droppedForCards.add(row.kind);
          leftAlone.add(LeftAlone.row(row, LeftAloneReason.unsafeName));
        }
        continue;
      }
      if (isKeptCopyPath(row.name) ||
          isKeptCopyPath(_slashes(file.relativePath))) {
        if (!cardsOnly) {
          leftAlone.add(LeftAlone.row(row, LeftAloneReason.keptCopy));
        }
        continue;
      }
      var identity = identifySave(file, system: canonical, games: games);
      if (identity is SharedCardIdentity && home != null) {
        identity = SharedCardIdentity(identity.system, home, identity.cardName);
      }
      if (cardsOnly && identity is! SharedCardIdentity) continue;
      final reason =
          notThisGames(identity) ??
          (remoteKindOf(identity!) == row.kind
              ? null
              : LeftAloneReason.kindMismatch);
      if (reason != null) {
        // A card's absence is told by the listing of all saves alone.
        if (reason == LeftAloneReason.kindMismatch &&
            (cardsOnly || identity is GameSaveIdentity)) {
          dropped
            ..add(row.kind)
            ..add(remoteKindOf(identity!));
        }
        leftAlone.add(LeftAlone.row(row, reason, identity: identity));
        continue;
      }
      order.add(identity!);
      (rowsOf[identity] ??= []).add(row);
    }
  }

  for (final source in gameListings) {
    take(source, cardsOnly: false);
  }
  if (cardListing != null) take(cardListing, cardsOnly: true);

  for (final identity in recorded) {
    if (notThisGames(identity) == null) order.add(identity);
  }

  final pairs = <SavePair<H>>[];
  for (final identity in order) {
    final kind = remoteKindOf(identity);
    final complete = identity is SharedCardIdentity
        ? (home == null || identity.home == home) &&
              !droppedForCards.contains(kind) &&
              (cardListing?.listing.isComplete(kind) ?? false)
        : !droppedForGame.contains(kind) &&
              gameListings.isNotEmpty &&
              gameListings.every((l) => l.listing.isComplete(kind));
    pairs.add(
      SavePair(
        identity,
        _pickLocal(
          identity,
          localsOf[identity] ?? const [],
          localComplete,
          leftAlone,
        ),
        _pickServer(
          kind,
          rowsOf[identity] ?? const [],
          complete: complete,
          listed: listed,
          record: recordOf?.call(identity),
        ),
      ),
    );
  }
  return GamePairing(pairs, leftAlone);
}

/// The most parts a folder file's path may have: 16.
const int maxFolderPathParts = 16;

/// The longest a folder file's path inside its folder may be: 512
/// characters.
const int maxFolderPathLength = 512;

/// Whether [relative], a folder file's path inside its folder as a server
/// gives it, is within bounds: at most [maxFolderPathParts] parts and
/// [maxFolderPathLength] characters, every part (split at `/` and `\`) one
/// safe file name ([isSafeFileName]), and no control character (`U+0000` to
/// `U+001F`) anywhere.
bool isBoundedFolderPath(String relative) {
  if (relative.length > maxFolderPathLength) return false;
  if (relative.codeUnits.any((unit) => unit < 0x20)) return false;
  final parts = relative.split(RegExp(r'[/\\]'));
  return parts.length <= maxFolderPathParts && parts.every(isSafeFileName);
}

/// The emulator a row's `v2/custom/<emulator>/` prefix names (as some
/// older NeoSync rows kept), or null when its path has none.
String? legacyPrefixEmulator(RemoteSave row) =>
    _legacyPrefix.firstMatch(row.pathHint ?? '')?.group(1);

final RegExp _legacyPrefix = RegExp(r'^v2/custom/([^/]+)/.');

/// Pairs the files of one standalone emulator's save folder with the rows
/// the server files that folder's files under, by [FolderFileIdentity]: the
/// emulator and the file's path inside the folder, both in lower case.
///
/// * [system] is the folder's system and [emulator] its emulator, as the
///   identity rule takes them ([SaveFile.folderEmulator]); [library] every
///   library game of the system and of those that count as it, so that a
///   game's file is told apart ([identifySave]).
/// * [localFiles] are the folder's files, each a [SaveFile] of its path
///   inside the folder with [emulator] as its folder emulator. The handle is
///   the path as found on disk: a pair's local spelling is always the
///   disk's, never the identity's, which is in lower case.
///   [localComplete] is whether the scan that found them was complete.
/// * [listing] is the folder's own place. [legacyListing], where the
///   server has one, is the place its files were filed at before rows named
///   their emulator (NeoSync's custom rows with no emulator).
///   [PairingListing.rowFile] gives a row's path inside the folder, any
///   older prefix the server kept already taken off. Both listings come from
///   one server and one account: ids are compared across them.
/// * [places] are where those listings' rows are filed. A row filed
///   elsewhere is no file of the folder's: it is left alone
///   ([LeftAloneReason.otherPlace]) at no cost to completeness. A row that
///   names no place is taken as its listing's.
/// * [recordOf] and [recorded] as for [pairGameSaves]: [recorded] lists the
///   identities of the folder's records, each paired even with no file or
///   row. An identity of another emulator's folder, or a game's, is
///   skipped.
/// * [maxPairs], when given, is the most files the pairing pairs: those
///   first by their path in the folder (in lower case, as the identity
///   keeps it), so each pass pairs the same ones. Every file and row of
///   another identity is left alone ([LeftAloneReason.tooMany]). The cut is
///   made by whole identities, so each file paired has all its facts, and
///   is synced as usual.
///
/// **Only folder files pair.** A file or row the library resolves to a
/// game's save ([GameSaveIdentity]) or to a shared memory card
/// ([SharedCardIdentity]) is left alone ([LeftAloneReason.gameFile]): a
/// game's pass owns it, and the folder's pass never writes it. A game's
/// pass syncs only the folders of its own layout, so such a file is synced
/// by the engine only where a game's layout takes in this folder; wiring the
/// engine (phase D) has to give it one, or the file is synced by neither.
///
/// **Legacy rows only meet files that are here,** as today's folder sync
/// treats them (it compares them with the files it uploads, and never
/// downloads one). Of [legacyListing], a row whose identity has no file
/// here is left alone ([LeftAloneReason.legacyOnly]), and so is a row whose
/// `v2/custom/<emulator>/` prefix names another emulator than [emulator]
/// ([LeftAloneReason.otherPlace]), both at no cost to completeness.
///
/// **A file here whose path is out of bounds** ([isBoundedFolderPath]: too
/// many parts, too long, a control character) is left alone
/// ([LeftAloneReason.unsafeName]) and never uploaded: every other device
/// would refuse its row, and read the folder's listing as incomplete.
///
/// The rest is as [pairGameSaves] does it: a row left out for its name (one
/// that is not a safe file name, a part of its path that isn't, or a path
/// out of bounds: [isBoundedFolderPath]) or its kind makes the kind
/// incomplete, so no file reads as absent because of it; a kept copy is
/// left out at no cost; a row listed twice counts once; of several rows of
/// one identity, the newest by the server's time, then by id
/// ([ServerListed]); a lone local file is the file, and two local files of
/// one identity (named alike but for their letter case) are left alone
/// ([LocalUnsettled]). The kind is complete only when every listing holds
/// it in full.
GamePairing<H> pairFolderFiles<H>({
  required String system,
  required String emulator,
  required Iterable<SaveGame> library,
  required Iterable<LocalSaveCandidate<H>> localFiles,
  required bool localComplete,
  required PairingListing listing,
  PairingListing? legacyListing,
  required Set<RemoteGameRef> places,
  PairingRecord? Function(SaveIdentity identity)? recordOf,
  Iterable<SaveIdentity> recorded = const [],
  int? maxPairs,
}) {
  final canonical = canonicalSaveSystem(system);
  final folder = emulator.toLowerCase();
  final games = library.toList(growable: false);
  final folderListings = [listing, ?legacyListing];
  final leftAlone = <LeftAlone<H>>[];
  final order = <SaveIdentity>{};
  final localsOf = <SaveIdentity, List<LocalSaveCandidate<H>>>{};
  final rowsOf = <SaveIdentity, List<RemoteSave>>{};
  final listed = <(RemoteSaveKind, String)>{};
  // Kinds of which the pairing left a row out.
  final dropped = <RemoteSaveKind>{};

  LeftAloneReason? notThisFolders(SaveIdentity? identity) => switch (identity) {
    null => LeftAloneReason.noIdentity,
    FolderFileIdentity(emulator: final other) =>
      other == folder ? null : LeftAloneReason.otherPlace,
    GameSaveIdentity() || SharedCardIdentity() => LeftAloneReason.gameFile,
  };

  for (final local in localFiles) {
    if (isKeptCopyPath(_slashes(local.file.relativePath))) {
      leftAlone.add(LeftAlone.local(local, LeftAloneReason.keptCopy));
      continue;
    }
    if (!isBoundedFolderPath(local.file.relativePath)) {
      leftAlone.add(LeftAlone.local(local, LeftAloneReason.unsafeName));
      continue;
    }
    final identity = identifySave(local.file, system: canonical, games: games);
    final reason = notThisFolders(identity);
    if (reason != null) {
      leftAlone.add(LeftAlone.local(local, reason, identity: identity));
      continue;
    }
    order.add(identity!);
    (localsOf[identity] ??= []).add(local);
  }

  for (final source in folderListings) {
    final legacy = identical(source, legacyListing);
    for (final row in source.listing.saves) {
      if (!listed.add((row.kind, row.id))) continue;
      final place = row.game;
      if (place != null && !places.contains(place)) {
        leftAlone.add(LeftAlone.row(row, LeftAloneReason.otherPlace));
        continue;
      }
      final file = source.rowFile(row);
      if (!_safeRow(row, file) ||
          !isBoundedFolderPath(file.relativePath) ||
          !isBoundedFolderPath(row.name)) {
        dropped.add(row.kind);
        leftAlone.add(LeftAlone.row(row, LeftAloneReason.unsafeName));
        continue;
      }
      if (isKeptCopyPath(row.name) ||
          isKeptCopyPath(_slashes(file.relativePath))) {
        leftAlone.add(LeftAlone.row(row, LeftAloneReason.keptCopy));
        continue;
      }
      if (legacy) {
        final named = legacyPrefixEmulator(row);
        if (named != null && named.toLowerCase() != folder) {
          leftAlone.add(LeftAlone.row(row, LeftAloneReason.otherPlace));
          continue;
        }
      }
      final identity = identifySave(file, system: canonical, games: games);
      final reason =
          notThisFolders(identity) ??
          (remoteKindOf(identity!) == row.kind
              ? null
              : LeftAloneReason.kindMismatch);
      if (reason != null) {
        if (reason == LeftAloneReason.kindMismatch) {
          dropped
            ..add(row.kind)
            ..add(remoteKindOf(identity!));
        }
        leftAlone.add(LeftAlone.row(row, reason, identity: identity));
        continue;
      }
      if (legacy && localsOf[identity] == null) {
        leftAlone.add(
          LeftAlone.row(row, LeftAloneReason.legacyOnly, identity: identity),
        );
        continue;
      }
      order.add(identity!);
      (rowsOf[identity] ??= []).add(row);
    }
  }

  for (final identity in recorded) {
    if (notThisFolders(identity) == null) order.add(identity);
  }

  // Past the cap, whole identities are left alone: the same ones each pass,
  // by their path in the folder.
  var kept = order;
  if (maxPairs != null && order.length > maxPairs) {
    final byPath = order.toList()
      ..sort((a, b) => _folderPath(a).compareTo(_folderPath(b)));
    final keep = byPath.take(maxPairs).toSet();
    kept = {
      for (final identity in order)
        if (keep.contains(identity)) identity,
    };
    for (final identity in byPath.skip(maxPairs)) {
      for (final local in localsOf[identity] ?? const []) {
        leftAlone.add(
          LeftAlone.local(local, LeftAloneReason.tooMany, identity: identity),
        );
      }
      for (final row in rowsOf[identity] ?? const <RemoteSave>[]) {
        leftAlone.add(
          LeftAlone.row(row, LeftAloneReason.tooMany, identity: identity),
        );
      }
    }
  }

  final pairs = <SavePair<H>>[];
  for (final identity in kept) {
    final kind = remoteKindOf(identity);
    final complete =
        !dropped.contains(kind) &&
        folderListings.every((l) => l.listing.isComplete(kind));
    pairs.add(
      SavePair(
        identity,
        _pickLocal(
          identity,
          localsOf[identity] ?? const [],
          localComplete,
          leftAlone,
        ),
        _pickServer(
          kind,
          rowsOf[identity] ?? const [],
          complete: complete,
          listed: listed,
          record: recordOf?.call(identity),
        ),
      ),
    );
  }
  return GamePairing(pairs, leftAlone);
}

/// A folder file's path in its folder, as its identity keeps it.
String _folderPath(SaveIdentity identity) =>
    identity is FolderFileIdentity ? identity.path : '';

LocalPick<H> _pickLocal<H>(
  SaveIdentity identity,
  List<LocalSaveCandidate<H>> files,
  bool complete,
  List<LeftAlone<H>> leftAlone,
) {
  if (files.isEmpty) return LocalNone(complete: complete);
  final reading = [
    for (final file in files)
      if (file.reads == EmulatorReads.reads) file,
  ];
  final LocalSaveCandidate<H>? active = reading.length == 1
      ? reading.single
      : files.length == 1 && files.single.reads != EmulatorReads.doesNotRead
      ? files.single
      : null;
  if (active != null) {
    for (final file in files) {
      if (!identical(file, active)) {
        leftAlone.add(
          LeftAlone.local(file, LeftAloneReason.notRead, identity: identity),
        );
      }
    }
    return LocalActive(active);
  }
  if (files.length == 1) {
    leftAlone.add(
      LeftAlone.local(
        files.single,
        LeftAloneReason.notRead,
        identity: identity,
      ),
    );
    return LocalNone(complete: complete);
  }
  for (final file in files) {
    leftAlone.add(
      LeftAlone.local(
        file,
        LeftAloneReason.severalLocalFiles,
        identity: identity,
      ),
    );
  }
  // None the emulator reads, however many: the save has no file here.
  if (files.every((file) => file.reads == EmulatorReads.doesNotRead)) {
    return LocalNone(complete: complete);
  }
  return LocalUnsettled(List.unmodifiable(files));
}

ServerPick _pickServer(
  RemoteSaveKind kind,
  List<RemoteSave> rows, {
  required bool complete,
  required Set<(RemoteSaveKind, String)> listed,
  required PairingRecord? record,
}) {
  final recordedId = record?.serverId;
  if (recordedId != null && !rows.any((row) => row.id == recordedId)) {
    if (listed.contains((kind, recordedId))) {
      return ServerUnsettled(
        List.unmodifiable(rows),
        ServerUnsettledReason.recordedRowElsewhere,
      );
    }
    if (!complete && rows.isNotEmpty) {
      return ServerUnsettled(
        List.unmodifiable(rows),
        ServerUnsettledReason.recordedRowNotListed,
      );
    }
  }
  if (rows.isEmpty) return ServerNoRow(complete: complete);
  final ranked = [...rows]..sort((a, b) => _rank(b, a, record));
  return ServerListed(ranked.first, List.unmodifiable(ranked.skip(1)));
}

/// Above zero when [a] ranks above [b] as the server's copy.
int _rank(RemoteSave a, RemoteSave b, PairingRecord? record) {
  final byTime = _compareTimes(a.serverTime, b.serverTime);
  if (byTime != 0) return byTime;
  final recordedId = record?.serverId;
  if (recordedId != null && (a.id == recordedId) != (b.id == recordedId)) {
    return a.id == recordedId ? 1 : -1;
  }
  final baseHash = record?.baseHash?.toLowerCase();
  if (baseHash != null) {
    final aBase = a.hash?.toLowerCase() == baseHash;
    if (aBase != (b.hash?.toLowerCase() == baseHash)) return aBase ? 1 : -1;
  }
  final byId = _compareIds(a.id, b.id);
  return byId != 0 ? byId : a.id.compareTo(b.id);
}

/// Server times in whole milliseconds; a missing one is the oldest.
int _compareTimes(DateTime? a, DateTime? b) {
  if (a == null || b == null) return (a == null ? 0 : 1) - (b == null ? 0 : 1);
  return a.millisecondsSinceEpoch.compareTo(b.millisecondsSinceEpoch);
}

/// Ids in one order: numbers first, by value, then every other id, as a
/// string. So the order holds across a mix of both.
int _compareIds(String a, String b) {
  final x = int.tryParse(a);
  final y = int.tryParse(b);
  if (x != null && y != null) return x.compareTo(y);
  if (x != null) return -1;
  if (y != null) return 1;
  return a.compareTo(b);
}

/// Whether [row]'s name, every part of its path hint and every part of
/// [file]'s path are safe file names.
bool _safeRow(RemoteSave row, SaveFile file) =>
    isSafeFileName(row.name) &&
    _safePath(file.relativePath) &&
    (row.pathHint == null || _safePath(row.pathHint!));

bool _safePath(String path) =>
    path.split(RegExp(r'[/\\]')).every(isSafeFileName);

String _slashes(String path) => path.replaceAll('\\', '/');

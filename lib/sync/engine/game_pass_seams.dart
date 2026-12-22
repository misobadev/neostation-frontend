/// What the caller tells the plan of one game's pass about where the game's
/// saves are: on the server ([ServerPlaces]) and on this device
/// ([LocalLayout]), and which launch downloads still wait to be checked
/// ([LaunchDownloadLookup]). The engine decides nothing here: these are the
/// caller's facts.
///
/// A standalone emulator's save folder, whose files are no game's, has its
/// own: [FolderLayout] and [FolderPlaces], made from the folder and its
/// places, and the caller's word on whether the emulator may be open
/// ([EmulatorMayBeOpen]).
library;

import 'package:path/path.dart' as p;

import '../../utils/safe_path.dart';
import 'save_identity.dart';
import 'save_pairing.dart';
import 'save_path_key.dart';
import 'save_transport.dart';
import 'sync_decision.dart';

/// Where the memory cards a system's games share are listed in full.
sealed class CardPlace {
  const CardPlace();
}

/// Every save of the account ([SaveTransport.listAllSaves]): RomM files a
/// shared card under any game.
final class CardPlaceAllSaves extends CardPlace {
  const CardPlaceAllSaves();
}

/// One place of its own ([SaveTransport.listGame] of [place]): NeoSync's
/// shared scope.
final class CardPlaceListed extends CardPlace {
  const CardPlaceListed(this.place);

  /// Opaque to the engine: passed to the transport untouched.
  final RemoteGameRef place;
}

/// Where and how the run creates a new save on the server
/// ([ServerPlaces.createPlaceFor]): what the transport's `create` takes besides
/// the file.
final class CreatePlace {
  const CreatePlace(this.place, {this.pathHint, this.metadata});

  /// Opaque to the engine: passed to the transport untouched.
  final RemoteGameRef place;

  /// The path the server files the new row under, for a server that files
  /// rows by path (NeoSync); null for the file's own name. Built by the
  /// caller, never from a name a server sent.
  final String? pathHint;

  /// What the server records with a new save, when it records anything.
  final SaveCreateMetadata? metadata;
}

/// Where one game's saves are filed on one server, as the caller's provider
/// addresses them. The engine passes every [RemoteGameRef] to the transport
/// untouched and never looks inside one.
abstract interface class ServerPlaces {
  /// The places the game's saves and states are listed from, each in full.
  /// Empty when the game has no place on the server yet (not linked).
  List<RemoteGameRef> get gamePlaces;

  /// Where and how a new save of [identity], the file at [localPath], is
  /// created. Used only by the run.
  CreatePlace createPlaceFor(SaveIdentity identity, String localPath);

  /// Where the system's shared memory cards are listed in full; null when
  /// the system shares none, or the server has no such listing.
  CardPlace? get cardPlace;

  /// The home of every memory card these listings hold, for
  /// [pairGameSaves]' `cardHome`; null when the rows say it themselves.
  String? get cardHome;

  /// The file a row would be on this device ([PairingListing.rowFile]).
  SaveFile rowFile(RemoteSave row);

  /// Whether [row]'s hash is the MD5 of the file's bytes, so it can be
  /// compared with a hash taken here. Not so for RomM's hash of a zipped
  /// save, which the caller can tell from the row and from [local], the
  /// file here that pairs with it: given only when the plan read that file
  /// (null when there is none, or it couldn't be read). When unsure:
  /// false, and the row is fetched to compare at a launch.
  ///
  /// The caller reads [local] only through the plan's `LocalFileFacts`,
  /// never by opening its path itself: that is what refuses links, folders,
  /// pipes and volumes that aren't there.
  Future<bool> hashIsMd5(RemoteSave row, LocalSaveCandidate<String>? local);
}

/// One folder of this device where the game's saves are.
final class LayoutFolder {
  const LayoutFolder(this.path, {this.recursive = true});

  final String path;

  /// Whether its subfolders are scanned too.
  final bool recursive;
}

/// Where one game's saves are on this device, as the caller's emulator
/// keeps them.
abstract interface class LocalLayout {
  /// The folders to scan. Every file a scan finds is offered to
  /// [saveFileOf].
  List<LayoutFolder> get folders;

  /// The file at [path] as the identity rule sees it, or null when it is
  /// no save of the layout's (outside its roots, say).
  SaveFile? saveFileOf(String path);

  /// Whether the emulator the game launches with reads the file at [path].
  /// [EmulatorReads.unknown] when that can't be told.
  EmulatorReads readsOf(String path);

  /// Where a new save of [identity] goes on this device: a download of a
  /// save with no file here. Null when there is no such place. Written to
  /// only by the run, and only while nothing is at it.
  ///
  /// The plan also looks here for the record of a save gone from this device,
  /// so name the file as the emulator does, letter case included: a card's
  /// name comes in lower case, and a record spelt otherwise isn't surely the
  /// same file (`SyncRecordStore.findItem`).
  ///
  /// The identity's strings (a save's suffix, a card's name and home) may
  /// come from a server's row: build the path with `safeJoin`
  /// (`lib/utils/safe_path.dart`) and answer null when it refuses.
  String? newSavePath(SaveIdentity identity);
}

/// The launch download still waiting to be checked for the file at [path],
/// if any (today `OpenGameGuard`'s, kept in the app's preferences). The
/// plan reads it and never writes it.
typedef LaunchDownloadLookup = LaunchDownloadFacts? Function(String path);

/// Whether the emulator whose save folder a folder pass syncs may be open
/// now, as the caller tells it (on Android, a launch of that emulator's
/// package the open game guard still holds; on desktop, any game session).
/// Asked before the folder is planned and wherever its run checks the wait:
/// while it answers true, nothing of the folder is written. When it can't be
/// told, it answers true.
typedef EmulatorMayBeOpen = bool Function();

/// One standalone emulator's save folder on this device ([root]), as a
/// [LocalLayout]: every file under it, at any depth, is a file of the
/// folder, named by its path inside it with [emulator] as its folder
/// emulator ([SaveFile.folderEmulator]).
///
/// **A file new here goes where its row says.** A folder file's identity
/// keeps its path in lower case, so the place a download of a file with
/// none here goes comes from the row, never from the identity
/// ([downloadPathOf]); [newSavePath] has none.
final class FolderLayout implements LocalLayout {
  FolderLayout(String root, this.emulator, {p.Context? context})
    : _p = context ?? p.context,
      root = (context ?? p.context).normalize(root);

  /// The folder, as the caller gave it, normalised.
  final String root;

  /// The emulator, as the server names it (NeoSync's `emulator_id`).
  final String emulator;

  final p.Context _p;

  @override
  List<LayoutFolder> get folders => [LayoutFolder(root)];

  @override
  SaveFile? saveFileOf(String path) {
    final relative = relativeOf(path);
    return relative == null
        ? null
        : SaveFile(relative, folderEmulator: emulator);
  }

  /// No file of the folder is known to be read or not: a lone file of an
  /// identity is the file.
  @override
  EmulatorReads readsOf(String path) => EmulatorReads.unknown;

  /// None: see [downloadPathOf].
  @override
  String? newSavePath(SaveIdentity identity) => null;

  /// Whether [path] is inside the folder, by the paths' keys
  /// ([savePathKey]): a path spelt in another letter case on a system that
  /// ignores it still is. For paths from the record, whose spelling may not
  /// be the scan's.
  bool holds(String path) => _p.isWithin(savePathKey(root), savePathKey(path));

  /// [path]'s place inside the folder, with forward slashes, or null when
  /// it is not inside it.
  String? relativeOf(String path) => _p.isWithin(root, path)
      ? _p.relative(path, from: root).replaceAll('\\', '/')
      : null;

  /// Where [row] sits inside the folder, as the server says: its path hint
  /// (its name when it has none), with the `v2/custom/<emulator>/` prefix
  /// some older rows kept taken off, as today's folder sync reads it (which
  /// emulator such a prefix names is the pairing's to check:
  /// [pairFolderFiles]). From the server, so untrusted: only
  /// [downloadPathOf] makes a path of it.
  static String relativePathOf(RemoteSave row) {
    final hint = row.pathHint;
    final relative = hint == null || hint.isEmpty ? row.name : hint;
    final legacy = _legacyPrefix.firstMatch(relative);
    return legacy == null ? relative : legacy.group(1)!;
  }

  static final RegExp _legacyPrefix = RegExp(r'^v2/custom/[^/]+/(.+)$');

  /// Where a download of [row] goes when no file of its identity is here:
  /// its place inside the folder ([relativePathOf]) joined to [root] with
  /// `safeJoin`. Null, so nothing is written, when that path isn't surely
  /// inside the folder, or is out of bounds ([isBoundedFolderPath]): a part
  /// that is not one safe file name (empty, `.`, `..`, a drive), a control
  /// character, too many parts or too long; any `:` (a URI's scheme, a
  /// drive, a Windows stream); or an absolute path.
  String? downloadPathOf(RemoteSave row) {
    final relative = relativePathOf(row);
    if (!isBoundedFolderPath(relative) || relative.contains(':')) return null;
    final path = safeJoin(root, relative, context: _p);
    return path != null && _p.isWithin(root, path) ? path : null;
  }

  /// The game name today's folder upload sends with a new file at
  /// [localPath]: the file's name without its last extension, or
  /// `Shared Save` when that leaves nothing. NeoSync refuses an upload whose
  /// game name is empty.
  String gameNameOf(String localPath) {
    final name = _p.basename(localPath);
    final dot = name.lastIndexOf('.');
    final stem = dot < 0 ? name : name.substring(0, dot);
    return stem.isEmpty ? 'Shared Save' : stem;
  }
}

/// Where one standalone emulator's folder's files are filed on one server,
/// as [ServerPlaces]: the folder's own [place], and the [legacyPlace] its
/// files were filed at before rows named their emulator, when the server
/// has one (NeoSync's custom rows with no emulator). Both are listed in
/// full; a new file is created at [place] only, under its path inside the
/// folder, with a game name ([FolderLayout.gameNameOf]).
///
/// A folder file's row is NeoSync's, whose hash is the MD5 of its bytes
/// (`content_md5`, else `file_hash`): every row with a hash can be compared
/// ([hashIsMd5]).
final class FolderPlaces implements ServerPlaces {
  FolderPlaces(this.place, {required this.layout, this.legacyPlace});

  /// Opaque to the engine: passed to the transport untouched.
  final RemoteGameRef place;
  final RemoteGameRef? legacyPlace;
  final FolderLayout layout;

  /// The places listed, the folder's own first.
  Set<RemoteGameRef> get places => {place, ?legacyPlace};

  @override
  List<RemoteGameRef> get gamePlaces => [place, ?legacyPlace];

  @override
  CardPlace? get cardPlace => null;

  @override
  String? get cardHome => null;

  @override
  SaveFile rowFile(RemoteSave row) => SaveFile(
    FolderLayout.relativePathOf(row),
    folderEmulator: layout.emulator,
  );

  @override
  CreatePlace createPlaceFor(SaveIdentity identity, String localPath) =>
      CreatePlace(
        place,
        pathHint: layout.relativeOf(localPath),
        metadata: SaveCreateMetadata(gameName: layout.gameNameOf(localPath)),
      );

  @override
  Future<bool> hashIsMd5(
    RemoteSave row,
    LocalSaveCandidate<String>? local,
  ) async => true;
}

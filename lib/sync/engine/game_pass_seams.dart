/// What the caller tells the plan of one game's pass about where the game's
/// saves are: on the server ([ServerPlaces]) and on this device
/// ([LocalLayout]), and which launch downloads still wait to be checked
/// ([LaunchDownloadLookup]). The engine decides nothing here: these are the
/// caller's facts.
library;

import 'save_identity.dart';
import 'save_pairing.dart';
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
  /// save with no file here. Null when there is no such place. Used only by
  /// the run, and only while nothing is at it.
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

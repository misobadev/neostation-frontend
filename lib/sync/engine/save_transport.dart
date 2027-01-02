import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show immutable, listEquals, mapEquals, setEquals;

import 'save_identity.dart';

/// The largest save a fetch reads, a plan fetches and a run downloads:
/// 256 MiB. A transport reads no body past it, whatever size the server
/// lists or sends.
const int defaultMaxFetchBytes = 256 * 1024 * 1024;

/// The save sync engine's view of a server: what saves it holds and how to
/// move them, as facts only.
///
/// A transport decides nothing. It never compares a remote save with a local
/// one, never picks a newer side and never chooses between versions; it
/// reports what the server holds and what happened to a write, and the engine
/// decides from that. One transport per provider (RomM, NeoSync) lets one
/// engine serve both.
///
/// Failures:
///
/// * **Reads** ([SaveTransport.listGame], [SaveTransport.listAllSaves],
///   [SaveTransport.fetch]) throw a [SaveTransportFailure] and nothing else.
///   A listing that could not be read is a failure, never an empty
///   [RemoteListing]; one that could be read only in part says which kinds
///   it holds in full ([RemoteListing.complete]).
/// * **Writes and deletes** ([SaveTransport.create], [SaveTransport.update],
///   [SaveTransport.delete]) never throw: a refusal is as ordinary an answer
///   as a success, so every outcome is a [SaveWriteResult] or a
///   [SaveDeleteResult].
///
/// **Checks before writes are atomic only with revisions.** A write or
/// delete acts only when the server still holds what the caller saw. On a
/// server with [SaveTransportCapabilities.hasRevisions] the server itself
/// checks that as it writes, and as it deletes only where
/// [SaveTransportCapabilities.deletesCheckedLikeWrites] holds too: NeoSync
/// checks writes but deletes whatever it is asked to, so its deletes are not
/// atomic. Without revisions (RomM) the transport checks by listing again
/// just before it acts, which leaves a window between the check and the
/// write, as long as the request (a whole upload, for a write). The same
/// window is left before a delete the server does not check. Another device
/// acting in that window can see its work lost unseen:
///
/// * its write to a row this device then updates or deletes is overwritten
///   or deleted with the row;
/// * a row it creates with the name this device then creates is written
///   over or gains a second version beside it, as the server does with a
///   name it already holds;
/// * a row it deletes makes this device's update or delete answer missing,
///   which is no loss.
///
/// **Ids and results belong to one connection.** A [RemoteSave], and every
/// result carrying one, is only meaningful on the server and account the
/// transport was made for. The engine records them under that connection,
/// and a transport whose connection has changed fails every call
/// ([SaveTransportFailureReason.connectionChanged]).
///
/// **Names are untrusted.** [RemoteSave.name] and [RemoteSave.pathHint] come
/// from the server. A transport leaves out rows whose names are not a single
/// safe file name or are kept copies of saves, but the engine must still join
/// any of them to a local folder through `safeJoin`
/// (`lib/utils/safe_path.dart`), never with a plain path join.
abstract interface class SaveTransport {
  /// What this transport's server can do.
  SaveTransportCapabilities get capabilities;

  /// The saves and states the server holds for [game].
  ///
  /// On a server that knows no games ([SaveTransportCapabilities.knowsGames]
  /// false), [game] is a place the server files rows under, and a place with
  /// nothing in it lists as complete and empty: it is never gone.
  ///
  /// Every row is listed, including several rows with one
  /// [RemoteSave.name] (RomM keeps dated versions of a save); the engine
  /// chooses between them. Saves and states are read apart: when one kind
  /// can't be read, the listing holds the other, and says so. This throws
  /// when neither can be read, and when nothing was listed and the server
  /// says the game is gone ([SaveTransportFailureReason.notFound]) or can't
  /// confirm that it still has it. A game hidden from this account reads as
  /// gone too: [SaveTransportFailureReason.notFound] says the link no longer
  /// leads anywhere, never that local saves may be dropped.
  Future<RemoteListing> listGame(RemoteGameRef game);

  /// Every save (not state) the server holds for this account, under any game.
  ///
  /// A memory card that every game of a system shares can sit under any of
  /// them, so finding its newest copy takes the whole library.
  Future<RemoteListing> listAllSaves();

  /// The bytes the server holds for [save], as a listing gave it, and the
  /// facts of what was fetched.
  ///
  /// A server that names the version it sends (revisions) gives that
  /// version's facts with the bytes. One that doesn't (RomM) is asked again
  /// after the download, and when the row has moved on from [save] since, or
  /// has gone since, the fetch fails as [SaveTransportFailureReason.stale]:
  /// list again and fetch what that lists. Without revisions the bytes can
  /// still, rarely, belong to a write the second listing doesn't show yet
  /// (RomM writes a file before it records the write, and keeps times to the
  /// second). A row already gone before the download fails as
  /// [SaveTransportFailureReason.notFound]; bytes that don't add up to the
  /// size of an unchanged row fail as [SaveTransportFailureReason.damaged].
  ///
  /// A transport never reads a body past the smaller of the size it was
  /// given for the row ([save]'s, or the size a download itself names) and
  /// its own limit ([defaultMaxFetchBytes] unless it was made with another):
  /// a server that lists a small size and sends more can't make the app hold
  /// the rest. Such a body fails as a short one does, as
  /// [SaveTransportFailureReason.damaged], or as
  /// [SaveTransportFailureReason.stale] when the row moved on or went.
  Future<RemoteFetch> fetch(RemoteSave save);

  /// Creates a [kind] for [game] from the local [file], named as the file is.
  ///
  /// [pathHint] is where the file sits relative to its emulator's folder, for
  /// a server that records it (NeoSync); a server without one ignores it.
  /// [metadata] describes the game, for a server that records it (NeoSync);
  /// a server without such a record ignores it. [identity] says which save
  /// it is, for a server that keeps that with the row (NeoSync); another
  /// ignores it. It changes nothing about where the row is filed.
  ///
  /// A server that already holds that name (or that path, where the server
  /// keys rows on one) for [game] answers [SaveWriteStale] with that row's
  /// facts, and nothing is written: the engine updates the row or keeps it,
  /// as it decides. Without revisions that holds up to the check, not the
  /// write (see the class comment).
  Future<SaveWriteResult> create(
    RemoteGameRef game,
    RemoteSaveKind kind,
    File file, {
    String? pathHint,
    SaveCreateMetadata? metadata,
    SaveIdentity? identity,
  });

  /// Replaces the bytes of the row [base] names with the local [file].
  ///
  /// [base] is the row's facts as this device last saw them: a listing, or
  /// what an earlier write answered. A transport writes only when the server
  /// has not moved on since [base] ([RemoteSave.movedOnFrom]); otherwise it
  /// answers [SaveWriteStale] with the server's current facts, or
  /// [SaveWriteMissing] when the row is gone. Without revisions that holds
  /// up to the check, not the write (see the class comment). A missing row
  /// is never created again here: that is the engine's call. [identity] is
  /// as for [create].
  Future<SaveWriteResult> update(
    RemoteSave base,
    File file, {
    SaveIdentity? identity,
  });

  /// Deletes the row [save] names, and only that row, when the server still
  /// holds it as [save] says.
  ///
  /// A row that moved on answers [SaveDeleteStale] and stays; one already
  /// gone answers [SaveDeleteMissing], which a caller that wanted it gone can
  /// treat as done. Without revisions, or on a server that checks writes
  /// but not deletes ([SaveTransportCapabilities.deletesCheckedLikeWrites]
  /// false), that holds up to the check, not the delete (see the class
  /// comment).
  Future<SaveDeleteResult> delete(RemoteSave save);
}

/// Whether a remote file is a save or a save state.
enum RemoteSaveKind { save, state }

/// What a server files saves under, as its provider addresses it.
///
/// A transport fails any variant it has no use for cleanly
/// ([SaveTransportFailureReason.other]), so a provider adds its own variant
/// here, beside these, without breaking the others.
sealed class RemoteGameRef {
  const RemoteGameRef();
}

/// A game on a RomM server: its ROM id.
@immutable
final class RommGameRef extends RemoteGameRef {
  const RommGameRef(this.romId);

  /// RomM's id for the game's ROM (`rom_id`).
  final int romId;

  @override
  bool operator ==(Object other) =>
      other is RommGameRef && other.romId == romId;

  @override
  int get hashCode => romId.hashCode;

  @override
  String toString() => 'RommGameRef($romId)';
}

/// The files every game of one system shares, such as a PS2 memory card, on a
/// server that files them apart from any game. RomM has no such place: it
/// files a shared card under each game. NeoSync's transport has no use for
/// it either: NeoSync's shared cards sit at a [NeoSyncPlaceRef] with the
/// `shared` scope.
@immutable
final class SharedSystemRef extends RemoteGameRef {
  const SharedSystemRef(this.system);

  /// The system, as the server names it.
  final String system;

  @override
  bool operator ==(Object other) =>
      other is SharedSystemRef && other.system == system;

  @override
  int get hashCode => system.hashCode;

  @override
  String toString() => 'SharedSystemRef($system)';
}

/// A place a NeoSync server files rows under: the `type` an upload sends
/// ([scope]: `save`, `state`, `shared` or `custom`), the system and the
/// emulator. NeoSync knows no games; the engine pairs a game with the places
/// its files go to by its own rules.
///
/// A place with the `state` scope holds states, and the others hold saves.
@immutable
final class NeoSyncPlaceRef extends RemoteGameRef {
  const NeoSyncPlaceRef(this.scope, this.system, [this.emulator]);

  /// The scopes a place can have, as uploads send them in `type`.
  static const Set<String> scopes = {'save', 'state', 'shared', 'custom'};

  /// `save`, `state`, `shared` or `custom`.
  final String scope;

  /// The system, as the server names it (`system_name`).
  final String system;

  /// The emulator, as the server names it, or null for rows filed without
  /// one.
  final String? emulator;

  /// The kind of row this place holds.
  RemoteSaveKind get kind =>
      scope == 'state' ? RemoteSaveKind.state : RemoteSaveKind.save;

  @override
  bool operator ==(Object other) =>
      other is NeoSyncPlaceRef &&
      other.scope == scope &&
      other.system == system &&
      other.emulator == emulator;

  @override
  int get hashCode => Object.hash(scope, system, emulator);

  @override
  String toString() => 'NeoSyncPlaceRef($scope, $system, $emulator)';
}

/// What a server that records it keeps about the game a created file belongs
/// to (NeoSync's `game_name`, `game_hash` and `scope`).
@immutable
class SaveCreateMetadata {
  const SaveCreateMetadata({this.gameName, this.gameHash, this.scope});

  /// The game's name, as the user sees it.
  final String? gameName;

  /// The RetroAchievements hash of the game's ROM.
  final String? gameHash;

  /// NeoSync's `scope` field: `shared` or `game`, as today's sync takes it
  /// from the save's cloud path, or none, as it sends for every other path.
  /// Sent only when given.
  final String? scope;
}

/// The facts a server gives about one save or state it holds.
@immutable
class RemoteSave {
  const RemoteSave({
    required this.id,
    required this.kind,
    required this.name,
    required this.size,
    this.serverTime,
    this.hash,
    this.revision,
    this.device,
    this.pathHint,
    this.game,
    this.location,
  });

  /// The server's id for the row. Unique within its [kind] only: RomM numbers
  /// saves and states apart, so a row is [kind] and [id] together.
  final String id;

  /// Save or state.
  final RemoteSaveKind kind;

  /// The file name as this device would write it: for RomM, without the time
  /// tag RomM adds to a slotted save. From the server, so untrusted: join it
  /// to a folder only through `safeJoin`.
  final String name;

  /// The server's own time for the row's content (RomM `updated_at`,
  /// NeoSync `content_updated_at`), or null when it gives none. A server's
  /// clock, never comparable with a local file's.
  final DateTime? serverTime;

  /// The server's hash of the stored bytes, or null when it has none (a RomM
  /// state, a row from before RomM computed them). An MD5 hex for a plain
  /// file; RomM hashes a zip archive entry by entry instead.
  final String? hash;

  /// The row's revision on a server that keeps them (NeoSync), else null.
  final int? revision;

  /// The device that last wrote the row, when the server records it.
  final String? device;

  /// Where the file sits relative to its emulator's folder, when the server
  /// records it (NeoSync's `file_path`). Untrusted, as [name] is.
  final String? pathHint;

  /// Size of the stored bytes. A server that leaves it out gives 0 (RomM
  /// always sends it), and fetching such a row then fails as damaged.
  final int size;

  /// What the row is filed under, when known.
  final RemoteGameRef? game;

  /// Where the transport fetches the bytes from, when the server names a
  /// place apart from the id (RomM's `download_path`). Only its transport
  /// reads it.
  final String? location;

  /// Whether this row, as the server holds it now, has moved on from [base],
  /// the same row as seen earlier: its revision, server time, hash or size
  /// differ. Without revisions or hashes (a RomM state), a rewrite that keeps
  /// the size shows only in the server time.
  bool movedOnFrom(RemoteSave base) =>
      revision != base.revision ||
      !sameServerTime(serverTime, base.serverTime) ||
      hash != base.hash ||
      size != base.size;

  @override
  bool operator ==(Object other) =>
      other is RemoteSave &&
      other.id == id &&
      other.kind == kind &&
      other.name == name &&
      sameServerTime(other.serverTime, serverTime) &&
      other.hash == hash &&
      other.revision == revision &&
      other.device == device &&
      other.pathHint == pathHint &&
      other.size == size &&
      other.game == game &&
      other.location == location;

  @override
  int get hashCode => Object.hash(
    id,
    kind,
    name,
    serverTime?.microsecondsSinceEpoch,
    hash,
    revision,
    device,
    pathHint,
    size,
    game,
    location,
  );

  @override
  String toString() =>
      'RemoteSave(${kind.name} $id "$name", $size B, time $serverTime, '
      'hash $hash, revision $revision, device $device, game $game)';
}

/// Whether two server times are the same instant, whatever zone each is in.
/// Two unknown times are the same; a known and an unknown one are not.
bool sameServerTime(DateTime? a, DateTime? b) =>
    a == null ? b == null : b != null && a.isAtSameMomentAs(b);

/// What a server listed.
@immutable
class RemoteListing {
  const RemoteListing(
    this.saves, {
    required this.complete,
    this.failures = const {},
  });

  /// The rows the server gave.
  final List<RemoteSave> saves;

  /// The kinds [saves] holds in full: everything the server holds of that
  /// kind for what was asked.
  ///
  /// Only a complete kind says that a row it lacks is gone from the server.
  /// A kind is incomplete when it could not be read ([failures]), when the
  /// server gave only part of it, or when the transport left rows out (an
  /// unsafe name); an incomplete kind says nothing about what it lacks. A
  /// kept copy of a save a transport leaves out costs nothing: it is never a
  /// save, so "everything the server holds" means every save it holds.
  final Set<RemoteSaveKind> complete;

  /// Why a kind could not be read at all, for each kind that couldn't.
  final Map<RemoteSaveKind, SaveTransportFailure> failures;

  /// Whether [kind] is listed in full.
  bool isComplete(RemoteSaveKind kind) => complete.contains(kind);

  @override
  bool operator ==(Object other) =>
      other is RemoteListing &&
      listEquals(other.saves, saves) &&
      setEquals(other.complete, complete) &&
      mapEquals(other.failures, failures);

  @override
  int get hashCode => Object.hash(
    Object.hashAll(saves),
    Object.hashAllUnordered(complete),
    Object.hashAllUnordered(failures.keys),
  );

  @override
  String toString() =>
      'RemoteListing(${saves.length} rows, complete '
      '${complete.map((k) => k.name).join('+')}, failures $failures)';
}

/// What [SaveTransport.fetch] got: the bytes and the facts they belong to.
@immutable
class RemoteFetch {
  const RemoteFetch(this.bytes, this.save);

  /// The bytes, as many as [save] says the row holds.
  final Uint8List bytes;

  /// The facts of the row the bytes came from: the listing's facts on a
  /// server that names no version on a download (RomM), the version the
  /// download names on one that does.
  final RemoteSave save;
}

/// What a server can do.
@immutable
class SaveTransportCapabilities {
  const SaveTransportCapabilities({
    required this.needsLinking,
    required this.hasQuota,
    required this.canDelete,
    required this.hasRevisions,
    required this.hasStateHashes,
    required this.knowsGames,
    required this.listsKindsApart,
    required this.deletesCheckedLikeWrites,
  });

  /// A local game must be linked to the server's game before its saves can
  /// sync (RomM: a ROM id).
  final bool needsLinking;

  /// The server limits how much an account may store.
  final bool hasQuota;

  /// The server deletes a row on request.
  final bool canDelete;

  /// Rows carry [RemoteSave.revision].
  final bool hasRevisions;

  /// States carry [RemoteSave.hash]. Saves may carry one either way.
  final bool hasStateHashes;

  /// The server knows games, so a game can be gone from it
  /// ([SaveTransportFailureReason.notFound]). Without (NeoSync), a
  /// [RemoteGameRef] is a place rows are filed under, which is never gone.
  final bool knowsGames;

  /// Saves and states are listed apart, so one kind can fail to list while
  /// the other is read. Without, one request lists both, and they fail
  /// together.
  final bool listsKindsApart;

  /// A delete is checked against the caller's facts as a write is: by the
  /// server as it acts, where it checks writes itself ([hasRevisions]), or
  /// by the transport's listing just before, where it doesn't. Without
  /// (NeoSync, whose server checks writes but deletes whatever it is asked
  /// to), only the transport's listing checks a delete, so another device's
  /// write in the window goes with the row.
  ///
  /// It means something only together with [hasRevisions]: a delete is
  /// atomic only where both hold. Without revisions neither writes nor
  /// deletes are, and RomM, which checks both by listing, has it true.
  final bool deletesCheckedLikeWrites;
}

/// Why a transport call failed, in terms a caller can act on.
enum SaveTransportFailureReason {
  /// The server could not be reached or did not answer in time. Worth trying
  /// again later.
  network,

  /// The server refused this account: signed out, a rejected key, or a
  /// permission it lacks. Trying again changes nothing until the user acts.
  auth,

  /// The connection the transport was made for has been replaced (another
  /// server or account). Its ids mean nothing on the new one, so this
  /// transport is done: make a new one and list again.
  connectionChanged,

  /// The server itself said it has no such thing (a row, a game), or a row
  /// asked for is gone from its listing.
  notFound,

  /// The account's storage is full.
  quota,

  /// The server answered with an error, or with something it should not have
  /// (another web server's page, a listing that doesn't add up).
  server,

  /// The bytes arrived damaged: at the server (NeoSync's 422), or here, short
  /// of the size the server gives or past it. Worth sending or fetching
  /// again.
  damaged,

  /// The local file could not be read.
  localFile,

  /// The row moved on (or went) between the facts the caller had and the
  /// call: list again, and act on what that lists.
  stale,

  /// Anything else, including a [RemoteGameRef] the transport has no use for.
  other,
}

/// The failure among [failures] a caller can best act on: a changed
/// connection, then a refusal, a full account, the network, a missing thing,
/// the server, and the rest. When a listing fails for every kind, this is the
/// one it reports. [failures] must not be empty.
SaveTransportFailure mostActionable(Iterable<SaveTransportFailure> failures) {
  const order = [
    SaveTransportFailureReason.connectionChanged,
    SaveTransportFailureReason.auth,
    SaveTransportFailureReason.quota,
    SaveTransportFailureReason.network,
    SaveTransportFailureReason.notFound,
    SaveTransportFailureReason.server,
    SaveTransportFailureReason.stale,
    SaveTransportFailureReason.damaged,
    SaveTransportFailureReason.localFile,
    SaveTransportFailureReason.other,
  ];
  return failures.reduce(
    (best, f) =>
        order.indexOf(f.reason) < order.indexOf(best.reason) ? f : best,
  );
}

/// A failed transport call: why, and a message for the log.
@immutable
class SaveTransportFailure implements Exception {
  const SaveTransportFailure(this.reason, this.message, {this.statusCode});

  /// What a caller can act on.
  final SaveTransportFailureReason reason;

  /// English, for the log; never shown to the user.
  final String message;

  /// The HTTP status the server answered with, when it answered.
  final int? statusCode;

  @override
  String toString() =>
      'SaveTransportFailure(${reason.name}'
      '${statusCode == null ? '' : ' $statusCode'}): $message';
}

/// The outcome of [SaveTransport.create] or [SaveTransport.update].
sealed class SaveWriteResult {
  const SaveWriteResult();
}

/// The bytes are on the server. The facts belong to the transport's
/// connection: record them under it.
final class SaveWritten extends SaveWriteResult {
  const SaveWritten(this.save);

  /// The row's facts after the write: the base for the next one.
  final RemoteSave save;
}

/// Not written: the server moved on since the base (another device wrote the
/// row), or already holds the name a create asked for. The one exception is
/// [wroteOver].
final class SaveWriteStale extends SaveWriteResult {
  const SaveWriteStale(this.current, {this.wroteOver = false});

  /// The row as the server holds it now.
  final RemoteSave current;

  /// Whether the bytes sent went over another row after all, which is
  /// [current] now: on a server that knows a base by its path and revision
  /// (NeoSync), a row deleted and made again at the base's path and revision
  /// meanwhile is written over, and what it held is lost on the server. The
  /// device that made it still has its copy.
  final bool wroteOver;
}

/// Not written: the row the base named is gone from the server.
final class SaveWriteMissing extends SaveWriteResult {
  const SaveWriteMissing();
}

/// Not written, for [failure]'s reason.
final class SaveWriteFailed extends SaveWriteResult {
  const SaveWriteFailed(this.failure);

  final SaveTransportFailure failure;
}

/// The outcome of [SaveTransport.delete].
sealed class SaveDeleteResult {
  const SaveDeleteResult();
}

/// The row is gone from the server: the server of the transport's
/// connection, under which the engine records it.
final class SaveDeleted extends SaveDeleteResult {
  const SaveDeleted();
}

/// Not deleted: the row moved on since the facts the caller gave.
final class SaveDeleteStale extends SaveDeleteResult {
  const SaveDeleteStale(this.current);

  /// The row as the server holds it now.
  final RemoteSave current;
}

/// The row was already gone: as good as deleted, for a caller that wanted it
/// gone.
final class SaveDeleteMissing extends SaveDeleteResult {
  const SaveDeleteMissing();
}

/// Not deleted, for [failure]'s reason.
final class SaveDeleteFailed extends SaveDeleteResult {
  const SaveDeleteFailed(this.failure);

  final SaveTransportFailure failure;
}

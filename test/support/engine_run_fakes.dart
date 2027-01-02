import 'dart:io';
import 'dart:typed_data';

import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/game_pass_seams.dart';
import 'package:neostation/sync/engine/kept_copy_writer.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_disk.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/utils/kept_save_copy.dart' as kept;
import 'package:neostation/utils/kept_save_copy.dart' show KeptCopySource;
import 'package:path/path.dart' as p;

import 'engine_pass_fakes.dart';
import 'fake_save_transport.dart';
import 'memory_sync_record_store.dart';

/// [EnginePassServer] that can give rows no server time, as NeoSync may.
class RunServer extends EnginePassServer {
  RunServer({super.revisions, super.hashesStates});

  /// Whether listings and writes give rows no server time.
  bool noServerTimes = false;

  /// The server time every row is given, when set: one a server may send,
  /// however far off.
  DateTime? sentServerTime;

  @override
  RemoteSave factsOf(FakeSaveRow row) {
    final facts = super.factsOf(row);
    if (!noServerTimes && sentServerTime == null) return facts;
    return RemoteSave(
      id: facts.id,
      kind: facts.kind,
      name: facts.name,
      size: facts.size,
      serverTime: noServerTimes ? null : sentServerTime,
      hash: facts.hash,
      revision: facts.revision,
      device: facts.device,
      pathHint: facts.pathHint,
      game: facts.game,
      location: facts.location,
    );
  }
}

/// [EnginePassTransport] with the run's hooks: one before each write is
/// sent, an update that writes over another row ([SaveWriteStale.wroteOver])
/// and what each create was given.
class RunTransport extends EnginePassTransport {
  RunTransport(super.server, {required super.device});

  /// Runs before each create or update, before the transport checks.
  void Function()? beforeWrite;

  /// The next update that writes answers stale, with wroteOver.
  bool wroteOverNext = false;

  /// The next create answers that the row is gone, and writes nothing.
  bool missingOnNextCreate = false;

  /// What each create was given: the place, the path hint and the name.
  final List<(RemoteGameRef, String?, String)> created = [];

  int get updates => calls.where((c) => c == TransportCall.update).length;
  int get creates => calls.where((c) => c == TransportCall.create).length;

  @override
  Future<SaveWriteResult> update(
    RemoteSave base,
    File file, {
    SaveIdentity? identity,
  }) async {
    beforeWrite?.call();
    final result = await super.update(base, file, identity: identity);
    if (wroteOverNext && result is SaveWritten) {
      wroteOverNext = false;
      return SaveWriteStale(result.save, wroteOver: true);
    }
    return result;
  }

  @override
  Future<SaveWriteResult> create(
    RemoteGameRef game,
    RemoteSaveKind kind,
    File file, {
    String? pathHint,
    SaveCreateMetadata? metadata,
    SaveIdentity? identity,
  }) async {
    beforeWrite?.call();
    created.add((game, pathHint, p.basename(file.path)));
    if (missingOnNextCreate) {
      missingOnNextCreate = false;
      calls.add(TransportCall.create);
      return const SaveWriteMissing();
    }
    return super.create(
      game,
      kind,
      file,
      pathHint: pathHint,
      metadata: metadata,
      identity: identity,
    );
  }
}

/// [CountingFileFacts] that keeps each file's bytes, for the simulated
/// disk, and can hold pipes (special files: never listed, read or written).
class RunFileFacts extends CountingFileFacts {
  RunFileFacts({super.userName});

  final Map<String, List<int>> _bytes = {};
  final Set<String> _pipes = {};

  /// Each path whose presence was asked for.
  final Set<String> probed = {};

  @override
  void write(String path, List<int> bytes) {
    super.write(path, bytes);
    _pipes.remove(path);
    _bytes[path] = List.of(bytes);
  }

  @override
  void delete(String path) {
    super.delete(path);
    _bytes.remove(path);
    _pipes.remove(path);
  }

  @override
  void link(String path, String target) {
    super.link(path, target);
    _bytes.remove(path);
  }

  /// Puts a pipe at [path].
  void pipe(String path) {
    delete(path);
    _pipes.add(path);
  }

  /// The bytes of the regular file at [path], or null.
  Future<List<int>?> bytesOf(String path) async =>
      await md5(path) is FileHashed ? List.of(_bytes[path]!) : null;

  @override
  Future<FilePresence> presence(String path) async {
    probed.add(path);
    return _pipes.contains(path) ? const FileUnknown() : super.presence(path);
  }

  @override
  Future<FileHash> md5(String path) async =>
      _pipes.contains(path) ? const FileHashUnreadable() : super.md5(path);

  @override
  Future<FileCheck> check(String path) async =>
      _pipes.contains(path) ? const FileCheckUnreadable() : super.check(path);

  @override
  Future<FileSettle> settled(String path) async => _pipes.contains(path)
      ? const FileSettleUnreadable()
      : super.settled(path);
}

/// [KeptCopyWriter] in memory, with NeoSync's sources: each copy is held in
/// [copies] by its path. A test can refuse, reuse or throw.
class FakeKeptCopies implements KeptCopyWriter {
  /// The copies kept, by path.
  final Map<String, List<int>> copies = {};

  /// Each call, by name: `server`, `device`, `firstSync`, `stage`,
  /// `commit`, `discard`.
  final List<String> calls = [];

  /// When it gives an answer for a keep (by the call's name and the copy's
  /// path), that answer is given and nothing kept.
  KeepCopyResult? Function(String call, String copyPath)? answer;

  /// The next keep throws.
  bool throwNext = false;

  /// The next commit of a staged copy throws.
  bool failCommit = false;

  var _n = 0;

  @override
  Set<KeptCopySource> get sources => kept.neoSyncKeptCopySources;

  Future<KeepCopyResult> _keep(
    String call,
    String copyPath,
    List<int>? bytes,
  ) async {
    calls.add(call);
    if (throwNext) {
      throwNext = false;
      throw const FileSystemException('injected');
    }
    final given = answer?.call(call, copyPath);
    if (given != null) return given;
    copies[copyPath] = List.of(bytes!);
    return CopyWritten(copyPath);
  }

  @override
  Future<KeepCopyResult> keepServerCopy(
    String savePath,
    List<int> bytes, {
    int? copyTime,
  }) => _keep('server', '$savePath.cloud-${++_n}.neosync.bak', bytes);

  @override
  Future<KeepCopyResult> keepDeviceCopy(String savePath, {List<int>? bytes}) =>
      _keep('device', '$savePath.local-${++_n}.neosync.bak', bytes);

  @override
  Future<KeepCopyResult> keepFirstSyncCopy(
    String savePath, {
    List<int>? bytes,
  }) => _keep('firstSync', '$savePath.first-${++_n}.neosync.bak', bytes);

  @override
  Future<KeepCopyResult> keepLaunchCopy(String savePath, List<int> bytes) =>
      throw UnimplementedError('The run keeps no launch copy');

  @override
  Future<KeepCopyResult> stageBeforeDownloadCopy(
    String savePath, {
    List<int>? bytes,
  }) => _keep('stage', kept.rommLocalSlotStagingPath(savePath), bytes);

  @override
  Future<String> commitBeforeDownloadCopy(
    String savePath,
    String stagedPath,
  ) async {
    calls.add('commit');
    if (failCommit) {
      failCommit = false;
      throw const FileSystemException('injected');
    }
    final slot = kept.rommLocalSlotPath(savePath);
    copies[slot] = copies.remove(stagedPath)!;
    return slot;
  }

  @override
  Future<void> discardBeforeDownloadCopy(
    String savePath,
    String stagedPath,
  ) async {
    calls.add('discard');
    copies.remove(stagedPath);
  }
}

/// [SaveDisk] over [RunFileFacts] and [FakeKeptCopies]. An upload's file is
/// written for real, under [uploads], named as the save is.
class FakeSaveDisk implements SaveDisk {
  FakeSaveDisk(this.files, this.copies, this.uploads);

  final RunFileFacts files;
  final FakeKeptCopies copies;
  final Directory uploads;

  /// Each call, by name (a fresh copy's discard with its path).
  final List<String> calls = [];

  /// The tidies asked for: the save and the copies just kept.
  final List<(String, Set<String>)> tidied = [];

  /// Runs once, just after the next side file is written.
  void Function()? afterWriteSide;

  /// The next side file write throws.
  bool failWriteSide = false;

  /// The next rename throws.
  bool failReplace = false;

  /// Folders can't be made.
  bool refuseFolders = false;

  var _n = 0;

  @override
  Future<DiskFileRead?> readRegular(String path) async {
    calls.add('read');
    final hash = await files.md5(path);
    if (hash is! FileHashed) return null;
    final bytes = await files.bytesOf(path);
    return DiskFileRead(Uint8List.fromList(bytes!), hash.fileTime);
  }

  @override
  Future<File?> uploadSource(String path) async {
    calls.add('upload');
    if (path.contains('://')) return null;
    final there = await files.presence(path);
    if (there is! FilePresent || there.isLink) return null;
    final bytes = await files.bytesOf(path);
    if (bytes == null) return null;
    final file = File(p.join(uploads.path, '${++_n}', p.basename(path)));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    return file;
  }

  @override
  Future<String?> writeSide(String target, List<int> bytes) async {
    calls.add('side');
    if (failWriteSide) {
      failWriteSide = false;
      throw const FileSystemException('injected');
    }
    final side = kept.neoSyncPartialPath(target);
    switch (await files.presence(side)) {
      case FileAbsent():
        break;
      case FilePresent(isLink: false):
        files.delete(side);
      default:
        return null;
    }
    files.write(side, bytes);
    final after = afterWriteSide;
    afterWriteSide = null;
    after?.call();
    return side;
  }

  @override
  Future<bool> replace(String sidePath, String target) async {
    calls.add('replace');
    if (failReplace) {
      failReplace = false;
      throw const FileSystemException('injected');
    }
    final there = await files.presence(target);
    if (there is FileUnknown || (there is FilePresent && there.isLink)) {
      return false;
    }
    final bytes = await files.bytesOf(sidePath);
    if (bytes == null) return false;
    files
      ..write(target, bytes)
      ..delete(sidePath);
    return true;
  }

  @override
  Future<bool> discardSide(String sidePath) async {
    calls.add('discardSide');
    if (!sidePath.endsWith(kept.neoSyncPartialMarker)) return false;
    if (await files.bytesOf(sidePath) == null) return false;
    files.delete(sidePath);
    return true;
  }

  @override
  Future<bool> discardFreshCopy(String copyPath) async {
    calls.add('discardFresh $copyPath');
    return copies.copies.remove(copyPath) != null;
  }

  @override
  Future<bool> ensureFolder(String folder) async {
    calls.add('folder');
    if (refuseFolders) return false;
    files.makeFolder(folder);
    return true;
  }

  @override
  Future<void> tidy(
    String savePath, {
    required Set<KeptCopySource> sources,
    required Set<String> justKept,
  }) async => tidied.add((savePath, justKept));

  /// Whether a side file is anywhere in the tree.
  Future<bool> anySideFile() async =>
      (await files.scan('/')).files
          .any((f) => f.path.endsWith(kept.neoSyncPartialMarker));
}

/// [MemorySyncRecordStore] whose next remote writes, and reads and writes of
/// an item's identity, can fail, and that counts the identity reads and
/// writes and the moves.
class RunStore extends MemorySyncRecordStore {
  /// How many of the next remote writes fail.
  int failRemoteWrites = 0;

  /// How many of the next reads of an item's identity fail, and writes.
  int failIdentityReads = 0;
  int failIdentityWrites = 0;

  /// How many times an item's identity was read, and set.
  int identityReads = 0;
  int identityWrites = 0;

  /// How many items were moved.
  int moves = 0;

  /// The id each remote written was given with, null for none.
  final List<int?> remoteIdsGiven = [];

  @override
  Future<SaveIdentity?> identityOf(int itemId) {
    identityReads++;
    if (failIdentityReads > 0) {
      failIdentityReads--;
      throw const SyncRecordException('injected');
    }
    return super.identityOf(itemId);
  }

  @override
  Future<bool> setIdentity(int itemId, SaveIdentity? identity) {
    identityWrites++;
    if (failIdentityWrites > 0) {
      failIdentityWrites--;
      throw const SyncRecordException('injected');
    }
    return super.setIdentity(itemId, identity);
  }

  @override
  Future<int> saveRemote(SyncConnection connection, SyncRemote remote) {
    if (failRemoteWrites > 0) {
      failRemoteWrites--;
      throw const SyncRecordException('injected');
    }
    remoteIdsGiven.add(remote.id);
    return super.saveRemote(connection, remote);
  }

  @override
  Future<SyncItemMove> moveItem(int itemId, String newPath) {
    moves++;
    return super.moveItem(itemId, newPath);
  }
}

/// [ServerPlaces] for one game at [place], filed as RetroArch does:
/// `saves/<name>` and `states/<name>`.
class RunPlaces implements ServerPlaces {
  RunPlaces(this.place);

  final RemoteGameRef place;

  /// Row names whose hash is not the MD5 of the file (a zipped save).
  final Set<String> notMd5 = {};

  /// The path hint a new save is created with, by its file's name.
  final Map<String, String> pathHints = {};

  @override
  List<RemoteGameRef> get gamePlaces => [place];

  @override
  CardPlace? get cardPlace => null;

  @override
  String? get cardHome => null;

  @override
  CreatePlace createPlaceFor(SaveIdentity identity, String localPath) =>
      CreatePlace(place, pathHint: pathHints[p.basename(localPath)]);

  @override
  SaveFile rowFile(RemoteSave row) => SaveFile(
    '${row.kind == RemoteSaveKind.state ? 'states' : 'saves'}/${row.name}',
  );

  @override
  Future<bool> hashIsMd5(
    RemoteSave row,
    LocalSaveCandidate<String>? local,
  ) async => !notMd5.contains(row.name);
}

/// [LocalLayout] of a RetroArch folder at [root]: `saves/` and `states/`.
/// A new save goes there under the game's name (games here are named with
/// a capital, as `Alpha`).
class RunLayout implements LocalLayout {
  RunLayout(this.root, {p.Context? context}) : _p = context ?? p.posix;

  final String root;
  final p.Context _p;

  @override
  List<LayoutFolder> get folders => [
    LayoutFolder(_p.join(root, 'saves')),
    LayoutFolder(_p.join(root, 'states')),
  ];

  @override
  SaveFile? saveFileOf(String path) => _p.isWithin(root, path)
      ? SaveFile(_p.relative(path, from: root).replaceAll('\\', '/'))
      : null;

  /// Files the emulator doesn't read; any other can't be told.
  final Set<String> notRead = {};

  @override
  EmulatorReads readsOf(String path) => notRead.contains(path)
      ? EmulatorReads.doesNotRead
      : EmulatorReads.unknown;

  @override
  String? newSavePath(SaveIdentity identity) => switch (identity) {
    GameSaveIdentity(:final game, :final kind, :final suffix) => _p.join(
      root,
      kind == SaveKind.state ? 'states' : 'saves',
      '${game.name[0].toUpperCase()}${game.name.substring(1)}$suffix',
    ),
    SharedCardIdentity() || FolderFileIdentity() => null,
  };
}

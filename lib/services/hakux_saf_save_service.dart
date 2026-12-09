import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/game_model.dart';
import '../repositories/game_repository.dart';
import '../repositories/neosync_save_folder_repository.dart';
import '../sync/open_game_guard.dart';
import '../utils/xbox_title_info.dart';
import 'logger_service.dart';
import 'saf_directory_service.dart';

class HakuXSafPreparation {
  const HakuXSafPreparation({
    required this.game,
    required this.configured,
    required this.ready,
    this.emulatorUniqueId,
  });

  final GameModel game;
  final bool configured;
  final bool ready;
  final String? emulatorUniqueId;

  bool get selected => emulatorUniqueId != null;
}

/// Bridges hakuX's UDATA DocumentsProvider with the filesystem-based save
/// engines. The provider remains the source of truth; local files are only a
/// private mirror refreshed before sync and flushed after a pre-launch restore.
class HakuXSafSaveService {
  HakuXSafSaveService._();

  static const emulatorUniqueId = 'xbox.com.rfandango.haku_x';
  static const debugEmulatorUniqueId = 'xbox.com.rfandango.haku_x.debug';
  static const launchBlockingFailure = 'hakux-saf-incomplete';
  static const defaultSyncTimeout = Duration(seconds: 15);
  static const _releaseAuthority = 'com.rfandango.haku_x.saves';
  static const _debugAuthority = 'com.rfandango.haku_x.debug.saves';
  static const _channel = MethodChannel('com.neogamelab.neostation/game');

  static final _log = LoggerService.instance;
  static var _nextOperationId = 0;
  static HakuXPrepareForTesting? _prepareForTesting;
  static HakuXFlushForTesting? _flushForTesting;
  static Future<void> _syncTail = Future<void>.value();

  @visibleForTesting
  static void overrideForTesting({
    HakuXPrepareForTesting? prepare,
    HakuXFlushForTesting? flush,
  }) {
    _prepareForTesting = prepare;
    _flushForTesting = flush;
  }

  @visibleForTesting
  static void resetForTesting() {
    _prepareForTesting = null;
    _flushForTesting = null;
    _syncTail = Future<void>.value();
  }

  static bool isSaveTreeUri(String uri) {
    final parsed = Uri.tryParse(uri);
    if (parsed == null) return false;
    final authority = parsed.authority.toLowerCase();
    final segments = parsed.pathSegments;
    return (authority == _releaseAuthority || authority == _debugAuthority) &&
        segments.length == 2 &&
        segments.first.toLowerCase() == 'tree' &&
        segments.last.toLowerCase() == 'udata';
  }

  static bool isSaveTreeUriForEmulator(String uri, String emulatorId) {
    if (!isSaveTreeUri(uri)) return false;
    final authority = Uri.parse(uri).authority.toLowerCase();
    return switch (emulatorId.toLowerCase()) {
      emulatorUniqueId => authority == _releaseAuthority,
      debugEmulatorUniqueId => authority == _debugAuthority,
      _ => false,
    };
  }

  static bool isHakuXEmulator(String? emulatorId) =>
      emulatorId?.toLowerCase() == emulatorUniqueId ||
      emulatorId?.toLowerCase() == debugEmulatorUniqueId;

  static Future<bool> managesSync(GameModel game, {String? emulatorId}) async =>
      await _hakuXEmulator(game, emulatorId: emulatorId) != null;

  static Future<T> runExclusive<T>(Future<T> Function() action) async {
    final previous = _syncTail;
    final release = Completer<void>();
    _syncTail = release.future;
    await previous;
    try {
      return await action();
    } finally {
      release.complete();
    }
  }

  static Future<String?> configure(String treeUri) async {
    if (!Platform.isAndroid || !isSaveTreeUri(treeUri)) return null;
    try {
      return await _channel.invokeMethod<String>('prepareHakuXSafMirror', {
        'treeUri': treeUri,
      });
    } on PlatformException catch (e) {
      _log.e('Could not configure hakuX save access: ${e.message}');
      rethrow;
    }
  }

  static Future<HakuXSafPreparation> prepareForSync(
    GameModel game, {
    String? emulatorId,
    Duration timeout = defaultSyncTimeout,
  }) async {
    final override = _prepareForTesting;
    if (override != null) {
      return override(game, emulatorId: emulatorId, timeout: timeout);
    }
    if (!Platform.isAndroid) {
      return HakuXSafPreparation(game: game, configured: false, ready: true);
    }

    final system = game.systemFolderName?.toLowerCase();
    if (system != 'xbox') {
      return HakuXSafPreparation(game: game, configured: false, ready: true);
    }
    final selectedEmulator = await _hakuXEmulator(game, emulatorId: emulatorId);
    if (selectedEmulator == null) {
      return HakuXSafPreparation(game: game, configured: false, ready: true);
    }

    final folder = await NeoSyncSaveFolderRepository.getSafFolder(
      'xbox',
      selectedEmulator,
    );
    if (folder == null ||
        !isSaveTreeUriForEmulator(folder.treeUri, selectedEmulator)) {
      return HakuXSafPreparation(
        game: game.copyWith(emulatorName: selectedEmulator),
        configured: false,
        ready: true,
        emulatorUniqueId: selectedEmulator,
      );
    }

    final refreshed = await _refresh(
      folder.treeUri,
      folder.folderPath,
      direction: _MirrorDirection.fromProvider,
      timeout: timeout,
    );
    if (!refreshed) {
      return HakuXSafPreparation(game: game, configured: true, ready: false);
    }

    final prepared = await _withTitleId(game);
    return HakuXSafPreparation(
      game: prepared.copyWith(emulatorName: selectedEmulator),
      configured: true,
      ready: true,
      emulatorUniqueId: selectedEmulator,
    );
  }

  static Future<bool> flushAfterSync(
    HakuXSafPreparation preparation, {
    Duration timeout = defaultSyncTimeout,
  }) async {
    final override = _flushForTesting;
    if (override != null) {
      return override(preparation, timeout: timeout);
    }
    final game = preparation.game;
    final emulator = preparation.emulatorUniqueId;
    if (!Platform.isAndroid || game.systemFolderName?.toLowerCase() != 'xbox') {
      return true;
    }
    if (emulator == null) return true;
    final folder = await NeoSyncSaveFolderRepository.getSafFolder(
      'xbox',
      emulator,
    );
    if (folder == null || !isSaveTreeUriForEmulator(folder.treeUri, emulator)) {
      return false;
    }
    return _refresh(
      folder.treeUri,
      folder.folderPath,
      direction: _MirrorDirection.toProvider,
      timeout: timeout,
    );
  }

  static Future<void> removeConfiguration(
    String system,
    String emulator,
  ) async {
    final folder = await NeoSyncSaveFolderRepository.getSafFolder(
      system,
      emulator,
    );
    if (folder == null) return;
    try {
      await SafDirectoryService.releasePermission(folder.treeUri);
    } on PlatformException catch (e) {
      _log.w('Could not release hakuX SAF permission: ${e.message}');
    }
    try {
      await _channel.invokeMethod<void>('removeHakuXSafMirror', {
        'mirrorPath': folder.folderPath,
      });
    } on PlatformException catch (e) {
      _log.w('Could not remove hakuX save mirror: ${e.message}');
    }
  }

  static Future<GameModel> _withTitleId(GameModel game) async {
    if (XboxTitleInfoExtractor.isValidTitleId(game.titleId) ||
        game.romPath == null) {
      return game;
    }
    final info = await XboxTitleInfoExtractor.extract(game.romPath!);
    if (info == null) return game;
    await GameRepository.updateGameTitleInfoByPath(
      game.romPath!,
      info.titleId,
      titleName: info.titleName,
    );
    return game.copyWith(titleId: info.titleId, titleName: info.titleName);
  }

  static Future<String?> _hakuXEmulator(
    GameModel game, {
    String? emulatorId,
  }) async {
    final selected = emulatorId ?? game.emulatorName;
    if (selected != null) {
      return isHakuXEmulator(selected) ? selected : null;
    }
    await OpenGameGuard.instance.load();
    for (final launch in OpenGameGuard.instance.launches) {
      if ((launch.package == 'com.rfandango.haku_x' ||
              launch.package == 'com.rfandango.haku_x.debug') &&
          launch.systemFolder?.toLowerCase() == 'xbox' &&
          launch.romname == game.romname) {
        return launch.package == 'com.rfandango.haku_x.debug'
            ? debugEmulatorUniqueId
            : emulatorUniqueId;
      }
    }
    return null;
  }

  static Future<bool> _refresh(
    String treeUri,
    String mirrorPath, {
    required _MirrorDirection direction,
    required Duration timeout,
    int attempts = 4,
  }) async {
    final deadline = DateTime.now().add(timeout);
    for (var attempt = 1; attempt <= attempts; attempt++) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) return false;
      final operationId =
          '${DateTime.now().microsecondsSinceEpoch}-${_nextOperationId++}';
      final sync = _channel.invokeMethod<void>('syncHakuXSafMirror', {
        'treeUri': treeUri,
        'mirrorPath': mirrorPath,
        'toProvider': direction == _MirrorDirection.toProvider,
        'operationId': operationId,
      });
      try {
        await sync.timeout(remaining);
        return true;
      } on TimeoutException {
        _log.w(
          'Timed out syncing hakuX saves (${direction.name}); '
          'cancelling operation $operationId',
        );
        try {
          await _channel
              .invokeMethod<void>('cancelHakuXSafSync', {
                'operationId': operationId,
              })
              .timeout(const Duration(seconds: 2));
        } catch (e) {
          _log.w('Could not cancel hakuX operation $operationId: $e');
        }
        try {
          await sync;
        } on PlatformException catch (e) {
          _log.w(
            'hakuX operation $operationId stopped after cancellation: '
            '${e.message}',
          );
        }
        return false;
      } on PlatformException catch (e) {
        _log.w(
          'Could not sync hakuX saves '
          '(${direction.name}, attempt $attempt/$attempts): ${e.message}',
        );
        if (attempt < attempts) {
          final retryDelay = const Duration(milliseconds: 750);
          final beforeRetry = deadline.difference(DateTime.now());
          if (beforeRetry <= Duration.zero) return false;
          await Future<void>.delayed(
            beforeRetry < retryDelay ? beforeRetry : retryDelay,
          );
        }
      }
    }
    return false;
  }
}

enum _MirrorDirection { fromProvider, toProvider }

typedef HakuXPrepareForTesting = Future<HakuXSafPreparation> Function(
  GameModel game, {
  String? emulatorId,
  required Duration timeout,
});

typedef HakuXFlushForTesting = Future<bool> Function(
  HakuXSafPreparation preparation, {
  required Duration timeout,
});

import '../sync/engine/game_pass_plan.dart';
import '../sync/engine/save_identity.dart';
import '../sync/engine/save_transport.dart';
import '../sync/engine/sync_decision.dart';
import '../sync/launch_sync.dart';

/// What a launch's question ("Which save do you want to use?") shows. It never
/// says which side is newer: a blank save an emulator has just made has the
/// newest time of all.
final class SaveQuestionView {
  const SaveQuestionView({
    required this.gameName,
    this.deviceTime,
    this.serverTime,
    this.serverDevice,
    this.coversMore = false,
    this.sharedCard = false,
  });

  /// [question] about [gameName], from the saves that ask. The others the
  /// answer covers would show a time the question isn't about.
  factory SaveQuestionView.of(
    LaunchQuestion question, {
    required String gameName,
  }) {
    final asking = [
      for (final save in question.saves)
        if (save.decision?.action == SyncAction.ask) save,
    ];
    DateTime? deviceTime;
    RemoteSave? newest;
    for (final save in asking) {
      deviceTime = _later(deviceTime, _fileTime(save));
      final row = _writtenRow(save);
      if (row == null) continue;
      if (newest == null ||
          _later(newest.serverTime, row.serverTime) != newest.serverTime) {
        newest = row;
      }
    }
    final from = newest?.device;
    final here = question.thisDevice;
    return SaveQuestionView(
      gameName: gameName,
      deviceTime: deviceTime,
      serverTime: newest?.serverTime,
      serverDevice: from != null && here != null && from != here
          ? newest?.deviceName
          : null,
      coversMore: question.saves.length > 1,
      sharedCard: question.saves.any((s) => s.identity is SharedCardIdentity),
    );
  }

  final String gameName;

  /// When this device's save was last written; null when it isn't known.
  final DateTime? deviceTime;

  /// When the server's save was; null when it isn't known.
  final DateTime? serverTime;

  /// The device the server's save came from; null when it isn't known, or is
  /// this one.
  final String? serverDevice;

  /// Whether the answer covers other files of the game too.
  final bool coversMore;

  /// Whether the answer covers a memory card other games use too.
  final bool sharedCard;

  static DateTime? _later(DateTime? a, DateTime? b) =>
      a == null || (b != null && b.isAfter(a)) ? b : a;

  /// A file with no time of its own reads as made at the epoch.
  static DateTime? _fileTime(SavePlan save) {
    final time = save.localRead?.fileTime;
    return time == null || time <= 0
        ? null
        : DateTime.fromMillisecondsSinceEpoch(time);
  }

  /// The server's row as [save] was decided on. A row fetched may leave out who
  /// wrote it, where the listing of the same version says so.
  static RemoteSave? _writtenRow(SavePlan save) {
    final row = save.row;
    final listed = save.listedRow;
    final sameVersion =
        listed != null &&
        listed.revision != null &&
        listed.revision == row?.revision;
    return row?.device == null && sameVersion ? listed : row;
  }
}

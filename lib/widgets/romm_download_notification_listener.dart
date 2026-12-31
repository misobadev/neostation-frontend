import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:provider/provider.dart';

import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/providers/romm_bulk_sync.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/services/global_notification_service.dart';

/// Keeps RomM transfer progress in the app-wide notification center.
///
/// RomM downloads outlive the browse tab, so this listener lives above the tab
/// content like the scraping and upload listeners.
class RommDownloadNotificationListener extends StatefulWidget {
  static const notificationId = 'romm_download_progress';

  final Widget child;

  const RommDownloadNotificationListener({super.key, required this.child});

  @override
  State<RommDownloadNotificationListener> createState() =>
      _RommDownloadNotificationListenerState();
}

class _RommDownloadNotificationListenerState
    extends State<RommDownloadNotificationListener> {
  RommProvider? _provider;
  final Set<int> _sessionIds = {};
  bool _sessionStarted = false;
  bool _sessionUsesBulk = false;
  String? _lastProgressSignature;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final provider = context.read<RommProvider>();
    if (provider == _provider) return;
    _provider?.removeListener(_onTransferStateChanged);
    _provider?.bulkSync.removeListener(_onTransferStateChanged);
    _provider = provider;
    _provider!.addListener(_onTransferStateChanged);
    _provider!.bulkSync.addListener(_onTransferStateChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(_provider, provider)) {
        _onTransferStateChanged();
      }
    });
  }

  @override
  void dispose() {
    _provider?.removeListener(_onTransferStateChanged);
    _provider?.bulkSync.removeListener(_onTransferStateChanged);
    super.dispose();
  }

  void _onTransferStateChanged() {
    final provider = _provider;
    if (provider == null || !mounted) return;

    final activeIds = provider.activeDownloadIds;
    final bulk = provider.bulkSync;
    final bulkDownloading = bulk.isRunning;

    if (activeIds.isNotEmpty ||
        (bulkDownloading && bulk.phase == RommBulkSyncPhase.downloading)) {
      if (!_sessionStarted) {
        _sessionIds.clear();
        _sessionStarted = true;
      }
      _sessionUsesBulk |=
          bulkDownloading && bulk.phase == RommBulkSyncPhase.downloading;
      _sessionIds.addAll(activeIds);

      final progress = _activeProgress(provider);
      final percent = progress == null ? null : (progress * 100).round();
      final title = _activeGamesTitle(provider, activeIds);
      final signature =
          '${activeIds.toList()..sort()}:'
          '${_sessionIds.toList()..sort()}:'
          '${bulk.finished}/${bulk.total}:$percent:$title';
      if (signature == _lastProgressSignature) return;
      _lastProgressSignature = signature;
      final downloading = AppLocale.rommDownloading.getString(context);
      GlobalNotificationService().show(
        id: RommDownloadNotificationListener.notificationId,
        title: title,
        message: percent == null ? downloading : '$downloading $percent%',
        type: GlobalNotificationType.info,
        progress: progress,
        ongoing: true,
      );
      return;
    }

    if (bulkDownloading || !_sessionStarted) return;

    final downloads = [for (final id in _sessionIds) provider.downloadFor(id)];
    if (downloads.any((download) => download == null)) {
      _clearSession();
      GlobalNotificationService().dismiss(
        RommDownloadNotificationListener.notificationId,
      );
      return;
    }

    final results = downloads.cast<RommDownload>().toList();
    if (results.any(
      (download) => download.status == RommDownloadStatus.downloading,
    )) {
      return;
    }

    _showTerminalNotification(results);
    _clearSession();
  }

  double? _activeProgress(RommProvider provider) {
    final bulk = provider.bulkSync;
    if (bulk.isRunning && bulk.phase == RommBulkSyncPhase.downloading) {
      if (bulk.total <= 0) return null;
      var fraction = bulk.finished.toDouble();
      for (final id in bulk.activeRomIds) {
        final transfer = provider.downloadFor(id);
        final progress = transfer?.fraction;
        if (progress == null) return null;
        fraction += progress.clamp(0, 1);
      }
      return (fraction / bulk.total).clamp(0, 1);
    }

    if (_sessionIds.isEmpty) return null;
    var fraction = 0.0;
    for (final id in _sessionIds) {
      final transfer = provider.downloadFor(id);
      if (transfer == null) return null;
      if (transfer.status != RommDownloadStatus.downloading) {
        fraction += 1;
        continue;
      }
      final progress = transfer.fraction;
      if (progress == null) return null;
      fraction += progress.clamp(0, 1);
    }
    return (fraction / _sessionIds.length).clamp(0, 1);
  }

  String? _activeGamesTitle(RommProvider provider, Set<int> activeIds) {
    final names = [
      for (final id in activeIds.toList()..sort())
        if (provider.downloadFor(id)?.displayName case final name?
            when name.isNotEmpty)
          name,
    ];
    if (names.isEmpty) return null;
    final separator = AppLocale.rommGameListSeparator.getString(context);
    if (names.length <= 4) return names.join(separator);
    return AppLocale.rommGameListMore
        .getString(context)
        .replaceFirst('{count}', '${names.length - 3}')
        .replaceFirst('{games}', names.take(3).join(separator));
  }

  void _showTerminalNotification(List<RommDownload> results) {
    final notifications = GlobalNotificationService();
    final bulk = _provider!.bulkSync;
    if (_sessionUsesBulk && (bulk.failed > 0 || bulk.lastError != null)) {
      notifications.show(
        id: RommDownloadNotificationListener.notificationId,
        message: bulk.failed > 1
            ? AppLocale.rommSyncFailedCount
                  .getString(context)
                  .replaceFirst('{count}', '${bulk.failed}')
            : AppLocale.rommDownloadFailed.getString(context),
        type: GlobalNotificationType.error,
      );
      return;
    }
    if (_sessionUsesBulk && bulk.cancelRequested) {
      notifications.show(
        id: RommDownloadNotificationListener.notificationId,
        message: AppLocale.rommSyncCancelled.getString(context),
        type: GlobalNotificationType.info,
      );
      return;
    }
    if (_sessionUsesBulk && bulk.completed > 0) {
      notifications.show(
        id: RommDownloadNotificationListener.notificationId,
        message: AppLocale.rommSyncComplete
            .getString(context)
            .replaceFirst('{count}', '${bulk.completed}'),
        type: GlobalNotificationType.success,
      );
      return;
    }

    if (results.any(
      (download) => download.status == RommDownloadStatus.failed,
    )) {
      notifications.show(
        id: RommDownloadNotificationListener.notificationId,
        message: AppLocale.rommDownloadFailed.getString(context),
        type: GlobalNotificationType.error,
      );
    } else if (results.any(
      (download) => download.status == RommDownloadStatus.cancelled,
    )) {
      notifications.show(
        id: RommDownloadNotificationListener.notificationId,
        message: AppLocale.rommDownloadCancelled.getString(context),
        type: GlobalNotificationType.info,
      );
    } else {
      notifications.show(
        id: RommDownloadNotificationListener.notificationId,
        message: AppLocale.rommDownloadComplete.getString(context),
        type: GlobalNotificationType.success,
      );
    }
  }

  void _clearSession() {
    _sessionStarted = false;
    _sessionUsesBulk = false;
    _sessionIds.clear();
    _lastProgressSignature = null;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

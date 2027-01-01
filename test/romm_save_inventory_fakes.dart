import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/i_sync_provider.dart';

class InventoryService extends RommService {
  Future<List<RommAsset>> Function() load = () async => [];
  int calls = 0;
  final List<int> detailCalls = [];
  Future<RommRom> Function(int) loadRom = (id) async =>
      RommRom.fromJson({'id': id, 'name': 'Game', 'platform_slug': 'gba'});

  /// `save:<id>` / `state:<id>` for every successful delete.
  final List<String> deleted = [];

  /// Every delete request, as `save:<ids>` / `state:<ids>`.
  final List<String> deleteRequests = [];

  /// `save:<id>` / `state:<id>` for files no longer on the server. As RomM
  /// does, a request deletes its files in order and stops with a 404 at the
  /// first of these.
  final Set<String> gone = {};

  /// `save:<id>` / `state:<id>` for files a RomM 5.5 snapshot holds. A request
  /// naming one is refused whole with a 409, before it deletes anything.
  final Set<String> held = {};
  Future<void> Function() beforeDelete = () async {};

  /// [files] as RomM would list them: without those no longer on the server.
  List<RommAsset> onServer(List<RommAsset> files) => [
    for (final file in files)
      if (!gone.contains('${file.isState ? 'state' : 'save'}:${file.id}')) file,
  ];

  @override
  Future<RommRom> getRom(int id) {
    detailCalls.add(id);
    return loadRom(id);
  }

  @override
  Future<List<RommAsset>> listSaveAssets() {
    calls++;
    return load();
  }

  @override
  Future<void> deleteSaves(List<int> assetIds) => _delete('save', assetIds);

  @override
  Future<void> deleteStates(List<int> assetIds) => _delete('state', assetIds);

  Future<void> _delete(String kind, List<int> assetIds) async {
    deleteRequests.add('$kind:${assetIds.join(',')}');
    await beforeDelete();
    if (assetIds.any((id) => held.contains('$kind:$id'))) {
      throw RommException('Delete failed (409)', statusCode: 409);
    }
    for (final id in assetIds) {
      if (!gone.add('$kind:$id')) {
        throw RommException('Delete failed (404)', statusCode: 404);
      }
      deleted.add('$kind:$id');
    }
  }
}

class InventoryConnection extends RommProvider {
  final inventory = InventoryService();
  bool connected = true;
  @override
  bool get isConnected => connected;
  @override
  RommService get service => inventory;

  void disconnectForTest() {
    connected = false;
    notifyListeners();
  }

  /// Reconnects as the app does: configuring the service starts a new
  /// session, which is how a delete tells this connection from the last.
  void reconnectForTest() {
    inventory.configure(serverUrl: 'https://romm.test', apiKey: 'test');
    connected = true;
    notifyListeners();
  }
}

class InventorySync implements ISyncProvider {
  InventorySync(this.providerId);
  @override
  final String providerId;
  int calls = 0;
  Future<SyncResult> Function() run = () async => SyncResult.ok();
  @override
  Future<SyncResult> fullSync() {
    calls++;
    return run();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

RommAsset inventoryAsset(
  String name, {
  bool state = false,
  int time = 0,
  int id = 1,
  int? romId = 1,
  String? slot,
  String? channelId,
}) => RommAsset(
  id: id,
  romId: romId,
  fileName: name,
  fileSizeBytes: 1024,
  isState: state,
  updatedAt: DateTime.fromMillisecondsSinceEpoch(time),
  slot: slot,
  channelId: channelId,
);

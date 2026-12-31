import '../models/core_emulator_model.dart';
import 'cloud_path_builder.dart';

/// Whether the emulator [uniqueId] is standalone, and the save folder
/// configured for it in [folders] (by emulator unique id), if any.
///
/// Decided as the folder picker decides it: a RetroArch core is never
/// standalone, even when it is flagged so, and an emulator this device
/// doesn't list is treated as not standalone, which keeps the RetroArch
/// placement used before standalone folders were known here.
({bool standalone, String? folder}) standaloneSaveFolderFor({
  required String uniqueId,
  required List<CoreEmulatorModel> emulators,
  required Map<String, String> folders,
}) {
  const notStandalone = (standalone: false, folder: null);
  if (CloudPathBuilder.slugFromEmulatorUniqueId(uniqueId)
      .startsWith('retroarch.')) {
    return notStandalone;
  }
  final emulator = emulators.where((e) => e.uniqueId == uniqueId).firstOrNull;
  if (emulator == null || !emulator.isStandalone) return notStandalone;
  final folder = folders[uniqueId];
  return (
    standalone: true,
    folder: folder == null || folder.isEmpty ? null : folder,
  );
}

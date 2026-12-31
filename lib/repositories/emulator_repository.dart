import 'dart:io';

import '../models/core_emulator_model.dart';
import '../models/custom_emulator_model.dart';
import '../services/macos_application_service.dart';
import '../models/emulator_model.dart';
import '../data/datasources/sqlite_service.dart';
import '../services/android_service.dart';

/// Repository for emulator configuration data access.
class EmulatorRepository {
  /// Returns the configured executable path for an emulator matched by
  /// [identifierLike] and [nameLike] (SQL LIKE patterns against
  /// app_emulators.unique_identifier and app_emulators.name).
  ///
  /// Returns the path string, or null if not configured.
  static Future<String?> getEmulatorPath(
    String identifierLike,
    String nameLike,
  ) async {
    final db = await SqliteService.getDatabase();
    final results = await db.rawQuery(
      '''
      SELECT uc.emulator_path
      FROM user_emulator_config uc
      JOIN app_emulators e ON e.unique_identifier = uc.emulator_unique_id
      WHERE e.unique_identifier LIKE ? OR e.name LIKE ?
      ORDER BY uc.is_user_default DESC
      LIMIT 1
      ''',
      [identifierLike, nameLike],
    );
    final path = results.isNotEmpty
        ? results.first['emulator_path']?.toString()
        : null;
    return (path != null && path.isNotEmpty) ? path : null;
  }

  // ── Per-system emulator queries ────────────────────────────────────────────

  static Future<List<CoreEmulatorModel>> getCoresBySystemId(String systemId) =>
      SqliteService.getCoresBySystemId(systemId);

  static Future<List<Map<String, dynamic>>> getStandaloneEmulatorsBySystemId(
    String systemId,
  ) => SqliteService.getStandaloneEmulatorsBySystemId(systemId);

  static Future<Map<String, EmulatorModel>> getUserDetectedEmulators() =>
      SqliteService.getUserDetectedEmulators();

  /// Every emulator's display name on the current OS, with its system id and,
  /// for a RetroArch core, the core file it launches.
  static Future<List<({String systemId, String name, String? coreFile})>>
  getEmulatorCoresCurrentOs() => SqliteService.getEmulatorCoresCurrentOs();

  /// Returns all emulators (cores + standalone) for a system on the current OS.
  static Future<List<CoreEmulatorModel>> getEmulatorsForSystemCurrentOs(
    String systemId,
  ) => SqliteService.getEmulatorsForSystemCurrentOs(systemId);

  // ── Emulator configuration (write) ────────────────────────────────────────

  static Future<void> setDefaultCore(
    String systemId,
    String uniqueIdentifier,
    int osId,
  ) => SqliteService.setDefaultCore(systemId, uniqueIdentifier, osId);

  static Future<void> setDefaultStandaloneEmulator(
    String systemId,
    String emulatorUniqueId,
  ) => SqliteService.setDefaultStandaloneEmulator(systemId, emulatorUniqueId);

  static Future<void> setStandaloneEmulatorPath(
    String emulatorUniqueId,
    String path, {
    bool setAsDefault = true,
  }) async {
    final resolvedPath = await _resolveMacOsPath(
      path,
      bundleIdentifierHint: emulatorUniqueId,
    );
    await SqliteService.setStandaloneEmulatorPath(
      emulatorUniqueId,
      resolvedPath,
      setAsDefault: setAsDefault,
    );
  }

  static Future<void> saveDetectedEmulatorPath({
    required String emulatorName,
    required String emulatorPath,
  }) async {
    final resolvedPath = await _resolveMacOsPath(
      emulatorPath,
      applicationName: emulatorName,
    );
    await SqliteService.saveDetectedEmulatorPath(
      emulatorName: emulatorName,
      emulatorPath: resolvedPath,
    );
  }

  static Future<String> _resolveMacOsPath(
    String configuredPath, {
    String? applicationName,
    String? bundleIdentifierHint,
  }) async {
    if (!Platform.isMacOS) return configuredPath;
    return await MacOsApplicationService.resolveExecutable(
          configuredPath,
          applicationName: applicationName,
          bundleIdentifierHint: bundleIdentifierHint,
        ) ??
        configuredPath;
  }

  // ── Custom emulators ──────────────────────────────────────────────────────

  /// The emulators the user added to a system on the current OS.
  static Future<List<CustomEmulatorModel>> getCustomEmulators(
    String systemFolderName,
  ) => SqliteService.getCustomEmulators(systemFolderName);

  /// The platform name custom emulators are stored under on this device.
  static String get currentOsName => SqliteService.getCurrentOs();

  static Future<void> saveCustomEmulator(
    String systemId,
    CustomEmulatorModel emulator,
  ) => SqliteService.saveCustomEmulator(systemId, emulator);

  static Future<void> deleteCustomEmulator(String uniqueId) =>
      SqliteService.deleteCustomEmulator(uniqueId);

  /// The program file to launch for a picked [path]: on macOS the executable
  /// inside the `.app`, elsewhere the path itself.
  static Future<String> resolveProgramPath(String path) =>
      _resolveMacOsPath(path);

  // ── Default emulator resolution ───────────────────────────────────────────

  static Future<CoreEmulatorModel?> getDefaultEmulatorForSystem(
    String systemId,
  ) => SqliteService.getDefaultEmulatorForSystem(systemId);

  static Future<CoreEmulatorModel?> getUserDefaultEmulatorForSystem(
    String systemId,
  ) => SqliteService.getUserDefaultEmulatorForSystem(systemId);

  /// Every RetroArch package the database knows about, installed or not.
  ///
  /// Prefer [getInstalledAndroidRetroArchPackages] anywhere the result is used
  /// to actually launch something: this list is seeded data, and picking from
  /// it directly is how an intent ends up addressed to a variant the user does
  /// not have.
  static Future<List<String>> getAndroidRetroArchPackages() =>
      SqliteService.getAndroidRetroArchPackages();

  /// The Android packages of the emulator with the unique id
  /// [uniqueIdentifier] (as a custom save folder's `emulator_slug` holds it),
  /// installed or not; empty when it has none.
  static Future<List<String>> getAndroidPackagesForEmulator(
    String uniqueIdentifier,
  ) => SqliteService.getAndroidPackagesForEmulator(uniqueIdentifier);

  /// The RetroArch variants that are genuinely installed, best first.
  ///
  /// Ordered by [CoreEmulatorModel.retroArchPackagePriority] rather than by
  /// database order, so `.first` is always a safe thing to launch. Returns an
  /// empty list when no variant is installed — which is a real answer, not a
  /// reason to guess.
  static Future<List<String>> getInstalledAndroidRetroArchPackages() async {
    final known = (await SqliteService.getAndroidRetroArchPackages()).toSet();
    final installed = <String>[];
    for (final pkg in CoreEmulatorModel.retroArchPackagePriority) {
      if (known.contains(pkg) && await AndroidService.isPackageInstalled(pkg)) {
        installed.add(pkg);
      }
    }
    // Any variant the priority list does not name yet (a future package) still
    // counts if it is installed; it just sorts after the known ones.
    for (final pkg in known) {
      if (!CoreEmulatorModel.retroArchPackagePriority.contains(pkg) &&
          await AndroidService.isPackageInstalled(pkg)) {
        installed.add(pkg);
      }
    }
    return installed;
  }

  /// Whether [packageName] is an installed RetroArch variant.
  static Future<bool> isRetroArchVariantInstalled(String packageName) async {
    if (!packageName.startsWith(CoreEmulatorModel.retroArchPackagePrefix)) {
      return false;
    }
    return AndroidService.isPackageInstalled(packageName);
  }

  static Future<void> fixRetroArchDefaultForAndroid(String preferredPackage) =>
      SqliteService.fixRetroArchDefaultForAndroid(preferredPackage);

  static Future<void> clearRetroArchDefaultsForAndroid() =>
      SqliteService.clearRetroArchDefaultsForAndroid();

  /// Resolves the detected RetroArch executable path for the current OS.
  static Future<String?> getRetroArchExecutablePath() async {
    final db = await SqliteService.getDatabase();
    final results = await db.rawQuery('''
      SELECT uc.emulator_path 
      FROM user_emulator_config uc
      LEFT JOIN app_emulators e ON e.unique_identifier = uc.emulator_unique_id
      WHERE (uc.emulator_unique_id LIKE '%ra' 
         OR uc.emulator_unique_id LIKE '%ra32'
         OR uc.emulator_unique_id LIKE '%ra64'
         OR uc.emulator_unique_id LIKE '%.ra.%'
         OR uc.emulator_unique_id LIKE '%.ra32.%'
         OR uc.emulator_unique_id LIKE '%.ra64.%')
         AND uc.emulator_unique_id NOT LIKE '%citra%'
         OR (e.name LIKE '%RetroArch%'
             AND e.unique_identifier NOT LIKE '%.custom.%')
      ORDER BY uc.is_user_default DESC
      LIMIT 1
    ''');

    if (results.isNotEmpty) {
      final path = results.first['emulator_path']?.toString();
      if (path != null && path.isNotEmpty) return path;
    }
    return null;
  }

  // ── Systems with standalone emulators ─────────────────────────────────────

  /// Returns systems that have at least one standalone emulator for the current OS,
  /// ordered by name.
  static Future<List<Map<String, dynamic>>>
  getSystemsWithStandaloneEmulators() async {
    final db = await SqliteService.getDatabase();
    final currentOs = SqliteService.getCurrentOs();

    final osResult = await db.query(
      'app_os',
      where: 'name = ?',
      whereArgs: [currentOs],
    );

    if (osResult.isEmpty) {
      throw Exception('OS context resolution failed: $currentOs');
    }

    final osId = int.tryParse(osResult.first['id']?.toString() ?? '0') ?? 0;

    final results = await db.rawQuery(
      '''
      SELECT DISTINCT
        s.id,
        s.real_name,
        s.folder_name,
        COUNT(DISTINCT e.id) as emulator_count
      FROM app_systems s
      INNER JOIN app_emulators e ON e.system_id = s.id
      WHERE e.os_id = ? AND e.is_standalone = 1
      GROUP BY s.id, s.real_name, s.folder_name
      ORDER BY s.real_name
      ''',
      [osId],
    );

    return results
        .map(
          (row) => {
            'id': row['id']?.toString() ?? '',
            'real_name': row['real_name']?.toString() ?? '',
            'folder_name': row['folder_name']?.toString() ?? '',
            'emulator_count':
                int.tryParse(row['emulator_count']?.toString() ?? '0') ?? 0,
          },
        )
        .toList();
  }
}

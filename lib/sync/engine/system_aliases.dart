/// Systems that are one console under two ids, for save identity: a save of
/// a game on one id is the save of the same game on the other.
///
/// Each key is the id that counts as another; its value is the id kept for
/// both (`md` → `genesis`, `tg16` → `pce`), chosen here. Which one is kept is
/// arbitrary, but once identities are stored or sent to a server it is part
/// of what they say, so it must not change.
///
/// The `-hacks` systems are not here, so each stays its own system, apart
/// from its parent and from the other hacks of its console (`md-hacks` is
/// not `gen-hacks`). This is not the scraper's system map
/// (`neoassets_system_map.dart`), which folds hacks into their parent.
const Map<String, String> saveSystemAliases = {
  'md': 'genesis',
  'sfc': 'snes',
  'fc': 'nes',
  'tg16': 'pce',
  'tgcd': 'pccd',
  'mcd': 'scd',
  'mark3': 'sms',
};

/// The id [system] (a system's folder name, such as `md`) counts as for save
/// identity ([saveSystemAliases]), in lower case.
String canonicalSaveSystem(String system) {
  final id = system.trim().toLowerCase();
  return saveSystemAliases[id] ?? id;
}

/// Every system id that counts as [system] for save identity, [system] itself
/// included: the systems whose games `identifySave` must be given to name a
/// file of [system]. In lower case, the canonical id first.
List<String> systemsCountingAs(String system) {
  final canonical = canonicalSaveSystem(system);
  return [
    canonical,
    for (final MapEntry(:key, :value) in saveSystemAliases.entries)
      if (value == canonical) key,
  ];
}

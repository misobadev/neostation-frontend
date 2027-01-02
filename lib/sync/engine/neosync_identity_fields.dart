import 'save_identity.dart';

/// The fields that tell NeoSync which save an upload is, for a row of
/// [type]: none when [identity] is none or [type] is one NeoSync keeps by its
/// path.
///
/// The server keys a save by its path and type. These fields let it key one
/// by what it is instead, and fold the rows one save has under several paths
/// into one. Until it does, it only stores them: an upload with none keeps
/// the ones the row has, and a merge can't name others. So a save that can't
/// be told sends none, rather than a guess that would stay.
///
/// Only a game's save or state has them, in a row of the type `save` or
/// `state`. NeoSync keeps the types `shared` and `custom` by path for good
/// and never merges them, and files more under them than the rule's shared
/// cards and folder files: a PS1 game's own card, and a game's save in a
/// standalone emulator's folder. None of those send any.
///
/// A state's suffix says it is one (`.state1`, `.state.auto`) and a save's
/// never does. Where the two disagree, the kind was told by a folder that
/// holds both (RetroArch can keep its states where its saves are), and other
/// devices may tell it another way: none either.
///
/// Used by today's sync and by the engine's transport, so that a save both
/// can tell says the same from either. The values are the identity's own: the system is the
/// one kept of two that are one console (`saveSystemAliases`), and all are in
/// lower case. Once sent they are part of what the server holds, so they must
/// not change.
///
/// Ask [neoSyncKeepsIdentity] first where telling [identity] costs something.
Map<String, String> neoSyncIdentityFields(
  SaveIdentity? identity, {
  required String type,
}) {
  if (identity is! GameSaveIdentity) return const {};
  final kind = switch (identity.kind) {
    SaveKind.save => 'save',
    SaveKind.state => 'state',
  };
  // A row of another type: one kept by path, or a kind told two ways.
  if (kind != type) return const {};
  final namedState = identity.suffix
      .split('.')
      .any((part) => part.startsWith('state'));
  if (namedState != (identity.kind == SaveKind.state)) return const {};
  return {
    'identity_system': identity.game.system,
    'identity_game': identity.game.name,
    'identity_kind': kind,
    'identity_suffix': identity.suffix,
  };
}

/// Whether an upload of [type] can have identity fields at all.
bool neoSyncKeepsIdentity(String type) => type == 'save' || type == 'state';

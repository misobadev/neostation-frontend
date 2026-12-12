/// The file a RomM download leaves in a game folder it installed, such as
/// `switch/Game/` or `psx/Game/`. `RommArchiveService` writes and reads it;
/// the library scan only checks that it exists.
///
/// Kept here, outside the RomM service, because the scan lives in the data
/// layer, which must not depend on services.
const String rommInstallRecordName = '.romm_installed';

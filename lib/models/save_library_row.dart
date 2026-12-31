/// One library game as the save identity rule needs it: the ROM's whole file
/// name, extension included, its title id when it has one, its system's
/// folder name and that system's extensions (lower case).
typedef SaveLibraryRow = ({
  String filename,
  String? titleId,
  String systemFolder,
  Set<String> extensions,
});

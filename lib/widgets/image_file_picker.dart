import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/widgets.dart';
import 'package:neostation/services/permission_service.dart';
import 'package:neostation/widgets/tv_directory_picker.dart';

/// Image extensions the app accepts for artwork the user picks.
const List<String> pickableImageExtensions = [
  'png',
  'jpg',
  'jpeg',
  'webp',
  'gif',
];

/// Lets the user pick an image file and returns its path, or null when none
/// was picked.
///
/// Asks for the files by [extensions] rather than as "an image": Android 14+
/// answers an image request with the Photo Picker, which handed nothing back
/// to the app (a Galaxy Tab on Android 16: the art never changed), while a
/// request by file type opens the system file browser on every version.
///
/// Android TV has no system file browser for the plugin to hand off to, so
/// there the in-app browser is used instead.
Future<String?> pickImageFile(
  BuildContext context, {
  String? dialogTitle,
  List<String> extensions = pickableImageExtensions,
}) async {
  if (Platform.isAndroid && await PermissionService.isTelevision()) {
    if (!context.mounted) return null;
    return TvDirectoryPicker.showFilePicker(context, extensions: extensions);
  }

  final result = await FilePicker.pickFile(
    type: FileType.custom,
    allowedExtensions: extensions,
    dialogTitle: dialogTitle,
    windowsOptions: const WindowsOptions(lockParentWindow: true),
    linuxOptions: const LinuxOptions(lockParentWindow: true),
  );
  return result?.path;
}

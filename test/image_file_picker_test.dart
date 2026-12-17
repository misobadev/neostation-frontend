import 'package:file_picker/file_picker.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/widgets/image_file_picker.dart';

/// Picking artwork (a game's art, a collection's image): the picker is asked
/// for files by extension, never as "an image". Android 14+ answers an image
/// request with the Photo Picker, which gave nothing back on a Galaxy Tab
/// (Android 16): the user picked their box art and it never changed.

class _FakePicker extends FilePickerPlatform {
  FileType? type;
  List<String>? allowedExtensions;
  String? dialogTitle;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    this.type = type;
    this.allowedExtensions = allowedExtensions;
    this.dialogTitle = dialogTitle;
    return null;
  }
}

void main() {
  late _FakePicker picker;
  late FilePickerPlatform original;

  setUp(() {
    original = FilePickerPlatform.instance;
    picker = _FakePicker();
    FilePickerPlatform.instance = picker;
  });

  tearDown(() => FilePickerPlatform.instance = original);

  Future<BuildContext> contextOf(WidgetTester tester) async {
    late BuildContext captured;
    await tester.pumpWidget(
      Builder(
        builder: (context) {
          captured = context;
          return const SizedBox();
        },
      ),
    );
    return captured;
  }

  testWidgets('asks for image files by extension, not as an image', (
    tester,
  ) async {
    final context = await contextOf(tester);

    await pickImageFile(context, dialogTitle: 'Change image');

    expect(
      picker.type,
      FileType.custom,
      reason:
          'FileType.image on Android '
          '14+ opens the Photo Picker',
    );
    expect(picker.allowedExtensions, pickableImageExtensions);
    expect(picker.dialogTitle, 'Change image');
  });

  testWidgets('a caller can narrow the extensions', (tester) async {
    final context = await contextOf(tester);

    await pickImageFile(context, extensions: const ['png']);

    expect(picker.allowedExtensions, ['png']);
  });

  testWidgets('answers null when nothing was picked', (tester) async {
    final context = await contextOf(tester);

    expect(await pickImageFile(context), isNull);
  });
}

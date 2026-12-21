import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/app_exit_service.dart';

void main() {
  late List<String> calls;

  setUp(() {
    calls = [];
    AppExitService.closeWindow = () {
      calls.add('close');
      return true;
    };
    AppExitService.popAndroid = () async => calls.add('pop');
    AppExitService.hardExit = (code) => calls.add('exit($code)');
    AppExitService.isAndroid = () => false;
  });

  tearDown(AppExitService.resetForTesting);

  test('desktop closes the window instead of exiting the process', () async {
    await AppExitService.quit();

    expect(calls, ['close']);
  });

  test(
    'desktop exits directly only when the window cannot be closed',
    () async {
      AppExitService.closeWindow = () {
        calls.add('close');
        return false;
      };

      await AppExitService.quit();

      expect(calls, ['close', 'exit(0)']);
    },
  );

  test('android pops the activity and never touches the window', () async {
    AppExitService.isAndroid = () => true;

    await AppExitService.quit();

    expect(calls, ['pop']);
  });
}
